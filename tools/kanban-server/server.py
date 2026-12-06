#!/usr/bin/env python3
"""Serve a PIN-gated single-user kanban board."""

import argparse
import datetime
import gzip
import hashlib
import hmac
import json
import math
import os
import re
import secrets
import shutil
import socket
import tempfile
import threading
import time
from collections import deque
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse


DATA_DIR = Path(os.environ.get("KANBAN_STORAGE", Path.home() / ".local/share/kanban"))
CALENDAR_DOMAIN = os.environ.get("KANBAN_DOMAIN", "kanban.local")
BOARD_PATH = DATA_DIR / "board.json"
BACKUP_DIR = DATA_DIR / "backups"
PIN_PATH = DATA_DIR / ".pin"
SECRET_PATH = DATA_DIR / ".secret"
ARCHIVE_PATH = DATA_DIR / "archive.jsonl"
PAGE_PATH = Path(__file__).with_name("index.html")
WORKER_PATH = Path(__file__).with_name("sw.js")
COOKIE_NAME = "kanban"
COOKIE_MAX_AGE = 400 * 24 * 60 * 60
MAX_BODY_BYTES = 1024 * 1024
BACKUPS_KEPT = 30
ARCHIVE_AFTER_DAYS = 120
UNLOCK_WINDOW_SECONDS = 15 * 60
UNLOCK_FAILURES_ALLOWED = 10
COLLECTIONS = {"column": "columns", "tag": "tags", "card": "cards"}
LIMITS = {"column": 24, "tag": 100, "card": 5000}
ID = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
COLOR = re.compile(r"^#[0-9a-f]{6}$")
REPEAT = re.compile(r"^(daily|weekdays|weekly|biweekly|monthly|yearly|[1-9][0-9]{0,2}[dwmy])$")
MANIFEST = json.dumps({
    "name": "Kanban",
    "short_name": "Kanban",
    "start_url": "/kanban/",
    "scope": "/kanban/",
    "display": "standalone",
    "background_color": "#000000",
    "theme_color": "#000000",
}).encode()
CONTENT_SECURITY_POLICY = (
    "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; "
    "img-src 'self' data:; font-src 'self'; connect-src 'self'; manifest-src 'self'; "
    "base-uri 'none'; form-action 'self'; frame-ancestors 'none'"
)
UNLOCK_FAILURES = deque()
UNLOCK_LOCK = threading.Lock()


def default_board():
    return {
        "rev": 0,
        "columns": [
            {"id": "todo", "name": "to do", "order": 1},
            {"id": "doing", "name": "doing", "order": 2},
            {"id": "done", "name": "done", "order": 3},
        ],
        "tags": [],
        "cards": [],
    }


