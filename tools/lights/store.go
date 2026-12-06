package main

// Favourites and automations, kept in ~/.config/lights/store.json (same format the Python version wrote).

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

type Favorite struct {
	Name  string              `json:"name"`
	Scene map[string]Settings `json:"scene"`
}

// Action is either a favourite to apply or settings (optionally for some bulbs only).
type Action struct {
	Favorite string    `json:"favorite,omitempty"`
	Settings *Settings `json:"settings,omitempty"`
	Targets  []string  `json:"targets,omitempty"`
}

// Automation is a one-off timer (At, epoch seconds) or a daily schedule (Time "HH:MM" on Days, 0 = Monday).
type Automation struct {
	ID     string  `json:"id"`
	Kind   string  `json:"kind"`
	Action Action  `json:"action"`
	At     float64 `json:"at,omitempty"`
	Time   string  `json:"time,omitempty"`
	Days   []int   `json:"days,omitempty"`
	Last   *string `json:"last,omitempty"`
}

type Store struct {
	path string
	mu   sync.Mutex
}

type storeData struct {
	Favorites   []Favorite   `json:"favorites"`
	Automations []Automation `json:"automations"`
	ClapsOff    bool         `json:"claps_off,omitempty"` // the panel's switch for the clap listener
}

func NewStore() *Store { return &Store{path: home(".config/lights/store.json")} }

func (s *Store) read() storeData {
	data := storeData{Favorites: []Favorite{}, Automations: []Automation{}}
	if body, err := os.ReadFile(s.path); err == nil {
		json.Unmarshal(body, &data)
	}
	if data.Favorites == nil {
		data.Favorites = []Favorite{}
	}
	if data.Automations == nil {
		data.Automations = []Automation{}
	}
	return data
}

func (s *Store) write(data storeData) error {
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return err
	}
	body, _ := json.MarshalIndent(data, "", "  ")
	temp, err := os.CreateTemp(filepath.Dir(s.path), ".store-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	if _, err := temp.Write(body); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return err
	}
	temp.Close()
	return os.Rename(temp.Name(), s.path)
}

func (s *Store) Favorites() []Favorite {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.read().Favorites
}

func (s *Store) ClapsEnabled() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return !s.read().ClapsOff
}

func (s *Store) SetClaps(enabled bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	data := s.read()
	data.ClapsOff = !enabled
	return s.write(data)
}

func (s *Store) Favorite(name string) (Favorite, error) {
	for _, f := range s.Favorites() {
		if f.Name == name {
			return f, nil
		}
	}
	return Favorite{}, missing("No favourite named %q", name)
}

// Snapshot turns live bulb states into settings that reproduce them.
func Snapshot(states []State) map[string]Settings {
	scene := map[string]Settings{}
	for _, state := range states {
		if !state.Online || state.Light == nil {
			continue
		}
		light := state.Light
		on := light.On
		if !on {
			scene[state.ID] = Settings{On: &on}
			continue
		}
		brightness := light.Brightness
		s := Settings{On: &on, Brightness: &brightness}
		if light.Color != "" {
			color := light.Color
			s.Color = &color
		} else if light.Temperature > 0 {
			kelvin := clamp(light.Temperature, 2200, 6500)
			s.Temperature = &kelvin
		}
		scene[state.ID] = s
	}
	return scene
}

