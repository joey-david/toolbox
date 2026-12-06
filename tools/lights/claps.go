package main

// Double-clap toggle: listens on the microphone and flips the lights on two claps under a second apart.
// Audio stays in memory; nothing is recorded or sent anywhere except the local on/off call.
//
// A sound counts as a clap only if it is:
//
//	sharp  rises by riseDB within 10 ms, at least loudDB above the room's recent background
//	short  falls decayDB below its peak within 150 ms (voices, doors and things that ring on fail)
//	and, when it only just decays fast enough (under crispDB), it must not be dull: its spectral
//	centroid must reach centroidHz (knocks and objects put down sit around 300-470 Hz)
//
// Calibrated on a laptop mic in a small room: real claps decayed 22-32 dB with centroids of
// 620-3700 Hz; everyday noises decayed 21 dB at most, and those decaying 15 dB or more had
// centroids under 470 Hz. Loosened twice for sensitivity, then tightened a step after false triggers.
// Two claps make a trigger only as a lone pair: gap apart, similar loudness, quiet just before the
// first, and no third sound in the after window (so applause, music beats and knocking don't fire).

import (
	"bytes"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"os/exec"
	"slices"
	"time"
)

const (
	rate       = 16000
	hop        = 80   // 5 ms
	loudDB     = 14.0 // peak above the background floor (recorded claps: 36-52 dB; lower for far spots)
	riseDB     = 12.0 // rise across two hops (10 ms)
	decayDB    = 17.0 // fall from peak by 150 ms after it, when not dull (noises that decayed 17-21 dB were all dull)
	crispDB    = 24.0 // decays at least this fast: a clap whatever its pitch
	centroidHz = 600.0
	brightDB   = 15.0   // a bright sound may decay only this much (live claps at 16-17 dB, 2800-3900 Hz)
	brightHz   = 2000.0 // noises that decayed 14 dB or more sat under 600 Hz
	gapMin     = 0.12   // seconds between the two claps
	gapMax     = 1.0
	matchDB    = 15.0 // the two claps' loudness may differ by this much (recorded pairs: up to 12 dB)
	beforeS    = 0.25 // quiet required before the pair (short, so a clap soon after speaking counts)
	afterS     = 0.5  // and no third sound after it
	cooldownS  = 1.5
	history    = 600 // hops kept: 3 s
)

func hops(seconds float64) int { return int(math.RoundToEven(seconds * rate / hop)) }

type clapHit struct {
	hop  int
	peak float64
}

type Event struct {
	At   float64
	Text string
}

// clapRun is a lone run of claps in progress: two of them toggle, three switch everything on.
type clapRun struct {
	first, last, count int
	lastPeak           float64
	fire               int    // hop at which the run is over and gets acted on
	spoiled            string // why it can't count, if something broke it
}

type ClapDetector struct {
	debug      bool
	index      int // absolute hop counter
	level      [history]float64
	audio      [history][hop]float32
	leftover   []float32
	pending    []int // onsets waiting for their decay to be measurable
	claps      []clapHit
	loud       []int // new sounds that weren't claps, for the "lone run" checks
	run        *clapRun
	quietUntil int
	floorCache float64
	floorSet   bool
	scratch    []float64
	Events     []Event
}

func (d *ClapDetector) db(i int) (float64, bool) {
	if i < 0 || i >= d.index || i < d.index-history {
		return 0, false
	}
	return d.level[i%history], true
}

// floor is the 20th percentile of the last 3 s, refreshed every 50 ms: the background moves slowly.
func (d *ClapDetector) floor() float64 {
	if d.index%10 == 0 || !d.floorSet {
		d.floorSet = true
		n := min(d.index, history)
		if n <= 20 {
			d.floorCache = -60
		} else {
			d.scratch = d.scratch[:0]
			for i := d.index - n; i < d.index; i++ {
				d.scratch = append(d.scratch, d.level[i%history])
			}
			slices.Sort(d.scratch)
			position := 0.2 * float64(n-1)
			low := int(math.Floor(position))
			high := min(low+1, n-1)
			d.floorCache = d.scratch[low] + (d.scratch[high]-d.scratch[low])*(position-float64(low))
		}
	}
	return d.floorCache
}

