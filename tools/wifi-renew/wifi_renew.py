#!/usr/bin/env python3
"""Configurable captive-portal keepalive daemon for macOS.

Probes internet connectivity, proactively renews sessions before timeout,
and recovers dropped captive-portal sessions via HTTP form submission
(with an optional Safari background-tab fallback).
"""
import argparse
import datetime
import fcntl
import http.cookiejar
import json
import os
from pathlib import Path
import re
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_STATE_DIR = Path.home() / ".local" / "share" / "wifi-renew"
DEFAULTS = {
    "ssid": "",
    "interface": "en0",
    "gateway": "",
    "probe_url": "https://example.com/",
    "probe_text": "Example Domain",
    "captive_url": "http://captive.apple.com/hotspot-detect.html",
    "portal_url": "",
    "portal_method": "POST",
    "portal_fields": {},
    "portal_headers": {},
    "allowed_hosts": [],
    "renew_interval": 2700,
    "poll_interval": 5,
    "safari_selector": "",
}


def load_config(config_path: Path | None = None) -> tuple[Path, dict]:
    state_dir = Path(os.environ.get("WIFI_RENEW_STATE_DIR", DEFAULT_STATE_DIR)).expanduser()
    cfg = dict(DEFAULTS)

    path = config_path
    if path is None and os.environ.get("WIFI_RENEW_CONFIG"):
        path = Path(os.environ["WIFI_RENEW_CONFIG"]).expanduser()
    elif path is None:
        default_file = state_dir / "config.json"
        if default_file.exists():
            path = default_file

    if path and path.exists():
        loaded = json.loads(path.read_text())
        if isinstance(loaded, dict):
            cfg.update(loaded)

    env_str = {
        "WIFI_RENEW_SSID": "ssid",
        "WIFI_RENEW_INTERFACE": "interface",
        "WIFI_RENEW_GATEWAY": "gateway",
        "WIFI_RENEW_PROBE_URL": "probe_url",
        "WIFI_RENEW_PROBE_TEXT": "probe_text",
        "WIFI_RENEW_CAPTIVE_URL": "captive_url",
        "WIFI_RENEW_PORTAL_URL": "portal_url",
        "WIFI_RENEW_PORTAL_METHOD": "portal_method",
        "WIFI_RENEW_SAFARI_SELECTOR": "safari_selector",
    }
    for env_key, cfg_key in env_str.items():
        if env_key in os.environ:
            cfg[cfg_key] = os.environ[env_key]

    for env_key, cfg_key in (
        ("WIFI_RENEW_RENEW_INTERVAL", "renew_interval"),
        ("WIFI_RENEW_POLL_INTERVAL", "poll_interval"),
    ):
        if env_key in os.environ:
            cfg[cfg_key] = int(os.environ[env_key])

    for env_key, cfg_key in (
        ("WIFI_RENEW_PORTAL_FIELDS", "portal_fields"),
        ("WIFI_RENEW_PORTAL_HEADERS", "portal_headers"),
    ):
        if env_key in os.environ:
            cfg[cfg_key] = json.loads(os.environ[env_key])

    if "WIFI_RENEW_ALLOWED_HOSTS" in os.environ:
        raw = os.environ["WIFI_RENEW_ALLOWED_HOSTS"]
        cfg["allowed_hosts"] = [h.strip() for h in raw.split(",") if h.strip()]

    cfg["portal_method"] = str(cfg["portal_method"]).upper()
    return state_dir, cfg


def log(state_dir: Path, event: str, **fields) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    record = dict(time=datetime.datetime.now().astimezone().isoformat(), event=event, **fields)
    with (state_dir / "events.jsonl").open("a") as out:
        out.write(json.dumps(record) + "\n")


def save_private(state_dir: Path, name: str, value) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    path = state_dir / name
    temporary = path.with_suffix(".tmp")
    fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as output:
        json.dump(value, output)
    temporary.replace(path)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def _host_allowed(url: str, allowed_hosts: list[str]) -> bool:
    if not allowed_hosts:
        return True
    parsed = urllib.parse.urlsplit(url)
    return parsed.hostname in allowed_hosts


