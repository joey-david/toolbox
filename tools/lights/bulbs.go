package main

// Both bulbs behind one interface: WiZ over UDP 38899, TECKIN over the Tuya LAN protocol.

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// userError is a bad request (400), or a missing favourite or automation (404).
type userError struct {
	msg  string
	code int
}

func (e userError) Error() string { return e.msg }

func bad(format string, args ...any) error {
	return userError{fmt.Sprintf(format, args...), 400}
}

func missing(format string, args ...any) error {
	return userError{fmt.Sprintf(format, args...), 404}
}

// Settings is a validated request: any of on, brightness (10-100), temperature (K) or color.
type Settings struct {
	On          *bool   `json:"on,omitempty"`
	Brightness  *int    `json:"brightness,omitempty"`
	Temperature *int    `json:"temperature,omitempty"`
	Color       *string `json:"color,omitempty"`
}

func parseSettings(raw map[string]json.RawMessage) (Settings, error) {
	var s Settings
	if len(raw) == 0 {
		return s, bad("Send on, brightness, temperature or color")
	}
	var unknown []string
	for key := range raw {
		if key != "on" && key != "brightness" && key != "temperature" && key != "color" {
			unknown = append(unknown, key)
		}
	}
	if len(unknown) > 0 {
		sort.Strings(unknown)
		return s, bad("Unknown setting: %s", strings.Join(unknown, ", "))
	}
	_, hasTemperature := raw["temperature"]
	_, hasColor := raw["color"]
	if hasTemperature && hasColor {
		return s, bad("Send temperature or color, not both")
	}
	if value, ok := raw["on"]; ok {
		var on bool
		if json.Unmarshal(value, &on) != nil {
			return s, bad("on must be true or false")
		}
		if !on && len(raw) > 1 {
			return s, bad("Turning off takes no other settings")
		}
		s.On = &on
	}
	for _, field := range []struct {
		name      string
		low, high float64
		into      **int
	}{{"brightness", 10, 100, &s.Brightness}, {"temperature", 2200, 6500, &s.Temperature}} {
		value, ok := raw[field.name]
		if !ok {
			continue
		}
		var number float64
		if json.Unmarshal(value, &number) != nil || number < field.low || number > field.high {
			return s, bad("%s must be %.0f–%.0f", field.name, field.low, field.high)
		}
		rounded := int(math.RoundToEven(number))
		*field.into = &rounded
	}
	if value, ok := raw["color"]; ok {
		var color string
		if json.Unmarshal(value, &color) != nil || !isColor(color) {
			return s, bad("color must be #rrggbb")
		}
		color = strings.ToLower(color)
		s.Color = &color
	}
	return s, nil
}

// validate re-checks settings that arrive already typed (favourites, automations).
func (s Settings) validate() (Settings, error) {
	raw := map[string]json.RawMessage{}
	body, _ := json.Marshal(s)
	json.Unmarshal(body, &raw)
	return parseSettings(raw)
}

func isColor(value string) bool {
	if len(value) != 7 || value[0] != '#' {
		return false
	}
	_, err := strconv.ParseUint(value[1:], 16, 32)
	return err == nil
}

func rgb(color string) (int, int, int) {
	n, _ := strconv.ParseUint(color[1:], 16, 32)
	return int(n >> 16 & 255), int(n >> 8 & 255), int(n & 255)
}

// Light is what a bulb shows: a white temperature or a colour, never both.
type Light struct {
	On          bool
	Brightness  int
	Temperature int    // kelvin; 0 while showing a colour
	Color       string // "#rrggbb"; "" while white
}

// State is a bulb's entry in the cache, flattened into the JSON the panel and clients read.
type State struct {
	ID, Label string
	Online    bool
	Light     *Light
	Error     string
	ReadAt    float64
}

func (s State) MarshalJSON() ([]byte, error) {
	out := map[string]any{"id": s.ID, "label": s.Label, "online": s.Online}
	if s.ReadAt > 0 {
		out["read_at"] = s.ReadAt
	}
	if s.Error != "" {
		out["error"] = s.Error
	}
	if s.Light != nil {
		out["on"], out["brightness"] = s.Light.On, s.Light.Brightness
		out["temperature"], out["color"] = nil, nil
		if s.Light.Temperature > 0 {
			out["temperature"] = s.Light.Temperature
		}
		if s.Light.Color != "" {
			out["color"] = s.Light.Color
		}
	}
	return json.Marshal(out)
}

