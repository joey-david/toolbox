#!/usr/bin/env python3
"""Ask Codex for help in a one-shot session."""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


CODEX = os.environ.get("CODEX_BIN") or shutil.which("codex") or "codex"
EX_USAGE = 64


def caller_name() -> str:
    # Antigravity sets ANTIGRAVITY_AGENT in its tool shells; Claude is the other caller.
    return "Antigravity" if os.environ.get("ANTIGRAVITY_AGENT") else "Claude"


def collaboration_note(caller: str) -> str:
    return (
        f"{caller} has asked you to help with this task. Collaborate naturally and "
        "use your judgment. Please do the work yourself without calling any further "
        f"agents, then return your result to {caller}."
    )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Ask Codex for help.")
    parser.add_argument("prompt", nargs="?", help="Prompt, or read it from stdin.")
    parser.add_argument("--cwd", help="Directory Codex should work in.")
    parser.add_argument("--model", help="Codex model to use.")
    parser.add_argument("--work", action="store_true", help="Allow file edits.")
    return parser.parse_args(argv)


def read_prompt(prompt: str | None) -> str:
    parts = [prompt.strip()] if prompt and prompt.strip() else []
    if not sys.stdin.isatty():
        piped = sys.stdin.read().strip()
        if piped:
            parts.append(piped)
    return "\n\n".join(parts)


def main(argv: list[str]) -> int:
    if "AGENT_BRIDGE_ACTIVE" in os.environ:
        sys.stderr.write(
            "ask-codex: another agent already called you; do this task yourself "
            "instead of calling a further agent.\n"
        )
        return EX_USAGE

    args = parse_args(argv)
    prompt = read_prompt(args.prompt)
    if not prompt:
        sys.stderr.write("ask-codex: pass a prompt as an argument or on stdin.\n")
        return EX_USAGE

    if args.cwd:
        cwd = Path(args.cwd).expanduser()
        if not cwd.is_dir():
            sys.stderr.write(f"ask-codex: --cwd is not a directory: {cwd}\n")
            return EX_USAGE
        args.cwd = str(cwd.resolve())

    fd, output_name = tempfile.mkstemp(prefix="ask-codex-", suffix=".txt")
    os.close(fd)
    output = Path(output_name)
    command = [
        CODEX,
        "exec",
        "--ephemeral",
        "--skip-git-repo-check",
        "--color",
        "never",
        "--output-last-message",
        str(output),
    ]
    if args.cwd:
        command += ["--cd", args.cwd]
    if args.model:
        command += ["--model", args.model]
    command += ["--sandbox", "workspace-write" if args.work else "read-only"]
    caller = caller_name()
    command.append(f"{collaboration_note(caller)}\n\n{prompt}")

    env = dict(os.environ)
    env["AGENT_BRIDGE_ACTIVE"] = f"{caller.lower()}-to-codex"
    try:
        result = subprocess.run(command, env=env)
        message = output.read_text(encoding="utf-8", errors="replace").strip()
        if message:
            print(message)
        elif result.returncode == 0:
            sys.stderr.write("ask-codex: Codex exited cleanly but said nothing.\n")
        return result.returncode
    except FileNotFoundError:
        sys.stderr.write(f"ask-codex: Codex not found at {CODEX}\n")
        return 127
    except KeyboardInterrupt:
        return 130
    finally:
        output.unlink(missing_ok=True)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