// Feed pushes samples in [-1, 1] and returns the runs that completed in this chunk: 2 for a double clap, 3 for a triple.
func (d *ClapDetector) Feed(samples []float32) []int {
	data := append(d.leftover, samples...)
	var fired []int
	start := 0
	for ; start+hop <= len(data); start += hop {
		var frame [hop]float32
		mean := 0.0
		for k := 0; k < hop; k++ {
			mean += float64(data[start+k])
		}
		mean /= hop
		energy := 0.0
		for k := 0; k < hop; k++ {
			frame[k] = data[start+k] - float32(mean) // the laptop mic carries a DC offset
			energy += float64(frame[k]) * float64(frame[k])
		}
		if run := d.step(&frame, 10*math.Log10(energy/hop+1e-12)); run > 0 {
			fired = append(fired, run)
		}
	}
	d.leftover = append(d.leftover[:0], data[start:]...)
	return fired
}

func (d *ClapDetector) step(frame *[hop]float32, db float64) int {
	floor := d.floor()
	d.level[d.index%history] = db
	d.audio[d.index%history] = *frame
	i := d.index
	d.index++

	before, ok := d.db(i - 2)
	if i < hops(0.3) {
		return 0 // the capture starts with a pop
	}
	near := func(list []int, span int, ahead bool) bool {
		for _, p := range list {
			if (ahead && i-p >= 0 && i-p < span) || (!ahead && abs(i-p) < span) {
				return true
			}
		}
		return false
	}
	clapWithin := func(span int, sinceOnly bool) bool {
		for _, c := range d.claps {
			if (sinceOnly && i-c.hop >= 0 && i-c.hop < span) || (!sinceOnly && i-c.hop < span) {
				return true
			}
		}
		return false
	}
	if ok && db-floor > loudDB && db-before > riseDB {
		if !near(d.pending, hops(0.1), false) && !clapWithin(hops(0.1), false) {
			d.pending = append(d.pending, i)
		}
	} else if ok && db-floor > loudDB && db-before > 6 && !clapWithin(hops(0.35), true) && !near(d.pending, hops(0.35), false) {
		d.noteLoud(i) // a new sound, not a clap's echo in the room
	}

	// Judge once the decay point exists: peak search (20 ms) + decay window (150 ms), plus a margin.
	var ready []int
	d.pending = slices.DeleteFunc(d.pending, func(p int) bool {
		if i-p >= hops(0.2) {
			ready = append(ready, p)
			return true
		}
		return false
	})
	for _, onset := range ready {
		d.judge(onset, floor)
	}

	if d.run != nil && i >= d.run.fire {
		for _, p := range d.pending {
			if p > d.run.last {
				return 0 // a later sound is still being judged; wait for it
			}
		}
		r := d.run
		d.run = nil
		for _, n := range d.loud {
			if r.spoiled == "" && r.last+hops(0.2) < n && n <= i {
				r.spoiled = "another sound followed"
			}
		}
		switch {
		case r.count < 2:
			return 0
		case r.spoiled != "":
			return d.say("rejected claps: "+r.spoiled, 0)
		case r.count > 3:
			return d.say(fmt.Sprintf("rejected claps: %d in a row", r.count), 0)
		case i < d.quietUntil:
			return d.say("rejected claps: too soon after the last command", 0)
		}
		d.quietUntil = i + hops(cooldownS)
		if r.count == 3 {
			return d.say("triple clap", 3)
		}
		return d.say(fmt.Sprintf("double clap (%.2f s apart)", float64(r.last-r.first)*hop/rate), 2)
	}
	return 0
}

func (d *ClapDetector) noteLoud(i int) {
	d.loud = append(d.loud, i)
	if len(d.loud) > 400 {
		d.loud = d.loud[len(d.loud)-400:]
	}
}

