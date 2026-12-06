package main

// Local HTTP API and panel for both bulbs, plus the automation clock.

import (
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"strconv"
	"time"
)

//go:embed lights/static/index.html
var page []byte

func serveCommand(args []string) {
	flags := flag.NewFlagSet("serve", flag.ExitOnError)
	host := flags.String("host", "127.0.0.1", "0.0.0.0 to reach it from phones on the home Wi-Fi")
	port := flags.Int("port", 24810, "port")
	flags.Parse(args)

	lights, err := NewLights(3 * time.Second)
	if err != nil {
		fatal("%v", err)
	}
	store := NewStore()
	go clock(lights, store)
	address := net.JoinHostPort(*host, strconv.Itoa(*port))
	fmt.Printf("Lights on http://%s/\n", address)
	server := &http.Server{Addr: address, Handler: handler(lights, store, env("LIGHTS_TOKEN")),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, WriteTimeout: 30 * time.Second}
	fatal("%v", server.ListenAndServe())
}

func clock(lights *Lights, store *Store) {
	for range time.Tick(5 * time.Second) {
		for _, action := range store.Due(time.Now()) {
			states, err := store.Run(lights, action)
			if err != nil {
				fmt.Fprintf(os.Stderr, "automation failed: %v\n", err)
				continue
			}
			var outcome []string
			for _, state := range states {
				result := "ok"
				if !state.Online {
					result = state.Error
				}
				outcome = append(outcome, result)
			}
			body, _ := json.Marshal(action)
			fmt.Fprintf(os.Stderr, "automation ran %s: %v\n", body, outcome)
		}
	}
}

