#!/usr/bin/env python3
"""
CLI pomodoro timer with pause/resume, notifications, and CSV persistence.
"""

import argparse
import csv
import curses
import datetime
import pathlib
import subprocess
import time
from typing import Dict


DEFAULT_WORK_MIN = 25
DEFAULT_PAUSE_MIN = 5
CSV_HEADER = [
    "date",
    "total_work_seconds",
    "total_pause_seconds",
    "total_extra_work_seconds",
    "total_extra_pause_seconds",
]


def fresh_totals() -> Dict[str, float]:
    return {
        "work": 0.0,
        "pause": 0.0,
        "extra_work": 0.0,
        "extra_pause": 0.0,
    }


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="CLI pomodoro timer with notifications and CSV persistence.")
    parser.add_argument("-t", "--time", type=float, default=DEFAULT_WORK_MIN, help="Work duration in minutes (default 25)")
    parser.add_argument("-p", "--pause", type=float, default=DEFAULT_PAUSE_MIN, help="Pause duration in minutes (default 5)")
    parser.add_argument("-f", "--file", type=pathlib.Path, default=pathlib.Path.cwd() / "pomodoro_totals.csv", help="CSV file to store today's totals")
    return parser.parse_args()


def load_totals(path: pathlib.Path) -> Dict[str, float]:
    if not path.exists():
        return fresh_totals()

    today = datetime.date.today()

    try:
        with path.open(newline="") as f:
            reader = csv.DictReader(f)
            for row in reader:
                stored_date = row.get("date")
                if stored_date:
                    try:
                        file_date = datetime.date.fromisoformat(stored_date)
                    except ValueError:
                        return fresh_totals()
                else:
                    # Backward compatibility for files written before we tracked dates.
                    try:
                        file_date = datetime.date.fromtimestamp(path.stat().st_mtime)
                    except OSError:
                        file_date = today

                if file_date != today:
                    return fresh_totals()

                return {
                    "work": float(row.get("total_work_seconds", 0) or 0),
                    "pause": float(row.get("total_pause_seconds", 0) or 0),
                    "extra_work": float(row.get("total_extra_work_seconds", 0) or 0),
                    "extra_pause": float(row.get("total_extra_pause_seconds", 0) or 0),
                }
    except Exception:
        # If file is malformed, start fresh rather than failing hard.
        return fresh_totals()

    return fresh_totals()


def write_totals(path: pathlib.Path, totals: Dict[str, float]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=CSV_HEADER)
        writer.writeheader()
        writer.writerow(
            {
                "date": datetime.date.today().isoformat(),
                "total_work_seconds": int(totals["work"]),
                "total_pause_seconds": int(totals["pause"]),
                "total_extra_work_seconds": int(totals["extra_work"]),
                "total_extra_pause_seconds": int(totals["extra_pause"]),
            }
        )


