#!/usr/bin/env python3
"""Open an authenticated root shell over SSH backed by a local command FIFO."""

import argparse
import getpass
import os
from pathlib import Path
import selectors
import subprocess
import sys
import tempfile


def main():
    parser = argparse.ArgumentParser(description="Start a persistent remote sudo shell fed by a local FIFO.")
    parser.add_argument("host", help="SSH host alias or user@host")
    args = parser.parse_args()
    host = args.host

    os.umask(0o077)
    session = Path(tempfile.mkdtemp(prefix="remote-sudo-"))
    commands = session / "commands"
    os.mkfifo(commands, 0o600)
    command_fd = os.open(commands, os.O_RDWR)
    remote = (
        "sudo -k -S -p 'REMOTE_SUDO_PASSWORD_REQUIRED\n' "
        "/bin/bash -c 'printf \"REMOTE_SUDO_READY\\n\"; "
        "exec /bin/bash --noprofile --norc -s'"
    )
    process = subprocess.Popen(
        [
            "ssh", "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3", host, remote,
        ],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    print(f"Session: {session}", flush=True)
    try:
        with (session / "output.log").open("wb", buffering=0) as output:
            while True:
                line = process.stdout.readline()
                if not line:
                    raise RuntimeError(f"Remote sudo shell on {host} did not start")
                if line.strip() == b"REMOTE_SUDO_PASSWORD_REQUIRED":
                    password = getpass.getpass(f"{host} sudo password: ")
                    process.stdin.write(password.encode() + b"\n")
                    process.stdin.flush()
                    del password
                    continue
                output.write(line)
                sys.stdout.buffer.write(line)
                sys.stdout.flush()
                if line.strip() == b"REMOTE_SUDO_READY":
                    break
            with selectors.DefaultSelector() as selector:
                selector.register(command_fd, selectors.EVENT_READ, "commands")
                selector.register(process.stdout, selectors.EVENT_READ, "output")
                while process.poll() is None:
                    for key, _ in selector.select(timeout=1):
                        chunk = os.read(key.fd, 65536)
                        if not chunk:
                            return
                        if key.data == "commands":
                            process.stdin.write(chunk)
                            process.stdin.flush()
                        else:
                            output.write(chunk)
                            sys.stdout.buffer.write(chunk)
                            sys.stdout.flush()
    finally:
        process.stdin.close()
        if process.poll() is None:
            process.terminate()
        process.wait()
        os.close(command_fd)
        commands.unlink(missing_ok=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        pass
