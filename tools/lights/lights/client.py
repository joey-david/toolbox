"""Talk to the running lights server (lightsd); the server is the only process that touches the bulbs."""
import json
import os
import urllib.error
import urllib.request
from pathlib import Path


def env(name):
    """One value from ~/.env."""
    try:
        for line in (Path.home() / ".env").read_text().splitlines():
            key, _, value = line.partition("=")
            if key.strip() == name:
                return value.strip().strip("'\"")
    except OSError:
        pass
    return None


BASE = os.environ.get("LIGHTS_URL") or env("LIGHTS_URL") or "http://127.0.0.1:24810"


def call(method, path, payload=None):
    token = env("LIGHTS_TOKEN")
    if not token:
        raise RuntimeError("LIGHTS_TOKEN missing from ~/.env")
    request = urllib.request.Request(
        BASE + path, method=method,
        data=None if payload is None else json.dumps(payload).encode(),
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.loads(response.read())
    except urllib.error.HTTPError as error:
        raise RuntimeError(json.loads(error.read()).get("error", str(error))) from None
    except urllib.error.URLError:
        raise RuntimeError(f"The lights server is not answering at {BASE}") from None
