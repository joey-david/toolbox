package main

import (
	"math"
	"testing"
)

// vowel is a voiced, speech-like sound: harmonics of f0 with a syllable envelope.
func (s synth) vowel(seconds, f0, gain float64) []float32 {
	n := int(seconds * rate)
	out := make([]float32, n)
	for i := range out {
		t := float64(i) / rate
		v := 0.0
		for k := 1.0; k < 12; k++ {
			v += math.Sin(2*math.Pi*f0*k*t) / k
		}
		out[i] = float32(gain * v * math.Sin(math.Pi*float64(i)/float64(n-1)))
	}
	return out
}

// The gate wakes the recognizer for speech only, says when someone spoke just before, and leaves
// long talk alone.
func TestVoiceGate(t *testing.T) {
	s := newSynth()
	run := func(signal []float32) (calls []utterance) {
		g := NewVoiceGate()
		g.Recognize = func(u utterance) { calls = append(calls, u) }
		g.Feed(signal)
		g.Feed(make([]float32, 2*rate))
		return calls
	}
	typing := []hit{}
	for k := 0; k < 30; k++ {
		typing = append(typing, hit{1 + float64(k)*0.13, s.clap(0.2, 0.01)})
	}
	cases := []struct {
		name         string
		signal       []float32
		calls, prior int
	}{
		{"silence", s.silence(4, 0.002), 0, 0},
		{"typing and claps", mix(s.silence(6, 0.002), typing...), 0, 0},
		{"door slams (low and pitched: the recognizer hears nothing)", mix(s.silence(3, 0.002), hit{1.0, s.thump(0.8)}, hit{1.5, s.thump(0.8)}), 1, 0},
		{"a word after quiet", mix(s.silence(4, 0.002), hit{1.5, s.vowel(0.5, 120, 0.1)}), 1, 0},
		{"two words heard together", mix(s.silence(4, 0.002), hit{1.5, s.vowel(0.4, 120, 0.1)}, hit{2.25, s.vowel(0.5, 120, 0.1)}), 2, 1}, // both, then the second alone
		{"a word right after other speech", mix(s.silence(5, 0.002), hit{1.0, s.vowel(1.0, 200, 0.1)}, hit{2.5, s.vowel(0.5, 120, 0.1)}), 2, 1},
		{"long talk", mix(s.silence(6, 0.002), hit{1.0, s.vowel(3.5, 150, 0.1)}), 0, 0},
	}
	for _, c := range cases {
		calls := run(c.signal)
		prior := 0
		for _, u := range calls {
			if len(u.prior) > 0 {
				prior++
			}
		}
		if len(calls) != c.calls || prior != c.prior {
			t.Errorf("%s: %d recognizer calls (%d after speech), want %d (%d)", c.name, len(calls), prior, c.calls, c.prior)
		}
	}
}
