#!/usr/bin/env python3
"""Resume local Codex, Claude and Antigravity (agy) sessions after their short usage windows reset.

Every POLL_SECONDS the daemon scans recently modified transcripts for usage-limit
events, merges them into a state file, and handles each entry independently:

    pending -> fired | cancelled | superseded | expired | failed | blocked | skipped

Invariants that keep it from wedging or running away:
  * One entry's error (missing transcript, failing CLI, bad cwd) never stops the
    others; failures retry with backoff and give up after MAX_ATTEMPTS.
  * Nothing stays pending forever: entries expire MAX_LATE after their reset, or
    as soon as their transcript disappears (archived/compressed).
  * State is written under a lock after every change, so a crash can't re-fire.
  * Per session: at most one live entry (the newest), at least MIN_REFIRE_GAP
    between fires, and at most MAX_CHAIN resumes without a human message.
  * Codex sub-agent threads are never targeted (the parent resumes them).
  * Reset times come from the limit message itself, in the timezone it names
    (Claude) or the machine's local zone (Codex), never a hard-coded one. agy
    messages may carry no time, so agy falls back to the quota windows its
    status line exports.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import contextmanager
from dataclasses import asdict, dataclass, fields
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo


HOME = Path.home()
STATE_PATH = Path(os.environ.get("AGENT_AUTORESUME_STATE", HOME / ".local/state/agent-autoresume.json"))
CODEX_ROOT = Path(os.environ.get("AGENT_AUTORESUME_CODEX_ROOT", HOME / ".codex/sessions"))
CLAUDE_ROOT = Path(os.environ.get("AGENT_AUTORESUME_CLAUDE_ROOT", HOME / ".claude/projects"))
CODEX_BIN = os.environ.get("AGENT_AUTORESUME_CODEX_BIN") or shutil.which("codex") or str(HOME / ".local/bin/codex")
CLAUDE_BIN = os.environ.get("AGENT_AUTORESUME_CLAUDE_BIN") or shutil.which("claude") or "claude"
AGY_ROOT = Path(os.environ.get("AGENT_AUTORESUME_AGY_ROOT", HOME / ".gemini/antigravity-cli"))
AGY_BIN = os.environ.get("AGENT_AUTORESUME_AGY_BIN") or shutil.which("agy") or "agy"
AGY_USAGE = Path(os.environ.get("AGENT_AUTORESUME_AGY_USAGE", HOME / ".topnotchers/usage/antigravity.json"))
RUN_LOG_DIR = Path(os.environ.get("AGENT_AUTORESUME_RUN_LOGS", HOME / "Library/Logs/agent-autoresume"))
CONTINUE = "Continue the unfinished work from before the usage limit."

POLL_SECONDS = 30
MAX_WAIT = timedelta(hours=12)        # longer resets (weekly limits) are not auto-resumed
MAX_LATE = timedelta(hours=12)        # still fire this long after the reset (e.g. after sleep)
SCAN_WINDOW = MAX_WAIT + MAX_LATE     # only transcripts modified this recently are parsed
FALLBACK_WAIT = timedelta(hours=5)    # reset time unknown: assume one 5-hour window
SAFETY_MARGIN = timedelta(seconds=60) # limit messages are minute-rounded
MIN_REFIRE_GAP = timedelta(minutes=15)
MAX_CHAIN = 3                         # auto-resumes in a row without a human message
MAX_ATTEMPTS = 5
RETENTION = timedelta(days=30)
TERMINAL = {"fired", "cancelled", "superseded", "expired", "failed", "blocked", "skipped"}
PERMANENT_ERRORS = ("sub-agent", "subagent", "not found", "no such thread", "unknown thread")
INJECTED_PREFIXES = ("<", "# AGENTS.md", "Caveat:")


@dataclass(frozen=True)
class Resume:
    provider: str
    session_id: str
    cwd: str
    due_at: float
    source: str
    offset: int
    model: str | None = None
    event_at: float = 0.0
    human_offset: int = -1
    permission_mode: str | None = None

    @property
    def key(self) -> str:
        return f"{self.provider}:{self.session_id}:{self.offset}"

    @property
    def session(self) -> str:
        return f"{self.provider}:{self.session_id}"


RESUME_FIELDS = {f.name for f in fields(Resume)}


def log(message: str) -> None:
    print(f"{datetime.now().strftime('%Y-%m-%d %H:%M:%S')} agent-autoresume: {message}", flush=True)


def stamp(ts: float) -> str:
    return datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M:%S")


# ---------------------------------------------------------------- parsing

def read_json_lines(path: Path):
    with path.open("r", encoding="utf-8", errors="replace") as handle:
        for offset, raw in enumerate(handle):
            try:
                record = json.loads(raw)
            except json.JSONDecodeError:
                continue
            if isinstance(record, dict):
                yield offset, record


def parse_timestamp(value) -> float | None:
    if isinstance(value, (int, float)):
        return float(value) / (1000 if value > 1e11 else 1)
    if not isinstance(value, str) or not value:
        return None
    text = value.strip().replace("Z", "+00:00")
    text = re.sub(r"(\.\d{6})\d+", r"\1", text)
    text = re.sub(r"\.(\d{1,5})(?=[+-]|$)", lambda m: "." + m.group(1).ljust(6, "0"), text)
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.timestamp()


def local_zone():
    return datetime.now().astimezone().tzinfo


def zone_named(name: str | None):
    if name:
        try:
            return ZoneInfo(name.strip())
        except Exception:
            pass
    return local_zone()


MONTHS = {m: i for i, m in enumerate(
    ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"], 1)}


def wall_clock_due(event_at: float, hour: int, minute: int, zone,
                   month: int | None = None, day: int | None = None, year: int | None = None) -> float:
    """Turn a wall-clock reset ("9:12 PM", optionally with a date) into an epoch.

    Without a date, the reset is the first occurrence not more than an hour before
    the event (a message can be generated a few seconds after its own reset time).
    """
    base = datetime.fromtimestamp(event_at, zone)
    if month and day:
        candidate = base.replace(year=year or base.year, month=month, day=day,
                                 hour=hour, minute=minute, second=0, microsecond=0)
        if year is None and candidate < base - timedelta(days=1):
            candidate = candidate.replace(year=candidate.year + 1)
    else:
        candidate = base.replace(hour=hour, minute=minute, second=0, microsecond=0)
        if candidate < base - timedelta(hours=1):
            candidate += timedelta(days=1)
    due = candidate + SAFETY_MARGIN
    return max(due.timestamp(), event_at + SAFETY_MARGIN.total_seconds())


def to_24h(hour: str, ampm: str) -> int:
    return int(hour) % 12 + (12 if ampm.lower() == "pm" else 0)


CLAUDE_RESET = re.compile(
    r"resets\s+(?:at\s+)?"
    r"(?:(?P<mon>[A-Za-z]{3})[a-z]*\.?\s+(?P<day>\d{1,2})(?:st|nd|rd|th)?,?\s+(?:at\s+)?)?"
    r"(?P<h>\d{1,2})(?::(?P<m>\d{2}))?\s*(?P<ap>[ap]m)"
    r"(?:\s*\((?P<tz>[A-Za-z_]+(?:/[A-Za-z0-9_+\-]+)*)\))?",
    re.I,
)
CODEX_RESET = re.compile(
    r"try again at\s+"
    r"(?:(?P<mon>[A-Za-z]{3})[a-z]*\.?\s+(?P<day>\d{1,2})(?:st|nd|rd|th)?,?\s+(?:(?P<year>\d{4})\s+)?)?"
    r"(?P<h>\d{1,2}):(?P<m>\d{2})\s*(?P<ap>[AP]M)",
    re.I,
)


def due_from_match(match, event_at: float, zone) -> float | None:
    if not match:
        return None
    month = MONTHS.get((match.group("mon") or "").lower()[:3])
    if match.group("mon") and not month:
        return None
    year = match.groupdict().get("year")
    try:
        return wall_clock_due(event_at, to_24h(match.group("h"), match.group("ap")), int(match.group("m") or 0),
                              zone, month, int(match.group("day")) if month else None, int(year) if year else None)
    except ValueError:
        return None


def claude_due_at(text: str, event_at: float) -> float | None:
    match = CLAUDE_RESET.search(text)
    return due_from_match(match, event_at, zone_named(match.group("tz")) if match else None)


def window_due(windows: list[tuple[float, float | None]], event_at: float) -> float | None:
    """Reset of the exhausted window, else of the first (short) one.

    `windows` holds (used percent, reset epoch) pairs, short window first.
    """
    exhausted = [float(r) for used, r in windows if r and (used or 0) >= 100]
    first = [float(windows[0][1])] if windows and windows[0][1] else []
    for options in (exhausted, first):
        if options and max(options) > event_at:
            return max(options) + 5
    return None


def codex_due_at(message: str, limits: dict | None, event_at: float) -> float | None:
    due = due_from_match(CODEX_RESET.search(message or ""), event_at, local_zone())
    if due:
        return due
    limits = limits or {}
    windows = [w for w in (limits.get("primary"), limits.get("secondary")) if isinstance(w, dict)]
    return window_due([(w.get("used_percent"), w.get("resets_at")) for w in windows], event_at)


# agy's own quota test (from its binary), minus the bare word "quota", which
# would also match tool errors such as "disk quota exceeded".
AGY_QUOTA = re.compile(r"RESOURCE_EXHAUSTED|\b429\b|exhausted your (?:capacity|quota)|out of quota|rate.?limit", re.I)
AGY_RESET_AFTER = re.compile(r"resets? (?:after|in) (?:(?P<h>\d+)h)?\s*(?:(?P<m>\d+)m)?\s*(?:(?P<s>\d+)s)?", re.I)


def agy_due_at(text: str, event_at: float) -> float | None:
    match = AGY_RESET_AFTER.search(text)
    if match and any(match.group(g) for g in "hms"):
        wait = timedelta(hours=int(match.group("h") or 0), minutes=int(match.group("m") or 0),
                         seconds=int(match.group("s") or 0))
        return event_at + (wait + SAFETY_MARGIN).total_seconds()
    try:  # written by agy-statusline.sh on each status-line refresh
        usage = json.loads(AGY_USAGE.read_text())
    except (OSError, json.JSONDecodeError):
        return None
    windows = [w for w in (usage.get("five_hour"), usage.get("seven_day")) if isinstance(w, dict)]
    return window_due([(w.get("used_percentage"), w.get("resets_at")) for w in windows], event_at)


def message_text(content) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict) and isinstance(p.get("text"), str))
    return ""


def is_human_text(text: str) -> bool:
    text = text.strip()
    if not text or text == CONTINUE:
        return False
    if text.startswith("<command-name>"):  # a slash command typed by the user
        return True
    return not text.startswith(INJECTED_PREFIXES)


def codex_is_human(record: dict) -> bool:
    payload = record.get("payload") or {}
    if record.get("type") == "response_item" and payload.get("type") == "message" and payload.get("role") == "user":
        return is_human_text(message_text(payload.get("content")))
    if record.get("type") == "event_msg" and payload.get("type") == "user_message":
        return is_human_text(message_text(payload.get("message")))
    return False


def claude_is_human(record: dict) -> bool:
    if record.get("type") != "user" or record.get("isMeta") or record.get("isSidechain") \
            or record.get("isCompactSummary") or record.get("toolUseResult") is not None:
        return False
    content = (record.get("message") or {}).get("content")
    if isinstance(content, list) and any(isinstance(p, dict) and p.get("type") == "tool_result" for p in content):
        return False
    return is_human_text(message_text(content))


AGY_REQUEST = re.compile(r"<USER_REQUEST>\s*(.*?)\s*</USER_REQUEST>", re.S)


def agy_is_human(record: dict) -> bool:
    if record.get("source") != "USER_EXPLICIT" or record.get("type") != "USER_INPUT":
        return False
    content = record.get("content") or ""
    match = AGY_REQUEST.search(content)  # agy wraps typed text in <USER_REQUEST> tags
    return is_human_text(match.group(1) if match else content)


def is_codex_subagent(meta: dict) -> bool:
    source = meta.get("source")
    return bool(meta.get("parent_thread_id")) or (isinstance(source, dict) and "subagent" in source)


def codex_candidates(path: Path) -> list[Resume]:
    found: list[Resume] = []
    session_id: str | None = None
    cwd, model, limits, human = str(HOME), None, None, -1
    for offset, record in read_json_lines(path):
        rtype, payload = record.get("type"), record.get("payload")
        if not isinstance(payload, dict):
            continue
        if rtype == "session_meta":
            if is_codex_subagent(payload):
                return []
            session_id = payload.get("id") or payload.get("session_id") or session_id
            if isinstance(payload.get("cwd"), str):
                cwd = payload["cwd"]
        if rtype == "turn_context" and isinstance(payload.get("cwd"), str):
            cwd = payload["cwd"].removeprefix("file://")
        if rtype == "response_item":
            metadata = payload.get("internal_chat_message_metadata_passthrough") or {}
            candidate_cwd = metadata.get("cwd") or payload.get("cwd")
            if isinstance(candidate_cwd, str):
                cwd = candidate_cwd.removeprefix("file://")
        candidate_model = payload.get("model")
        if not isinstance(candidate_model, str):
            candidate_model = (payload.get("thread_settings") or {}).get("model")
        if isinstance(candidate_model, str):
            model = candidate_model
        if codex_is_human(record):
            human = offset
        if rtype == "event_msg" and payload.get("type") == "token_count" and payload.get("rate_limits"):
            limits = payload["rate_limits"]
        if rtype != "event_msg" or payload.get("type") != "task_complete":
            continue
        error = payload.get("error") or {}
        if error.get("codex_error_info") != "usage_limit_exceeded":
            continue
        event_at = parse_timestamp(record.get("timestamp")) or path.stat().st_mtime
        due_at = codex_due_at(error.get("message", ""), limits, event_at) or event_at + FALLBACK_WAIT.total_seconds()
        sid = session_id or codex_session_id(path, record)
        if sid:
            found.append(Resume("codex", sid, cwd, due_at, str(path), offset, model, event_at, human))
    return found


def codex_session_id(path: Path, record: dict) -> str | None:
    payload = record.get("payload") or {}
    for value in (payload.get("thread_id"), payload.get("threadId")):
        if isinstance(value, str):
            return value
    match = re.search(r"([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})", path.name)
    return match.group(1) if match else None


def claude_candidates(path: Path) -> list[Resume]:
    found: list[Resume] = []
    model, human, permission = None, -1, None
    for offset, record in read_json_lines(path):
        candidate_model = (record.get("message") or {}).get("model")
        if isinstance(candidate_model, str) and candidate_model != "<synthetic>":
            model = candidate_model
        if claude_is_human(record):
            human = offset
            permission = record.get("permissionMode") or permission
        if record.get("error") != "rate_limit" or record.get("isSidechain"):
            continue
        event_at = parse_timestamp(record.get("timestamp")) or path.stat().st_mtime
        due_at = claude_due_at(message_text((record.get("message") or {}).get("content")), event_at)
        session_id = record.get("sessionId") or record.get("session_id")
        cwd = record.get("cwd")
        if due_at and isinstance(session_id, str) and isinstance(cwd, str):
            found.append(Resume("claude", session_id, cwd, due_at, str(path), offset, model, event_at, human, permission))
    return found


def agy_conversation(session_id: str) -> tuple[str, bool]:
    """(workspace dir, is sub-agent) for an agy conversation, from its summary index."""
    try:
        with sqlite3.connect(f"file:{AGY_ROOT / 'conversation_summaries.db'}?mode=ro", uri=True) as db:
            row = db.execute("select workspace_uris, parent_conversation_id from conversation_summaries "
                             "where conversation_id = ?", (session_id,)).fetchone()
    except sqlite3.Error:
        row = None
    if not row:
        return str(HOME), False
    try:
        uris = json.loads(row[0] or "[]")
    except json.JSONDecodeError:
        uris = []
    cwd = uris[0].removeprefix("file://") if uris and isinstance(uris[0], str) else str(HOME)
    return cwd, bool(row[1])


def agy_candidates(path: Path) -> list[Resume]:
    # path is brain/<conversation id>/.system_generated/logs/transcript.jsonl
    session_id = path.parents[2].name
    found: list[Resume] = []
    human = -1
    for offset, record in read_json_lines(path):
        if agy_is_human(record):
            human = offset
        error = record.get("error")
        if record.get("status") != "ERROR" or not isinstance(error, str) or not AGY_QUOTA.search(error):
            continue
        event_at = parse_timestamp(record.get("created_at")) or path.stat().st_mtime
        due_at = agy_due_at(error, event_at) or event_at + FALLBACK_WAIT.total_seconds()
        found.append(Resume("agy", session_id, "", due_at, str(path), offset, None, event_at, human))
    if not found:
        return []
    cwd, is_subagent = agy_conversation(session_id)
    return [] if is_subagent else [Resume(**dict(asdict(r), cwd=cwd)) for r in found]


def recent_files(root: Path, since: float, pattern: str = "*.jsonl"):
    if not root.exists():
        return
    for path in root.rglob(pattern):
        try:
            if path.stat().st_mtime >= since:
                yield path
        except OSError:
            continue


def collect(now: float) -> list[Resume]:
    found: list[Resume] = []
    since = now - SCAN_WINDOW.total_seconds()
    sources = ((CODEX_ROOT, "*.jsonl", codex_candidates), (CLAUDE_ROOT, "*.jsonl", claude_candidates),
               (AGY_ROOT / "brain", "logs/transcript.jsonl", agy_candidates))
    for root, pattern, extractor in sources:
        for path in recent_files(root, since, pattern):
            try:
                found.extend(extractor(path))
            except Exception as error:  # one unreadable transcript must not hide the rest
                log(f"skipping unreadable {path}: {error}")
    return found


def activity_after(resume: Resume) -> str | None:
    """Why this entry should not fire any more, judging by its transcript, or None."""
    for offset, record in read_json_lines(Path(resume.source)):
        if offset <= resume.offset:
            continue
        payload = record.get("payload") if isinstance(record.get("payload"), dict) else {}
        if resume.provider == "codex":
            if codex_is_human(record):
                return "cancelled"
            if record.get("type") == "event_msg" and payload.get("type") in {"turn_aborted", "thread_goal_updated"}:
                return "cancelled"
            if record.get("type") == "event_msg" and payload.get("type") == "task_started":
                return "superseded"
        elif resume.provider == "agy":
            if agy_is_human(record):
                return "cancelled"
            if record.get("type") == "PLANNER_RESPONSE" and record.get("status") == "DONE":
                return "superseded"
        else:
            if claude_is_human(record):
                return "cancelled"
            message = record.get("message") or {}
            if record.get("type") == "assistant" and not record.get("error") \
                    and message.get("model") not in (None, "<synthetic>"):
                return "superseded"
    return None


# ---------------------------------------------------------------- state

def empty_state() -> dict:
    return {"version": 2, "entries": {}, "sessions": {}}


def migrate(state: dict) -> dict:
    if state.get("version") == 2:
        state.setdefault("entries", {})
        state.setdefault("sessions", {})
        return state
    migrated, now = empty_state(), time.time()
    for key, info in (state.get("fired") or {}).items():
        provider, session_id, offset = (key.split(":") + ["", "", "-1"])[:3]
        migrated["entries"][key] = {"provider": provider, "session_id": session_id, "offset": int(offset or -1),
                                    "due_at": info.get("due_at", 0), "status": "fired",
                                    "fired_at": info.get("fired_at", now), "updated_at": info.get("fired_at", now)}
    for key, raw in (state.get("pending") or {}).items():
        entry = {k: v for k, v in raw.items() if k in RESUME_FIELDS}
        entry.update(status="pending", attempts=0, updated_at=now)
        migrated["entries"][key] = entry
    for key, info in (state.get("cancelled") or {}).items():
        migrated["sessions"][":".join(key.split(":")[:2])] = {"cancelled_at": info.get("cancelled_at", now)}
    return migrated


def load_state() -> dict:
    try:
        return migrate(json.loads(STATE_PATH.read_text()))
    except (FileNotFoundError, json.JSONDecodeError):
        return empty_state()


def save_state(state: dict) -> None:
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    temporary = STATE_PATH.with_suffix(".tmp")
    temporary.write_text(json.dumps(state, indent=2, sort_keys=True) + "\n")
    temporary.replace(STATE_PATH)


@contextmanager
def locked_state():
    STATE_PATH.parent.mkdir(parents=True, exist_ok=True)
    with open(STATE_PATH.with_suffix(".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        state = load_state()
        yield state
        save_state(state)


def resume_of(entry: dict) -> Resume:
    return Resume(**{k: v for k, v in entry.items() if k in RESUME_FIELDS})


def finish(state: dict, key: str, status: str, now: float, reason: str, actions: list) -> None:
    entry = state["entries"][key]
    entry.update(status=status, reason=reason, updated_at=now)
    actions.append((status, key))
    log(f"{status} {key}: {reason}")
    save_state(state)


# ---------------------------------------------------------------- acting

_children: list[subprocess.Popen] = []


def reap_children() -> None:
    _children[:] = [child for child in _children if child.poll() is None]


def invoke(resume: Resume, dry_run: bool = False) -> list[str]:
    cwd = resume.cwd if Path(resume.cwd).is_dir() else str(HOME)
    if resume.provider == "codex":
        # `queue` runs the message with the thread's own model; --resume loads the thread
        # on the local daemon if no client has it open, so the message actually runs.
        command = [CODEX_BIN, "queue", "--thread", resume.session_id, "--message", CONTINUE, "--resume"]
        if not dry_run:
            result = subprocess.run(command, cwd=cwd, capture_output=True, text=True, timeout=120)
            if result.returncode != 0:
                raise RuntimeError((result.stderr or result.stdout or f"exit {result.returncode}").strip()[-500:])
        return command
    if resume.provider == "agy":
        # agy keeps the conversation's model; tool approval follows its settings.json.
        command = [AGY_BIN, "--conversation", resume.session_id, "--print", CONTINUE]
    else:
        command = [CLAUDE_BIN, "--resume", resume.session_id, "--print", CONTINUE]
        if resume.model:
            command += ["--model", resume.model]
        if resume.permission_mode:
            command += ["--permission-mode", resume.permission_mode]
    if not dry_run:
        # The resumed turn can run for hours: detach it instead of waiting on it.
        RUN_LOG_DIR.mkdir(parents=True, exist_ok=True)
        with open(RUN_LOG_DIR / f"{resume.provider}-{resume.session_id}.log", "a") as output:
            output.write(f"\n=== {stamp(time.time())} {' '.join(command)}\n")
            output.flush()
            child = subprocess.Popen(command, cwd=cwd, stdin=subprocess.DEVNULL, stdout=output,
                                     stderr=subprocess.STDOUT, start_new_session=True)
        time.sleep(0.5)
        if child.poll() not in (None, 0):
            raise RuntimeError(f"{resume.provider} exited {child.returncode} at start; see {output.name}")
        _children.append(child)
    return command


def run_once(now: float | None = None, dry_run: bool = False) -> list[tuple[str, str]]:
    now = time.time() if now is None else now
    actions: list[tuple[str, str]] = []
    reap_children()
    candidates = collect(now)
    with locked_state() as state:
        entries, sessions = state["entries"], state["sessions"]

        for resume in candidates:
            if resume.key in entries or now > resume.due_at + MAX_LATE.total_seconds():
                continue
            if resume.event_at and resume.event_at <= sessions.get(resume.session, {}).get("cancelled_at", 0):
                continue
            entry = dict(asdict(resume), status="pending", attempts=0, updated_at=now)
            entries[resume.key] = entry
            if resume.due_at - (resume.event_at or now) > MAX_WAIT.total_seconds():
                finish(state, resume.key, "skipped", now, f"reset {stamp(resume.due_at)} is beyond MAX_WAIT", actions)
            else:
                log(f"pending {resume.key}: due {stamp(resume.due_at)} cwd={resume.cwd}")

        # Only the newest pending entry per session may fire.
        newest: dict[str, str] = {}
        for key, entry in entries.items():
            if entry.get("status") == "pending" and "session_id" in entry:
                session = f"{entry['provider']}:{entry['session_id']}"
                if session not in newest or entry.get("offset", -1) > entries[newest[session]].get("offset", -1):
                    newest[session] = key
        for key, entry in list(entries.items()):
            if entry.get("status") != "pending":
                continue
            try:
                handle_pending(state, key, entry, newest, now, dry_run, actions)
            except Exception as error:
                finish(state, key, "failed", now, f"internal error: {error}", actions)

        for key in [k for k, e in entries.items()
                    if e.get("status") in TERMINAL and now - e.get("updated_at", now) > RETENTION.total_seconds()]:
            del entries[key]
    return actions


def handle_pending(state: dict, key: str, entry: dict, newest: dict, now: float, dry_run: bool, actions: list) -> None:
    entries = state["entries"]
    if not all(name in entry for name in ("provider", "session_id", "cwd", "due_at", "source", "offset")):
        return finish(state, key, "expired", now, "incomplete legacy entry", actions)
    resume = resume_of(entry)
    if newest.get(resume.session) != key:
        return finish(state, key, "superseded", now, "a newer limit event exists for this session", actions)
    if now > resume.due_at + MAX_LATE.total_seconds():
        return finish(state, key, "expired", now, f"reset {stamp(resume.due_at)} is more than {MAX_LATE} ago", actions)
    if not Path(resume.source).exists():
        return finish(state, key, "expired", now, "transcript no longer exists (archived?)", actions)
    reason = activity_after(resume)
    if reason:
        return finish(state, key, reason, now, "session saw activity after the limit", actions)
    if resume.due_at > now or entry.get("next_try", 0) > now:
        actions.append(("waiting", key))
        return

    fired = [e for e in entries.values() if e.get("status") == "fired"
             and e.get("provider") == resume.provider and e.get("session_id") == resume.session_id]
    chain = [e for e in fired if e.get("offset", -1) > resume.human_offset]
    if len(chain) >= MAX_CHAIN:
        return finish(state, key, "blocked", now,
                      f"{len(chain)} auto-resumes in a row without a human message; not looping", actions)
    last_fire = max((e.get("fired_at", 0) for e in fired), default=0)
    if now - last_fire < MIN_REFIRE_GAP.total_seconds():
        entry["next_try"] = last_fire + MIN_REFIRE_GAP.total_seconds()
        save_state(state)
        actions.append(("waiting", key))
        return

    entry["attempts"] = entry.get("attempts", 0) + 1
    try:
        command = invoke(resume, dry_run=dry_run)
    except Exception as error:
        message = str(error).strip() or type(error).__name__
        entry["last_error"] = message
        if entry["attempts"] >= MAX_ATTEMPTS or any(p in message.lower() for p in PERMANENT_ERRORS):
            return finish(state, key, "failed", now, f"attempt {entry['attempts']}: {message}", actions)
        delay = min(60 * 2 ** (entry["attempts"] - 1), 1800)
        entry["next_try"] = now + delay
        entry["updated_at"] = now
        save_state(state)
        log(f"retry {key} in {delay}s after attempt {entry['attempts']}: {message}")
        actions.append(("retrying", key))
        return
    if dry_run:
        entry["attempts"] -= 1
        actions.append(("would-resume", key))
        return
    entry["fired_at"] = now
    finish(state, key, "fired", now, " ".join(command[:4]), actions)


def cancel(provider: str, session_id: str) -> list[str]:
    now = time.time()
    actions: list = []
    with locked_state() as state:
        state["sessions"][f"{provider}:{session_id}"] = {"cancelled_at": now}
        for key, entry in state["entries"].items():
            if entry.get("status") == "pending" and entry.get("provider") == provider \
                    and entry.get("session_id") == session_id:
                finish(state, key, "cancelled", now, "cancelled from the command line", actions)
    return [key for _, key in actions]


def status() -> None:
    state = load_state()
    rows = sorted(state["entries"].items(), key=lambda kv: kv[1].get("updated_at", 0))
    for key, entry in rows[-15:]:
        due = stamp(entry["due_at"]) if entry.get("due_at") else "?"
        print(f"{entry.get('status', '?'):10} due {due}  {key}  {entry.get('reason') or entry.get('last_error') or ''}")


# ---------------------------------------------------------------- tests

class SelfTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        global STATE_PATH, CODEX_ROOT, CLAUDE_ROOT, CODEX_BIN, CLAUDE_BIN, RUN_LOG_DIR, AGY_ROOT, AGY_BIN, AGY_USAGE
        self.saved = STATE_PATH, CODEX_ROOT, CLAUDE_ROOT, CODEX_BIN, CLAUDE_BIN, RUN_LOG_DIR, AGY_ROOT, AGY_BIN, AGY_USAGE
        STATE_PATH, CODEX_ROOT, CLAUDE_ROOT = root / "state.json", root / "codex", root / "claude"
        CODEX_BIN, CLAUDE_BIN, RUN_LOG_DIR = str(root / "fake-codex"), str(root / "fake-claude"), root / "runs"
        AGY_ROOT, AGY_BIN, AGY_USAGE = root / "agy", str(root / "fake-agy"), root / "agy-usage.json"
        self.calls = root / "calls"
        for binary in (Path(CODEX_BIN), Path(CLAUDE_BIN), Path(AGY_BIN)):
            binary.write_text("#!/bin/sh\nprintf '%s\\n' \"$@\" >> '" + str(self.calls) + "'\n"
                              "[ -f '" + str(root / "fail") + "' ] && { echo 'boom' >&2; exit 1; }\nexit 0\n")
            binary.chmod(0o755)

    def tearDown(self):
        global STATE_PATH, CODEX_ROOT, CLAUDE_ROOT, CODEX_BIN, CLAUDE_BIN, RUN_LOG_DIR, AGY_ROOT, AGY_BIN, AGY_USAGE
        STATE_PATH, CODEX_ROOT, CLAUDE_ROOT, CODEX_BIN, CLAUDE_BIN, RUN_LOG_DIR, AGY_ROOT, AGY_BIN, AGY_USAGE = self.saved
        for child in _children:
            child.wait()
        self.temp.cleanup()

    @staticmethod
    def iso(ts):
        return datetime.fromtimestamp(ts, timezone.utc).isoformat().replace("+00:00", "Z")

    def codex_file(self, sid, rows, meta=None):
        path = CODEX_ROOT / f"2026/11/05/rollout-2026-11-05T00-00-00-{sid}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        head = {"type": "session_meta", "payload": dict({"id": sid, "cwd": self.temp.name, "source": "vscode"}, **(meta or {}))}
        path.write_text("\n".join(json.dumps(r) for r in [head] + rows) + "\n")
        return path

    def limit(self, event_at, reset_text):
        return {"type": "event_msg", "timestamp": self.iso(event_at), "payload": {"type": "task_complete", "error": {
            "codex_error_info": "usage_limit_exceeded", "message": f"You've hit your usage limit. try again at {reset_text}."}}}

    def test_codex_resumes_at_message_time_in_local_zone(self):
        now = time.time()
        due_local = datetime.fromtimestamp(now + 3600).replace(second=0, microsecond=0)
        sid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
        self.codex_file(sid, [self.limit(now, due_local.strftime("%-I:%M %p"))])
        key = f"codex:{sid}:1"
        self.assertEqual(run_once(now=now), [("waiting", key)])
        self.assertAlmostEqual(load_state()["entries"][key]["due_at"], due_local.timestamp() + 60, delta=1)
        self.assertEqual(run_once(now=due_local.timestamp() + 61), [("fired", key)])
        calls = self.calls.read_text()
        self.assertIn("--resume", calls)
        self.assertNotIn("--model", calls)

    def test_reset_a_few_seconds_old_is_not_pushed_a_day(self):
        now = time.time()
        reset = datetime.fromtimestamp(now - 20).strftime("%-I:%M %p")
        sid = "aaaaaaaa-bbbb-cccc-dddd-000000000001"
        self.codex_file(sid, [self.limit(now, reset)])
        self.assertLess(collect(now)[0].due_at, now + 120)

    def test_subagent_threads_are_ignored(self):
        now = time.time()
        self.codex_file("aaaaaaaa-bbbb-cccc-dddd-000000000002", [self.limit(now, "9:12 PM")],
                        {"parent_thread_id": "x", "source": {"subagent": {"other": "guardian"}}})
        self.assertEqual(run_once(now=now), [])

    def test_one_broken_entry_does_not_block_others(self):
        now = time.time()
        sid = "aaaaaaaa-bbbb-cccc-dddd-000000000003"
        path = self.codex_file(sid, [self.limit(now - 7200, datetime.fromtimestamp(now - 3600).strftime("%-I:%M %p"))])
        STATE_PATH.write_text(json.dumps({"pending": {"codex:dead:5": {
            "provider": "codex", "session_id": "dead", "cwd": "/nope", "due_at": now - 60,
            "source": str(path.parent / "gone.jsonl"), "offset": 5}}, "fired": {}}))
        actions = dict((k, s) for s, k in run_once(now=now))
        self.assertEqual(actions["codex:dead:5"], "expired")
        self.assertEqual(actions[f"codex:{sid}:1"], "fired")

    def test_stale_pending_expires(self):
        now = time.time()
        STATE_PATH.write_text(json.dumps({"pending": {"codex:old:1": {
            "provider": "codex", "session_id": "old", "cwd": "/", "due_at": now - 86400 * 50,
            "source": __file__, "offset": 1}}}))
        self.assertEqual(run_once(now=now), [("expired", "codex:old:1")])

    def test_failures_back_off_then_give_up(self):
        now = time.time()
        sid = "aaaaaaaa-bbbb-cccc-dddd-000000000004"
        self.codex_file(sid, [self.limit(now - 600, datetime.fromtimestamp(now - 300).strftime("%-I:%M %p"))])
        (Path(self.temp.name) / "fail").touch()
        key = f"codex:{sid}:1"
        self.assertEqual(run_once(now=now), [("retrying", key)])
        self.assertEqual(run_once(now=now + 1), [("waiting", key)])
        t = now
        for _ in range(MAX_ATTEMPTS - 1):
            t += 3600
            result = run_once(now=t)
        self.assertEqual(result, [("failed", key)])
        self.assertEqual(run_once(now=t + 3600), [])

    def test_runaway_chain_is_blocked(self):
        now = time.time()
        sid = "aaaaaaaa-bbbb-cccc-dddd-000000000005"
        rows = []
        t = now - 3 * 3600
        for i in range(MAX_CHAIN + 1):
            rows.append(self.limit(t, datetime.fromtimestamp(t + 60).strftime("%-I:%M %p")))
            path = self.codex_file(sid, rows)
            t += 1800
            result = run_once(now=t)
            rows.append({"type": "response_item", "payload": {"type": "message", "role": "user",
                                                              "content": [{"type": "input_text", "text": CONTINUE}]}})
        self.assertEqual(result[-1][0], "blocked")
        self.assertTrue(path.exists())

    def test_claude_zone_and_noise_does_not_cancel(self):
        now = time.time()
        zone = ZoneInfo("Asia/Tokyo")
        due = datetime.fromtimestamp(now + 3600, zone).replace(second=0, microsecond=0)
        sid = "cccccccc-dddd-eeee-ffff-000000000000"
        path = CLAUDE_ROOT / "project" / f"{sid}.jsonl"
        path.parent.mkdir(parents=True)
        rows = [
            {"type": "user", "permissionMode": "bypassPermissions", "message": {"content": "do the thing"}},
            {"type": "assistant", "timestamp": self.iso(now), "sessionId": sid, "cwd": self.temp.name, "error": "rate_limit",
             "message": {"model": "<synthetic>", "content": [{"text": f"You've hit your 5-hour limit · resets {due.strftime('%-I:%M%p').lower()} (Asia/Tokyo)"}]}},
            {"type": "user", "message": {"content": "<task-notification>\n<task-id>x</task-id>"}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "content": "ok"}]}},
        ]
        path.write_text("\n".join(json.dumps(r) for r in rows) + "\n")
        key = f"claude:{sid}:1"
        self.assertEqual(run_once(now=now), [("waiting", key)])
        self.assertAlmostEqual(load_state()["entries"][key]["due_at"], due.timestamp() + 60, delta=1)
        self.assertEqual(run_once(now=due.timestamp() + 61), [("fired", key)])
        _children[-1].wait()
        self.assertIn("--permission-mode\nbypassPermissions", self.calls.read_text())

    def test_human_message_cancels_claude(self):
        now = time.time()
        sid = "cccccccc-dddd-eeee-ffff-000000000001"
        path = CLAUDE_ROOT / "project" / f"{sid}.jsonl"
        path.parent.mkdir(parents=True)
        reset = datetime.fromtimestamp(now + 3600, ZoneInfo("Europe/Paris")).strftime("%-I:%M%p").lower()
        rows = [
            {"type": "assistant", "timestamp": self.iso(now), "sessionId": sid, "cwd": self.temp.name, "error": "rate_limit",
             "message": {"content": [{"text": f"You've hit your session limit · resets {reset} (Europe/Paris)"}]}},
            {"type": "user", "message": {"content": "stop"}},
        ]
        path.write_text("\n".join(json.dumps(r) for r in rows) + "\n")
        self.assertEqual(run_once(now=now), [("cancelled", f"claude:{sid}:0")])

    def test_agy_resumes_at_statusline_reset_in_workspace(self):
        now = time.time()
        sid = "eeeeeeee-ffff-0000-1111-000000000000"
        AGY_ROOT.mkdir()
        with sqlite3.connect(AGY_ROOT / "conversation_summaries.db") as db:
            db.execute("create table conversation_summaries (conversation_id text, workspace_uris text, "
                       "parent_conversation_id text)")
            db.execute("insert into conversation_summaries values (?, ?, '')",
                       (sid, json.dumps([f"file://{self.temp.name}"])))
        AGY_USAGE.write_text(json.dumps({"five_hour": {"used_percentage": 100, "resets_at": now + 3600},
                                         "seven_day": {"used_percentage": 40, "resets_at": now + 86400 * 3}}))
        path = AGY_ROOT / "brain" / sid / ".system_generated/logs/transcript.jsonl"
        path.parent.mkdir(parents=True)
        rows = [
            {"source": "USER_EXPLICIT", "type": "USER_INPUT", "status": "DONE", "content": "<USER_REQUEST>\ngo\n</USER_REQUEST>"},
            {"source": "MODEL", "type": "GENERIC", "status": "ERROR", "created_at": self.iso(now),
             "error": "Encountered error in step execution: disk quota exceeded"},
            {"source": "MODEL", "type": "PLANNER_RESPONSE", "status": "ERROR", "created_at": self.iso(now),
             "error": "RESOURCE_EXHAUSTED (code 429): You have exhausted your quota on this model."},
        ]
        path.write_text("\n".join(json.dumps(r) for r in rows) + "\n")
        key = f"agy:{sid}:2"
        self.assertEqual(run_once(now=now), [("waiting", key)])
        self.assertEqual(load_state()["entries"][key]["cwd"], self.temp.name)
        self.assertAlmostEqual(load_state()["entries"][key]["due_at"], now + 3605, delta=1)
        self.assertEqual(run_once(now=now + 3606), [("fired", key)])
        _children[-1].wait()
        self.assertIn(f"--conversation\n{sid}\n--print", self.calls.read_text())

    def test_cli_cancel_matches_session(self):
        now = time.time()
        sid = "aaaaaaaa-bbbb-cccc-dddd-000000000006"
        self.codex_file(sid, [self.limit(now, datetime.fromtimestamp(now + 3600).strftime("%-I:%M %p"))])
        run_once(now=now)
        self.assertEqual(cancel("codex", sid), [f"codex:{sid}:1"])
        self.assertEqual(run_once(now=now + 7200), [])


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--once", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--status", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--cancel", nargs=2, metavar=("PROVIDER", "SESSION_ID"))
    args = parser.parse_args()
    if args.self_test:
        result = unittest.main(argv=["agent-autoresume"], exit=False).result
        sys.exit(0 if result.wasSuccessful() else 1)
    if args.status:
        return status()
    if args.cancel:
        print("\n".join(cancel(*args.cancel)) or "no pending entries; future events before now are ignored")
        return
    if args.once:
        for action, key in run_once(dry_run=args.dry_run):
            print(f"{action}: {key}")
        return
    log(f"started (pid {os.getpid()})")
    last_error = None
    while True:
        try:
            run_once(dry_run=args.dry_run)
            last_error = None
        except Exception as error:
            if repr(error) != last_error:  # log a repeating error once, not every poll
                log(f"pass failed: {error!r}")
                last_error = repr(error)
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    main()
