#!/usr/bin/env python3
"""
Small Tkinter GUI to control PulseAudio channel balance with a slider.
The script nudges the left/right volumes around the current average level.
"""

import re
import subprocess
import sys
import tkinter as tk
from tkinter import messagebox, ttk


def _run(cmd):
    """Run a command and return stdout."""
    return subprocess.check_output(cmd, text=True)


def get_default_sink():
    """Return the default PulseAudio sink name."""
    try:
        info = _run(["pactl", "info"])
    except (subprocess.CalledProcessError, FileNotFoundError) as exc:
        raise RuntimeError("Could not query PulseAudio (is pactl installed?)") from exc

    for line in info.splitlines():
        if line.startswith("Default Sink:"):
            sink_name = line.split(":", 1)[1].strip()
            if sink_name:
                return sink_name
    return "@DEFAULT_SINK@"


def get_channel_volumes(sink_name):
    """Return (left, right) channel volumes for sink_name."""
    try:
        output = _run(["pactl", "get-sink-volume", sink_name])
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"Failed to read volume for sink '{sink_name}'.") from exc

    values = re.findall(r"front-(?:left|right):\s+\d+\s+/\s+(\d+)%", output)
    if len(values) < 2:
        raise RuntimeError("Could not parse channel volumes from pactl output.")
    return int(values[0]), int(values[1])


def set_channel_volumes(sink_name, left, right):
    """Set channel volumes (clamped to PulseAudio's accepted range)."""
    left = max(0, min(150, int(left)))
    right = max(0, min(150, int(right)))
    try:
        subprocess.check_call(
            ["pactl", "set-sink-volume", sink_name, f"{left}%", f"{right}%"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except subprocess.CalledProcessError as exc:
        raise RuntimeError("Updating the sink volume failed.") from exc


class BalanceApp(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Channel Balance")
        self.resizable(False, False)
        self.geometry("360x180")

        try:
            self.sink = get_default_sink()
            left, right = get_channel_volumes(self.sink)
        except RuntimeError as exc:
            messagebox.showerror("PulseAudio Error", str(exc))
            self.after(0, self.destroy)
            return

        self.neutral_volume = (left + right) / 2
        self.slider_limit = 60
        self.ignore_slider_event = False

        self.mainframe = ttk.Frame(self, padding=16)
        self.mainframe.pack(fill=tk.BOTH, expand=True)

        ttk.Label(self.mainframe, text="Shift balance (Left ↔ Right)").pack(anchor=tk.W)

        self.balance_scale = tk.Scale(
            self.mainframe,
            from_=-self.slider_limit,
            to=self.slider_limit,
            orient=tk.HORIZONTAL,
            length=280,
            resolution=1,
            command=self.on_slider_change,
        )
        current_delta = right - self.neutral_volume
        self.balance_scale.set(current_delta)
        self.balance_scale.pack(fill=tk.X, pady=(8, 12))

        self.volume_var = tk.StringVar()
        self.volume_label = ttk.Label(self.mainframe, textvariable=self.volume_var)
        self.volume_label.pack(anchor=tk.CENTER, pady=(0, 12))

        button_row = ttk.Frame(self.mainframe)
        button_row.pack(fill=tk.X)
        ttk.Button(button_row, text="Reset", command=self.reset_balance).pack(
            side=tk.LEFT
        )
        ttk.Button(button_row, text="Re-sync", command=self.sync_from_sink).pack(
            side=tk.RIGHT
        )

        self.update_volume_label(left, right)

    def on_slider_change(self, value):
        if self.ignore_slider_event:
            return
        delta = float(value)
        left = round(self.neutral_volume - delta)
        right = round(self.neutral_volume + delta)
        try:
            set_channel_volumes(self.sink, left, right)
        except RuntimeError as exc:
            messagebox.showerror("PulseAudio Error", str(exc))
            return
        self.update_volume_label(left, right)

    def reset_balance(self):
        self.balance_scale.set(0)

    def sync_from_sink(self):
        try:
            left, right = get_channel_volumes(self.sink)
        except RuntimeError as exc:
            messagebox.showerror("PulseAudio Error", str(exc))
            return
        self.neutral_volume = (left + right) / 2
        delta = right - self.neutral_volume
        self.ignore_slider_event = True
        self.balance_scale.set(delta)
        self.ignore_slider_event = False
        self.update_volume_label(left, right)

    def update_volume_label(self, left, right):
        self.volume_var.set(f"Left: {left}%    Right: {right}%")


def main():
    app = BalanceApp()
    try:
        app.mainloop()
    except KeyboardInterrupt:
        sys.exit(0)


if __name__ == "__main__":
    main()
