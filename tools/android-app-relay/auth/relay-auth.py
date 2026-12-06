#!/usr/bin/python3
"""PIN-gated auth proxy and on-demand lifecycle controller for an Android emulator relay."""

import base64
import hashlib
import hmac
import json
import os
import secrets
import subprocess
import threading
import time
from datetime import date, datetime, timedelta
from html import escape
from http import cookies
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from string import Template
from urllib.parse import parse_qs, urlsplit
from zoneinfo import ZoneInfo

COOKIE = "relay_session"
MAX_AGE = 30 * 24 * 60 * 60
PRESENCE_TTL = 120
MAX_FAILURES = 100
LOCKOUT_SECONDS = 15 * 60
ORIGIN = os.environ["RELAY_ORIGIN"].rstrip("/")
APP_TITLE = os.environ.get("RELAY_TITLE", "Android App Relay")
STATE_PATH = Path(os.environ.get("RELAY_STATE_PATH", "/var/lib/android-relay/auth-state.json"))
LOCAL_TIME = ZoneInfo(os.environ.get("RELAY_TIMEZONE", "UTC"))
HISTORY_DAYS = 372
PIN_LENGTH = int(os.environ.get("RELAY_PIN_LENGTH", "6"))
ADB_PORT = os.environ.get("RELAY_ADB_PORT", "5038")
ADB_BIN = os.environ.get("RELAY_ADB_BIN", "/opt/android-sdk/platform-tools/adb")
EMULATOR_USER = os.environ.get("RELAY_EMULATOR_USER", "android")
LISTEN_HOST = os.environ.get("RELAY_HOST", "127.0.0.1")
LISTEN_PORT = int(os.environ.get("RELAY_PORT", "6082"))
FONT_DIR = Path(os.environ.get("RELAY_FONT_DIR", "/usr/share/android-relay/fonts"))

USER_PASSWORD_HASHES = dict(
    entry.split(":", 1)
    for entry in os.environ["RELAY_USER_PASSWORD_HASHES"].split(",")
    if entry
)
USERS = tuple(USER_PASSWORD_HASHES)
FONT_CSS = ""
SECRET = bytes.fromhex(os.environ["RELAY_SECRET"])
PRESENCE = {}
PRESENCE_LOCK = threading.Lock()
STATE_LOCK = threading.Lock()
SERVICES_LOCK = threading.Lock()
SERVICES_REQUESTED = False
REVOKED = {}
SERVICES = (
    "android-relay-emulator.service",
    "android-relay-vnc.service",
    "android-relay-websockify.service",
)
STOP_SERVICES = (
    "android-relay-websockify.service",
    "android-relay-vnc.service",
    "android-relay-emulator.service",
    "android-relay-display.service",
)


def sign(username, timestamp):
    message = f"{username}:{timestamp}".encode()
    return hmac.new(SECRET, message, hashlib.sha256).hexdigest()


def session_from_header(header):
    jar = cookies.SimpleCookie()
    try:
        jar.load(header or "")
        username, timestamp, signature = jar[COOKIE].value.split(".", 2)
        age = int(time.time()) - int(timestamp.split("-", 1)[0])
    except (KeyError, ValueError):
        return None
    if username not in USERS or not 0 <= age <= MAX_AGE:
        return None
    if not hmac.compare_digest(signature, sign(username, timestamp)):
        return None
    session_id = f"{username}.{timestamp}.{signature}"
    if session_id in REVOKED:
        return None
    # A session only lives while its page checks in, so every visit asks for the PIN.
    now = time.monotonic()
    with PRESENCE_LOCK:
        if not any(key[0] == session_id and now - seen <= PRESENCE_TTL
                   for key, seen in PRESENCE.items()):
            return None
    return username, session_id


def revoke(session_id):
    # Logged-out cookies stay rejected until they would have expired anyway.
    issued = int(session_id.split(".", 2)[1].split("-", 1)[0])
    now = int(time.time())
    with STATE_LOCK:
        state = load_state()
        revoked = {
            key: expiry for key, expiry in state.get("revoked", {}).items() if expiry > now
        }
        revoked[session_id] = issued + MAX_AGE
        state["revoked"] = revoked
        save_state(state)
    REVOKED.clear()
    REVOKED.update(revoked)


def load_state():
    try:
        return json.loads(STATE_PATH.read_text())
    except (OSError, json.JSONDecodeError):
        return {"last_login": {}}


def save_state(state):
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    temporary = STATE_PATH.with_suffix(".tmp")
    temporary.write_text(json.dumps(state))
    temporary.chmod(0o600)
    os.replace(temporary, STATE_PATH)


def login_date(timestamp):
    return datetime.fromtimestamp(timestamp, LOCAL_TIME).date()


def login_days(state, username):
    days = set(state.get("login_days", {}).get(username, ()))
    previous = state.get("last_login", {}).get(username)
    if previous is not None:
        days.add(login_date(previous).isoformat())
    return days