type Bulb interface {
	ID() string
	Label() string
	Read() (Light, error)
	Apply(s Settings, current Light) (Light, error)
}

func clamp(value, low, high int) int { return max(low, min(high, value)) }

func number(value any) (float64, bool) {
	n, ok := value.(float64)
	return n, ok
}

// Wiz speaks JSON over UDP 38899; every reply is checked against the bulb's MAC.
type Wiz struct{ id, label, ip, mac string }

func (w *Wiz) ID() string    { return w.id }
func (w *Wiz) Label() string { return w.label }

func (w *Wiz) send(method string, params map[string]any) (map[string]any, error) {
	conn, err := net.ListenUDP("udp4", nil)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	packet, _ := json.Marshal(map[string]any{"method": method, "params": params})
	target := &net.UDPAddr{IP: net.ParseIP(w.ip), Port: 38899}
	buffer := make([]byte, 4096)
	for attempt := 0; attempt < 3; attempt++ {
		conn.WriteToUDP(packet, target)
		conn.SetReadDeadline(time.Now().Add(1500 * time.Millisecond))
		for {
			n, from, err := conn.ReadFromUDP(buffer)
			if err != nil {
				break // timed out: send again
			}
			if from.IP.String() != w.ip {
				continue
			}
			var reply struct {
				Result map[string]any `json:"result"`
				Error  any            `json:"error"`
			}
			if json.Unmarshal(buffer[:n], &reply) != nil {
				continue
			}
			if reply.Error != nil {
				return nil, fmt.Errorf("%s refused %s: %v", w.label, method, reply.Error)
			}
			return reply.Result, nil
		}
	}
	return nil, fmt.Errorf("%s did not answer at %s", w.label, w.ip)
}

func (w *Wiz) Read() (Light, error) {
	r, err := w.send("getPilot", map[string]any{})
	if err != nil {
		return Light{}, err
	}
	if mac, _ := r["mac"].(string); strings.ToLower(mac) != w.mac {
		return Light{}, fmt.Errorf("another device answered at %s", w.ip)
	}
	on, _ := r["state"].(bool)
	dimming, _ := number(r["dimming"])
	light := Light{On: on, Brightness: int(dimming)}
	if temp, ok := number(r["temp"]); ok {
		light.Temperature = int(temp)
	} else if red, ok := number(r["r"]); ok {
		green, _ := number(r["g"])
		blue, _ := number(r["b"])
		light.Color = fmt.Sprintf("#%02x%02x%02x", int(red), int(green), int(blue))
	}
	return light, nil
}

// Apply sends one setPilot and returns the resulting light; the bulb's ack stands in for a read-back.
func (w *Wiz) Apply(s Settings, current Light) (Light, error) {
	if s.On != nil && !*s.On {
		_, err := w.send("setPilot", map[string]any{"state": false})
		current.On = false
		return current, err
	}
	params, out := map[string]any{"state": true}, current
	out.On = true
	if s.Brightness != nil {
		params["dimming"], out.Brightness = *s.Brightness, *s.Brightness
	}
	if s.Temperature != nil {
		kelvin := clamp(*s.Temperature, 2200, 6500)
		params["temp"], out.Temperature, out.Color = kelvin, kelvin, ""
	}
	if s.Color != nil {
		params["r"], params["g"], params["b"] = rgb(*s.Color)
		out.Color, out.Temperature = *s.Color, 0
	}
	_, err := w.send("setPilot", params)
	return out, err
}

// Teckin is the TECKIN SB50: Tuya data points 1 on, 2 mode, 3 brightness, 4 white temperature, 5 colour.
type Teckin struct {
	id, label, ip, deviceID string
	link                    *TuyaLink
	mu                      sync.Mutex
	dps                     map[string]any
}

const teckinLow, teckinHigh = 2700, 6500

func (t *Teckin) ID() string    { return t.id }
func (t *Teckin) Label() string { return t.label }

