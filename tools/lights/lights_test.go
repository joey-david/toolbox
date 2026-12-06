package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"math/rand/v2"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Real recordings from calibration/ (made with `lightsd calibrate`): every spot must behave.
// They stay out of the code; the test skips when the folder isn't there.
func TestRecordings(t *testing.T) {
	spots, _ := filepath.Glob("calibration/*")
	if len(spots) == 0 {
		t.Skip("no calibration recordings")
	}
	for _, spot := range spots {
		for _, step := range calibrationSteps {
			path := filepath.Join(spot, step.name+".wav")
			if _, err := os.Stat(path); err != nil {
				continue
			}
			t.Run(filepath.Base(spot)+"/"+step.name, func(t *testing.T) {
				samples, err := readWAV(path)
				if err != nil {
					t.Fatal(err)
				}
				if heard, events := analyseOutcome(samples); heard != step.expected {
					t.Errorf("heard %v, expected %v:\n%s", heard, step.expected, describe(events))
				}
			})
		}
	}
}

func describe(events []Event) string {
	var lines []string
	for _, e := range events {
		lines = append(lines, strings.TrimSpace(strings.Join([]string{formatSeconds(e.At), e.Text}, " ")))
	}
	return strings.Join(lines, "\n")
}

func formatSeconds(s float64) string {
	b, _ := json.Marshal(math.Round(s*100) / 100)
	return string(b) + "s"
}

// Synthetic sounds: what must fire and what must not.
type synth struct{ rng *rand.Rand }

func newSynth() synth { return synth{rand.New(rand.NewPCG(7, 7))} }

func (s synth) silence(seconds, level float64) []float32 {
	out := make([]float32, int(seconds*rate))
	for i := range out {
		out[i] = float32(s.rng.NormFloat64() * level)
	}
	return out
}

// clap is a broadband crack that dies within a few tens of ms, with a room tail (small room: room=0.06).
func (s synth) clap(gain, room float64) []float32 {
	n := int(0.45 * rate)
	burst := make([]float64, n)
	peak := 0.0
	previous := 0.0
	for i := range burst {
		x := s.rng.NormFloat64() * math.Exp(-float64(i)/rate/0.006)
		burst[i], previous = x-previous, x // tilt the energy upwards in frequency
		peak = math.Max(peak, math.Abs(burst[i]))
	}
	out := make([]float32, n)
	for i := range out {
		tail := s.rng.NormFloat64() * room * math.Exp(-float64(i)/rate/0.08)
		out[i] = float32(gain*burst[i]/peak + tail)
	}
	return out
}

// thump is a door slam: low, with a long ring.
func (s synth) thump(gain float64) []float32 {
	out := make([]float32, int(0.4*rate))
	for i := range out {
		t := float64(i) / rate
		out[i] = float32(gain * (math.Sin(2*math.Pi*90*t)*math.Exp(-t/0.12) + 0.3*math.Sin(2*math.Pi*180*t)*math.Exp(-t/0.08)))
	}
	return out
}

// speech is syllable-like bursts of low harmonics.
func (s synth) speech(seconds float64) []float32 {
	out := s.silence(seconds, 0.002)
	n := int(0.18 * rate)
	for start := 0.1; start < seconds-0.2; start += 0.26 {
		f := 140 + s.rng.Float64()*80
		at := int(start * rate)
		for i := 0; i < n && at+i < len(out); i++ {
			t := float64(i) / rate
			v := 0.0
			for k := 1.0; k < 6; k++ {
				v += math.Sin(2*math.Pi*f*k*t) / k
			}
			out[at+i] += float32(v * math.Sin(math.Pi*float64(i)/float64(n-1)) * 0.3)
		}
	}
	return out
}

type hit struct {
	at    float64
	sound []float32
}

func mix(base []float32, hits ...hit) []float32 {
	out := append([]float32{}, base...)
	for _, h := range hits {
		start := int(h.at * rate)
		for i, v := range h.sound {
			if start+i < len(out) {
				out[start+i] += v
			}
		}
	}
	return out
}

func count(samples []float32) outcome {
	doubles, triples, _ := Analyse(samples)
	return outcome{doubles, triples}
}

