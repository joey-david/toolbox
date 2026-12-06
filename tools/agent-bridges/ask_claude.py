#!/usr/bin/env python3
"""Bounded Codex/Antigravity-to-Claude bridge with a shared recursion guard."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path


CLAUDE = os.environ.get("CLAUDE_BIN") or shutil.which("claude") or "claude"
GUARD = "AGENT_BRIDGE_ACTIVE"


def caller_name() -> str:
    # Antigravity sets ANTIGRAVITY_AGENT in its tool shells; Codex is the other caller.
    return "Antigravity" if os.environ.get("ANTIGRAVITY_AGENT") else "Codex"


def guard_prompt(caller: str) -> str:
    return (
        f"{caller} has asked you to help with this task. Collaborate naturally and use your judgment. "
        f"Please do the work yourself without calling any further agents, then return your result to {caller}."
    )


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prompt", nargs="*", help="Prompt text; stdin is used when omitted")
    parser.add_argument("--model", default="opus", help="Claude model or alias (default: opus)")
    parser.add_argument("--cwd", type=Path, default=Path.cwd(), help="Trusted working directory")
    parser.add_argument("--resume", help="Resume a Claude session ID")
    parser.add_argument("--work", action="store_true", help="Allow bounded local file tools")
    parser.add_argument("--json", action="store_true", help="Print the full Claude JSON envelope")
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if os.environ.get(GUARD):
        print(
            f"ask-claude disabled: {GUARD}={os.environ[GUARD]!r}; "
            "delegated agent sessions cannot start another agent.",
            file=sys.stderr,
        )
        return 64

    prompt = " ".join(args.prompt).strip() if args.prompt else sys.stdin.read().strip()
    if not prompt:
        print("ask-claude: provide a prompt as arguments or stdin", file=sys.stderr)
        return 2
    if not args.cwd.is_dir():
        print(f"ask-claude: working directory does not exist: {args.cwd}", file=sys.stderr)
        return 2

    caller = caller_name()
    command = [
        CLAUDE,
        "--print",
        "--model",
        args.model,
        "--effort",
        "high",
        "--output-format",
        "json",
        "--append-system-prompt",
        guard_prompt(caller),
    ]
    if args.resume:
        command.extend(["--resume", args.resume])
    if args.work:
        command.extend(
            [
                "--permission-mode",
                "auto",
                "--allowedTools",
                "Read,Write,Edit,Glob,Grep,Bash",
            ]
        )
    else:
        command.extend(["--tools", ""])
    command.extend(["--", prompt])

    env = os.environ.copy()
    env[GUARD] = f"{caller.lower()}-to-claude"
    try:
        completed = subprocess.run(
            command,
            cwd=args.cwd,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
    except FileNotFoundError:
        print(f"ask-claude: claude not found at {CLAUDE}", file=sys.stderr)
        return 127
    if completed.returncode:
        if completed.stdout:
            try:
                error_envelope = json.loads(completed.stdout)
                message = error_envelope.get("result") or error_envelope.get("error")
                print(message or completed.stdout.rstrip(), file=sys.stderr)
            except json.JSONDecodeError:
                print(completed.stdout.rstrip(), file=sys.stderr)
        if completed.stderr:
            print(completed.stderr.rstrip(), file=sys.stderr)
        return completed.returncode

    try:
        envelope = json.loads(completed.stdout)
    except json.JSONDecodeError:
        print(completed.stdout, end="")
        return 0

    if args.json:
        print(json.dumps(envelope, ensure_ascii=False, indent=2))
    else:
        result = envelope.get("result")
        print(result if isinstance(result, str) else json.dumps(envelope, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
