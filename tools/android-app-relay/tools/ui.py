#!/usr/bin/env python3
"""Dump visible UI nodes from the Android emulator inside the LXD container."""

import os
import subprocess
import xml.etree.ElementTree as ET

CONTAINER = os.environ.get("LXD_CONTAINER", "android-relay")
ADB_PORT = os.environ.get("ADB_PORT", "5038")
ADB_BIN = os.environ.get("ADB_BIN", "/opt/android-sdk/platform-tools/adb")


def main():
    base = ["lxc", "exec", CONTAINER, "--", ADB_BIN, "-P", ADB_PORT]
    subprocess.run(base + ["shell", "uiautomator", "dump", "/sdcard/window.xml"], stdout=subprocess.DEVNULL, check=True)
    xml_data = subprocess.check_output(base + ["shell", "cat", "/sdcard/window.xml"])
    for node in ET.fromstring(xml_data).iter("node"):
        attrs = node.attrib
        if attrs.get("text") or attrs.get("content-desc") or attrs.get("class") == "android.widget.EditText":
            print({
                key: ("[hidden]" if attrs.get("password") == "true" and key == "text" else attrs[key])
                for key in ("text", "content-desc", "resource-id", "class", "bounds")
            })


if __name__ == "__main__":
    main()
