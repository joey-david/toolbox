#!/usr/bin/env python3
"""slurm-agent-watch helper for Codex threads: hold events while the Codex usage limit blocks the thread,
and redeliver events whose turn failed (the native queue consumed them into a dead turn).

  limit SID                    exit 0 + print reset epoch while blocked; exit 1 when deliverable
  sent SID QID FILE            record a queued message (text = header + FILE) for reconciliation
  reconcile SID HEADER         failed turns -> event lines back to the inbox; prints log lines

Local only: reads ~/.codex sqlite (read-only) and the thread's rollout; no network."""
import datetime as dt, json, os, re, sqlite3, sys, time

CX = os.path.expanduser(os.environ.get("CODEX_HOME", "~/.codex"))
D = os.environ.get("SLURM_WATCH_STATE_DIR", os.path.expanduser("~/.local/state/slurm-agent-watch"))
MARGIN = int(os.environ.get("SLURM_WATCH_CODEX_MARGIN", 60))  # s after the reset before delivering
MAX_TRIES = 4


def q(dbname, sql, args=()):
    try:
        c = sqlite3.connect(f"file:{CX}/{dbname}?mode=ro", uri=True, timeout=5)
        try:
            return c.execute(sql, args).fetchall()
        finally:
            c.close()
    except sqlite3.Error:
        return []


def usage_limited(err):  # error_json spells it codexErrorInfo/usageLimitExceeded; rollouts use snake_case
    return bool(re.search(r"usage_?limit|usageLimit", err, re.I))


def last_turn(sid):
    r = q("thread_history_1.sqlite", "select status, coalesce(error_json,''), started_at from thread_turns "
          "where thread_id=? order by rollout_ordinal desc limit 1", (sid,))
    return r[0] if r else None


def reset_from_rollout(sid, t_fail):
    """Latest rate-limit snapshot at 100% whose window resets after the failure (5 h or weekly window)."""
    r = q("state_5.sqlite", "select rollout_path from threads where id=?", (sid,))
    if not r or not r[0][0] or not os.path.exists(r[0][0]):
        return None
    best = None
    with open(r[0][0], errors="replace") as f:
        for line in f:
            if '"used_percent"' not in line:
                continue
            try:
                rl = json.loads(line)["payload"]["rate_limits"]
            except Exception:
                continue
            ts = [w["resets_at"] for w in (rl.get("primary"), rl.get("secondary"))
                  if w and w.get("used_percent", 0) >= 100 and w.get("resets_at", 0) > t_fail]
            if ts:
                best = max(ts)
    return best


def reset_from_message(msg, t_fail):
    """'... try again at 10:50 AM.' or '... try again at Nov 9th, 2026 10:50 AM.' (local time)."""
    m = re.search(r"try again at ([^.]*?)(\d{1,2}):(\d{2})\s*([AP]M)", msg)
    if not m:
        return None
    h, mi = int(m.group(2)) % 12 + (12 if m.group(4) == "PM" else 0), int(m.group(3))
    base = dt.datetime.fromtimestamp(t_fail)
    d = re.search(r"([A-Z][a-z]{2})[a-z]*\.? (\d{1,2})(?:st|nd|rd|th)?,?(?: (\d{4}))?", m.group(1))
    if d:
        try:
            day = dt.datetime.strptime(f"{d.group(1)} {d.group(2)} {d.group(3) or base.year}", "%b %d %Y")
            return int(day.replace(hour=h, minute=mi).timestamp())
        except ValueError:
            pass
    t = base.replace(hour=h, minute=mi, second=0, microsecond=0)
    if t.timestamp() <= t_fail:
        t += dt.timedelta(days=1)
    return int(t.timestamp())


