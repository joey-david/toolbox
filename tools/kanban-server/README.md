<p align="center"><b>Self-hosted, single-user, PIN-gated Kanban board with offline PWA support and ICS calendar feed.</b></p>

## Quickstart

```sh
mkdir -p ~/.local/share/kanban
printf '1234\n' > ~/.local/share/kanban/.pin
python3 server.py --bind 127.0.0.1 --port 6086 --insecure-cookie
```

Open `http://127.0.0.1:6086/kanban/`. For production behind HTTPS, omit `--insecure-cookie` and install `systemd/kanban.service`.

Stores board state, daily backups, and archived cards in `KANBAN_STORAGE` (default `~/.local/share/kanban`).