func TestSynthetic(t *testing.T) {
	s := newSynth()
	clap := func() []float32 { return s.clap(0.5, 0.02) }
	late := func() []float32 { // peaks ~15 ms after onset: once judged before its decay existed
		sound := clap()
		ramp := int(0.015 * rate)
		out := make([]float32, 0, ramp+len(sound))
		for i := 0; i < ramp; i++ {
			out = append(out, sound[i]*float32(0.2+0.8*float64(i)/float64(ramp-1))*0.3)
		}
		return append(out, sound...)
	}
	beats := []hit{}
	for k := 0; k < 8; k++ {
		beats = append(beats, hit{0.5 + float64(k)*0.45, s.clap(0.4, 0.02)})
	}
	none, double, triple := outcome{}, outcome{1, 0}, outcome{0, 1}
	cases := []struct {
		name   string
		signal []float32
		want   outcome
	}{
		{"double clap fires once", mix(s.silence(3, 0.002), hit{1.0, clap()}, hit{1.4, clap()}), double},
		{"fast pair", mix(s.silence(3, 0.002), hit{1.0, clap()}, hit{1.18, clap()}), double},
		{"slow pair", mix(s.silence(3, 0.002), hit{1.0, clap()}, hit{1.9, s.clap(0.35, 0.02)}), double},
		{"single clap", mix(s.silence(3, 0.002), hit{1.0, clap()}), none},
		{"too far apart", mix(s.silence(4, 0.002), hit{1.0, clap()}, hit{2.3, clap()}), none},
		{"three claps", mix(s.silence(4, 0.002), hit{1.0, clap()}, hit{1.35, clap()}, hit{1.7, clap()}), triple},
		{"four claps", mix(s.silence(4, 0.002), hit{1.0, clap()}, hit{1.3, clap()}, hit{1.6, clap()}, hit{1.9, clap()}), none},
		{"door slams", mix(s.silence(3, 0.002), hit{1.0, s.thump(0.8)}, hit{1.5, s.thump(0.8)}), none},
		{"speech", s.speech(4), none},
		{"clap right after speaking", mix(append(s.speech(2), s.silence(2, 0.002)...), hit{2.05, clap()}, hit{2.4, clap()}), double},
		{"rhythm", mix(s.silence(5, 0.01), beats...), none},
		{"over background noise", mix(s.silence(3, 0.02), hit{1.0, clap()}, hit{1.45, clap()}), double},
		{"echoey room", mix(s.silence(3, 0.002), hit{1.0, s.clap(0.5, 0.06)}, hit{1.27, s.clap(0.5, 0.06)}), double},
		{"three claps, echoey", mix(s.silence(4, 0.002), hit{1.0, s.clap(0.5, 0.06)}, hit{1.3, s.clap(0.5, 0.06)}, hit{1.6, s.clap(0.5, 0.06)}), triple},
		{"late peak", mix(s.silence(3, 0.002), hit{1.0, late()}, hit{1.28, late()}), double},
		{"two double claps", mix(s.silence(6, 0.002), hit{1.0, clap()}, hit{1.4, clap()}, hit{4.0, clap()}, hit{4.4, clap()}), outcome{2, 0}},
		{"retry after a miss", mix(s.silence(5, 0.002), hit{1.0, clap()}, hit{2.3, clap()}, hit{2.6, clap()}), double},
	}
	for _, c := range cases {
		if got := count(c.signal); got != c.want {
			t.Errorf("%s: heard %v, want %v", c.name, got, c.want)
		}
	}
}

// Reference values from the Python version this replaced.
func TestColourEncoding(t *testing.T) {
	for _, c := range []struct {
		color      string
		brightness int
		want       string
	}{
		{"#005aff", 100, "005aff00dbffff"}, {"#ff3300", 70, "b22400000cffb2"}, {"#ff3300", 30, "4c0f00000cff4c"},
		{"#ffffff", 50, "80808000000080"}, {"#00ff00", 10, "001a000078ff1a"},
	} {
		if got := encodeColour(c.color, c.brightness); got != c.want {
			t.Errorf("encodeColour(%s, %d) = %s, want %s", c.color, c.brightness, got, c.want)
		}
	}
	light := decodeTeckin(map[string]any{"1": true, "2": "colour", "5": "005aff00daffff"}) // hue 218 is #005eff in both
	if light.Color != "#005eff" || light.Brightness != 100 {
		t.Errorf("decoded %+v", light)
	}
}

// Tuya 3.3 framing and AES-ECB encryption round-trip check.
func TestTuyaFrameRoundTrip(t *testing.T) {
	link, err := NewTuyaLink("00000000000000000000", "0.0.0.0", "0123456789abcdef")
	if err != nil {
		t.Fatalf("NewTuyaLink failed: %v", err)
	}
	payload := `{"dps":{"1":true,"5":"005aff00daffff"}}`
	encrypted := link.encrypt([]byte(payload))
	body := append([]byte{0, 0, 0, 0}, encrypted...)
	frame := link.frame(tuyaQuery, body, 1)
	if hex.EncodeToString(frame[:4]) != "000055aa" || hex.EncodeToString(frame[len(frame)-4:]) != "0000aa55" {
		t.Fatalf("unexpected frame envelope: %x", frame)
	}
	command, message, err := link.parse(frame[:16], frame[16:])
	if err != nil || command != tuyaQuery || message["dps"].(map[string]any)["5"] != "005aff00daffff" {
		t.Fatalf("reply decoded to %d %v %v", command, message, err)
	}
}