func (t *Teckin) call(work func() (map[string]any, error)) (map[string]any, error) {
	var err error
	for attempt := 0; attempt < 3; attempt++ {
		var reply map[string]any
		if reply, err = work(); err == nil {
			return reply, nil
		}
		time.Sleep(time.Duration(1500*(attempt+1)) * time.Millisecond)
	}
	return nil, fmt.Errorf("%s did not answer at %s: %v", t.label, t.ip, err)
}

func (t *Teckin) read() (Light, error) {
	reply, err := t.call(t.link.Status)
	if err != nil {
		return Light{}, err
	}
	return t.decodeReply(reply)
}

func (t *Teckin) decodeReply(reply map[string]any) (Light, error) {
	if id, ok := reply["devId"].(string); ok && id != t.deviceID {
		return Light{}, fmt.Errorf("another device answered at %s", t.ip)
	}
	dps, ok := reply["dps"].(map[string]any)
	if !ok {
		return Light{}, fmt.Errorf("%s sent no state", t.label)
	}
	t.dps = dps
	return decodeTeckin(t.dps), nil
}

func (t *Teckin) Read() (Light, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.read()
}

func decodeTeckin(dps map[string]any) Light {
	on, _ := dps["1"].(bool)
	light := Light{On: on}
	if mode, _ := dps["2"].(string); mode == "colour" {
		if value, ok := dps["5"].(string); ok && len(value) >= 14 {
			hue, _ := strconv.ParseUint(value[6:10], 16, 16)
			sat, _ := strconv.ParseUint(value[10:12], 16, 8)
			val, _ := strconv.ParseUint(value[12:14], 16, 8)
			r, g, b := hsvToRGB(float64(hue)/360, float64(sat)/255, 1)
			light.Color = fmt.Sprintf("#%02x%02x%02x", r, g, b)
			light.Brightness = max(10, int(math.RoundToEven(float64(val)*100/255)))
			return light
		}
	}
	brightness, _ := number(dps["3"])
	temperature, _ := number(dps["4"])
	light.Brightness = max(10, int(math.RoundToEven(brightness*100/255)))
	light.Temperature = int(math.RoundToEven(teckinLow + temperature*(teckinHigh-teckinLow)/255))
	return light
}

// encodeColour builds the bulb's colour value: rrggbb at this brightness, then hue hhhh, saturation ss, value vv.
func encodeColour(color string, brightness int) string {
	r, g, b := rgb(color)
	h, s, _ := rgbToHSV(float64(r)/255, float64(g)/255, float64(b)/255)
	v := float64(brightness) / 100
	r2, g2, b2 := hsvToRGB(h, s, v)
	return fmt.Sprintf("%02x%02x%02x%04x%02x%02x", r2, g2, b2, int(math.RoundToEven(h*360))%360,
		int(math.RoundToEven(s*255)), int(math.RoundToEven(v*255)))
}

// Apply writes every changed value in one message and returns the result without a read-back.
func (t *Teckin) Apply(s Settings, current Light) (Light, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if len(t.dps) == 0 {
		var err error
		if current, err = t.read(); err != nil {
			return current, err
		}
	}
	if s.On != nil && !*s.On {
		if _, err := t.call(func() (map[string]any, error) { return t.link.Set(map[string]any{"1": false}) }); err != nil {
			return current, err
		}
		t.dps["1"] = false
		return decodeTeckin(t.dps), nil
	}
	brightness := current.Brightness
	if s.Brightness != nil {
		brightness = *s.Brightness
	}
	if brightness == 0 {
		brightness = 100
	}
	var dps map[string]any
	if s.Color != nil || (s.Temperature == nil && current.Color != "") {
		color := current.Color
		if s.Color != nil {
			color = *s.Color
		}
		dps = map[string]any{"1": true, "2": "colour", "5": encodeColour(color, brightness)}
	} else {
		kelvin := current.Temperature
		if s.Temperature != nil {
			kelvin = *s.Temperature
		}
		if kelvin == 0 {
			kelvin = teckinLow
		}
		kelvin = clamp(kelvin, teckinLow, teckinHigh)
		dps = map[string]any{"1": true, "2": "white",
			"3": max(25, int(math.RoundToEven(float64(brightness)*255/100))),
			"4": int(math.RoundToEven(float64(kelvin-teckinLow) * 255 / (teckinHigh - teckinLow)))}
	}
	reply, err := t.call(func() (map[string]any, error) { return t.link.Set(dps) })
	if err != nil {
		return current, err
	}
	for key, value := range dps {
		if n, ok := value.(int); ok {
			value = float64(n) // match what a JSON read gives back
		}
		t.dps[key] = value
	}
	if pushed, ok := reply["dps"].(map[string]any); ok {
		for key, value := range pushed {
			t.dps[key] = value
		}
	}
	return decodeTeckin(t.dps), nil
}

