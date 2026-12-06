<p align="center">Compact Antigravity CLI status line showing directory, git branch and status, and remaining 5-hour and weekly quota.</p>

## Quickstart

```sh
install -m 755 agy-statusline.sh ~/.local/bin/
printf '{"cwd":"%s"}\n' "$PWD" | ~/.local/bin/agy-statusline.sh
```

Point Antigravity's status-line setting at `~/.local/bin/agy-statusline.sh`; set `AGY_USAGE_FILE` (or create `~/.topnotchers`) to export quota JSON for external monitors.