func TestSettingsValidation(t *testing.T) {
	for body, want := range map[string]string{
		`{}`: "Send on", `{"on":false,"brightness":50}`: "Turning off", `{"brightness":5}`: "brightness must be",
		`{"color":"#zzzzzz"}`: "color must be", `{"temperature":3000,"color":"#ffffff"}`: "not both", `{"glow":1}`: "Unknown setting",
	} {
		var raw map[string]json.RawMessage
		json.Unmarshal([]byte(body), &raw)
		if _, err := parseSettings(raw); err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: got %v, want %q", body, err, want)
		}
	}
}

// fakeBulb behaves like a bulb that, given a bare "on", comes back at full brightness (as the real
// ones did), so restoring has to be done by the server. It can also lose power.
type fakeBulb struct {
	id      string
	mu      sync.Mutex
	light   Light
	noPower bool
}

func (f *fakeBulb) ID() string    { return f.id }
func (f *fakeBulb) Label() string { return strings.ToUpper(f.id) }
func (f *fakeBulb) Read() (Light, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.noPower {
		return Light{}, errors.New("no answer")
	}
	return f.light, nil
}
func (f *fakeBulb) Apply(s Settings, current Light) (Light, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.noPower {
		return current, errors.New("no answer")
	}
	f.light.On = s.On == nil || *s.On
	if f.light.On && s.Brightness == nil && s.Color == nil && s.Temperature == nil {
		f.light.Brightness = 100
	}
	if s.Brightness != nil {
		f.light.Brightness = *s.Brightness
	}
	if s.Color != nil {
		f.light.Color, f.light.Temperature = *s.Color, 0
	}
	if s.Temperature != nil {
		f.light.Temperature, f.light.Color = *s.Temperature, ""
	}
	return f.light, nil
}

func (f *fakeBulb) set(light Light) {
	f.mu.Lock()
	f.light = light
	f.mu.Unlock()
}

func fakeLights(t *testing.T, bulbs ...*fakeBulb) *Lights {
	t.Setenv("HOME", t.TempDir())
	l := &Lights{cache: map[string]State{}, changed: map[string]time.Time{}, memory: home("memory.json")}
	for _, b := range bulbs {
		l.bulbs = append(l.bulbs, b)
	}
	l.loadMemory()
	l.each(l.bulbs, l.refresh)
	return l
}

// When the ceiling was turned off externally, double clap turns off the lamp, the next double
// clap must bring back only the lamp, as it was; a triple clap then brings back both as they were.
func TestToggleRestoresWhatWasOn(t *testing.T) {
	lamp := &fakeBulb{id: "lampadaire", light: Light{On: true, Brightness: 40, Temperature: 3000}}
	ceiling := &fakeBulb{id: "plafond", light: Light{On: true, Brightness: 70, Color: "#ff3300"}}
	l := fakeLights(t, lamp, ceiling)
	ceiling.set(Light{Brightness: 70, Color: "#ff3300"}) // switched off in the app
	l.refresh(ceiling)

	l.Toggle(nil)
	if lamp.light.On || ceiling.light.On {
		t.Fatalf("first toggle should leave both off: lamp %+v ceiling %+v", lamp.light, ceiling.light)
	}
	l.Toggle(nil)
	if !lamp.light.On || lamp.light.Brightness != 40 || lamp.light.Temperature != 3000 {
		t.Errorf("lamp not restored: %+v", lamp.light)
	}
	if ceiling.light.On {
		t.Errorf("ceiling came back on, but it was off before the toggle")
	}
	on := true
	l.Apply(Settings{On: &on}, nil) // triple clap
	if !ceiling.light.On || ceiling.light.Brightness != 70 || ceiling.light.Color != "#ff3300" {
		t.Errorf("ceiling not restored by all-on: %+v", ceiling.light)
	}

	// The memory survives a restart.
	again := fakeLights(t, lamp, ceiling)
	again.memory = l.memory
	again.loadMemory()
	if again.lastOn["plafond"].Color != "#ff3300" {
		t.Errorf("last light not reloaded: %+v", again.lastOn)
	}
}

// A bulb dropping off the Wi-Fi (or losing power) changes nothing else: the other lamp stays as it is.
func TestUnreachableBulbLeavesTheOtherAlone(t *testing.T) {
	lamp := &fakeBulb{id: "lampadaire", light: Light{On: true, Brightness: 40, Temperature: 3000}}
	ceiling := &fakeBulb{id: "plafond", light: Light{On: true, Brightness: 70, Temperature: 2700}}
	l := fakeLights(t, lamp, ceiling)
	ceiling.noPower = true
	l.refresh(ceiling)
	l.refresh(lamp)
	if states, _ := l.States(nil); !states[0].Online || states[1].Online || !lamp.light.On {
		t.Errorf("states after the ceiling dropped: %+v, lamp %+v", states, lamp.light)
	}
}