def load_secret():
    try:
        return SECRET_PATH.read_bytes().strip()
    except FileNotFoundError:
        pass
    value = secrets.token_hex(32).encode()
    descriptor = os.open(SECRET_PATH, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as handle:
        handle.write(value)
    return value


def text(value, limit):
    return value.strip()[:limit] if isinstance(value, str) else ""


def number(value, fallback=0):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        return fallback
    return value


def date_or_none(value, field):
    if value is None:
        return None
    try:
        return datetime.date.fromisoformat(value).isoformat()
    except (TypeError, ValueError):
        raise ValueError(f"Malformed {field}.") from None


def checklist(value):
    items = []
    for entry in value if isinstance(value, list) else []:
        if isinstance(entry, dict) and isinstance(entry.get("id"), str) and ID.fullmatch(entry["id"]):
            items.append({"id": entry["id"], "text": text(entry.get("text"), 300), "done": entry.get("done") is True})
    return items[:100]


def clean(kind, item, state):
    if not isinstance(item, dict) or not isinstance(item.get("id"), str) or not ID.fullmatch(item["id"]):
        raise ValueError("Malformed item.")
    if kind == "column":
        limit = item.get("limit")
        return {
            "id": item["id"],
            "name": text(item.get("name"), 60) or "untitled",
            "order": number(item.get("order")),
            "done": item.get("done") is True,
            "limit": limit if isinstance(limit, int) and not isinstance(limit, bool) and 0 < limit < 100 else None,
        }
    if kind == "tag":
        color = item.get("color")
        if not isinstance(color, str) or not COLOR.fullmatch(color.lower()):
            raise ValueError("Malformed tag colour.")
        return {"id": item["id"], "name": text(item.get("name"), 40) or "tag", "color": color.lower()}

    columns = sorted(state["columns"], key=lambda column: column["order"])
    column_ids = {column["id"] for column in columns}
    tag_ids = {tag["id"] for tag in state["tags"]}
    column = item.get("col") if item.get("col") in column_ids else columns[0]["id"]
    tags = item.get("tags") if isinstance(item.get("tags"), list) else []
    due = date_or_none(item.get("due"), "deadline")
    start = date_or_none(item.get("start"), "snooze date")
    repeat = item.get("repeat")
    if repeat is not None and (not isinstance(repeat, str) or not REPEAT.fullmatch(repeat)):
        raise ValueError("Malformed repeat.")
    priority = item.get("prio")
    if priority is not None and (isinstance(priority, bool) or priority not in (0, 1, 2, 3)):
        raise ValueError("Malformed priority.")
    now = int(time.time() * 1000)
    return {
        "id": item["id"],
        "col": column,
        "order": number(item.get("order")),
        "title": text(item.get("title"), 500),
        "notes": item["notes"][:20000] if isinstance(item.get("notes"), str) else "",
        "tags": list(dict.fromkeys(tag for tag in tags if tag in tag_ids))[:20],
        "due": due,
        "start": start,
        "repeat": repeat,
        "prio": priority,
        "star": item.get("star") is True,
        "checklist": checklist(item.get("checklist")),
        "from": item.get("from") if item.get("from") in column_ids else None,
        "doneAt": number(item.get("doneAt"), None),
        "created": number(item.get("created"), now),
        "updated": now,
    }


def apply_op(state, op):
    if not isinstance(op, dict) or op.get("kind") not in COLLECTIONS:
        raise ValueError("Malformed change.")
    kind = op["kind"]
    key = COLLECTIONS[kind]
    if op.get("op") == "put":
        item = clean(kind, op.get("item"), state)
        for index, existing in enumerate(state[key]):
            if existing["id"] == item["id"]:
                if kind == "card":
                    item["created"] = existing.get("created", item["created"])
                state[key][index] = item
                return
        if len(state[key]) >= LIMITS[kind]:
            raise ValueError(f"The board already has {LIMITS[kind]} {key}.")
        state[key].append(item)
    elif op.get("op") == "del":
        target = op.get("id")
        if not any(existing["id"] == target for existing in state[key]):
            return
        if kind == "column":
            if len(state["columns"]) == 1:
                raise ValueError("The board needs at least one column.")
            state["cards"] = [card for card in state["cards"] if card["col"] != target]
        elif kind == "tag":
            for card in state["cards"]:
                card["tags"] = [tag for tag in card["tags"] if tag != target]
        state[key] = [existing for existing in state[key] if existing["id"] != target]
    else:
        raise ValueError("Malformed change.")


def ics_text(value):
    return value.replace("\\", "\\\\").replace(";", "\\;").replace(",", "\\,").replace("\r", "").replace("\n", "\\n")


def ics_fold(line):
    encoded = line.encode("utf-8")
    parts = []
    while len(encoded) > 73:
        cut = 73
        while (encoded[cut] & 0xC0) == 0x80:
            cut -= 1
        parts.append(encoded[:cut].decode("utf-8"))
        encoded = encoded[cut:]
    parts.append(encoded.decode("utf-8"))
    return "\r\n ".join(parts)


def calendar(state):
    done = {column["id"] for column in state["columns"] if column.get("done")}
    if not done and len(state["columns"]) > 1:
        done = {max(state["columns"], key=lambda column: column["order"])["id"]}
    tags = {tag["id"]: tag["name"] for tag in state["tags"]}
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//kanban//board//EN", "CALSCALE:GREGORIAN",
             "X-WR-CALNAME:Kanban", "REFRESH-INTERVAL;VALUE=DURATION:PT1H", "X-PUBLISHED-TTL:PT1H"]
    for card in state["cards"]:
        if not card.get("due") or card["col"] in done:
            continue
        day = datetime.date.fromisoformat(card["due"])
        prefix = f"P{card['prio']} · " if card.get("prio") is not None else ""
        details = [", ".join("#" + tags[tag] for tag in card.get("tags", []) if tag in tags), card.get("notes", "")]
        lines += [
            "BEGIN:VEVENT",
            f"UID:{card['id']}@{CALENDAR_DOMAIN}",
            f"DTSTAMP:{stamp}",
            f"DTSTART;VALUE=DATE:{day.strftime('%Y%m%d')}",
            f"DTEND;VALUE=DATE:{(day + datetime.timedelta(days=1)).strftime('%Y%m%d')}",
            f"SUMMARY:{ics_text(prefix + (card.get('title') or 'untitled'))}",
            f"DESCRIPTION:{ics_text(chr(10).join(part for part in details if part))}",
            "TRANSP:TRANSPARENT",
            "BEGIN:VALARM", "ACTION:DISPLAY", "TRIGGER:PT9H", f"DESCRIPTION:{ics_text(card.get('title') or 'Kanban')}", "END:VALARM",
            "END:VEVENT",
        ]
    lines.append("END:VCALENDAR")
    return ("\r\n".join(ics_fold(line) for line in lines) + "\r\n").encode("utf-8")