func handler(lights *Lights, store *Store, token string) http.HandlerFunc {
	reply := func(w http.ResponseWriter, code int, value any) {
		header := w.Header()
		header.Set("Cache-Control", "no-store")
		header.Set("X-Content-Type-Options", "nosniff")
		header.Set("Content-Security-Policy", "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline' https://fonts.googleapis.com; font-src https://fonts.gstatic.com; connect-src 'self'; frame-ancestors 'none'")
		if body, ok := value.([]byte); ok {
			header.Set("Content-Type", "text/html; charset=utf-8")
			w.WriteHeader(code)
			w.Write(body)
			return
		}
		header.Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(code)
		json.NewEncoder(w).Encode(value)
	}
	allowed := func(r *http.Request) bool {
		supplied := r.Header.Get("Authorization")
		if token != "" && subtle.ConstantTimeCompare([]byte(supplied), []byte("Bearer "+token)) == 1 {
			return true
		}
		return r.Header.Get("Origin") == "http://"+r.Host
	}
	readBody := func(r *http.Request) ([]byte, map[string]json.RawMessage, error) {
		kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if r.ContentLength < 1 || r.ContentLength > 4096 || kind != "application/json" {
			return nil, nil, bad("Send a small JSON object")
		}
		body, err := io.ReadAll(io.LimitReader(r.Body, 4096))
		if err != nil {
			return nil, nil, bad("Send a small JSON object")
		}
		var fields map[string]json.RawMessage
		if json.Unmarshal(body, &fields) != nil || fields == nil {
			return nil, nil, bad("Invalid JSON")
		}
		return body, fields, nil
	}
	route := func(r *http.Request) (int, any, error) {
		path, query := r.URL.Path, r.URL.Query()
		if r.Method == "GET" && (path == "/" || path == "/index.html") {
			return 200, page, nil
		}
		if r.Method != "GET" && !allowed(r) {
			return 403, map[string]string{"error": "Same-origin requests or a bearer token only"}, nil
		}
		switch {
		case r.Method == "GET" && path == "/api/state":
			lights.Watched()
			states, _ := lights.States(nil)
			// Favourites and the clap switch ride along, so every open panel sees changes made elsewhere.
			return 200, map[string]any{"bulbs": states, "favorites": store.Favorites(), "claps": store.ClapsEnabled(),
				"time": float64(time.Now().UnixNano()) / 1e9}, nil
		case r.Method == "POST" && path == "/api/set":
			_, fields, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			var targets []string
			if raw, ok := fields["targets"]; ok {
				delete(fields, "targets")
				if string(raw) != "null" && json.Unmarshal(raw, &targets) != nil {
					return 0, nil, bad("targets must be a list of bulb ids")
				}
				if targets == nil && string(raw) != "null" {
					targets = []string{}
				}
			}
			settings, err := parseSettings(fields)
			if err != nil {
				return 0, nil, err
			}
			states, err := lights.Apply(settings, targets)
			return 200, map[string]any{"bulbs": states}, err
		case r.Method == "POST" && path == "/api/toggle":
			var targets []string
			if r.ContentLength > 0 {
				_, fields, err := readBody(r)
				if err != nil {
					return 0, nil, err
				}
				if raw, ok := fields["targets"]; ok && string(raw) != "null" {
					if json.Unmarshal(raw, &targets) != nil || targets == nil {
						return 0, nil, bad("targets must be a list of bulb ids")
					}
				}
			}
			states, err := lights.Toggle(targets)
			return 200, map[string]any{"bulbs": states}, err
		case r.Method == "POST" && path == "/api/clap": // from the clap listener: {"count": 2 or 3}
			_, fields, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			var count int
			json.Unmarshal(fields["count"], &count)
			if count != 2 && count != 3 {
				return 0, nil, bad("count must be 2 or 3")
			}
			if !store.ClapsEnabled() {
				return 200, map[string]any{"ignored": "clapping is switched off"}, nil
			}
			var states []State
			if count == 2 {
				states, err = lights.Toggle(nil)
			} else {
				on := true
				states, err = lights.Apply(Settings{On: &on}, nil) // everything on, each as it last was
			}
			return 200, map[string]any{"bulbs": states}, err
		case r.Method == "POST" && path == "/api/voice": // from the voice listener: {"action": "on"|"off"|"toggle", "targets"}
			_, fields, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			var action string
			var targets []string
			json.Unmarshal(fields["action"], &action)
			if raw, ok := fields["targets"]; ok && string(raw) != "null" && json.Unmarshal(raw, &targets) != nil {
				return 0, nil, bad("targets must be a list of bulb ids")
			}
			if !store.ClapsEnabled() { // the panel's hands-free switch
				return 200, map[string]any{"ignored": "hands-free is switched off"}, nil
			}
			var states []State
			switch action {
			case "toggle":
				states, err = lights.Toggle(targets)
			case "on", "off":
				on := action == "on"
				states, err = lights.Apply(Settings{On: &on}, targets) // on: each as it last was
			default:
				return 0, nil, bad("action must be on, off or toggle")
			}
			return 200, map[string]any{"bulbs": states}, err
		case r.Method == "POST" && path == "/api/claps":
			_, fields, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			var enabled *bool
			if json.Unmarshal(fields["enabled"], &enabled) != nil || enabled == nil {
				return 0, nil, bad("enabled must be true or false")
			}
			return 200, map[string]bool{"claps": *enabled}, store.SetClaps(*enabled)
		case path == "/api/favorites" && r.Method == "GET":
			return 200, map[string]any{"favorites": store.Favorites()}, nil
		case path == "/api/favorites" && r.Method == "POST":
			_, fields, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			var name string
			json.Unmarshal(fields["name"], &name)
			var scene map[string]Settings
			if raw, ok := fields["scene"]; ok && string(raw) != "null" {
				if json.Unmarshal(raw, &scene) != nil {
					return 0, nil, bad("scene must map bulb ids to settings")
				}
			}
			if len(scene) == 0 {
				states, _ := lights.States(nil)
				scene = Snapshot(states)
			}
			favorite, err := store.SaveFavorite(name, scene)
			return 200, favorite, err
		case path == "/api/favorites" && r.Method == "DELETE":
			name := query.Get("name")
			return 200, map[string]string{"deleted": name}, store.DeleteFavorite(name)
		case path == "/api/favorites/apply" && r.Method == "POST":
			_, fields, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			var name string
			json.Unmarshal(fields["name"], &name)
			favorite, err := store.Favorite(name)
			if err != nil {
				return 0, nil, err
			}
			states, err := lights.ApplyEach(favorite.Scene)
			return 200, map[string]any{"bulbs": states}, err
		case path == "/api/automations" && r.Method == "GET":
			return 200, map[string]any{"automations": store.Automations(), "time": float64(time.Now().UnixNano()) / 1e9}, nil
		case path == "/api/automations" && r.Method == "POST":
			body, _, err := readBody(r)
			if err != nil {
				return 0, nil, err
			}
			item, err := store.AddAutomation(body)
			return 200, item, err
		case path == "/api/automations" && r.Method == "DELETE":
			id := query.Get("id")
			return 200, map[string]string{"deleted": id}, store.DeleteAutomation(id)
		}
		return 404, map[string]string{"error": "Unknown endpoint"}, nil
	}
	return func(w http.ResponseWriter, r *http.Request) {
		code, value, err := route(r)
		var user userError
		switch {
		case errors.As(err, &user):
			reply(w, user.code, map[string]string{"error": user.msg})
		case err != nil:
			reply(w, 500, map[string]string{"error": err.Error()})
		default:
			reply(w, code, value)
		}
	}
}