func TestHTTPAPI(t *testing.T) {
	a, b := &fakeBulb{id: "a", light: Light{On: true, Brightness: 80, Temperature: 2700}}, &fakeBulb{id: "b"}
	lights := fakeLights(t, a, b)
	server := httptest.NewServer(handler(lights, NewStore(), "secret"))
	defer server.Close()

	call := func(method, path, body string, auth bool) (int, map[string]any) {
		request, _ := http.NewRequest(method, server.URL+path, strings.NewReader(body))
		if body != "" {
			request.Header.Set("Content-Type", "application/json")
		}
		if auth {
			request.Header.Set("Authorization", "Bearer secret")
		}
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		var out map[string]any
		json.NewDecoder(response.Body).Decode(&out)
		return response.StatusCode, out
	}
	if code, _ := call("POST", "/api/set", `{"on":true}`, false); code != 403 {
		t.Errorf("unauthenticated write: %d, want 403", code)
	}
	if code, out := call("POST", "/api/set", `{"brightness":40,"targets":["b"]}`, true); code != 200 || b.light.Brightness != 40 || a.light.Brightness != 80 {
		t.Errorf("targeted set: %d %v", code, out)
	}
	if code, _ := call("POST", "/api/set", `{"brightness":5}`, true); code != 400 {
		t.Errorf("bad brightness: %d, want 400", code)
	}
	if code, out := call("POST", "/api/favorites", `{"name":"Reading"}`, true); code != 200 || out["name"] != "Reading" {
		t.Errorf("save favourite: %d %v", code, out)
	}
	call("POST", "/api/set", `{"on":false}`, true)
	if code, _ := call("POST", "/api/favorites/apply", `{"name":"Reading"}`, true); code != 200 || !a.light.On || a.light.Brightness != 80 {
		t.Errorf("apply favourite: %d %+v", code, a.light)
	}
	if code, _ := call("POST", "/api/favorites/apply", `{"name":"Nope"}`, true); code != 404 {
		t.Errorf("missing favourite: %d, want 404", code)
	}
	code, out := call("POST", "/api/automations", `{"kind":"daily","time":"07:15","days":[4,0,0],"action":{"settings":{"on":true}}}`, true)
	if code != 200 || out["time"] != "07:15" {
		t.Fatalf("add daily: %d %v", code, out)
	}
	if days := out["days"].([]any); len(days) != 2 {
		t.Errorf("days not deduplicated: %v", days)
	}
	if code, _ := call("POST", "/api/automations", `{"kind":"timer","minutes":0,"action":{"settings":{"on":false}}}`, true); code != 400 {
		t.Errorf("zero-minute timer: %d, want 400", code)
	}
	if code, _ := call("DELETE", "/api/automations?id="+out["id"].(string), "", true); code != 200 {
		t.Errorf("delete automation: %d", code)
	}
	if code, _ := call("POST", "/api/toggle", "", true); code != 200 || a.light.On || b.light.On {
		t.Errorf("toggle off: %d %+v %+v", code, a.light, b.light)
	}
	if code, _ := call("POST", "/api/toggle", `{"targets":["a"]}`, true); code != 200 || !a.light.On || a.light.Brightness != 80 {
		t.Errorf("toggle back: %d %+v", code, a.light)
	}
	if code, _ := call("POST", "/api/claps", `{"enabled":false}`, true); code != 200 {
		t.Errorf("switch clapping off: %d", code)
	}
	if code, out := call("POST", "/api/clap", `{"count":2}`, true); code != 200 || out["ignored"] == nil || !a.light.On {
		t.Errorf("clap while switched off: %d %v %+v", code, out, a.light)
	}
	call("POST", "/api/claps", `{"enabled":true}`, true)
	if code, _ := call("POST", "/api/clap", `{"count":2}`, true); code != 200 || a.light.On {
		t.Errorf("double clap: %d %+v", code, a.light)
	}
	if code, _ := call("POST", "/api/clap", `{"count":3}`, true); code != 200 || !a.light.On || !b.light.On {
		t.Errorf("triple clap: %d %+v %+v", code, a.light, b.light)
	}
	if code, _ := call("POST", "/api/clap", `{"count":4}`, true); code != 400 {
		t.Errorf("four claps: %d, want 400", code)
	}
	if code, out := call("GET", "/api/state", "", false); code != 200 || len(out["bulbs"].([]any)) != 2 ||
		out["claps"] != true || len(out["favorites"].([]any)) != 1 {
		t.Errorf("state: %d %v", code, out)
	}
	if code, _ := call("GET", "/", "", false); code != 200 {
		t.Errorf("panel page: %d", code)
	}
}