func rgbToHSV(r, g, b float64) (h, s, v float64) {
	high, low := math.Max(r, math.Max(g, b)), math.Min(r, math.Min(g, b))
	v = high
	if high == low {
		return 0, 0, v
	}
	s = (high - low) / high
	rc, gc, bc := (high-r)/(high-low), (high-g)/(high-low), (high-b)/(high-low)
	switch {
	case r == high:
		h = bc - gc
	case g == high:
		h = 2 + rc - bc
	default:
		h = 4 + gc - rc
	}
	h = math.Mod(h/6, 1)
	if h < 0 {
		h++
	}
	return h, s, v
}

func hsvToRGB(h, s, v float64) (int, int, int) {
	to := func(x float64) int { return int(math.RoundToEven(x * 255)) }
	if s == 0 {
		return to(v), to(v), to(v)
	}
	i := math.Floor(h * 6)
	f := h*6 - i
	p, q, t := v*(1-s), v*(1-s*f), v*(1-s*(1-f))
	switch int(i) % 6 {
	case 0:
		return to(v), to(t), to(p)
	case 1:
		return to(q), to(v), to(p)
	case 2:
		return to(p), to(v), to(t)
	case 3:
		return to(p), to(q), to(v)
	case 4:
		return to(t), to(p), to(v)
	}
	return to(v), to(p), to(q)
}

func loadBulbs() ([]Bulb, error) {
	path := home(".config/lights/bulbs.ini")
	order, sections, err := readINI(path)
	if err != nil {
		return nil, fmt.Errorf("missing %s", path)
	}
	var bulbs []Bulb
	for _, id := range order {
		item := sections[id]
		label := item["label"]
		if label == "" {
			label = id
		}
		switch item["type"] {
		case "wiz":
			bulbs = append(bulbs, &Wiz{id, label, item["ip"], strings.ToLower(strings.ReplaceAll(item["mac"], ":", ""))})
		case "tuya":
			if version := item["version"]; version != "" && version != "3.3" {
				return nil, fmt.Errorf("%s speaks Tuya %s; only 3.3 is implemented", label, version)
			}
			key := env("TECKIN_LOCAL_KEY")
			if key == "" {
				return nil, errors.New("TECKIN_LOCAL_KEY missing from ~/.env")
			}
			link, err := NewTuyaLink(item["id"], item["ip"], key)
			if err != nil {
				return nil, err
			}
			bulbs = append(bulbs, &Teckin{id: id, label: label, ip: item["ip"], deviceID: item["id"], link: link, dps: map[string]any{}})
		default:
			return nil, fmt.Errorf("unknown bulb type in %s: %q", path, item["type"])
		}
	}
	return bulbs, nil
}

// Lights holds the last known state of every bulb so reads never wait on the network.
// Each bulb has its own poller: every `poll` while someone has the panel open, every
// idlePoll otherwise (which also keeps Plafond's connection from going stale), skipping a
// round right after a change so writes don't queue behind reads.
//
// It also remembers, across restarts, each bulb's last light while on (so a plain "on" brings
// back that brightness and colour rather than whatever the bulb defaults to) and which bulbs the
// last toggle switched off (so the next toggle brings back only those).
type Lights struct {
	bulbs    []Bulb
	mu       sync.Mutex
	cache    map[string]State
	changed  map[string]time.Time
	viewed   time.Time
	lastOn   map[string]Light
	offScene []string
	memory   string // file for lastOn and offScene; "" keeps them in memory only
}

type memoryFile struct {
	LastOn   map[string]Settings `json:"last_on"`
	OffScene []string            `json:"off_scene"`
}

