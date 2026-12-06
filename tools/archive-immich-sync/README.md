<p align="center"><b>Register Immich uploads written to a shared photo directory into an archive database.</b></p>

## Quickstart

```sh
CLOUD_APP_DIR=/path/to/cloud-app ARCHIVE_DIR=/path/to/photos ARCHIVE_OWNER=alice python3 sync.py
```

For periodic runs, copy `systemd/archive-immich-sync.{service,timer}` to `~/.config/systemd/user/`, update the paths, and enable the timer.

Only indexes files matching `IMMICH_PREFIX` (default `immich_`) after they have settled for `SETTLE_SECONDS` (default `60`).
