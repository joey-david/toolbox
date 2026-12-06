package main

// Voice commands. The always-on part is this gate: plain Go on the microphone stream, a few MB and a
// fraction of a percent of a core. It cuts sound into phrases and keeps only speech (voiced, pitched
// phrases: no clicks, typing, knocks or music beats). Each short phrase, with whatever follows it
// within 0.6 s, goes to voice/recognize.py, which is started on the first one and exits after 10
// quiet minutes, so nothing heavier runs unless someone is talking. The recognizer knows nothing but
// the commands (Vosk small models, French and English, restricted to them), and when someone spoke
// in the second before, it compares voices (a CAM++ speaker embedding) so a command only counts from
// a voice that had been quiet for a second. Audio stays in memory; nothing is recorded.
//
//	allume / allumer / on               everything on, each lamp as it last was
//	éteins / éteindre / off             everything off
//	allume le lampadaire, éteins le plafond, allume la grosse ampoule, turn off the lamp, ...
//	lumière / lights                    toggle (bare words also need a second of quiet after them)

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"time"
)

const (
	vFrame      = 160 // 10 ms
	vWindow     = 512 // 32 ms pitch window ending at the frame
	vRing       = 10 * rate
	activeDB    = 9.0 // above the room's floor
	phraseGap   = 25  // frames of quiet that end a phrase
	minPhrase   = 15  // frames; shorter is a click
	minVoiced   = 12  // pitched frames a phrase needs to count as speech
	minPitched  = 0.3 // and the share of its frames that are pitched (live: speech 0.35-0.8, typing and noise 0.07-0.25)
	joinGap     = 60  // frames: phrases closer than this are heard together ("allume … le plafond")
	quietBefore = 100 // frames a voice must have been silent before a command
	quietAfter  = 100 // frames of silence a bare word needs after it
	maxCommand  = 250 // frames: longer is conversation
	padding     = 15  // frames of audio kept around an utterance for the recognizer
)

type phrase struct {
	start, end int // frames
	voiced     int
	judged     bool
}

type voiceAction struct {
	Phrase  string   `json:"phrase"`
	Heard   *string  `json:"heard"`
	Lang    string   `json:"lang"`
	Conf    float64  `json:"conf"`
	Voice   *float64 `json:"voice"` // speaker distance to the speech before, when there was some
	Action  string   `json:"action"`
	Targets []string `json:"targets"`
	Alone   bool     `json:"alone"`
	Level   *float64 `json:"level"`
	Peak    *float64 `json:"peak"`
}

// utterance is what goes to the recognizer: a phrase and what joins it, plus the speech just before.
type utterance struct {
	start, end int
	pcm, prior []int16
}

type pendingAction struct {
	act      voiceAction
	deadline int
}

type VoiceGate struct {
	debug     bool
	frame     int
	ring      []float32
	written   int
	levels    []float64
	floor     float64
	dc        float64
	current   *phrase
	quiet     int
	phrases   []*phrase
	pending   []pendingAction
	Recognize func(u utterance) // hands an utterance to the recognizer; the answer comes back through Heard
	Act       func(act voiceAction)
	window    []float64
}

func NewVoiceGate() *VoiceGate {
	return &VoiceGate{ring: make([]float32, vRing), floor: -60, window: make([]float64, vWindow)}
}

func (g *VoiceGate) seconds(frame int) float64 { return float64(frame) * vFrame / rate }

func (g *VoiceGate) log(format string, args ...any) {
	if g.debug {
		fmt.Fprintf(os.Stderr, "%8.2fs  "+format+"\n", append([]any{g.seconds(g.frame)}, args...)...)
	}
}

// Feed takes samples in [-1, 1].
func (g *VoiceGate) Feed(samples []float32) {
	for _, s := range samples {
		g.dc += (float64(s) - g.dc) * 0.001 // the laptop mic carries a DC offset
		g.ring[g.written%vRing] = float32(float64(s) - g.dc)
		g.written++
		if g.written%vFrame == 0 {
			g.step()
		}
	}
}

func (g *VoiceGate) sample(i int) float64 {
	if i < 0 || i >= g.written || i < g.written-vRing {
		return 0
	}
	return float64(g.ring[i%vRing])
}

func (g *VoiceGate) step() {
	energy := 0.0
	for i := g.written - vFrame; i < g.written; i++ {
		v := g.sample(i)
		energy += v * v
	}
	level := 10 * math.Log10(energy/vFrame+1e-12)
	g.levels = append(g.levels, level)
	if len(g.levels) > 500 {
		g.levels = g.levels[len(g.levels)-500:]
	}
	if g.frame%10 == 0 { // the floor: 20th percentile of the last 5 s
		sorted := slices.Clone(g.levels)
		slices.Sort(sorted)
		g.floor = sorted[len(sorted)/5]
	}
	if g.frame > 50 && level > g.floor+activeDB {
		if g.current == nil {
			g.current = &phrase{start: g.frame}
		}
		if g.pitched() {
			g.current.voiced++
		}
		g.current.end = g.frame
		g.quiet = 0
	} else if g.current != nil {
		if g.quiet++; g.quiet >= phraseGap {
			p := g.current
			g.current = nil
			if n := p.end - p.start + 1; n >= minPhrase && p.voiced >= minVoiced && float64(p.voiced) >= minPitched*float64(n) {
				g.phrases = append(g.phrases, p)
				for i := range g.pending { // a bare word followed by more speech is conversation
					if pa := &g.pending[i]; pa.deadline >= 0 && p.start <= pa.deadline {
						g.log("cancelled %q: more speech followed", pa.act.Phrase)
						pa.deadline = -1
					}
				}
			}
		}
	}
	g.judge()
	g.runPending()
	g.phrases = slices.DeleteFunc(g.phrases, func(p *phrase) bool { return p.end < g.frame-600 })
	g.frame++
}