func (l *Lights) loadMemory() {
	l.lastOn = map[string]Light{}
	body, err := os.ReadFile(l.memory)
	if err != nil {
		return
	}
	var saved memoryFile
	if json.Unmarshal(body, &saved) != nil {
		return
	}
	for id, s := range saved.LastOn {
		light := Light{On: true}
		if s.Brightness != nil {
			light.Brightness = *s.Brightness
		}
		if s.Color != nil {
			light.Color = *s.Color
		} else if s.Temperature != nil {
			light.Temperature = *s.Temperature
		}
		l.lastOn[id] = light
	}
	l.offScene = saved.OffScene
}

// saveMemory writes lastOn and offScene; the caller holds l.mu.
func (l *Lights) saveMemory() {
	if l.memory == "" {
		return
	}
	saved := memoryFile{LastOn: map[string]Settings{}, OffScene: l.offScene}
	for id, light := range l.lastOn {
		saved.LastOn[id] = restoreSettings(light)
	}
	body, _ := json.MarshalIndent(saved, "", "  ")
	temp := l.memory + ".tmp"
	if os.WriteFile(temp, body, 0o600) == nil {
		os.Rename(temp, l.memory)
	}
}

// restoreSettings turns a remembered light back into the settings that reproduce it.
func restoreSettings(light Light) Settings {
	on := true
	s := Settings{On: &on}
	if light.Brightness > 0 {
		brightness := clamp(light.Brightness, 10, 100)
		s.Brightness = &brightness
	}
	if light.Color != "" {
		color := light.Color
		s.Color = &color
	} else if light.Temperature > 0 {
		kelvin := clamp(light.Temperature, 2200, 6500)
		s.Temperature = &kelvin
	}
	return s
}

// bareOn is a plain "turn on" with nothing else: it gets expanded to the bulb's last light.
func (s Settings) bareOn() bool {
	return s.On != nil && *s.On && s.Brightness == nil && s.Temperature == nil && s.Color == nil
}

const idlePoll, viewerWindow = 20 * time.Second, 30 * time.Second

func NewLights(poll time.Duration) (*Lights, error) {
	bulbs, err := loadBulbs()
	if err != nil {
		return nil, err
	}
	l := &Lights{bulbs: bulbs, cache: map[string]State{}, changed: map[string]time.Time{}, memory: home(".config/lights/memory.json")}
	l.loadMemory()
	for _, b := range bulbs {
		l.cache[b.ID()] = State{ID: b.ID(), Label: b.Label(), Error: "Not read yet"}
	}
	l.each(bulbs, l.refresh)
	if poll > 0 {
		for _, b := range bulbs {
			go l.poll(b, poll)
		}
	}
	return l, nil
}

func (l *Lights) store(b Bulb, light Light, err error) State {
	l.mu.Lock()
	defer l.mu.Unlock()
	state := State{ID: b.ID(), Label: b.Label(), ReadAt: float64(time.Now().UnixNano()) / 1e9}
	if err == nil {
		state.Online, state.Light = true, &light
		if light.On {
			if l.lastOn == nil {
				l.lastOn = map[string]Light{}
			}
			if l.lastOn[b.ID()] != light {
				l.lastOn[b.ID()] = light
				l.saveMemory()
			}
		}
	} else {
		state.Error, state.Light = err.Error(), l.cache[b.ID()].Light // keep the last known light for the panel
	}
	l.cache[b.ID()] = state
	return state
}

func (l *Lights) refresh(b Bulb) State {
	light, err := b.Read()
	return l.store(b, light, err)
}

func (l *Lights) poll(b Bulb, every time.Duration) {
	last := time.Now()
	for range time.Tick(every) {
		l.mu.Lock()
		interval, changed := every, l.changed[b.ID()]
		if time.Since(l.viewed) >= viewerWindow {
			interval = idlePoll
		}
		l.mu.Unlock()
		if time.Since(last) >= interval && time.Since(changed) > every {
			l.refresh(b)
			last = time.Now()
		}
	}
}

// Watched is called on each panel read: poll quickly while someone is looking.
func (l *Lights) Watched() {
	l.mu.Lock()
	l.viewed = time.Now()
	l.mu.Unlock()
}