def day_edits(state, username):
    edits = state.get("day_edits", {}).get(username, {})
    return set(edits.get("added", ())), set(edits.get("removed", ()))


def edit_days(state, username, add, remove):
    added, removed = day_edits(state, username)
    state.setdefault("day_edits", {})[username] = {
        "added": sorted((added | add) - remove),
        "removed": sorted((removed | remove) - add),
    }


def parse_days(value, today):
    days = set()
    for item in filter(None, value.split(",")):
        day = date.fromisoformat(item)
        if not today - timedelta(days=HISTORY_DAYS) <= day <= today:
            raise ValueError(item)
        days.add(day.isoformat())
    return days


def login_data(today, state):
    users = list(USERS)
    since = (today - timedelta(days=HISTORY_DAYS)).isoformat()
    days = {}
    for user in users:
        added, removed = day_edits(state, user)
        merged = (login_days(state, user) | added) - removed
        days[user] = sorted(d for d in merged if d >= since)
    data = {"today": today.isoformat(), "users": users, "days": days, "pin": PIN_LENGTH}
    return json.dumps(data, separators=(",", ":")).replace("<", "\\u003c")


def load_font_css():
    rules = []
    for family, filename, weight in (
        ("Newsreader", "newsreader.woff2", 560),
        ("JetBrains Mono", "jetbrains-mono.woff2", 400),
    ):
        path = FONT_DIR / filename
        if path.is_file():
            encoded = base64.b64encode(path.read_bytes()).decode()
            rules.append(
                f'@font-face {{ font-family: "{family}"; '
                f'src: url(data:font/woff2;base64,{encoded}) format("woff2"); '
                f'font-weight: {weight}; font-display: swap; }}'
            )
    return "\n  ".join(rules)


def authenticate(username, password):
    if username not in USER_PASSWORD_HASHES:
        return False, False
    with STATE_LOCK:
        state = load_state()
        attempts = state.setdefault("login_attempts", {})
        attempt = attempts.setdefault(username, {"failures": 0, "locked_until": 0})
        now = int(time.time())
        if attempt["locked_until"] > now:
            return False, True
        if attempt["locked_until"]:
            attempt.update(failures=0, locked_until=0)
        salt, expected = USER_PASSWORD_HASHES[username].split("$", 1)
        actual = hashlib.scrypt(
            password.encode(), salt=bytes.fromhex(salt), n=16384, r=8, p=1, dklen=32
        ).hex()
        valid = hmac.compare_digest(actual, expected)
        if valid:
            attempt.update(failures=0, locked_until=0)
            today = login_date(now).isoformat()
            days = login_days(state, username)
            days.add(today)
            state.setdefault("login_days", {})[username] = sorted(days)
            state.setdefault("last_login", {})[username] = now
            removed = state.get("day_edits", {}).get(username, {}).get("removed", [])
            if today in removed:
                removed.remove(today)
        else:
            attempt["failures"] += 1
            if attempt["failures"] >= MAX_FAILURES:
                attempt["locked_until"] = now + LOCKOUT_SECONDS
        save_state(state)
        return valid, attempt["locked_until"] > now


def start_services():
    global SERVICES_REQUESTED
    subprocess.run(["systemctl", "start", "--no-block", *SERVICES], check=True)
    SERVICES_REQUESTED = True


def stop_services():
    global SERVICES_REQUESTED
    subprocess.run(["systemctl", "stop", *STOP_SERVICES[:-1]], check=False)
    subprocess.run(["systemctl", "stop", STOP_SERVICES[-1]], check=False)
    SERVICES_REQUESTED = False


def mark_present(session_id, client):
    with SERVICES_LOCK:
        with PRESENCE_LOCK:
            if client != "login":
                PRESENCE.pop((session_id, "login"), None)
            PRESENCE[(session_id, client)] = time.monotonic()
        if not SERVICES_REQUESTED:
            start_services()


def drop_presence(session_id, client=None):
    with PRESENCE_LOCK:
        for key in tuple(PRESENCE):
            if key[0] == session_id and (client is None or key[1] == client):
                del PRESENCE[key]


def stop_if_idle():
    with SERVICES_LOCK:
        with PRESENCE_LOCK:
            idle = not PRESENCE
        if idle and SERVICES_REQUESTED:
            stop_services()


def reap_presence():
    # Presence lives in memory: after a restart, give open pages one TTL to check in again.
    started = time.monotonic()
    while True:
        time.sleep(5)
        now = time.monotonic()
        if now - started < PRESENCE_TTL:
            continue
        with SERVICES_LOCK:
            with PRESENCE_LOCK:
                for key, seen in tuple(PRESENCE.items()):
                    if now - seen > PRESENCE_TTL:
                        del PRESENCE[key]
                idle = not PRESENCE
            if idle and SERVICES_REQUESTED:
                stop_services()


