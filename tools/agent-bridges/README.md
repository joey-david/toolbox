<p align="center">One-shot CLI bridges between Claude Code, Codex, and Antigravity with a shared recursion guard.</p>

## Quickstart

```sh
install -m 755 ask_claude.py ~/.local/bin/ask-claude
install -m 755 ask_codex.py ~/.local/bin/ask-codex
install -m 755 ask_agy.py ~/.local/bin/ask-agy
ask-claude "Review this diff for bugs" < patch.diff
```

Pass `--work` to allow file edits, or set `CLAUDE_BIN`, `CODEX_BIN`, or `AGY_BIN` to override binary lookup; `AGENT_BRIDGE_ACTIVE` blocks nested agent calls.