def done_column(state):
    flagged = [column["id"] for column in state["columns"] if column.get("done")]
    if flagged:
        return flagged[0]
    columns = sorted(state["columns"], key=lambda column: column["order"])
    return columns[-1]["id"] if len(columns) > 1 else None


class Board:
    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.swept_on = None
        try:
            self.state = json.loads(path.read_text())
        except FileNotFoundError:
            self.state = default_board()
        archived = self.sweep(self.state)
        if archived:
            self.state["rev"] += 1
            self.archive(archived)
            self.save(self.encode(self.state))
        self.encoded = self.encode(self.state)

    def sweep(self, state):
        """Move cards finished long ago out of the live board, at most once a day."""
        today = datetime.date.today()
        if self.swept_on == today:
            return []
        self.swept_on = today
        done = done_column(state)
        if not done:
            return []
        cutoff = (time.time() - ARCHIVE_AFTER_DAYS * 86400) * 1000
        old = [card for card in state["cards"] if card["col"] == done and (card.get("doneAt") or card.get("updated") or 0) < cutoff]
        if old:
            stale = {card["id"] for card in old}
            state["cards"] = [card for card in state["cards"] if card["id"] not in stale]
        return old

    @staticmethod
    def archive(cards):
        with ARCHIVE_PATH.open("a", encoding="utf-8") as handle:
            for card in cards:
                handle.write(json.dumps(card, ensure_ascii=False) + "\n")
        os.chmod(ARCHIVE_PATH, 0o600)

    @staticmethod
    def archived():
        try:
            lines = ARCHIVE_PATH.read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            return []
        return [json.loads(line) for line in lines if line.strip()]

    @staticmethod
    def encode(state):
        return json.dumps(state, ensure_ascii=False, separators=(",", ":")).encode("utf-8")

    def apply(self, base, ops):
        with self.lock:
            previous = self.state["rev"]
            state = json.loads(self.encoded)
            rejected = []
            for op in ops:
                try:
                    apply_op(state, op)
                except ValueError as error:
                    rejected.append(str(error))
            if len(rejected) == len(ops):
                return {"rev": previous, "stale": base != previous, "rejected": rejected}
            archived = self.sweep(state)
            state["rev"] = previous + 1
            encoded = self.encode(state)
            if archived:
                self.archive(archived)
            self.save(encoded)
            self.state, self.encoded = state, encoded
            return {"rev": state["rev"], "stale": base != previous, "rejected": rejected}

    def save(self, encoded):
        BACKUP_DIR.mkdir(mode=0o700, exist_ok=True)
        backup = BACKUP_DIR / f"board-{datetime.date.today().isoformat()}.json"
        if self.path.exists() and not backup.exists():
            shutil.copy2(self.path, backup)
            for stale in sorted(BACKUP_DIR.glob("board-*.json"))[:-BACKUPS_KEPT]:
                stale.unlink(missing_ok=True)
        with tempfile.NamedTemporaryFile("wb", dir=self.path.parent, prefix=".board-", delete=False) as handle:
            handle.write(encoded)
            handle.flush()
            os.fsync(handle.fileno())
            temporary = handle.name
        os.chmod(temporary, 0o600)
        os.replace(temporary, self.path)


class KanbanServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64


class IPv6KanbanServer(KanbanServer):
    address_family = socket.AF_INET6


