package main

// Guided clap calibration: you do each action, press Enter, and see what the detector made of it.
// Each step is saved as a WAV under calibration/<spot>/ next to the binary, so thresholds can be
// tuned against real recordings from every spot in the room. Delete that folder whenever you like.
// The live clap service is paused while this runs (only one program can hold the mic) and restarted after.

import (
	"bufio"
	"bytes"
	"encoding/binary"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

type calibrationStep struct {
	name, instruction string
	expected          outcome
}

// outcome is how many double and triple claps a recording should produce.
type outcome struct{ doubles, triples int }

func (o outcome) String() string {
	return fmt.Sprintf("%d double, %d triple", o.doubles, o.triples)
}

var calibrationSteps = []calibrationStep{
	{"double", "Double-clap 3 times, a few seconds apart, the way you'd switch the lights.", outcome{3, 0}},
	{"single", "Clap once. Then wait a couple of seconds.", outcome{}},
	{"triple", "Triple-clap once (three claps in a row), the way you'd switch everything on.", outcome{0, 1}},
	{"talk", "Talk normally for a few seconds.", outcome{}},
	{"noise", "Make everyday noises: knock on the desk, put something down, close a door, cough.", outcome{}},
}

func analyseOutcome(samples []float32) (outcome, []Event) {
	doubles, triples, events := Analyse(samples)
	return outcome{doubles, triples}, events
}

func calibrationRoot() string {
	executable, err := os.Executable()
	if err != nil {
		fatal("%v", err)
	}
	return filepath.Join(filepath.Dir(executable), "calibration")
}

func readWAV(path string) ([]float32, error) {
	body, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if len(body) < 44 || string(body[:4]) != "RIFF" {
		return nil, fmt.Errorf("%s is not a WAV file", path)
	}
	// Walk the chunks to the sample data rather than assuming a 44-byte header.
	for offset := 12; offset+8 <= len(body); {
		size := int(binary.LittleEndian.Uint32(body[offset+4:]))
		if string(body[offset:offset+4]) == "data" {
			return pcm(body[offset+8 : min(offset+8+size, len(body))]), nil
		}
		offset += 8 + size + size%2
	}
	return nil, fmt.Errorf("%s has no audio data", path)
}

func writeWAV(path string, raw []byte) error {
	var header bytes.Buffer
	header.WriteString("RIFF")
	binary.Write(&header, binary.LittleEndian, uint32(36+len(raw)))
	header.WriteString("WAVEfmt ")
	binary.Write(&header, binary.LittleEndian, []any{uint32(16), uint16(1), uint16(1), uint32(rate), uint32(rate * 2), uint16(2), uint16(16)})
	header.WriteString("data")
	binary.Write(&header, binary.LittleEndian, uint32(len(raw)))
	return os.WriteFile(path, append(header.Bytes(), raw...), 0o600)
}

func analyseCommand(args []string) {
	if len(args) == 0 {
		fatal("usage: lightsd analyse file.wav...")
	}
	for _, path := range args {
		samples, err := readWAV(path)
		if err != nil {
			fatal("%v", err)
		}
		heard, events := analyseOutcome(samples)
		fmt.Printf("%s: %.1f s, %v\n", path, float64(len(samples))/rate, heard)
		for _, event := range events {
			fmt.Printf("  %6.2fs %s\n", event.At, event.Text)
		}
	}
}

func service(action string) {
	exec.Command("systemctl", "--user", action, "lights-claps").Run()
}

func calibrateCommand(args []string) {
	flags := flag.NewFlagSet("calibrate", flag.ExitOnError)
	device := flags.String("device", "plughw:1,0", "ALSA capture device")
	details := flags.Bool("details", false, "list every sound the detector judged")
	flags.Parse(args)

	input := bufio.NewReader(os.Stdin)
	ask := func(prompt string) string {
		fmt.Print(prompt)
		line, _ := input.ReadString('\n')
		return strings.TrimSpace(line)
	}
	wasRunning := exec.Command("systemctl", "--user", "is-active", "--quiet", "lights-claps").Run() == nil
	if wasRunning {
		service("stop")
		defer service("start")
	}
	type result struct {
		spot, step      string
		expected, heard outcome
	}
	var results []result
	slug := regexp.MustCompile(`[^\w-]+`)
	fmt.Println("Guided clap calibration. Recordings go to", calibrationRoot())
	for {
		spot := ask("\nWhere in the room are you? (e.g. bed, desk, door; Enter alone to finish) ")
		if spot == "" {
			break
		}
		folder := filepath.Join(calibrationRoot(), strings.ToLower(strings.Trim(slug.ReplaceAllString(spot, "-"), "-")))
		if err := os.MkdirAll(folder, 0o700); err != nil {
			fatal("%v", err)
		}
		for _, step := range calibrationSteps {
			fmt.Printf("\n[%s] %s\n", spot, step.instruction)
			ask("   Press Enter, wait a second, then start... ")
			command := exec.Command("arecord", "-q", "-D", *device, "-f", "S16_LE", "-r", itoa(rate), "-c", "1", "-t", "raw")
			stream, _ := command.StdoutPipe()
			var stderr bytes.Buffer
			command.Stderr = &stderr
			if err := command.Start(); err != nil {
				fatal("couldn't start arecord: %v", err)
			}
			captured := make(chan []byte)
			go func() { raw, _ := io.ReadAll(stream); captured <- raw }()
			time.Sleep(300 * time.Millisecond)
			if command.ProcessState != nil {
				fatal("couldn't open the microphone: %s", strings.TrimSpace(stderr.String()))
			}
			ask("   Recording. Press Enter when you're done... ")
			command.Process.Signal(os.Interrupt)
			raw := <-captured
			command.Wait()
			raw = raw[:len(raw)/2*2]
			if err := writeWAV(filepath.Join(folder, step.name+".wav"), raw); err != nil {
				fatal("%v", err)
			}
			heard, events := analyseOutcome(pcm(raw))
			verdict := "as expected"
			if heard != step.expected {
				verdict = fmt.Sprintf("expected %v", step.expected)
			}
			fmt.Printf("   Heard %v (%s).\n", heard, verdict)
			if *details || heard != step.expected {
				for _, event := range events {
					fmt.Printf("      %6.2fs  %s\n", event.At, event.Text)
				}
			}
			results = append(results, result{spot, step.name, step.expected, heard})
		}
	}
	if len(results) > 0 {
		fmt.Println("\nSummary")
		for _, r := range results {
			mark := "ok"
			if r.heard != r.expected {
				mark = "MISS"
			}
			fmt.Printf("  %-12s %-7s heard %v, expected %v  %s\n", r.spot, r.step, r.heard, r.expected, mark)
		}
		fmt.Println("\nRecordings are in", calibrationRoot()+". Tell Claude you're done so it can tune against them.")
	}
}