def probe(cfg: dict) -> tuple[bool, int]:
    started = time.monotonic()
    try:
        request = urllib.request.Request(cfg["probe_url"], headers={"Cache-Control": "no-cache"})
        with urllib.request.urlopen(request, timeout=3) as response:
            body = response.read(4096)
            needle = cfg["probe_text"].encode("utf-8")
            ok = response.status == 200 and (not needle or needle in body)
        return ok, round((time.monotonic() - started) * 1000)
    except (OSError, urllib.error.URLError):
        return False, round((time.monotonic() - started) * 1000)


def current_ssid(interface: str) -> str:
    try:
        out = subprocess.run(
            ["/usr/sbin/ipconfig", "getsummary", interface],
            capture_output=True,
            text=True,
            timeout=3,
        ).stdout
        match = re.search(r"^\s*SSID\s*:\s*(.+)$", out, re.MULTILINE)
        if match:
            return match.group(1).strip()
    except (OSError, subprocess.TimeoutExpired):
        pass
    return ""


def network_matches(cfg: dict) -> bool:
    iface = cfg.get("interface", "en0")
    if cfg.get("ssid"):
        if current_ssid(iface) != cfg["ssid"]:
            return False
    if cfg.get("gateway"):
        try:
            route = subprocess.run(
                ["/sbin/route", "-n", "get", "default"],
                capture_output=True,
                text=True,
                timeout=3,
            ).stdout
        except (OSError, subprocess.TimeoutExpired):
            return False
        if cfg["gateway"] not in route or iface not in route:
            return False
    return True


def discover_portal(state_dir: Path, cfg: dict) -> str:
    sep = "&" if "?" in cfg["captive_url"] else "?"
    url = f"{cfg['captive_url']}{sep}wifi-renew={time.time_ns()}"
    try:
        request = urllib.request.Request(url, headers={"Cache-Control": "no-cache"})
        with urllib.request.build_opener(NoRedirect).open(request, timeout=3):
            pass
    except urllib.error.HTTPError as error:
        if error.code in (301, 302, 303, 307, 308):
            target = urllib.parse.urljoin(url, error.headers.get("Location", ""))
            if _host_allowed(target, cfg["allowed_hosts"]):
                save_private(state_dir, "entry.json", {"url": target, "captured_at": time.time()})
                log(state_dir, "portal_discovered", host=urllib.parse.urlsplit(target).hostname)
                return target
    except OSError:
        pass
    return cfg["portal_url"] or url


def renew_http(cfg: dict, portal_url: str | None = None, check=None) -> dict:
    target = portal_url or cfg["portal_url"]
    if not target:
        raise ValueError("No portal_url configured or discovered")
    if not _host_allowed(target, cfg["allowed_hosts"]):
        raise ValueError(f"Portal host not in allowed_hosts: {target}")

    cookies = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookies))
    headers = dict(cfg.get("portal_headers") or {})
    fields = dict(cfg.get("portal_fields") or {})
    method = cfg["portal_method"]

    if method == "GET":
        if fields:
            sep = "&" if "?" in target else "?"
            target = f"{target}{sep}{urllib.parse.urlencode(fields)}"
        req = urllib.request.Request(target, headers=headers, method="GET")
    else:
        data = urllib.parse.urlencode(fields).encode("utf-8")
        headers.setdefault("Content-Type", "application/x-www-form-urlencoded")
        req = urllib.request.Request(target, data=data, headers=headers, method=method)

    with opener.open(req, timeout=8) as response:
        response.read(4096)

    verify = check or (lambda: probe(cfg))
    if not verify()[0]:
        raise ValueError("Connectivity probe still offline after portal submit")
    return {"granted_at": time.time(), "renew_after_seconds": cfg["renew_interval"], "via": "HTTP"}


