"""Command line for the lights server.

lights state
lights on | off | toggle            [--only lampadaire,plafond]   (on restores each lamp as it was)
lights set brightness=60 temperature=2700 | color=#ff8800
lights fav [name] | fav save <name> | fav delete <name>
lights timer <minutes> [off | on | <favourite>]
lights daily HH:MM [off | on | <favourite>] [--days 0,1,2,3,4]
lights auto | auto delete <id>
"""
import argparse
import json
import sys
from urllib.parse import quote

from .client import call


def main(argv=None):
    parser = argparse.ArgumentParser(prog="lights", usage=__doc__)
    parser.add_argument("command")
    parser.add_argument("args", nargs="*")
    parser.add_argument("--only", help="comma-separated bulb ids")
    parser.add_argument("--days", help="for daily: 0=Monday … 6=Sunday")
    a = parser.parse_args(argv)
    targets = a.only.split(",") if a.only else None

    def action(word):
        if word in (None, "off", "on"):
            out = {"settings": {"on": word == "on"}}
            return dict(out, targets=targets) if targets else out
        return {"favorite": word}

    def with_targets(payload):
        return dict(payload, targets=targets) if targets else payload

    try:
        if a.command == "state":
            out = call("GET", "/api/state")
        elif a.command in ("on", "off"):
            out = call("POST", "/api/set", with_targets({"on": a.command == "on"}))
        elif a.command == "toggle":
            out = call("POST", "/api/toggle", with_targets({}))
        elif a.command == "set":
            payload = {}
            for pair in a.args:
                key, _, value = pair.partition("=")
                payload[key] = value if key == "color" else int(value)
            out = call("POST", "/api/set", with_targets(payload))
        elif a.command == "fav":
            if not a.args:
                out = call("GET", "/api/favorites")
            elif a.args[0] == "save":
                out = call("POST", "/api/favorites", {"name": " ".join(a.args[1:])})
            elif a.args[0] == "delete":
                out = call("DELETE", "/api/favorites?name=" + quote(" ".join(a.args[1:])))
            else:
                out = call("POST", "/api/favorites/apply", {"name": " ".join(a.args)})
        elif a.command == "timer":
            out = call("POST", "/api/automations", {"kind": "timer", "minutes": float(a.args[0]),
                                                    "action": action(" ".join(a.args[1:]) or None)})
        elif a.command == "daily":
            request = {"kind": "daily", "time": a.args[0], "action": action(" ".join(a.args[1:]) or None)}
            if a.days:
                request["days"] = [int(d) for d in a.days.split(",")]
            out = call("POST", "/api/automations", request)
        elif a.command == "auto":
            out = (call("DELETE", "/api/automations?id=" + quote(a.args[1])) if a.args[:1] == ["delete"]
                   else call("GET", "/api/automations"))
        else:
            parser.error(f"unknown command {a.command!r}")
    except (RuntimeError, ValueError, IndexError) as error:
        print(f"lights: {error}", file=sys.stderr)
        return 1
    print(json.dumps(out, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
