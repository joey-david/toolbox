#!/usr/bin/env python3
"""Keep macOS awake and dim the built-in display while the lid is closed."""
import ctypes
import plistlib
import signal
import subprocess
import sys
import time

cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
ds = ctypes.CDLL(
    "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
)
ds.DisplayServicesGetBrightness.argtypes = [
    ctypes.c_uint32,
    ctypes.POINTER(ctypes.c_float),
]
ds.DisplayServicesSetBrightness.argtypes = [ctypes.c_uint32, ctypes.c_float]
ids = (ctypes.c_uint32 * 32)()
count = ctypes.c_uint32()
if cg.CGGetOnlineDisplayList(32, ids, ctypes.byref(count)):
    raise RuntimeError("Cannot list displays")
display = next((d for d in ids[: count.value] if cg.CGDisplayIsBuiltin(d)), None)
if display is None:
    raise RuntimeError("Cannot find built-in display")


def brightness():
    value = ctypes.c_float()
    if ds.DisplayServicesGetBrightness(display, ctypes.byref(value)):
        raise RuntimeError("Cannot read brightness")
    return value.value


def set_brightness(value):
    if ds.DisplayServicesSetBrightness(display, value):
        raise RuntimeError("Cannot set brightness")


def lid_closed():
    result = subprocess.run(
        ["/usr/sbin/ioreg", "-a", "-r", "-k", "AppleClamshellState", "-d", "4"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    # ioreg fails for a moment while the registry changes (e.g. as the lid
    # closes); return None so the caller keeps its state and asks again.
    if result.returncode:
        return None
    for entry in plistlib.loads(result.stdout):
        if "AppleClamshellState" in entry:
            return entry["AppleClamshellState"]
    raise RuntimeError("Cannot read lid state")


if sys.argv[1:] == ["--check"]:
    print(
        f"Built-in display {display}: brightness={brightness():.3f}, lid_closed={lid_closed()}"
    )
    sys.exit()


def stop(signum, frame):
    raise KeyboardInterrupt


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGHUP, stop)
saved = None
# 260000 = ~3 days
process = subprocess.Popen(
    ["/usr/bin/caffeinate", "-diu"] + (sys.argv[1:] or ["-t", "260000"])
)
try:
    while process.poll() is None:
        closed = lid_closed()
        if closed is True and saved is None:
            saved = brightness()
            set_brightness(0)
        elif closed is False and saved is not None:
            set_brightness(saved)
            saved = None
        time.sleep(0.5)
except KeyboardInterrupt:
    pass
finally:
    process.terminate()
    process.wait()
    if saved is not None:
        set_brightness(saved)
