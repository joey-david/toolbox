"""MCP tools so an assistant (Claude Code, Codex, or a remote connector) can drive the lights."""
from typing import Optional

from mcp.server.mcpserver import MCPServer

from .client import call

mcp = MCPServer("lights")


@mcp.tool()
def light_state() -> dict:
    """Read both bulbs: on/off, brightness (10-100), white temperature in kelvin or colour as #rrggbb."""
    return call("GET", "/api/state")


@mcp.tool()
def set_lights(on: Optional[bool] = None, brightness: Optional[int] = None,
               temperature: Optional[int] = None, color: Optional[str] = None,
               targets: Optional[list[str]] = None) -> dict:
    """Change the bulbs. brightness 10-100; temperature 2200-6500 K (warm to cool) or color "#rrggbb", not both.
    on=false turns them off and takes nothing else; on=true alone brings each back as it last was. targets limits it to bulb ids: "lampadaire" (floor lamp)
    or "plafond" (ceiling light); default is both."""
    payload = {k: v for k, v in dict(on=on, brightness=brightness, temperature=temperature, color=color).items()
               if v is not None}
    if targets:
        payload["targets"] = targets
    return call("POST", "/api/set", payload)


@mcp.tool()
def toggle_lights(targets: Optional[list[str]] = None) -> dict:
    """Like a double clap: if any lamp is on, switch those off and remember them; otherwise bring back
    the ones last switched off, each as it was. targets: "lampadaire" and/or "plafond"; default is both."""
    return call("POST", "/api/toggle", {"targets": targets} if targets else {})


@mcp.tool()
def list_favorites() -> dict:
    """List saved favourite scenes by name."""
    return call("GET", "/api/favorites")


@mcp.tool()
def apply_favorite(name: str) -> dict:
    """Set the bulbs to a saved favourite scene."""
    return call("POST", "/api/favorites/apply", {"name": name})


@mcp.tool()
def save_favorite(name: str) -> dict:
    """Save what the bulbs show right now as a favourite with this name."""
    return call("POST", "/api/favorites", {"name": name})


def _action(on, favorite, targets):
    action = {"favorite": favorite} if favorite and on else {"settings": {"on": on}}
    if targets and "settings" in action:
        action["targets"] = targets
    return action


@mcp.tool()
def schedule_once(on: bool, minutes: Optional[float] = None, at: Optional[float] = None,
                  favorite: Optional[str] = None, targets: Optional[list[str]] = None) -> dict:
    """Turn the lights on (on=true) or off (on=false) once: after `minutes`, or at `at` (Unix epoch seconds).
    When turning on, a favourite name sets how they come on; otherwise they return to their last light.
    targets: "lampadaire" and/or "plafond"; default is both."""
    request = {"kind": "timer", "action": _action(on, favorite, targets)}
    if minutes is not None:
        request["minutes"] = minutes
    else:
        request["at"] = at
    return call("POST", "/api/automations", request)


@mcp.tool()
def schedule_daily(on: bool, time: str, days: Optional[list[int]] = None,
                   favorite: Optional[str] = None, targets: Optional[list[str]] = None) -> dict:
    """Turn the lights on or off at HH:MM (24 h, local time) on repeat. days: 0=Monday … 6=Sunday, default every day.
    When turning on, a favourite name sets how they come on. targets: "lampadaire" and/or "plafond"; default is both."""
    request = {"kind": "daily", "time": time, "action": _action(on, favorite, targets)}
    if days is not None:
        request["days"] = days
    return call("POST", "/api/automations", request)


@mcp.tool()
def list_automations() -> dict:
    """List pending timers and daily schedules."""
    return call("GET", "/api/automations")


@mcp.tool()
def delete_automation(id: str) -> dict:
    """Cancel a timer or daily schedule by its id."""
    return call("DELETE", f"/api/automations?id={id}")


if __name__ == "__main__":
    mcp.run()