func (d *ClapDetector) judge(onset int, floor float64) {
	peakAt, peak := onset, math.Inf(-1)
	for k := 0; k < hops(0.02); k++ {
		if level, ok := d.db(onset + k); ok && level > peak {
			peakAt, peak = onset+k, level
		}
	}
	decay := 0.0
	if tail, ok := d.db(peakAt + hops(0.15)); ok {
		decay = peak - tail
	}
	centroid := d.centroid(onset)
	verdict := "rejected: too dull"
	switch {
	case decay >= brightDB && centroid >= brightHz:
		verdict = "clap"
	case decay < math.Min(decayDB, peak-floor-3): // a quiet clap can't fall further than the background
		verdict = "rejected: rings on"
	case centroid < 250: // thuds; the dullest real clap measured 368 Hz
	case decay >= crispDB || centroid >= centroidHz:
		verdict = "clap"
	}
	d.say(fmt.Sprintf("%s  +%.0f dB  decay %.0f dB  centre %.0f Hz", verdict, peak-floor, decay, centroid), 0)
	if verdict != "clap" {
		d.noteLoud(onset)
		return
	}
	d.claps = slices.DeleteFunc(d.claps, func(c clapHit) bool { return onset-c.hop >= hops(3) })
	d.claps = append(d.claps, clapHit{onset, peak})

	if r := d.run; r != nil { // extend the run in progress, or spoil it
		gap := float64(onset-r.last) * hop / rate
		window := afterS // later claps must keep coming before the run is over
		if r.count == 1 {
			window = gapMax
		}
		switch {
		case gap < gapMin:
			r.spoiled = fmt.Sprintf("claps only %.2f s apart", gap)
		case math.Abs(peak-r.lastPeak) > matchDB:
			r.spoiled = fmt.Sprintf("loudness differs by %.0f dB", math.Abs(peak-r.lastPeak))
		case gap <= window:
			r.count, r.last, r.lastPeak, r.fire = r.count+1, onset, peak, onset+hops(afterS)
		}
		return
	}

	// Start a run only from quiet: not straight after other claps (applause, a beat) or other sounds.
	earlier := false
	for _, c := range d.claps[:len(d.claps)-1] {
		// Within half a second it's applause or a beat; older, a stray sound or a missed attempt.
		earlier = earlier || onset-c.hop < hops(0.5)
	}
	busy := 0
	for k := onset - hops(beforeS); k < onset-hops(0.02); k++ {
		if level, ok := d.db(k); ok && level-floor > 10 {
			busy++
		}
	}
	noisy := busy > hops(0.05)
	reason := "a sound just before it"
	if noisy {
		reason = "sound in the 0.25 s before it"
	}
	for _, n := range d.loud {
		if !noisy && onset-hops(beforeS) <= n && n < onset {
			noisy, reason = true, fmt.Sprintf("a sound %.2f s before it", float64(onset-n)*hop/rate)
		}
	}
	switch {
	case earlier:
		d.say("rejected clap: another clap just before", 0)
	case noisy:
		d.say("rejected clap: "+reason, 0)
	default:
		d.run = &clapRun{first: onset, last: onset, count: 1, lastPeak: peak, fire: onset + hops(gapMax)}
	}
}

// centroid is the spectral centre of the 30 ms from onset, Hann-windowed like numpy's rfft check was.
func (d *ClapDetector) centroid(onset int) float64 {
	if onset < d.index-history {
		return 0
	}
	n := 6 * hop
	chunk := make([]float64, 0, n)
	for k := 0; k < 6 && onset+k < d.index; k++ {
		for _, sample := range d.audio[(onset+k)%history] {
			chunk = append(chunk, float64(sample))
		}
	}
	n = len(chunk)
	for j := range chunk {
		chunk[j] *= 0.5 - 0.5*math.Cos(2*math.Pi*float64(j)/float64(n-1))
	}
	total, weighted := 0.0, 0.0
	for k := 0; k <= n/2; k++ {
		re, im := 0.0, 0.0
		for j, x := range chunk {
			angle := 2 * math.Pi * float64(k*j) / float64(n)
			re += x * math.Cos(angle)
			im -= x * math.Sin(angle)
		}
		power := re*re + im*im
		total += power
		weighted += power * float64(k) * rate / float64(n)
	}
	return weighted / (total + 1e-12)
}