def safari(state_dir: Path, action: str, value: str = "", allowed_prefix: str = "") -> str:
    owner_file = state_dir / "safari-tab.json"
    owner = json.loads(owner_file.read_text()) if owner_file.exists() else {"window": 0, "index": 0}
    script = """on isOwnedURL(u, prefix)
return u starts with "about:blank#wifi-renew-owned" or u starts with "http://captive.apple.com/" or u starts with "https://captive.apple.com/" or (prefix is not "" and u starts with prefix)
end isOwnedURL
on run argv
set actionName to item 1 of argv
set valueText to item 2 of argv
set savedId to (item 3 of argv) as integer
set savedIndex to (item 4 of argv) as integer
set allowedPrefix to item 5 of argv
tell application "Safari"
 set chosen to missing value
 repeat with w in windows
  if id of w is savedId and savedIndex > 0 and (count of tabs of w) >= savedIndex then
   set candidate to tab savedIndex of w
   if my isOwnedURL(URL of candidate, allowedPrefix) then set chosen to candidate
  end if
 end repeat
 if actionName is "close" then
  if chosen is missing value then return "absent"
  close chosen
  return "closed"
 end if
 if chosen is missing value then
  if actionName is not "open" then error "Recovery tab missing"
  if (count of windows) is 0 then error "Background recovery needs an existing Safari window"
  set targetWindow to front window
  set savedId to id of targetWindow
  set chosen to make new tab at end of tabs of targetWindow with properties {URL:"about:blank#wifi-renew-owned"}
  set savedIndex to index of chosen
 end if
 if actionName is "open" then
  set URL of chosen to valueText
  return "{\\"window\\":" & savedId & ",\\"index\\":" & savedIndex & "}"
 end if
 if actionName is "js" then return do JavaScript valueText in chosen
end tell
end run"""
    result = subprocess.run(
        ["/usr/bin/osascript", "-e", script, action, value, str(owner["window"]), str(owner["index"]), allowed_prefix],
        capture_output=True,
        text=True,
        timeout=15,
    )
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "Safari AppleScript failed")
    output = result.stdout.strip()
    if action == "open":
        save_private(state_dir, "safari-tab.json", json.loads(output))
    elif action == "close":
        owner_file.unlink(missing_ok=True)
    return output


def recover_safari(state_dir: Path, cfg: dict, start_url: str, check=None) -> bool:
    selector = cfg.get("safari_selector", "")
    if not selector:
        return False
    parsed = urllib.parse.urlsplit(start_url)
    prefix = f"{parsed.scheme}://{parsed.netloc}/" if parsed.scheme and parsed.netloc else ""
    verify = check or (lambda: probe(cfg))
    safari(state_dir, "open", start_url, prefix)
    clicked = False
    deadline = time.monotonic() + 30
    try:
        while time.monotonic() < deadline:
            time.sleep(0.5)
            if verify()[0]:
                log(state_dir, "recovery_online", via="Safari", clicked=clicked)
                if clicked:
                    save_private(state_dir, "renewal.json", {"granted_at": time.time(), "renew_after_seconds": cfg["renew_interval"], "via": "Safari"})
                return True
            if not clicked:
                js = f"(()=>{{const el=document.querySelector({json.dumps(selector)});if(!el)return false;el.click();return true}})()"
                clicked = safari(state_dir, "js", js, prefix) == "true"
                if clicked:
                    log(state_dir, "login_clicked", via="Safari")
        log(state_dir, "recovery_failed", via="Safari")
        return False
    finally:
        safari(state_dir, "close", allowed_prefix=prefix)


def self_test() -> None:
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import tempfile
    import threading

    session = {"expires": 0.0, "grants": 0}

    class Portal(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path.startswith("/probe"):
                if time.monotonic() < session["expires"]:
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(b"OK online")
                else:
                    self.send_response(403)
                    self.end_headers()
                return
            if self.path.startswith("/captive"):
                self.send_response(302)
                self.send_header("Location", "/login")
                self.end_headers()
                return
            self.send_response(200)
            self.end_headers()

        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length).decode("utf-8")
            fields = urllib.parse.parse_qs(body)
            if self.path == "/login" and fields.get("accept") == ["1"]:
                session["expires"] = time.monotonic() + 2.0
                session["grants"] += 1
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"granted")
                return
            self.send_response(400)
            self.end_headers()

    server = ThreadingHTTPServer(("127.0.0.1", 0), Portal)
    origin = f"http://127.0.0.1:{server.server_port}"
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        with tempfile.TemporaryDirectory() as tmp:
            state_dir = Path(tmp)
            cfg = dict(
                DEFAULTS,
                probe_url=f"{origin}/probe",
                probe_text="OK online",
                captive_url=f"{origin}/captive",
                portal_method="POST",
                portal_fields={"accept": "1"},
                allowed_hosts=["127.0.0.1"],
                renew_interval=1,
            )
            assert not probe(cfg)[0], "Test must start offline"
            portal_url = discover_portal(state_dir, cfg)
            assert portal_url == f"{origin}/login", f"Unexpected portal URL: {portal_url}"
            result = renew_http(cfg, portal_url)
            assert result["via"] == "HTTP"
            assert probe(cfg)[0], "Probe must be online after HTTP renewal"
            assert session["grants"] == 1
            print(json.dumps({"passed": True, "grants": session["grants"], "portal_url": portal_url}))
    finally:
        server.shutdown()


