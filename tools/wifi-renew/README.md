<p align="center"><strong>wifi-renew</strong> — Configurable captive-portal keepalive daemon for macOS.</p>

## Quickstart

Run the local self-test, copy the example config, and start the daemon:

```sh
python3 wifi_renew.py self-test
cp config.example.json ~/.local/share/wifi-renew/config.json
python3 wifi_renew.py run --config ~/.local/share/wifi-renew/config.json
```

All fields in `config.example.json` can also be set via `WIFI_RENEW_*` env vars, and `local.wifi-renew.plist` runs it as a LaunchAgent.
