#!/bin/zsh
# Runs a local copy of the panel for testing on http://127.0.0.1:24810 (Tuya bulbs accept one TCP connection).
set -eu
cd "${0:A:h}"
exec go run . serve "$@"
