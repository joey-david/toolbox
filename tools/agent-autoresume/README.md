<p align="center">Automatically resume Codex, Claude Code, and Antigravity sessions after short usage-limit windows reset.</p>

## Quickstart

```sh
install -m 755 agent-autoresume ~/.local/bin/
install -m 644 agent_autoresume.py ~/.local/lib/
agent-autoresume --self-test
agent-autoresume --once --dry-run
```

Load `com.user.agent-autoresume.plist.example` in `~/Library/LaunchAgents/` (replacing `YOUR_USER`) to run continuously in the background; check state with `agent-autoresume --status`.