// pitched reports whether the last 32 ms carry a voice: a clear period between 70 and 400 Hz.
func (g *VoiceGate) pitched() bool {
	x := g.window
	for j := range x {
		x[j] = g.sample(g.written - vWindow + j)
	}
	for l := rate / 400; l <= rate/70; l++ {
		num, ea, eb := 0.0, 0.0, 0.0
		for j := 0; j+l < vWindow; j++ {
			num += x[j] * x[j+l]
			ea += x[j] * x[j]
			eb += x[j+l] * x[j+l]
		}
		if num/math.Sqrt(ea*eb+1e-20) > 0.5 {
			return true
		}
	}
	return false
}

// judge hands each phrase to the recognizer once what may follow it (within joinGap) is known.
func (g *VoiceGate) judge() {
	for i, p := range g.phrases {
		if p.judged {
			continue
		}
		end := p.end
		for _, q := range g.phrases[i+1:] {
			if q.start-end < joinGap {
				end = max(end, q.end)
			}
		}
		if g.current != nil && g.current.start-end < joinGap {
			return // still being said
		}
		if g.frame-end < joinGap {
			return
		}
		p.judged = true
		if end-p.start+1 > maxCommand {
			continue // a long stretch of talk
		}
		priorFrom := -1 // the speech in the second before it, for the recognizer's voice comparison
		for _, q := range g.phrases[:i] {
			if q.end >= p.start-quietBefore && priorFrom < 0 {
				priorFrom = q.start
			}
		}
		u := utterance{start: p.start, end: end, pcm: g.audio(p.start-padding, end+padding)}
		after := ""
		if priorFrom >= 0 {
			u.prior = g.audio(max(priorFrom, p.start-200), p.start-phraseGap/2)
			after = ", after other speech"
		}
		g.log("phrase %.2f s (%.0f%% pitched)%s: listening", g.seconds(end-p.start+1), 100*float64(p.voiced)/float64(p.end-p.start+1), after)
		if g.Recognize != nil {
			g.Recognize(u)
		}
	}
}

func (g *VoiceGate) audio(from, to int) []int16 {
	a, b := max(from*vFrame, g.written-vRing, 0), min(to*vFrame, g.written)
	out := make([]int16, 0, max(0, b-a))
	for i := a; i < b; i++ {
		out = append(out, int16(math.Max(-32768, math.Min(32767, g.sample(i)*32768))))
	}
	return out
}

// Heard takes the recognizer's answer for an utterance.
func (g *VoiceGate) Heard(act voiceAction, u utterance) {
	voice := ""
	if act.Voice != nil {
		voice = fmt.Sprintf(", voice distance %.2f", *act.Voice)
	}
	if act.Phrase == "" {
		heard := "nothing"
		if act.Heard != nil {
			heard = fmt.Sprintf("%q (%.2f)", *act.Heard, act.Conf)
		}
		if act.Level != nil && act.Peak != nil {
			heard += fmt.Sprintf(" [%.0f dBFS, peak %.0f]", *act.Level, *act.Peak)
		}
		g.log("not a command: heard %s%s", heard, voice)
		return
	}
	for _, p := range g.phrases { // so "le plafond" isn't judged again on its own
		if p.start >= u.start && p.start <= u.end {
			p.judged = true
		}
	}
	if !act.Alone {
		g.do(act, voice)
		return
	}
	for _, p := range g.phrases {
		if p.start > u.end && p.start <= u.end+quietAfter {
			g.log("dropped %q: more speech followed", act.Phrase)
			return
		}
	}
	g.pending = append(g.pending, pendingAction{act, u.end + quietAfter})
}

func (g *VoiceGate) runPending() {
	g.pending = slices.DeleteFunc(g.pending, func(p pendingAction) bool {
		if p.deadline < 0 {
			return true
		}
		if g.frame < p.deadline || (g.current != nil && g.current.start <= p.deadline) {
			return false // wait for the quiet after it, or for the sound in progress to be judged
		}
		g.do(p.act, "")
		return true
	})
}

func (g *VoiceGate) do(act voiceAction, voice string) {
	g.log("command %q (%s, %.2f%s): %s %v", act.Phrase, act.Lang, act.Conf, voice, act.Action, act.Targets)
	if g.Act != nil {
		g.Act(act)
	}
}