def play_sound() -> None:
    """Try to play a short sound; fall back to terminal bell."""
    sound_commands = [
        ["paplay", "/usr/share/sounds/freedesktop/stereo/complete.oga"],
        ["aplay", "/usr/share/sounds/freedesktop/stereo/complete.wav"],
        ["canberra-gtk-play", "--id", "bell"],
    ]
    for cmd in sound_commands:
        try:
            result = subprocess.run(cmd, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if result.returncode == 0:
                return
        except FileNotFoundError:
            continue
    print("\a", end="", flush=True)


def send_notification(title: str, body: str) -> None:
    try:
        subprocess.run(["notify-send", title, body], check=False)
    except FileNotFoundError:
        pass


def format_seconds(seconds: float) -> str:
    total = max(0, int(seconds))
    mins, secs = divmod(total, 60)
    hours, mins = divmod(mins, 60)
    if hours:
        return f"{hours:02d}:{mins:02d}:{secs:02d}"
    return f"{mins:02d}:{secs:02d}"


def progress_line(elapsed: float, total: float, width: int = 40) -> str:
    total = max(1.0, total)
    pct = max(0.0, min(1.0, elapsed / total))
    filled = int(pct * width)
    bar = "#" * filled + "-" * (width - filled)
    return f"[{bar}] {format_seconds(elapsed)}/{format_seconds(total)} ({pct*100:5.1f}%)"


def draw_screen(
    stdscr,
    mode: str,
    remaining: float,
    total_duration: float,
    elapsed_in_phase: float,
    paused: bool,
    waiting_for_enter: bool,
    session: Dict[str, float],
    overall: Dict[str, float],
    extra_elapsed: float,
) -> None:
    stdscr.erase()
    height, width = stdscr.getmaxyx()
    width = max(40, width)

    def add_centered(row: int, text: str) -> None:
        if row >= height:
            return
        truncated = text[: max(0, width - 1)]
        x = max((width - len(truncated)) // 2, 0)
        try:
            stdscr.addstr(row, x, truncated)
        except curses.error:
            pass

    status = "Awaiting Enter" if waiting_for_enter else ("Paused" if paused else "Running")
    header = f" Pomodoro — {mode.capitalize()} ".center(width, "=")
    status_line = f"Status: {status:14} | Remaining: {format_seconds(remaining):>8} | Total: {format_seconds(total_duration)}"

    bar_width = min(50, max(20, width - 20))
    bar_text = progress_line(elapsed_in_phase, total_duration, width=bar_width)

    if waiting_for_enter:
        msg = f"Finished. Extra {mode}: {format_seconds(extra_elapsed)} — press Enter to switch."
    else:
        msg = ""

    def totals_row(label: str, totals: Dict[str, float]) -> str:
        work = f"{format_seconds(totals['work'])} (+{format_seconds(totals['extra_work'])})"
        pause = f"{format_seconds(totals['pause'])} (+{format_seconds(totals['extra_pause'])})"
        return f"{label:<8} {work:<20} {pause:<20}"

    today_totals = {
        "work": overall["work"] + session["work"],
        "pause": overall["pause"] + session["pause"],
        "extra_work": overall["extra_work"] + session["extra_work"],
        "extra_pause": overall["extra_pause"] + session["extra_pause"],
    }

    totals_header = f"{'':8} {'Work (+extra)':<20} {'Pause (+extra)':<20}"

    lines = [
        header,
        "",
        status_line,
        "",
        bar_text,
        msg,
        "",
        totals_header,
        totals_row("Session", session),
        totals_row("Today", today_totals),
        "",
        "Controls: space=pause/resume  Enter=acknowledge  q/Esc=quit",
    ]

    start_row = max((height - len(lines)) // 2, 0)
    for idx, line in enumerate(lines):
        add_centered(start_row + idx, line)

    stdscr.refresh()


def handle_transition(mode: str) -> None:
    next_mode = "Pause" if mode == "work" else "Work"
    play_sound()
    send_notification("Pomodoro", f"{mode.capitalize()} done. Press Enter for {next_mode}.")


def run_timer(
    stdscr,
    work_seconds: float,
    pause_seconds: float,
    overall_totals: Dict[str, float],
) -> Dict[str, float]:
    curses.curs_set(0)
    stdscr.nodelay(True)
    stdscr.timeout(200)

    session = {
        "work": 0.0,
        "pause": 0.0,
        "extra_work": 0.0,
        "extra_pause": 0.0,
    }

    mode = "work"
    remaining = work_seconds
    total_duration = work_seconds
    elapsed_in_phase = 0.0
    paused = False
    waiting_for_enter = False
    extra_start = None
    extra_elapsed = 0.0
    last_tick = time.perf_counter()

    while True:
        now = time.perf_counter()
        delta = now - last_tick
        last_tick = now

        if not paused and not waiting_for_enter:
            spent = min(delta, remaining)
            remaining -= delta
            elapsed_in_phase = total_duration - remaining
            if mode == "work":
                session["work"] += spent
            else:
                session["pause"] += spent

            if remaining <= 0:
                remaining = 0
                waiting_for_enter = True
                extra_start = now
                extra_elapsed = 0.0
                handle_transition(mode)
        elif waiting_for_enter and extra_start is not None:
            extra_elapsed = now - extra_start
            elapsed_in_phase = total_duration + extra_elapsed
        else:
            elapsed_in_phase = total_duration - remaining

        draw_screen(
            stdscr,
            mode,
            remaining,
            total_duration,
            elapsed_in_phase,
            paused,
            waiting_for_enter,
            session,
            overall_totals,
            extra_elapsed,
        )

        try:
            key = stdscr.getch()
        except KeyboardInterrupt:
            key = ord("q")

        if key == -1:
            continue

        if key == ord(" "):
            if not waiting_for_enter:
                paused = not paused
        elif key in (curses.KEY_ENTER, 10, 13):
            if waiting_for_enter:
                if mode == "work":
                    session["extra_work"] += extra_elapsed
                    session["work"] += extra_elapsed
                else:
                    session["extra_pause"] += extra_elapsed
                    session["pause"] += extra_elapsed
                mode = "pause" if mode == "work" else "work"
                remaining = pause_seconds if mode == "pause" else work_seconds
                total_duration = remaining
                elapsed_in_phase = 0.0
                waiting_for_enter = False
                paused = False
                extra_start = None
                extra_elapsed = 0.0
                last_tick = time.perf_counter()
        elif key in (ord("q"), 27):
            if waiting_for_enter and extra_start is not None:
                if mode == "work":
                    session["extra_work"] += extra_elapsed
                    session["work"] += extra_elapsed
                else:
                    session["extra_pause"] += extra_elapsed
                    session["pause"] += extra_elapsed
            break

    return session


def main() -> None:
    args = parse_args()
    work_seconds = max(1, int(args.time * 60))
    pause_seconds = max(1, int(args.pause * 60))

    overall_totals = load_totals(args.file)

    try:
        session_totals = curses.wrapper(
            lambda stdscr: run_timer(stdscr, work_seconds, pause_seconds, overall_totals)
        )
    except KeyboardInterrupt:
        session_totals = {
            "work": 0.0,
            "pause": 0.0,
            "extra_work": 0.0,
            "extra_pause": 0.0,
        }

    updated_totals = {
        "work": overall_totals["work"] + session_totals["work"],
        "pause": overall_totals["pause"] + session_totals["pause"],
        "extra_work": overall_totals["extra_work"] + session_totals["extra_work"],
        "extra_pause": overall_totals["extra_pause"] + session_totals["extra_pause"],
    }

    write_totals(args.file, updated_totals)


if __name__ == "__main__":
    main()
