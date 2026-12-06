#!/bin/zsh
# Builds lightsd (static Linux amd64) and runs the tests first.
set -eu
cd "${0:A:h}"
go vet ./...
go test -count=1 ./...
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o build/lightsd .
ls -lh build/lightsd
