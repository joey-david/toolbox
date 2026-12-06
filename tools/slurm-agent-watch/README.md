<p align="center">Watch Slurm jobs over SSH and route finished, failed, or stalled jobs back to the AI agent session that submitted them.</p>

## Quickstart

```sh
install -m 755 slurm-agent-watch slurm-agent-watch-codex.py ~/.local/bin/
mkdir -p ~/.config/slurm-agent-watch
cp config.example ~/.config/slurm-agent-watch/config
$EDITOR ~/.config/slurm-agent-watch/config
slurm-agent-watch status
```

Load `com.user.slurm-agent-watch.plist.example` in `~/Library/LaunchAgents/` (replacing `YOUR_USER`) to poll every 30 s, and wire `hook`, `hook-posttool`, `hook-pretool`, and `hook-wait` into Claude Code, Codex, or Antigravity hooks.