def emulator_status():
    result = subprocess.run(
        ["systemctl", "show", "android-relay-emulator.service", "--property=ActiveState",
         "--property=ExecMainStartTimestampMonotonic"],
        capture_output=True, text=True, check=True,
    )
    properties = dict(line.split("=", 1) for line in result.stdout.splitlines())
    state = properties["ActiveState"]
    started = int(properties["ExecMainStartTimestampMonotonic"]) / 1_000_000
    elapsed = max(0, time.monotonic() - started) if started else 0
    phase = "failed" if state == "failed" else "stopped"
    if state == "deactivating":
        phase = "saving"
    elif state == "active":
        phase = "ready"
    elif state == "activating":
        phase = "restoring"
        try:
            boot = subprocess.run(
                ["runuser", "-u", EMULATOR_USER, "--", ADB_BIN,
                 "-P", ADB_PORT, "shell", "getprop", "sys.boot_completed"],
                capture_output=True, text=True, timeout=3,
            )
            if boot.stdout.strip() == "1":
                phase = "opening"
        except subprocess.TimeoutExpired:
            pass
    return {"status": state if state in {"active", "activating"} else "stopped",
            "phase": phase, "elapsed": round(elapsed, 2), "run": started}


LOGIN_PAGE = Template("""<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#000000">
<title>$title</title>
<style>
  $font_css
  :root {
    color-scheme: dark;
    --bg: #000; --paper: #1b1815; --line: #25201c; --text: #e8e4de; --dim: #8d857d; --faint: #4f4943; --ghost: #171412;
    --ok: #4db88a; --urgent: #f07a66; --expo: cubic-bezier(.19, 1, .22, 1);
    --serif: "Newsreader", Georgia, serif; --mono: "JetBrains Mono", ui-monospace, monospace;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  [hidden] { display: none !important; }
  body {
    min-height: 100dvh; background: var(--bg); color: var(--text); font-family: var(--serif);
    -webkit-font-smoothing: antialiased; -webkit-tap-highlight-color: transparent;
  }
  button { font: inherit; color: inherit; background: none; border: 0; cursor: pointer; }
  :focus-visible { outline: 2px solid var(--dim); outline-offset: 3px; border-radius: .3rem; }

  .split { min-height: 100dvh; display: flex; flex-direction: column; justify-content: center; }
  .split > button {
    flex: 1; display: grid; place-content: center; justify-items: center; gap: 1.1rem;
    padding: max(1.5rem, env(safe-area-inset-top)) 1.5rem max(1.5rem, env(safe-area-inset-bottom));
    transition: background-color .25s ease;
  }
  .split > button:hover, .split > button:active { background: color-mix(in srgb, var(--c) 5%, transparent); }
  .split > button:focus-visible { outline-offset: -6px; border-radius: 1rem; }
  .split hr { width: 2.5rem; align-self: center; border: 0; border-top: 1px solid var(--faint); }
  .name { font-size: 2.6rem; font-weight: 560; letter-spacing: -.035em; line-height: 1; color: var(--c); }
  .sub { font: .7rem var(--mono); color: var(--dim); }

  /* Heat maps, GitHub style: one column per week, Monday on top. */
  .heat { --s: 8px; --g: 2px; display: grid; grid-auto-flow: column; grid-template-rows: repeat(7, var(--s)); grid-auto-columns: var(--s); gap: var(--g); }
  .heat i { border-radius: 2px; background: var(--ghost); }
  .heat i.on { background: var(--c); }
  .heat i.later { background: none; }
  .heat i.now { box-shadow: 0 0 0 1px var(--text); }
  .heat.year { --g: 1.5px; --s: clamp(4px, calc((min(100vw - 4.5rem, 30rem) - 52 * 1.5px) / 53), 8px); }

  /* Unlock */
  form { min-height: 100dvh; display: grid; place-content: center; justify-items: center; gap: 1.8rem; padding: 2rem 1.25rem; }
  form.keyboard-open {
    position: fixed; inset-inline: 0; top: var(--visible-top);
    height: var(--visible-height); min-height: 0; overflow: auto;
    align-content: start; gap: 1rem;
    padding-top: max(1rem, env(safe-area-inset-top));
  }
  form.keyboard-open .note { margin-top: -.5rem; }
  form .name { padding: .2rem .4rem; }
  .who { border: 0; display: flex; gap: 1.6rem; }
  .js .who { display: none; }
  .who input { position: absolute; opacity: 0; }
  .who label { font-size: 1.15rem; color: var(--faint); cursor: pointer; }
  .who input:checked + label { color: var(--text); }

  .cal { display: grid; justify-items: center; gap: .9rem; min-width: 14.7rem; max-width: calc(100vw - 2.5rem); }
  #grid { display: grid; justify-items: center; gap: 1rem; }
  .cal header { width: 100%; display: flex; justify-content: space-between; align-items: baseline; font: .68rem var(--mono); color: var(--dim); }
  .cal nav { display: flex; gap: .15rem; }
  .cal nav button { padding: .2rem .3rem; color: var(--faint); font: inherit; transition: color 120ms ease; }
  .cal nav button[aria-pressed="true"] { color: var(--text); }
  .cal nav span { width: 1px; margin: .15rem .3rem; background: var(--line); }
  .days { display: grid; grid-template-columns: repeat(7, 2.1rem); font: .7rem var(--mono); }
  .days > * { display: grid; grid-template-rows: .7rem 1rem .7rem; place-items: center; height: 2.5rem; color: var(--faint); border-radius: .5rem; transition: background-color .3s ease, color .3s ease; }
  .days .wd { height: 1.4rem; grid-template-rows: 1fr; font-size: .6rem; }
  .days .on { color: var(--dim); }
  .days .now { background: var(--paper); color: var(--text); }
  .days div > .marks { grid-row: 1; align-self: end; display: flex; gap: 2px; font-size: .55rem; line-height: 1; }
  .days > * > span { grid-row: 2; }
  .days.me .hit { background: var(--c); color: var(--bg); }
  .days.me .now:not(.hit) { box-shadow: inset 0 0 0 1px var(--faint); background: none; }
  .days.edit button.on { color: var(--text); }
  .days.edit button.hit { color: var(--bg); }
  .days.edit button:disabled { cursor: default; }
  #period button { padding: 0 .35rem; color: var(--dim); }
  #period button:disabled { color: var(--ghost); cursor: default; }
  .years { display: grid; gap: .55rem; }
  .years > div { display: flex; align-items: center; gap: .6rem; }
  .years > div > b { width: .6rem; font: .6rem var(--mono); color: var(--c); }
  .rhythm { display: flex; gap: .35rem; font: .58rem var(--mono); color: var(--faint); }
  .rhythm > span { display: grid; justify-items: center; gap: .25rem; }
  .rhythm i { width: .9rem; height: .9rem; border-radius: 3px; background: var(--c); }
  .rhythm .top { color: var(--text); }
  .stats { min-height: 1rem; font: .68rem var(--mono); color: var(--dim); text-align: center; }
  .stats em { font-style: normal; color: var(--text); }

  .pin { position: relative; display: flex; gap: 1.05rem; padding: .8rem .6rem; cursor: text; }
  .pin input { position: absolute; inset: 0; width: 100%; height: 100%; opacity: 0; font-size: 16px; color: transparent; caret-color: transparent; border: 0; background: none; }
  .pin i { width: .8rem; height: .8rem; border: 1.5px solid var(--dim); border-radius: 50%; transition: background-color 120ms ease, border-color 120ms ease, transform 200ms var(--expo); }
  .pin i.is-on { border-color: var(--text); background: var(--text); transform: scale(1.08); }
  .pin:focus-within i.is-next { border-color: var(--text); }
  .pin.is-checking i { animation: breathe 600ms ease-in-out infinite alternate; }
  .pin.is-good i { border-color: var(--ok); background: var(--ok); }
  .pin.is-wrong { animation: nudge 320ms ease; }
  .pin.is-wrong i { border-color: var(--urgent); }
  .note { min-height: 1rem; margin-top: -1.3rem; color: var(--dim); font: .72rem var(--mono); }
  .note.is-error { color: var(--urgent); }
  @keyframes nudge { 20% { transform: translateX(-6px); } 60% { transform: translateX(6px); } }
  @keyframes breathe { to { opacity: .35; } }
  ::view-transition-old(root), ::view-transition-new(root) { animation-duration: .28s; }
  @media (prefers-reduced-motion: reduce) { *, *::before, ::view-transition-group(*) { animation: none !important; transition: none !important; } }
</style>
<div class="split" id="split" hidden></div>
<form method="post" action="/login" id="unlock" autocomplete="off">
  <button type="button" class="name" id="back" hidden aria-label="Switch user"></button>
  <fieldset class="who" aria-label="User">$users</fieldset>
  <section class="cal" id="cal" hidden>
    <header><span id="period"></span><nav aria-label="Calendar view">
      <button type="button" data-view="week" aria-label="Week">w</button>
      <button type="button" data-view="year" aria-label="Year">y</button>
      <span></span>
      <button type="button" data-view="me" aria-label="Only me">me</button>
      <span></span>
      <button type="button" data-view="edit" aria-label="Edit days">edit</button>
    </nav></header>
    <div id="grid"></div>
    <p class="stats" id="stats" aria-live="polite"></p>
  </section>
  <label class="pin" id="pin">
    <input id="password" name="password" type="text" inputmode="numeric" pattern="[0-9]*" autocomplete="off" autocorrect="off" spellcheck="false" aria-label="PIN" required>
    <span id="dots" aria-hidden="true" style="display:contents"></span>
  </label>
  <p class="note$note_class" id="note" role="alert">$note</p>
</form>
<script type="application/json" id="data">$data</script>
<script>
  document.documentElement.classList.add('js');
  const D = JSON.parse(document.getElementById('data').textContent);
  const PALETTE = ['#7ea4e0', '#e2ae58', '#68c39f', '#d984a8', '#a68ce0', '#e08b67'];
  const colorOf = (u) => PALETTE[Math.max(0, D.users.indexOf(u)) % PALETTE.length];
  const length = D.pin;
  const MONTHS = ['january', 'february', 'march', 'april', 'may', 'june', 'july', 'august', 'september', 'october', 'november', 'december'];
  const WD = ['monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'sunday'];
  const form = document.getElementById('unlock');
  const field = document.getElementById('pin');
  const input = document.getElementById('password');
  const note = document.getElementById('note');
  const split = document.getElementById('split');
  const back = document.getElementById('back');
  const cal = document.getElementById('cal');
  const grid = document.getElementById('grid');
  const stats = document.getElementById('stats');
  const sets = Object.fromEntries(D.users.map((u) => [u, new Set(D.days[u] || [])]));
  const dots = Array.from({ length }, () => document.createElement('i'));
  document.getElementById('dots').append(...dots);
  let user = null;
  let view = localStorage.getItem('relay-view') === 'year' ? 'year' : 'week';
  let me = localStorage.getItem('relay-me') === '1' || D.users.length === 1;
  let busy = false;
  let editing = false;
  let month = null;
  let saves = 0;

  const day = (s) => new Date(s + 'T00:00:00Z');
  const iso = (d) => d.toISOString().slice(0, 10);
  const add = (d, n) => new Date(d.getTime() + n * 864e5);
  const wd = (d) => (d.getUTCDay() + 6) % 7;
  const monday = (d) => add(d, -wd(d));
  const today = day(D.today);
  const went = (u, d) => sets[u].has(iso(d));
  const earliest = add(today, -372);
  function el(tag, cls, text) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text != null) node.textContent = text;
    return node;
  }
  function range(from, to) { const out = []; for (let d = from; d <= to; d = add(d, 1)) out.push(d); return out; }
  function count(u, from, to) { return range(from, to).filter((d) => d <= today && went(u, d)).length; }
  function ago(u) {
    const last = [...sets[u]].sort().pop();
    if (!last) return null;
    const n = Math.round((today - day(last)) / 864e5);
    return n === 0 ? 'today' : n === 1 ? 'yesterday' : n + 'd ago';
  }
  function weekday(u, from) {
    const tally = [0, 0, 0, 0, 0, 0, 0];
    for (const d of range(from, today)) if (went(u, d)) tally[wd(d)]++;
    return tally;
  }
  function streaks(u) {
    const weeks = [];
    for (let w = monday(add(today, -52 * 7)); w <= today; w = add(w, 7)) weeks.push(count(u, w, add(w, 6)) > 0);
    let best = 0, run = 0;
    for (const hit of weeks) { run = hit ? run + 1 : 0; best = Math.max(best, run); }
    let current = 0, i = weeks.length - 1;
    if (!weeks[i]) i--;
    while (i >= 0 && weeks[i]) { current++; i--; }
    return { current, best };
  }

  function line(parts) {
    stats.replaceChildren();
    parts.filter(Boolean).forEach((part, i) => {
      if (i) stats.append(' · ');
      if (typeof part === 'string') stats.append(part);
      else {
        const node = el(part.tag || 'em', part.cls, part.text);
        if (part.color) node.style.color = part.color;
        stats.append(node);
      }
    });
  }

  function heat(u, weeks, cls) {
    const box = el('div', 'heat ' + (cls || ''));
    box.style.setProperty('--c', colorOf(u));
    for (const d of range(add(monday(today), -(weeks - 1) * 7), add(monday(today), 6))) {
      const cell = el('i', d > today ? 'later' : went(u, d) ? 'on' : '');
      if (+d === +today) cell.classList.add('now');
      cell.title = iso(d);
      box.append(cell);
    }
    return box;
  }

  function days(list, lead) {
    const box = el('div', 'days' + (me ? ' me' : ''));
    if (me) box.style.setProperty('--c', colorOf(user));
    for (const w of 'mtwtfss') box.append(el('div', 'wd', w));
    for (let i = 0; i < lead; i++) box.append(el('div'));
    for (const d of list) {
      const who = D.users.filter((u) => went(u, d));
      const cell = el('div', d <= today ? 'on' : '');
      if (+d === +today) cell.classList.add('now');
      if (me && who.includes(user)) cell.classList.add('hit');
      cell.setAttribute('aria-label', MONTHS[d.getUTCMonth()] + ' ' + d.getUTCDate() + (who.length ? ', ' + who.join(', ') : ''));
      if (!me && who.length) {
        const marks = el('span', 'marks');
        for (const u of who) {
          const m = el('b', '', u[0]);
          m.style.color = colorOf(u);
          marks.append(m);
        }
        cell.append(marks);
      }
      cell.append(el('span', '', d.getUTCDate()));
      box.append(cell);
    }
    return box;
  }

  function editor() {
    const box = el('div', 'days me edit');
    box.style.setProperty('--c', colorOf(user));
    for (const w of 'mtwtfss') box.append(el('div', 'wd', w));
    for (let i = 0; i < wd(month); i++) box.append(el('div'));
    const last = add(new Date(Date.UTC(month.getUTCFullYear(), month.getUTCMonth() + 1, 1)), -1);
    for (const d of range(month, last)) {
      const cell = el('button', d <= today ? 'on' : '');
      cell.type = 'button';
      cell.disabled = d > today || d < earliest;
      if (+d === +today) cell.classList.add('now');
      if (went(user, d)) cell.classList.add('hit');
      cell.setAttribute('aria-pressed', went(user, d));
      cell.setAttribute('aria-label', MONTHS[d.getUTCMonth()] + ' ' + d.getUTCDate());
      cell.append(el('span', '', d.getUTCDate()));
      cell.addEventListener('click', () => toggleDay(user, iso(d)));
      box.append(cell);
    }
    return box;
  }

  async function toggleDay(u, key) {
    const going = !sets[u].has(key);
    going ? sets[u].add(key) : sets[u].delete(key);
    render();
    const id = ++saves;
    try {
      const response = await fetch('/days', {
        method: 'POST', headers: { Accept: 'application/json' },
        body: new URLSearchParams({ username: u, [going ? 'add' : 'remove']: key }),
      });
      if (!response.ok) throw response;
      const fresh = await response.json();
      if (id !== saves) return;
      D.days = fresh.days;
      for (const v of D.users) sets[v] = new Set(D.days[v] || []);
      say('saved');
    } catch {
      going ? sets[u].delete(key) : sets[u].add(key);
      say('couldn\\'t save ' + key, true);
    }
    buildSplit();
    if (user) render();
  }

  function step(months) {
    const b = el('button', '', months < 0 ? '‹' : '›');
    b.type = 'button';
    b.setAttribute('aria-label', months < 0 ? 'Previous month' : 'Next month');
    const target = new Date(Date.UTC(month.getUTCFullYear(), month.getUTCMonth() + months, 1));
    b.disabled = target > today || add(new Date(Date.UTC(target.getUTCFullYear(), target.getUTCMonth() + 1, 1)), -1) < earliest;
    b.addEventListener('click', () => { month = target; render(); });
    return b;
  }

  function render() {
    for (const b of cal.querySelectorAll('nav button')) {
      const edit = b.dataset.view === 'edit';
      b.hidden = editing && !edit;
      b.setAttribute('aria-pressed', b.dataset.view === view || (b.dataset.view === 'me' && me) || (edit && editing));
      if (edit) b.textContent = editing ? 'done' : 'edit';
    }
    for (const gap of cal.querySelectorAll('nav span')) gap.hidden = editing;
    const period = document.getElementById('period');
    if (editing) {
      period.replaceChildren(step(-1), MONTHS[month.getUTCMonth()] + ' ' + month.getUTCFullYear(), step(1));
      grid.replaceChildren(editor());
      line([{ text: count(user, month, add(new Date(Date.UTC(month.getUTCFullYear(), month.getUTCMonth() + 1, 1)), -1)) + ' this month' }]);
      return;
    }
    if (view === 'week') {
      const from = monday(today), to = add(from, 6);
      period.textContent = MONTHS[from.getUTCMonth()].slice(0, 3) + ' ' + from.getUTCDate() + ' – ' + to.getUTCDate();
      grid.replaceChildren(days(range(from, to), 0));
      const last = count(user, add(from, -7), add(from, -1));
      if (me) line([{ text: count(user, from, to) + ' of 7 days' }, 'last week ' + last, streaks(user).current + ' wk streak']);
      else line(D.users.map((u) => ({ tag: 'span', color: colorOf(u), text: u + ' ' + count(u, from, to) })));
    } else {
      const from = monday(add(today, -52 * 7));
      period.textContent = 'past year';
      if (me) {
        const tally = weekday(user, from), top = Math.max(...tally);
        const rhythm = el('div', 'rhythm');
        rhythm.style.setProperty('--c', colorOf(user));
        tally.forEach((n, i) => {
          const col = el('span', n && n === top ? 'top' : '');
          const sq = el('i');
          sq.style.opacity = top ? 0.12 + 0.88 * n / top : 0.12;
          col.append(sq, 'mtwtfss'[i]);
          col.title = WD[i] + ': ' + n;
          rhythm.append(col);
        });
        grid.replaceChildren(heat(user, 53, 'year'), rhythm);
        const n = count(user, from, today), s = streaks(user);
        const weeks = Math.max(1, Math.min(53, Math.ceil((today - day([...sets[user]].sort()[0] || D.today)) / 6048e5) + 1));
        line([{ text: n + ' sessions' }, (n / weeks).toFixed(1) + '/wk', top ? 'mostly ' + WD[tally.indexOf(top)].slice(0, 3) : null, 'best ' + s.best + ' wk']);
      } else {
        const box = el('div', 'years');
        for (const u of D.users) {
          const row = el('div');
          row.style.setProperty('--c', colorOf(u));
          row.append(el('b', '', u[0]), heat(u, 53, 'year'));
          box.append(row);
        }
        grid.replaceChildren(box);
        line(D.users.map((u) => ({ tag: 'span', color: colorOf(u), text: u + ' ' + count(u, from, today) })));
      }
    }
  }

  function paint() {
    const n = input.value.length;
    dots.forEach((dot, i) => { dot.classList.toggle('is-on', i < n); dot.classList.toggle('is-next', i === n); });
  }
  function say(text, error = false) { note.textContent = text; note.classList.toggle('is-error', error); }

  const viewport = window.visualViewport;
  function updateKeyboardLayout() {
    if (!viewport) return;
    const open = !form.hidden && document.activeElement === input &&
      Math.abs(viewport.scale - 1) < 0.01 &&
      document.documentElement.clientHeight - viewport.height > 100;
    form.classList.toggle('keyboard-open', open);
    if (open) {
      form.style.setProperty('--visible-top', viewport.offsetTop + 'px');
      form.style.setProperty('--visible-height', viewport.height + 'px');
    }
  }
  viewport?.addEventListener('resize', updateKeyboardLayout);
  viewport?.addEventListener('scroll', updateKeyboardLayout);
  input.addEventListener('focus', updateKeyboardLayout);
  input.addEventListener('blur', () => form.classList.remove('keyboard-open'));

  function swap(change) {
    if (document.startViewTransition && !matchMedia('(prefers-reduced-motion: reduce)').matches) document.startViewTransition(change);
    else change();
  }
  function show(next) {
    if (!next && D.users.length === 1) next = D.users[0];
    user = D.users.includes(next) ? next : null;
    split.hidden = !!user;
    form.hidden = !user;
    updateKeyboardLayout();
    if (!user) return;
    const radios = form.elements.username;
    if (radios) {
      if (radios.length != null) { for (const radio of radios) radio.checked = radio.value === user; }
      else radios.checked = radios.value === user;
    }
    back.textContent = user;
    back.style.setProperty('--c', colorOf(user));
    back.hidden = D.users.length === 1;
    cal.hidden = false;
    editing = false;
    input.value = '';
    paint();
    say('enter your PIN');
    render();
    input.focus({ preventScroll: true });
  }
  function route() { swap(() => show(location.hash.slice(1))); }

  function buildSplit() {
    split.replaceChildren();
    for (const u of D.users) {
      const half = el('button');
      half.type = 'button';
      half.style.setProperty('--c', colorOf(u));
      const summary = [ago(u) && 'last ' + ago(u)];
      half.append(el('span', 'name', u), heat(u, 26), el('span', 'sub', summary.filter(Boolean).join(' · ')));
      half.addEventListener('click', () => { location.hash = u; });
      if (split.children.length) split.append(el('hr'));
      split.append(half);
    }
  }
  buildSplit();
  back.addEventListener('click', () => { history.length > 1 && location.hash ? history.back() : (location.hash = ''); });
  for (const b of cal.querySelectorAll('nav button')) b.addEventListener('click', () => {
    if (b.dataset.view === 'edit') {
      editing = !editing;
      month = new Date(Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), 1));
      say(editing ? 'tap days to toggle' : 'enter your PIN');
      render();
      return;
    }
    if (b.dataset.view === 'me') me = !me; else view = b.dataset.view;
    localStorage.setItem('relay-view', view);
    localStorage.setItem('relay-me', me ? '1' : '');
    render();
    input.focus({ preventScroll: true });
  });

  async function unlock() {
    if (busy || !user) return;
    busy = true;
    field.classList.remove('is-wrong');
    field.classList.add('is-checking');
    try {
      const response = await fetch('/login', {
        method: 'POST', headers: { Accept: 'application/json' },
        body: new URLSearchParams({ username: user, password: input.value }),
      });
      field.classList.remove('is-checking');
      if (!response.ok) throw response;
      field.classList.add('is-good');
      sets[user].add(D.today);
      render();
      setTimeout(() => location.replace('/'), 420);
    } catch (error) {
      field.classList.remove('is-checking');
      field.classList.add('is-wrong');
      say(error.status === 429 ? 'locked for 15 min' : error.status === 403 ? 'wrong PIN' : 'can\\'t reach server', true);
      input.value = '';
      paint();
      input.focus({ preventScroll: true });
      busy = false;
    }
  }
  input.addEventListener('input', () => {
    input.value = input.value.replace(/\\D/g, '').slice(0, length);
    field.classList.remove('is-wrong');
    if (note.classList.contains('is-error')) say('enter your PIN');
    paint();
    if (input.value.length === length) unlock();
  });
  form.addEventListener('submit', (event) => { event.preventDefault(); if (input.value) unlock(); });
  addEventListener('keydown', (event) => {
    if (event.key !== 'Escape' || !user) return;
    if (editing) cal.querySelector('[data-view="edit"]').click(); else if (D.users.length > 1) back.click();
  });
  addEventListener('hashchange', route);
  addEventListener('pageshow', paint);
  show(location.hash.slice(1));
  if (note.classList.contains('is-error') && !user && split.firstChild) {
    split.firstChild.querySelector('.sub').append(' · ' + note.textContent);
  }
</script>
</html>""")


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def reply_json(self, status, value):
        body = json.dumps(value).encode()
        self.reply(status, body, (("Content-Type", "application/json"),))

    def do_GET(self):
        request = urlsplit(self.path)
        session = session_from_header(self.headers.get("Cookie"))
        if request.path == "/auth":
            self.reply(204 if session else 401)
            return
        if request.path == "/status":
            if not session:
                self.reply(401)
                return
            self.reply_json(200, emulator_status())
            return
        if request.path == "/login":
            note, note_class = "enter your PIN", ""
            if request.query == "error=1":
                note, note_class = "wrong PIN", " is-error"
            elif request.query == "error=locked":
                note, note_class = "locked for 15 min", " is-error"
            users = "".join(
                f'<input type="radio" name="username" id="u-{escape(u)}" value="{escape(u)}" required>'
                f'<label for="u-{escape(u)}">{escape(u)}</label>' for u in USERS
            )
            today = login_date(time.time())
            with STATE_LOCK:
                state = load_state()
            body = LOGIN_PAGE.substitute(
                title=escape(APP_TITLE),
                note=note,
                note_class=note_class,
                users=users,
                data=login_data(today, state),
                font_css=FONT_CSS,
            ).encode()
            self.reply(200, body, (("Content-Type", "text/html; charset=utf-8"),))
            return
        self.reply(404)

    def do_POST(self):
        path = urlsplit(self.path).path
        length = min(int(self.headers.get("Content-Length", "0")), 4096)
        data = parse_qs(self.rfile.read(length).decode())
        if path == "/login":
            username = data.get("username", [""])[0]
            password = data.get("password", [""])[0]
            valid, locked = authenticate(username, password)
            wants_json = "application/json" in self.headers.get("Accept", "")
            if not valid:
                if wants_json:
                    self.reply(429 if locked else 403)
                    return
                error = "locked" if locked else "1"
                self.reply(303, headers=(("Location", f"/login?error={error}"),))
                return
            timestamp = f"{int(time.time())}-{secrets.token_hex(8)}"
            value = f"{username}.{timestamp}.{sign(username, timestamp)}"
            cookie = f"{COOKIE}={value}; Path=/; HttpOnly; Secure; SameSite=Strict"
            mark_present(value, "login")
            if wants_json:
                self.reply(204, headers=(("Set-Cookie", cookie),))
                return
            self.reply(303, headers=(("Location", "/"), ("Set-Cookie", cookie)))
            return
        if path == "/days":
            # Edits come from the login page and need no PIN, only the page's own origin.
            username = data.get("username", [""])[0]
            if username not in USERS or self.headers.get("Origin") != ORIGIN:
                self.reply(403)
                return
            today = login_date(time.time())
            try:
                add = parse_days(data.get("add", [""])[0], today)
                remove = parse_days(data.get("remove", [""])[0], today)
            except ValueError:
                self.reply(400)
                return
            if not add and not remove or add & remove:
                self.reply(400)
                return
            with STATE_LOCK:
                state = load_state()
                edit_days(state, username, add, remove)
                save_state(state)
            body = login_data(today, state).encode()
            self.reply(200, body, (("Content-Type", "application/json"),))
            return
        session = session_from_header(self.headers.get("Cookie"))
        if not session:
            self.reply(401)
            return
        if self.headers.get("Origin") != ORIGIN:
            self.reply(403)
            return
        _, session_id = session
        if path == "/presence":
            client = data.get("client", [""])[0]
            if not 1 <= len(client) <= 64:
                self.reply(400)
                return
            if data.get("state", [""])[0] != "closed":
                mark_present(session_id, client)
            self.reply(204)
            return
        if path == "/restart":
            with SERVICES_LOCK:
                start_services()
                subprocess.run(["systemctl", "restart", "--no-block", "android-relay-emulator.service"], check=True)
            if "application/json" in self.headers.get("Accept", ""):
                self.reply_json(202, {"status": "restarting"})
            else:
                self.reply(303, headers=(("Location", "/?restarted=1"),))
            return
        if path == "/logout":
            revoke(session_id)
            drop_presence(session_id)
            # Shut Android down now unless another session is still watching.
            threading.Thread(target=stop_if_idle, daemon=True).start()
            cookie = f"{COOKIE}=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Strict"
            if "application/json" in self.headers.get("Accept", ""):
                self.reply(204, headers=(("Set-Cookie", cookie),))
            else:
                self.reply(303, headers=(("Location", "/login"), ("Set-Cookie", cookie)))
            return
        self.reply(404)


if __name__ == "__main__":
    FONT_CSS = load_font_css()
    REVOKED.update(
        (key, expiry) for key, expiry in load_state().get("revoked", {}).items()
        if expiry > time.time()
    )
    SERVICES_REQUESTED = subprocess.run(
        ["systemctl", "is-active", "--quiet", *SERVICES], check=False
    ).returncode == 0
    threading.Thread(target=reap_presence, daemon=True).start()
    ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler).serve_forever()