// recognizer runs voice/recognize.py on demand; it exits by itself when idle.
type recognizer struct {
	script string
	cmd    *exec.Cmd
	in     io.WriteCloser
	out    *bufio.Reader
}

func int16Bytes(pcm []int16) []byte {
	raw := make([]byte, 2*len(pcm))
	for i, v := range pcm {
		raw[2*i], raw[2*i+1] = byte(v), byte(uint16(v)>>8)
	}
	return raw
}

func (r *recognizer) ask(u utterance) (voiceAction, error) {
	var act voiceAction
	for attempt := 0; attempt < 2; attempt++ {
		if r.cmd == nil {
			started := time.Now()
			python := filepath.Join(filepath.Dir(r.script), ".venv", "bin", "python")
			cmd := exec.Command(python, "-I", r.script)
			cmd.Stderr = os.Stderr
			in, _ := cmd.StdinPipe()
			out, _ := cmd.StdoutPipe()
			if err := cmd.Start(); err != nil {
				return act, err
			}
			r.cmd, r.in, r.out = cmd, in, bufio.NewReader(out)
			if _, err := r.out.ReadString('\n'); err != nil {
				r.stop()
				return act, fmt.Errorf("recognizer didn't start: %v", err)
			}
			fmt.Fprintf(os.Stderr, "recognizer started in %.1f s\n", time.Since(started).Seconds())
		}
		_, err := fmt.Fprintf(r.in, "utt %d %d\n", len(u.pcm), len(u.prior))
		if err == nil {
			_, err = r.in.Write(append(int16Bytes(u.pcm), int16Bytes(u.prior)...))
		}
		var line string
		if err == nil {
			line, err = r.out.ReadString('\n')
		}
		if err != nil { // it had exited after being idle: start it again
			r.stop()
			continue
		}
		act = voiceAction{}
		return act, json.Unmarshal([]byte(line), &act)
	}
	return act, fmt.Errorf("recognizer keeps failing")
}

func (r *recognizer) stop() {
	if r.cmd != nil {
		r.in.Close()
		r.cmd.Process.Kill()
		r.cmd.Wait()
		r.cmd = nil
	}
}

func voiceCommand(args []string) {
	flags := flag.NewFlagSet("voice", flag.ExitOnError)
	debug := flags.Bool("debug", false, "log each phrase's numbers and the recognizer's verdict (never audio)")
	dryRun := flags.Bool("dry-run", false, "recognize but don't touch the lights")
	device := flags.String("device", "plughw:1,0", "ALSA capture device")
	file := flags.String("file", "", "run a recording through instead of the microphone (implies --dry-run)")
	script := flags.String("recognizer", "", "path to recognize.py (default: voice/ beside the binary)")
	flags.Parse(args)
	executable, _ := os.Executable()
	rec := &recognizer{script: filepath.Join(filepath.Dir(executable), "voice", "recognize.py")}
	if *script != "" {
		rec.script = *script
	}

	gate := NewVoiceGate()
	gate.debug = *debug
	gate.Act = func(act voiceAction) {
		if *dryRun || *file != "" {
			fmt.Printf("%.2fs  %s: %s %v\n", gate.seconds(gate.frame), act.Phrase, act.Action, act.Targets)
			return
		}
		body, _ := json.Marshal(map[string]any{"action": act.Action, "targets": act.Targets, "phrase": act.Phrase})
		if err := post("/api/voice", string(body)); err != nil {
			fmt.Fprintf(os.Stderr, "%q, but the lights server failed: %v\n", act.Phrase, err)
		} else {
			fmt.Printf("%q: done\n", act.Phrase)
		}
	}

	if *file != "" { // a recording, judged in step
		gate.Recognize = func(u utterance) {
			act, err := rec.ask(u)
			if err != nil {
				fatal("recognizer: %v", err)
			}
			gate.Heard(act, u)
		}
		samples, err := readWAV(*file)
		if err != nil {
			fatal("%v", err)
		}
		gate.Feed(samples)
		gate.Feed(make([]float32, 2*rate))
		rec.stop()
		return
	}

	type job struct {
		u   utterance
		act voiceAction
	}
	jobs := make(chan job, 8)
	results := make(chan job, 8)
	go func() { // recognition runs beside the audio loop, which must never stall
		for j := range jobs {
			var err error
			if j.act, err = rec.ask(j.u); err != nil {
				fmt.Fprintln(os.Stderr, "recognizer:", err)
				continue
			}
			results <- j
		}
	}()
	gate.Recognize = func(u utterance) {
		select {
		case jobs <- job{u: u}:
		default:
			gate.log("recognizer busy: skipped a phrase")
		}
	}
	command, stream := microphone(*device)
	fmt.Println("Listening for voice commands")
	buffer := make([]byte, vFrame*2*5)
	for {
		if _, err := io.ReadFull(stream, buffer); err != nil {
			rec.stop()
			fatal("microphone stream ended: %v (%v)", err, command.Wait())
		}
		gate.Feed(pcm(buffer))
		for len(results) > 0 {
			j := <-results
			gate.Heard(j.act, j.u)
		}
	}
}
