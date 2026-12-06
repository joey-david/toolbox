#!/usr/bin/python3
"""Cap Linux CPU frequency when a hwmon thermal sensor crosses a threshold."""

import os
import time
from pathlib import Path

HWMON = Path("/sys/class/hwmon")
CPUFREQ = Path("/sys/devices/system/cpu/cpufreq")
SENSOR_NAME = os.environ.get("THERMAL_SENSOR", "k10temp")
THROTTLED_KHZ = int(os.environ.get("THERMAL_CAP_KHZ", "1200000"))
ENGAGE_MC = int(os.environ.get("THERMAL_ENGAGE_MC", "60000"))
RELEASE_MC = int(os.environ.get("THERMAL_RELEASE_MC", "50000"))


def read_int(path):
    return int(path.read_text())


def read_temperature():
    for name in HWMON.glob("hwmon*/name"):
        if name.read_text().strip() == SENSOR_NAME:
            return read_int(name.with_name("temp1_input"))
    raise FileNotFoundError(f"{SENSOR_NAME} CPU sensor is unavailable")


def should_throttle(temp, throttled):
    if temp is None or temp > ENGAGE_MC:
        return True
    if temp < RELEASE_MC:
        return False
    return throttled


def get_limits():
    limits = sorted(CPUFREQ.glob("policy*/scaling_max_freq"))
    if not limits:
        raise RuntimeError("No CPU frequency policies found")
    return limits


def apply_limits(limits, throttled):
    for limit in limits:
        maximum = read_int(limit.with_name("cpuinfo_max_freq"))
        if throttled:
            minimum = read_int(limit.with_name("scaling_min_freq"))
            maximum = max(minimum, min(THROTTLED_KHZ, maximum))
        if read_int(limit) != maximum:
            limit.write_text(f"{maximum}\n")


def main():
    throttled = all(read_int(limit) == THROTTLED_KHZ for limit in get_limits())
    last_report = None
    while True:
        try:
            temp = read_temperature()
        except (OSError, ValueError):
            temp = None
        throttled = should_throttle(temp, throttled)
        apply_limits(get_limits(), throttled)
        report = (throttled, temp is None)
        if report != last_report:
            state = f"{THROTTLED_KHZ / 1000:g} MHz cap" if throttled else "normal CPU limit"
            reading = f"{temp / 1000:.1f} C" if temp is not None else "CPU sensor unavailable"
            print(f"{state} ({reading})", flush=True)
            last_report = report
        time.sleep(1)


if __name__ == "__main__":
    main()
