<p align="center"><b>Self-hosted PIN-gated file drop with web previews, video thumbnails, and a CLI uploader.</b></p>

## Quickstart

```sh
SHARE_UPLOAD_PIN=1234 python3 server.py --bind 127.0.0.1 --port 6084
```

Upload from the terminal with `bin/tempshare`:

```sh
TEMPSHARE_URL=http://127.0.0.1:6084/upload TEMPSHARE_PIN=1234 bin/tempshare ./file.pdf
```

Install `systemd/temp-file-share*.{service,timer}` for background serving and hourly cleanup of expired uploads.