func (l *Lights) ids() []string {
	var ids []string
	for _, b := range l.bulbs {
		ids = append(ids, b.ID())
	}
	return ids
}

func (l *Lights) targets(ids []string) ([]Bulb, error) {
	if ids == nil {
		return l.bulbs, nil
	}
	if len(ids) == 0 {
		return nil, bad("targets must be a list drawn from: %s", strings.Join(l.ids(), ", "))
	}
	var out []Bulb
	seen := map[string]bool{}
	for _, id := range ids {
		found := false
		for _, b := range l.bulbs {
			if b.ID() == id {
				found = true
				if !seen[id] {
					out, seen[id] = append(out, b), true
				}
			}
		}
		if !found {
			return nil, bad("targets must be a list drawn from: %s", strings.Join(l.ids(), ", "))
		}
	}
	return out, nil
}

func (l *Lights) States(ids []string) ([]State, error) {
	bulbs, err := l.targets(ids)
	if err != nil {
		return nil, err
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	var out []State
	for _, b := range bulbs {
		out = append(out, l.cache[b.ID()])
	}
	return out, nil
}

func (l *Lights) each(bulbs []Bulb, work func(Bulb) State) []State {
	out := make([]State, len(bulbs))
	var wait sync.WaitGroup
	for i, b := range bulbs {
		wait.Add(1)
		go func(i int, b Bulb) { // one unreachable bulb must not block the other
			defer wait.Done()
			out[i] = work(b)
		}(i, b)
	}
	wait.Wait()
	return out
}

func (l *Lights) change(b Bulb, s Settings) State {
	l.mu.Lock()
	l.changed[b.ID()] = time.Now()
	current := Light{}
	if cached := l.cache[b.ID()].Light; cached != nil {
		current = *cached
	}
	if remembered, ok := l.lastOn[b.ID()]; ok && s.bareOn() {
		s = restoreSettings(remembered) // come back as it was, not at the bulb's default
	}
	l.mu.Unlock()
	light, err := b.Apply(s, current)
	return l.store(b, light, err)
}

// Toggle switches off whichever of the targets are on and remembers them; when none are on, it
// brings back the ones the last toggle switched off (or all targets if it remembers none of them).
func (l *Lights) Toggle(ids []string) ([]State, error) {
	bulbs, err := l.targets(ids)
	if err != nil {
		return nil, err
	}
	l.mu.Lock()
	var lit []Bulb
	for _, b := range bulbs {
		if state := l.cache[b.ID()]; state.Online && state.Light != nil && state.Light.On {
			lit = append(lit, b)
		}
	}
	var restore []Bulb
	if len(lit) > 0 {
		l.offScene = nil
		for _, b := range lit {
			l.offScene = append(l.offScene, b.ID())
		}
		l.saveMemory()
	} else {
		for _, b := range bulbs {
			if slices.Contains(l.offScene, b.ID()) {
				restore = append(restore, b)
			}
		}
		if len(restore) == 0 {
			restore = bulbs
		}
	}
	l.mu.Unlock()
	off, on := false, true
	if len(lit) > 0 {
		l.each(lit, func(b Bulb) State { return l.change(b, Settings{On: &off}) })
	} else {
		l.each(restore, func(b Bulb) State { return l.change(b, Settings{On: &on}) })
	}
	return l.States(ids)
}

func (l *Lights) Apply(s Settings, ids []string) ([]State, error) {
	bulbs, err := l.targets(ids)
	if err != nil {
		return nil, err
	}
	return l.each(bulbs, func(b Bulb) State { return l.change(b, s) }), nil
}

// ApplyEach applies a different setting to each bulb, e.g. a favourite saved from the current scene.
func (l *Lights) ApplyEach(scene map[string]Settings) ([]State, error) {
	var bulbs []Bulb
	for id := range scene {
		if _, err := l.targets([]string{id}); err != nil {
			return nil, bad("Unknown bulb: %s", id)
		}
	}
	for _, b := range l.bulbs {
		if _, ok := scene[b.ID()]; ok {
			bulbs = append(bulbs, b)
		}
	}
	return l.each(bulbs, func(b Bulb) State { return l.change(b, scene[b.ID()]) }), nil
}
