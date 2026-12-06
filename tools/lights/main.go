// Command lightsd runs the room lights: the panel and API, the double-clap listener and its
// calibration. One static binary on the standard library, so the host needs no Python for serving.
//
//	lightsd serve [--host 0.0.0.0] [--port 24810]
//	lightsd claps [--device plughw:1,0] [--debug] [--dry-run] [--seconds N]
//	lightsd calibrate [--device plughw:1,0] [--details]
//	lightsd analyse file.wav...
package main

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

func main() {
	if len(os.Args) < 2 {
		usage()
	}
	args := os.Args[2:]
	switch os.Args[1] {
	case "serve":
		serveCommand(args)
	case "claps":
		clapsCommand(args)
	case "calibrate":
		calibrateCommand(args)
	case "analyse":
		analyseCommand(args)
	case "voice":
		voiceCommand(args)
	default:
		usage()
	}
}

func usage() {
	fmt.Fprintln(os.Stderr, "usage: lightsd serve | claps | calibrate | analyse file.wav...")
	os.Exit(2)
}

func home(parts ...string) string {
	dir, err := os.UserHomeDir()
	if err != nil {
		fatal("no home directory: %v", err)
	}
	return filepath.Join(append([]string{dir}, parts...)...)
}

// env reads one value from ~/.env; the real environment wins.
func env(name string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	file, err := os.Open(home(".env"))
	if err != nil {
		return ""
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		key, value, found := strings.Cut(scanner.Text(), "=")
		if found && strings.TrimSpace(key) == name {
			return strings.Trim(strings.TrimSpace(value), `'"`)
		}
	}
	return ""
}

// readINI parses the bulb list: [section] headers and key = value lines, in file order.
func readINI(path string) ([]string, map[string]map[string]string, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer file.Close()
	var order []string
	sections := map[string]map[string]string{}
	current := ""
	scanner := bufio.NewScanner(file)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		switch {
		case line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";"):
		case strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]"):
			current = strings.TrimSpace(line[1 : len(line)-1])
			order = append(order, current)
			sections[current] = map[string]string{}
		case current != "":
			if key, value, found := strings.Cut(line, "="); found {
				sections[current][strings.TrimSpace(key)] = strings.TrimSpace(value)
			}
		}
	}
	return order, sections, scanner.Err()
}

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "lightsd: "+format+"\n", args...)
	os.Exit(1)
}