func (d *ClapDetector) say(text string, value int) int {
	at := float64(d.index) * hop / rate
	d.Events = append(d.Events, Event{at, text})
	if d.debug {
		fmt.Fprintf(os.Stderr, "%8.2fs  %s\n", at, text)
	}
	return value
}

func abs(x int) int {
	if x < 0 {
		return -x
	}
	return x
}

// Analyse runs a whole recording through a fresh detector, with a second of silence so a pair ending at the very end still fires.
func Analyse(samples []float32) (doubles, triples int, events []Event) {
	d := &ClapDetector{}
	var runs []int
	for start := 0; start < len(samples); start += 1600 {
		runs = append(runs, d.Feed(samples[start:min(start+1600, len(samples))])...)
	}
	runs = append(runs, d.Feed(make([]float32, 2*rate))...)
	for _, run := range runs {
		if run == 2 {
			doubles++
		} else {
			triples++
		}
	}
	return doubles, triples, d.Events
}

func pcm(raw []byte) []float32 {
	out := make([]float32, len(raw)/2)
	for i := range out {
		out[i] = float32(int16(binary.LittleEndian.Uint16(raw[2*i:]))) / 32768
	}
	return out
}

func microphone(device string) (*exec.Cmd, io.ReadCloser) {
	command := exec.Command("arecord", "-q", "-D", device, "-f", "S16_LE", "-r", itoa(rate), "-c", "1", "-t", "raw")
	out, err := command.StdoutPipe()
	if err == nil {
		err = command.Start()
	}
	if err != nil {
		fatal("couldn't start arecord: %v", err)
	}
	return command, out
}

func itoa(n int) string { return fmt.Sprint(n) }

func lightsURL() string {
	if url := env("LIGHTS_URL"); url != "" {
		return url
	}
	return "http://127.0.0.1:24810"
}

// post sends one command to the lights server, which owns the bulbs and remembers what to restore.
func post(path, body string) error {
	client := &http.Client{Timeout: 10 * time.Second}
	request, _ := http.NewRequest("POST", lightsURL()+path, bytes.NewReader([]byte(body)))
	request.Header.Set("Authorization", "Bearer "+env("LIGHTS_TOKEN"))
	request.Header.Set("Content-Type", "application/json")
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	response.Body.Close()
	if response.StatusCode != 200 {
		return fmt.Errorf("HTTP %d", response.StatusCode)
	}
	return nil
}

func clapsCommand(args []string) {
	flags := flag.NewFlagSet("claps", flag.ExitOnError)
	debug := flags.Bool("debug", false, "print every loud sound and why it was or wasn't a clap")
	dryRun := flags.Bool("dry-run", false, "detect but don't touch the lights")
	device := flags.String("device", "plughw:1,0", "ALSA capture device")
	seconds := flags.Float64("seconds", 0, "stop after this long (for calibration)")
	flags.Parse(args)

	detector := &ClapDetector{debug: *debug}
	command, stream := microphone(*device)
	fmt.Println("Listening for double claps")
	stop := time.Time{}
	if *seconds > 0 {
		stop = time.Now().Add(time.Duration(*seconds * float64(time.Second)))
	}
	buffer := make([]byte, hop*2*50)
	for {
		if _, err := io.ReadFull(stream, buffer); err != nil {
			fatal("microphone stream ended: %v (%v)", err, command.Wait())
		}
		for _, run := range detector.Feed(pcm(buffer)) {
			name := "double clap"
			if run == 3 {
				name = "triple clap"
			}
			if *dryRun {
				fmt.Println(name)
			} else if err := post("/api/clap", fmt.Sprintf(`{"count":%d}`, run)); err != nil { // the server knows if clapping is off
				fmt.Fprintf(os.Stderr, "%s, but the lights server failed: %v\n", name, err)
			} else {
				fmt.Println(name + ": done")
			}
		}
		if !stop.IsZero() && time.Now().After(stop) {
			command.Process.Kill()
			return
		}
	}
}