def limit(sid):
    st = last_turn(sid)
    if not st or st[0] != "failed" or not usage_limited(st[1]):
        return 1
    status, err, started = st
    cache = os.path.join(D, "codex_hold", sid)
    try:
        c = json.load(open(cache))
    except Exception:
        c = {}
    reset = c.get("reset")
    # Reuse the estimate unless a failure happened after it (a wrong estimate or a new window).
    if not reset or started > reset:
        try:
            msg = json.loads(err).get("message", "")
        except Exception:
            msg = ""
        reset = reset_from_rollout(sid, started) or reset_from_message(msg, started) or started + 1800
        os.makedirs(os.path.dirname(cache), exist_ok=True)
        json.dump({"reset": reset, "failed_turn": started, "computed": int(time.time())}, open(cache, "w"))
    if time.time() >= reset + MARGIN:
        return 1
    print(reset)
    return 0


def sent(sid, qid, path):
    d = os.path.join(D, "codex_sent", sid)
    os.makedirs(d, exist_ok=True)
    rec = {"qid": qid, "t": int(time.time()), "body": open(path).read()}
    prev = os.path.join(D, "codex_sent", sid + ".tries")
    try:
        tries = json.load(open(prev))
    except Exception:
        tries = {}
    rec["tries"] = max([tries.get(l, 0) for l in rec["body"].splitlines() if l.strip()] or [0]) + 1
    json.dump(rec, open(os.path.join(d, qid + ".json"), "w"))
    return 0


def reconcile(sid, header):
    d = os.path.join(D, "codex_sent", sid)
    if not os.path.isdir(d):
        return 0
    queued = {r[0] for r in q("queue_1.sqlite", "select id from queued_items where thread_id=?", (sid,))}
    tries_f = os.path.join(D, "codex_sent", sid + ".tries")
    try:
        tries = json.load(open(tries_f))
    except Exception:
        tries = {}
    for name in sorted(os.listdir(d)):
        p = os.path.join(d, name)
        try:
            rec = json.load(open(p))
        except Exception:
            os.remove(p)
            continue
        if rec["qid"] in queued:
            continue  # still waiting in Codex's queue
        rows = q("thread_history_1.sqlite",
                 "select t.status, coalesce(t.error_json,'') from thread_items i join thread_turns t "
                 "on t.thread_id=i.thread_id and t.turn_id=i.turn_id where i.thread_id=? and i.item_type='userMessage' "
                 "and i.created_at_ms>=? and i.item_json like ? order by i.created_at_ms",
                 (sid, (rec["t"] - 120) * 1000, "%" + re.sub(r'[%"\\\\]', "_", rec["body"].splitlines()[0][:60]) + "%"))
        hit = rows[0] if rows else None  # first turn after queueing that carries this event line
        if hit is None:
            if time.time() - rec["t"] > 6 * 3600:
                print(f"{rec['qid']}: never seen in thread after 6 h; dropped (see accepted.log)")
                os.remove(p)
            continue
        status, err = hit
        if status in ("completed", "interrupted"):
            for l in rec["body"].splitlines():
                tries.pop(l, None)
            os.remove(p)
            print(f"{rec['qid']}: turn {status}; delivery confirmed")
        elif status == "failed":
            why = "usage limit" if usage_limited(err) else "turn failed"
            if rec.get("tries", 1) >= MAX_TRIES:
                print(f"{rec['qid']}: {why} after {rec['tries']} tries; giving up (event kept in accepted.log)")
            else:
                with open(os.path.join(D, "inbox", sid), "a") as f:
                    f.write(rec["body"] if rec["body"].endswith("\n") else rec["body"] + "\n")
                for l in rec["body"].splitlines():
                    if l.strip():
                        tries[l] = rec.get("tries", 1)
                print(f"{rec['qid']}: {why}; events returned to inbox for redelivery")
            os.remove(p)
    json.dump(tries, open(tries_f, "w"))
    return 0


if __name__ == "__main__":
    cmd, *a = sys.argv[1:]
    sys.exit({"limit": limit, "sent": sent, "reconcile": reconcile}[cmd](*a))