func (s *Store) SaveFavorite(name string, scene map[string]Settings) (Favorite, error) {
	name = strings.TrimSpace(name)
	if len([]rune(name)) < 1 || len([]rune(name)) > 40 {
		return Favorite{}, bad("Name the favourite (up to 40 characters)")
	}
	if len(scene) == 0 {
		return Favorite{}, bad("A favourite needs at least one reachable bulb")
	}
	clean := map[string]Settings{}
	for bulb, settings := range scene {
		checked, err := settings.validate()
		if err != nil {
			return Favorite{}, err
		}
		clean[bulb] = checked
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	data := s.read()
	data.Favorites = slices.DeleteFunc(data.Favorites, func(f Favorite) bool { return f.Name == name })
	favorite := Favorite{Name: name, Scene: clean}
	data.Favorites = append(data.Favorites, favorite)
	return favorite, s.write(data)
}

func (s *Store) DeleteFavorite(name string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	data := s.read()
	kept := slices.DeleteFunc(slices.Clone(data.Favorites), func(f Favorite) bool { return f.Name == name })
	if len(kept) == len(data.Favorites) {
		return missing("No favourite named %q", name)
	}
	data.Favorites = kept
	return s.write(data)
}

func (s *Store) Automations() []Automation {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.read().Automations
}

type automationRequest struct {
	Kind    string          `json:"kind"`
	Minutes *float64        `json:"minutes"`
	At      *float64        `json:"at"`
	Time    *string         `json:"time"`
	Days    []int           `json:"days"`
	Action  json.RawMessage `json:"action"`
}

var clockPattern = regexp.MustCompile(`^([01]\d|2[0-3]):[0-5]\d$`)

func (s *Store) parseAction(raw json.RawMessage) (Action, error) {
	var fields map[string]json.RawMessage
	if json.Unmarshal(raw, &fields) != nil || fields == nil {
		return Action{}, bad("action must be an object")
	}
	if name, ok := fields["favorite"]; ok {
		var favorite string
		json.Unmarshal(name, &favorite)
		if _, err := s.Favorite(favorite); err != nil {
			return Action{}, err
		}
		return Action{Favorite: favorite}, nil
	}
	var settingsRaw map[string]json.RawMessage
	json.Unmarshal(fields["settings"], &settingsRaw)
	settings, err := parseSettings(settingsRaw)
	if err != nil {
		return Action{}, err
	}
	action := Action{Settings: &settings}
	if targets, ok := fields["targets"]; ok && string(targets) != "null" {
		if json.Unmarshal(targets, &action.Targets) != nil {
			return Action{}, bad("targets must be a list of bulb ids")
		}
	}
	return action, nil
}

func newID() string {
	bytes := make([]byte, 4)
	rand.Read(bytes)
	return hex.EncodeToString(bytes)
}

func (s *Store) AddAutomation(body []byte) (Automation, error) {
	var request automationRequest
	if json.Unmarshal(body, &request) != nil {
		return Automation{}, bad("Send a JSON object")
	}
	action, err := s.parseAction(request.Action)
	if err != nil {
		return Automation{}, err
	}
	item := Automation{ID: newID(), Kind: request.Kind, Action: action}
	switch request.Kind {
	case "timer":
		now := float64(time.Now().UnixNano()) / 1e9
		switch {
		case request.Minutes != nil:
			if *request.Minutes <= 0 || *request.Minutes > 24*60 {
				return Automation{}, bad("minutes must be between 0 and 1440")
			}
			item.At = now + *request.Minutes*60
		case request.At != nil && *request.At > now:
			item.At = *request.At
		default:
			return Automation{}, bad("A timer needs minutes or a future at")
		}
	case "daily":
		if request.Time == nil || !clockPattern.MatchString(*request.Time) {
			return Automation{}, bad("time must be HH:MM")
		}
		days := request.Days
		if days == nil {
			days = []int{0, 1, 2, 3, 4, 5, 6}
		}
		if len(days) == 0 {
			return Automation{}, bad("days must list 0 (Monday) to 6 (Sunday)")
		}
		for _, day := range days {
			if day < 0 || day > 6 {
				return Automation{}, bad("days must list 0 (Monday) to 6 (Sunday)")
			}
		}
		slices.Sort(days)
		item.Time, item.Days = *request.Time, slices.Compact(days)
	default:
		return Automation{}, bad(`kind must be "timer" or "daily"`)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	data := s.read()
	data.Automations = append(data.Automations, item)
	return item, s.write(data)
}

func (s *Store) DeleteAutomation(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	data := s.read()
	kept := slices.DeleteFunc(slices.Clone(data.Automations), func(a Automation) bool { return a.ID == id })
	if len(kept) == len(data.Automations) {
		return missing("No automation %q", id)
	}
	data.Automations = kept
	return s.write(data)
}

func plusMinutes(clock string, minutes int) string {
	var hours, mins int
	fmt.Sscanf(clock, "%d:%d", &hours, &mins)
	total := min(hours*60+mins+minutes, 24*60-1)
	return fmt.Sprintf("%02d:%02d", total/60, total%60)
}

// Due pops finished timers and marks daily runs, returning the actions to run now.
// A daily schedule fires once per day within 5 minutes of its time (missed if the server was down).
func (s *Store) Due(now time.Time) []Action {
	s.mu.Lock()
	defer s.mu.Unlock()
	data := s.read()
	var actions []Action
	var kept []Automation
	clock, today, weekday := now.Format("15:04"), now.Format("2006-01-02"), (int(now.Weekday())+6)%7
	for _, item := range data.Automations {
		if item.Kind == "timer" {
			if item.At <= float64(now.UnixNano())/1e9 {
				actions = append(actions, item.Action)
				continue
			}
		} else if slices.Contains(item.Days, weekday) && clock >= item.Time && clock < plusMinutes(item.Time, 5) &&
			(item.Last == nil || *item.Last != today) {
			day := today
			item.Last = &day
			actions = append(actions, item.Action)
		}
		kept = append(kept, item)
	}
	if len(actions) > 0 {
		if kept == nil {
			kept = []Automation{}
		}
		data.Automations = kept
		s.write(data)
	}
	return actions
}

func (s *Store) Run(lights *Lights, action Action) ([]State, error) {
	if action.Favorite != "" {
		favorite, err := s.Favorite(action.Favorite)
		if err != nil {
			return nil, err
		}
		return lights.ApplyEach(favorite.Scene)
	}
	if action.Settings == nil {
		return nil, bad("action has no settings")
	}
	return lights.Apply(*action.Settings, action.Targets)
}
