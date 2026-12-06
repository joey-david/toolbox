#!/usr/bin/env python3
"""Ask Antigravity (agy) for help in a one-shot session, from Claude or Codex."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path


AGY = os.environ.get("AGY_BIN") or shutil.which("agy") or "agy"
GUARD = "AGENT_BRIDGE_ACTIVE"
EX_USAGE = 64


def caller_name() -> str:
    # Claude Code sets CLAUDECODE in its tool shells; Codex is the other caller.
    return "Claude" if os.environ.get("CLAUDECODE") else "Codex"


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Ask Antigravity for help.")
    parser.add_argument("prompt", nargs="?", help="Prompt, or read it from stdin.")
    parser.add_argument("--cwd", type=Path, default=Path.cwd(), help="Workspace for agy.")
    parser.add_argument("--model", help="agy model id (see `agy models`).")
    parser.add_argument("--resume", help="Continue an earlier agy conversation by ID.")
    parser.add_argument("--work", action="store_true", help="Allow file edits.")
    parser.add_argument("--json", action="store_true", help="Print agy's full JSON reply.")
    return parser.parse_args(argv)


def read_prompt(prompt: str | None) -> str:
    parts = [prompt.strip()] if prompt and prompt.strip() else []
    if not sys.stdin.isatty():
        piped = sys.stdin.read().strip()
        if piped:
            parts.append(piped)
    return "\n\n".join(parts)


def read_only_settings(cwd: Path) -> str:
    # Deny file-tool writes everywhere; the workspace rule also stops
    # sandboxed shell commands from writing there.
    rules = ["write_file(/)", f"write_file({cwd})"]
    return json.dumps({"permissions": {"deny": rules}})


def main(argv: list[str]) -> int:
    if GUARD in os.environ:
        sys.stderr.write(
            f"ask-agy: {GUARD}={os.environ[GUARD]!r}; another agent already called "
            "you, so do this task yourself instead of calling a further agent.\n"
        )
        return EX_USAGE

    args = parse_args(argv)
    prompt = read_prompt(args.prompt)
    if not prompt:
        sys.stderr.write("ask-agy: pass a prompt as an argument or on stdin.\n")
        return EX_USAGE
    cwd = args.cwd.expanduser()
    if not cwd.is_dir():
        sys.stderr.write(f"ask-agy: --cwd is not a directory: {cwd}\n")
        return EX_USAGE
    cwd = cwd.resolve()

    caller = caller_name()
    note = (
        f"{caller} has asked you to help with this task. Collaborate naturally and "
        "use your judgment. Please do the work yourself without calling any further "
        f"agents, then return your result to {caller}."
    )
    if not args.work:
        note += " You are read-only: do not edit files; answer in your reply."

    command = [AGY, "--output-format", "json"]
    if args.model:
        command += ["--model", args.model]
    if args.resume:
        command += ["--conversation", args.resume]
    if not args.work:
        command += ["--sandbox", "--settings", read_only_settings(cwd)]
    # agy's --print swallows the next token, so attach the prompt with "=".
    command.append(f"--print={note}\n\n{prompt}")

    env = dict(os.environ)
    env[GUARD] = f"{caller.lower()}-to-agy"
    try:
        result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, text=True)
    except FileNotFoundError:
        sys.stderr.write(f"ask-agy: agy not found at {AGY}\n")
        return 127
    except KeyboardInterrupt:
        return 130

    if result.stderr.strip():
        sys.stderr.write(result.stderr)
    try:
        reply = json.loads(result.stdout)
    except json.JSONDecodeError:
        print(result.stdout, end="")
        return result.returncode or 1

    if args.json:
        print(json.dumps(reply, ensure_ascii=False, indent=2))
    elif reply.get("response", "").strip():
        print(reply["response"].strip())
    sys.stderr.write(f"ask-agy: conversation {reply.get('conversation_id')}\n")
    if reply.get("denied_actions"):
        denied = ", ".join(a.get("action", "?") for a in reply["denied_actions"])
        sys.stderr.write(f"ask-agy: agy was denied: {denied}\n")
    if result.returncode:
        return result.returncode
    return 0 if reply.get("status") == "SUCCESS" else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
