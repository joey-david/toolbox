<p align="center"><strong>Terminal UI for searching a torrent catalogue over Tor and queueing downloads in local qBittorrent.</strong></p>

## Quickstart

```sh
./qbdl.py
./qbdl.py --magnet 'magnet:?xt=urn:btih:...'
```

Expects Tor SOCKS on `127.0.0.1:9150` (`TOR_SOCKS`) and qBittorrent Web UI on `http://127.0.0.1:8080` (`QBIT_URL`, optional `QBIT_USER`/`QBIT_PASSWORD`).
