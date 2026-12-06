<p align="center"><strong>Local Go web panel, HTTP API, double-clap detector, and offline voice controller for WiZ and Tuya LAN bulbs.</strong></p>

<p align="center"><img src="assets/preview.png" alt="lights web panel" width="80%" /></p>

## Quickstart

```sh
mkdir -p ~/.config/lights
cp bulbs.example.ini ~/.config/lights/bulbs.ini
export LIGHTS_TOKEN=change-me TECKIN_LOCAL_KEY=your-16-byte-key
go run . serve
```

Opens the web panel on `http://127.0.0.1:24810`; run `./build.sh` to compile a static Linux binary or `lightsd claps` / `lightsd voice` for local audio triggers.