def run(state_dir: Path, cfg: dict) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    lock = (state_dir / "lock").open("w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return

    previous = None
    failures = 0
    last_attempt = 0.0
    last_renew_attempt = 0.0
    poll_interval = max(1, int(cfg["poll_interval"]))

    while True:
        ok, elapsed = probe(cfg)
        state = {"online": ok, "probe_ms": elapsed, "checked_at": time.time(), "pid": os.getpid()}
        tmp = state_dir / "status.tmp"
        tmp.write_text(json.dumps(state))
        tmp.replace(state_dir / "status.json")
        if ok != previous:
            log(state_dir, "connectivity", **state)
            previous = ok

        failures = 0 if ok else failures + 1

        if (
            ok
            and cfg["renew_interval"] > 0
            and time.monotonic() - last_renew_attempt >= 120
            and network_matches(cfg)
        ):
            entry_file = state_dir / "entry.json"
            renewal_file = state_dir / "renewal.json"
            portal_url = cfg["portal_url"] or (
                json.loads(entry_file.read_text()).get("url", "") if entry_file.exists() else ""
            )
            if portal_url:
                renewal = (
                    json.loads(renewal_file.read_text())
                    if renewal_file.exists()
                    else {"granted_at": 0.0, "renew_after_seconds": cfg["renew_interval"]}
                )
                if time.time() >= renewal["granted_at"] + renewal["renew_after_seconds"]:
                    last_renew_attempt = time.monotonic()
                    try:
                        log(state_dir, "renewal_started")
                        updated = renew_http(cfg, portal_url)
                        save_private(state_dir, "renewal.json", updated)
                        log(state_dir, "renewal_accepted", **updated)
                    except (OSError, ValueError, KeyError, RuntimeError) as error:
                        log(state_dir, "renewal_failed", error=type(error).__name__)

        if failures >= 2 and time.monotonic() - last_attempt > 30 and network_matches(cfg):
            last_attempt = time.monotonic()
            try:
                portal_url = cfg["portal_url"] or discover_portal(state_dir, cfg)
                try:
                    updated = renew_http(cfg, portal_url)
                except (OSError, ValueError, KeyError, RuntimeError) as error:
                    log(state_dir, "http_recovery_failed", error=type(error).__name__)
                    if cfg.get("safari_selector"):
                        recover_safari(state_dir, cfg, portal_url)
                else:
                    save_private(state_dir, "renewal.json", updated)
                    log(state_dir, "recovery_online", via="HTTP")
            except (OSError, RuntimeError, subprocess.TimeoutExpired, json.JSONDecodeError) as error:
                log(state_dir, "recovery_error", error=type(error).__name__)

        time.sleep(poll_interval)


def main() -> None:
    parser = argparse.ArgumentParser(description="Configurable captive-portal keepalive daemon.")
    parser.add_argument("action", choices=["run", "probe", "renew", "self-test"])
    parser.add_argument("-c", "--config", type=Path, default=None, help="Path to JSON config file")
    args = parser.parse_args()

    if args.action == "self-test":
        self_test()
        return

    state_dir, cfg = load_config(args.config)
    if args.action == "probe":
        ok, ms = probe(cfg)
        print(json.dumps({"online": ok, "probe_ms": ms}))
    elif args.action == "renew":
        portal_url = cfg["portal_url"] or discover_portal(state_dir, cfg)
        result = renew_http(cfg, portal_url)
        save_private(state_dir, "renewal.json", result)
        print(json.dumps(result))
    else:
        run(state_dir, cfg)


if __name__ == "__main__":
    main()