class KanbanHandler(BaseHTTPRequestHandler):
    server_version = "kanban"
    board = None
    secret = b""
    secure_cookie = True

    def route(self):
        path = urlparse(self.path).path
        if path == "/kanban" or path.startswith("/kanban/"):
            path = path.removeprefix("/kanban")
        return path.rstrip("/") or "/"

    def do_GET(self):
        path = self.route()
        if path in ("/", "/index.html"):
            self.serve_page()
        elif path.startswith("/calendar/") and path.endswith(".ics"):
            token = path.removeprefix("/calendar/").removesuffix(".ics")
            if not hmac.compare_digest(token.encode(), self.calendar_token().encode()):
                self.send_json(HTTPStatus.NOT_FOUND, {"error": "Not found."})
                return
            self.send_bytes(HTTPStatus.OK, calendar(self.board.state), "text/calendar; charset=utf-8", cache="no-cache")
        elif path == "/api/calendar":
            if not self.authorized():
                self.send_json(HTTPStatus.UNAUTHORIZED, {"error": "Locked."})
                return
            self.send_json(HTTPStatus.OK, {"path": f"/kanban/calendar/{self.calendar_token()}.ics"})
        elif path == "/sw.js":
            try:
                script = WORKER_PATH.read_bytes()
            except OSError:
                self.send_json(HTTPStatus.NOT_FOUND, {"error": "Not found."})
                return
            self.send_bytes(HTTPStatus.OK, script, "text/javascript; charset=utf-8", cache="no-cache",
                            extra={"Service-Worker-Allowed": "/kanban/"})
        elif path == "/api/export":
            if not self.authorized():
                self.send_json(HTTPStatus.UNAUTHORIZED, {"error": "Locked."})
                return
            today = datetime.date.today().isoformat()
            body = json.dumps({"exported": today, "board": self.board.state, "archived": self.board.archived()},
                              ensure_ascii=False, indent=1).encode("utf-8")
            self.send_bytes(HTTPStatus.OK, body, "application/json",
                            extra={"Content-Disposition": f'attachment; filename="kanban-{today}.json"'})
        elif path == "/manifest.webmanifest":
            self.send_bytes(HTTPStatus.OK, MANIFEST, "application/manifest+json", cache="public, max-age=86400")
        elif path == "/api/board":
            if not self.authorized():
                self.send_json(HTTPStatus.UNAUTHORIZED, {"error": "Locked."})
                return
            known = parse_qs(urlparse(self.path).query).get("rev", [""])[0]
            if known == str(self.board.state["rev"]):
                self.send_response(HTTPStatus.NO_CONTENT)
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                return
            self.send_bytes(HTTPStatus.OK, self.board.encoded, "application/json")
        else:
            self.send_json(HTTPStatus.NOT_FOUND, {"error": "Not found."})

    def do_POST(self):
        path = self.route()
        if not self.headers.get("Content-Type", "").startswith("application/json"):
            self.send_json(HTTPStatus.UNSUPPORTED_MEDIA_TYPE, {"error": "Expected JSON."})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            length = -1
        if not 0 <= length <= MAX_BODY_BYTES:
            self.close_connection = True
            self.send_json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "Request too large."})
            return
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except (UnicodeDecodeError, json.JSONDecodeError):
            body = None
        if not isinstance(body, dict):
            self.send_json(HTTPStatus.BAD_REQUEST, {"error": "Malformed request."})
            return

        if path == "/api/unlock":
            self.unlock(body.get("pin"))
        elif path == "/api/lock":
            self.send_json(HTTPStatus.OK, {"ok": True}, cookie=self.cookie("", 0))
        elif path == "/api/ops":
            if not self.authorized():
                self.send_json(HTTPStatus.UNAUTHORIZED, {"error": "Locked."})
                return
            ops = body.get("ops")
            if not isinstance(ops, list) or len(ops) > 500:
                self.send_json(HTTPStatus.BAD_REQUEST, {"error": "Malformed request."})
                return
            try:
                result = self.board.apply(body.get("base"), ops)
            except OSError:
                self.send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": "The server could not save the board."})
                return
            self.send_json(HTTPStatus.OK, result)
        else:
            self.send_json(HTTPStatus.NOT_FOUND, {"error": "Not found."})

    def unlock(self, pin):
        now = time.monotonic()
        with UNLOCK_LOCK:
            while UNLOCK_FAILURES and now - UNLOCK_FAILURES[0] > UNLOCK_WINDOW_SECONDS:
                UNLOCK_FAILURES.popleft()
            if len(UNLOCK_FAILURES) >= UNLOCK_FAILURES_ALLOWED:
                minutes = math.ceil((UNLOCK_WINDOW_SECONDS - (now - UNLOCK_FAILURES[0])) / 60)
                self.send_json(HTTPStatus.TOO_MANY_REQUESTS, {"error": f"Too many attempts. Try again in {minutes} min."})
                return
        try:
            expected = PIN_PATH.read_text().strip()
        except OSError:
            expected = ""
        if not expected:
            self.send_json(HTTPStatus.SERVICE_UNAVAILABLE, {"error": "No PIN is configured on the server."})
            return
        if isinstance(pin, str) and hmac.compare_digest(pin.encode(), expected.encode()):
            # The board rides along so the page can open without a second round trip.
            body = b'{"ok":true,"board":' + self.board.encoded + b"}"
            self.send_bytes(HTTPStatus.OK, body, "application/json",
                            extra={"Set-Cookie": self.cookie(self.session_token(), COOKIE_MAX_AGE)})
            return
        with UNLOCK_LOCK:
            UNLOCK_FAILURES.append(now)
        time.sleep(0.4)
        self.send_json(HTTPStatus.FORBIDDEN, {"error": "Incorrect PIN."})

    def session_token(self):
        return hmac.new(self.secret, b"kanban-session-v1", hashlib.sha256).hexdigest()

    def calendar_token(self):
        return hmac.new(self.secret, b"kanban-calendar-v1", hashlib.sha256).hexdigest()[:32]

    def cookie(self, value, max_age):
        secure = "; Secure" if self.secure_cookie else ""
        return f"{COOKIE_NAME}={value}; Path=/kanban; Max-Age={max_age}; HttpOnly; SameSite=Strict{secure}"

    def authorized(self):
        for part in self.headers.get("Cookie", "").split(";"):
            name, _, value = part.strip().partition("=")
            if name == COOKIE_NAME and hmac.compare_digest(value.encode(), self.session_token().encode()):
                return True
        return False

    def serve_page(self):
        try:
            page = PAGE_PATH.read_bytes()
        except OSError:
            self.send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": "The page is missing."})
            return
        try:
            pin_length = len(PIN_PATH.read_text().strip())
        except OSError:
            pin_length = 4
        # Only the length is shared, so the page can unlock as soon as the last digit is typed.
        page = page.replace(b"__PIN_LENGTH__", str(pin_length or 4).encode())
        etag = f'W/"{hashlib.sha256(page).hexdigest()[:20]}"'
        if self.headers.get("If-None-Match") == etag:
            self.send_response(HTTPStatus.NOT_MODIFIED)
            self.send_header("ETag", etag)
            self.end_headers()
            return
        self.send_bytes(HTTPStatus.OK, page, "text/html; charset=utf-8", cache="no-cache", extra={
            "ETag": etag,
            "Content-Security-Policy": CONTENT_SECURITY_POLICY,
            "Referrer-Policy": "no-referrer",
            "X-Robots-Tag": "noindex",
        })

    def send_json(self, status, payload, cookie=None):
        extra = {"Set-Cookie": cookie} if cookie else None
        self.send_bytes(status, json.dumps(payload).encode("utf-8"), "application/json", extra=extra)

    def send_bytes(self, status, body, content_type, cache="no-store", extra=None):
        headers = {"Content-Type": content_type, "Cache-Control": cache, "X-Content-Type-Options": "nosniff"}
        if len(body) > 1024 and "gzip" in self.headers.get("Accept-Encoding", ""):
            body = gzip.compress(body, 6)
            headers["Content-Encoding"] = "gzip"
            headers["Vary"] = "Accept-Encoding"
        headers.update(extra or {})
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        try:
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            return

    def log_message(self, format, *args):
        print("%s - %s" % (self.address_string(), format % args), flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=6086)
    parser.add_argument("--insecure-cookie", action="store_true", help="omit Secure on the session cookie (local http testing)")
    args = parser.parse_args()
    DATA_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    KanbanHandler.board = Board(BOARD_PATH)
    KanbanHandler.secret = load_secret()
    KanbanHandler.secure_cookie = not args.insecure_cookie
    server_class = IPv6KanbanServer if ":" in args.bind else KanbanServer
    server_class((args.bind, args.port), KanbanHandler).serve_forever()


if __name__ == "__main__":
    main()
