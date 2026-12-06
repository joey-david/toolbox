#!/usr/bin/env python3
"""qbdl: TUI client for searching and adding torrents through qBittorrent.

qBittorrent credentials can be supplied with QBIT_USER/QBIT_PASSWORD. The
search API defaults to The Pirate Bay-compatible API at TPB_API_URL.
"""

from __future__ import annotations

import argparse
import curses
import html
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from dataclasses import dataclass
from html.parser import HTMLParser
from pathlib import Path
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, quote_plus, unquote, urlencode, urljoin, urlparse
from urllib.request import Request, build_opener, HTTPCookieProcessor
import http.cookiejar


USER_AGENT = "qbdl/2.1"
SIZE_RE = re.compile(r"\b\d+(?:\.\d+)?\s*(?:KiB|MiB|GiB|TiB|KB|MB|GB|TB)\b", re.I)
YEAR_RE = re.compile(r"(?<!\d)(?:19\d{2}|20\d{2})(?!\d)")
RESOLUTION_RE = re.compile(
    r"(?i)(?<![a-z0-9])(?:\d{3,4}p|\d{3,4}x\d{3,4}|[248]k|uhd|hd)(?![a-z0-9])"
)
MOVIE_BLOAT_EXTENSIONS = {
    ".bmp",
    ".gif",
    ".html",
    ".htm",
    ".jpeg",
    ".jpg",
    ".md",
    ".nfo",
    ".png",
    ".sfv",
    ".tif",
    ".tiff",
    ".txt",
    ".webp",
}
MPV_START_FILE_PROGRESS = 2.0
MPV_START_FILE_BYTES = 20_000_000
MPV_PROBE_TIMEOUT = 5
TOR_BROWSER_APP = "/Applications/Tor Browser.app"
QBITTORRENT_APP = "/Applications/qBittorrent.app"
VIDEO_EXTENSIONS = {".avi", ".m4v", ".mkv", ".mov", ".mp4", ".webm"}


@dataclass(slots=True)
class Result:
    name: str
    size: str = "unknown size"
    seeders: str = "?"
    leechers: str = "?"
    magnet: str | None = None
    torrent_path: Path | None = None


@dataclass(frozen=True, slots=True)
class PeerProxy:
    """A qBittorrent peer-proxy configuration, without exposing credentials."""

    scheme: str
    host: str
    port: int
    username: str | None = None
    password: str | None = None

    @property
    def qbit_type(self) -> int:
        if self.scheme == "http":
            return 3 if self.username or self.password else 1
        return 4 if self.username or self.password else 2


def parse_peer_proxy(value: str) -> PeerProxy:
    """Parse an explicit HTTP/SOCKS5 proxy URL for qBittorrent peers."""
    parsed = urlparse(value)
    if parsed.scheme.lower() not in {"http", "socks5", "socks5h"}:
        raise ValueError("QBIT_PROXY must use http://, socks5://, or socks5h://")
    if parsed.hostname is None or parsed.port is None:
        raise ValueError("QBIT_PROXY must include a proxy host and port")
    if parsed.path not in ("", "/") or parsed.query or parsed.fragment:
        raise ValueError("QBIT_PROXY must not include a path, query, or fragment")
    username = unquote(parsed.username) if parsed.username is not None else None
    password = unquote(parsed.password) if parsed.password is not None else None
    if (username is None) != (password is None):
        raise ValueError("QBIT_PROXY credentials must include both username and password")
    return PeerProxy(
        scheme=parsed.scheme.lower(),
        host=parsed.hostname,
        port=parsed.port,
        username=username,
        password=password,
    )


def validate_peer_safety_inputs(proxy_url: str | None, interface: str | None) -> None:
    """Validate optional safety inputs before qbdl starts qBittorrent."""
    if proxy_url:
        parse_peer_proxy(proxy_url)
    if interface and interface not in {name for _, name in socket.if_nameindex()}:
        raise RuntimeError(f"QBIT_INTERFACE does not exist: {interface}")


def magnet_params(magnet: str) -> dict[str, list[str]]:
    parsed = urlparse(magnet)
    if parsed.scheme.lower() != "magnet":
        raise ValueError("input is not a magnet URI")
    params = parse_qs(parsed.query)
    if not params.get("xt"):
        raise ValueError("magnet URI has no xt content identifier")
    return params


def magnet_name(magnet: str) -> str:
    names = magnet_params(magnet).get("dn")
    return names[0] if names else "direct magnet"


def display_title(name: str) -> tuple[str, str | None]:
    """Return a readable title and move its first resolution to the end."""
    readable = re.sub(r"(?<=\w)\.(?=\w)", " ", name)
    resolutions = RESOLUTION_RE.findall(readable)
    title = RESOLUTION_RE.sub("", readable)
    title = re.sub(r"\s+", " ", title).strip(" .-_")
    resolution = resolutions[0].upper() if resolutions else None
    return title or name, resolution


def title_segments(name: str) -> list[tuple[str, str]]:
    """Split a title into normal text and year-highlight segments."""
    title, _ = display_title(name)
    segments: list[tuple[str, str]] = []
    cursor = 0
    for match in YEAR_RE.finditer(title):
        if match.start() > cursor:
            segments.append((title[cursor : match.start()], "title"))
        segments.append((match.group(0), "year"))
        cursor = match.end()
    if cursor < len(title):
        segments.append((title[cursor:], "title"))
    return segments


def crop_segments(
    segments: list[tuple[str, str]], max_width: int
) -> list[tuple[str, str]]:
    """Crop styled text to a terminal width, preserving a visible ellipsis."""
    if max_width <= 0:
        return []
    if sum(len(text) for text, _ in segments) <= max_width:
        return segments
    if max_width == 1:
        return [("…", "title")]

    cropped: list[tuple[str, str]] = []
    remaining = max_width - 1
    for text, palette in segments:
        if remaining <= 0:
            break
        part = text[:remaining]
        if part:
            cropped.append((part, palette))
            remaining -= len(part)
    cropped.append(("…", "title"))
    return cropped


class LegalBayParser(HTMLParser):
    """Parse The Legal Bay's Pirate-Bay-compatible search-result rows."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.results: list[Result] = []
        self._in_entry = False
        self._entry_depth = 0
        self._field: str | None = None
        self._field_depth = 0
        self._title_parts: list[str] = []
        self._size_parts: list[str] = []
        self._seed_parts: list[str] = []
        self._leech_parts: list[str] = []
        self._magnet: str | None = None

    @staticmethod
    def _classes(attrs: dict[str, str | None]) -> set[str]:
        return set((attrs.get("class") or "").split())

    def handle_starttag(
        self, tag: str, attrs_list: list[tuple[str, str | None]]
    ) -> None:
        attrs = dict(attrs_list)
        classes = self._classes(attrs)

        if tag == "li" and "list-entry" in classes:
            self._in_entry = True
            self._entry_depth = 1
            self._field = None
            self._title_parts = []
            self._size_parts = []
            self._seed_parts = []
            self._leech_parts = []
            self._magnet = None
            return

        if not self._in_entry:
            return

        self._entry_depth += 1
        if tag == "span":
            if "item-title" in classes or (
                "item-name" in classes and "list-item" in classes
            ):
                self._field, self._field_depth = "title", self._entry_depth
            elif "item-size" in classes:
                self._field, self._field_depth = "size", self._entry_depth
            elif "item-seed" in classes:
                self._field, self._field_depth = "seed", self._entry_depth
            elif "item-leech" in classes:
                self._field, self._field_depth = "leech", self._entry_depth

        if tag == "a":
            href = html.unescape(attrs.get("href") or "")
            if href.lower().startswith("magnet:"):
                self._magnet = href

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if self._in_entry:
            self.handle_starttag(tag, attrs)
            self.handle_endtag(tag)

    def handle_data(self, data: str) -> None:
        if not self._in_entry or not self._field:
            return
        if self._field == "title":
            self._title_parts.append(data)
        elif self._field == "size":
            self._size_parts.append(data)
        elif self._field == "seed":
            self._seed_parts.append(data)
        elif self._field == "leech":
            self._leech_parts.append(data)

    def handle_endtag(self, tag: str) -> None:
        if not self._in_entry:
            return

        if self._field and self._entry_depth == self._field_depth:
            self._field = None

        self._entry_depth -= 1
        if tag == "li" and self._entry_depth == 0:
            name = " ".join("".join(self._title_parts).split()) or "(unnamed lecture)"
            size_text = " ".join("".join(self._size_parts).split())
            size_match = SIZE_RE.search(size_text)
            size = size_match.group(0) if size_match else "unknown size"
            seeders = "".join(self._seed_parts).strip() or "?"
            leechers = "".join(self._leech_parts).strip() or "?"
            if self._magnet:
                self.results.append(Result(name, size, seeders, leechers, self._magnet))
            self._in_entry = False
            self._field = None


class GenericMagnetParser(HTMLParser):
    """Fallback parser for simple pages containing magnet anchors."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.results: list[Result] = []
        self._magnet: str | None = None
        self._text: list[str] = []

    def handle_starttag(
        self, tag: str, attrs_list: list[tuple[str, str | None]]
    ) -> None:
        attrs = dict(attrs_list)
        href = html.unescape(attrs.get("href") or "")
        if tag == "a" and href.lower().startswith("magnet:"):
            self._magnet = href
            self._text = []

    def handle_data(self, data: str) -> None:
        if self._magnet is not None:
            self._text.append(data)

    def handle_endtag(self, tag: str) -> None:
        if tag == "a" and self._magnet:
            label = " ".join("".join(self._text).split()) or "(unnamed lecture)"
            match = SIZE_RE.search(label)
            self.results.append(
                Result(
                    label,
                    match.group(0) if match else "unknown size",
                    magnet=self._magnet,
                )
            )
            self._magnet = None
            self._text = []


def parse_results(markup: str) -> list[Result]:
    try:
        payload = json.loads(markup)
    except json.JSONDecodeError:
        payload = None
    if isinstance(payload, list):
        results: list[Result] = []
        for item in payload:
            if not isinstance(item, dict):
                continue
            name = str(item.get("name") or "(unnamed torrent)")
            magnet = str(item.get("magnet") or item.get("magnet_uri") or "").strip()
            info_hash = str(item.get("info_hash") or "").strip()
            if not magnet and not info_hash:
                continue
            if not magnet:
                magnet = (
                    f"magnet:?xt=urn:btih:{info_hash}"
                    f"&dn={quote_plus(name)}"
                )
            results.append(
                Result(
                    name=name,
                    size=format_size(item.get("size")),
                    seeders=str(item.get("seeders") or "0"),
                    leechers=str(item.get("leechers") or "0"),
                    magnet=magnet,
                )
            )
        return results

    parser = LegalBayParser()
    parser.feed(markup)
    if parser.results:
        return parser.results
    fallback = GenericMagnetParser()
    fallback.feed(markup)
    return fallback.results


def format_size(value: Any) -> str:
    try:
        size = float(value)
    except (TypeError, ValueError):
        return "unknown size"
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return f"{int(size)} B" if unit == "B" else f"{size:.1f} {unit}"
        size /= 1024
    return "unknown size"


def build_api_search_url(api_base: str, query: str) -> str:
    encoded = quote_plus(query.strip())
    if not encoded:
        raise ValueError("search term cannot be empty")
    return urljoin(api_base.rstrip("/") + "/", f"q.php?q={encoded}&cat=")


def ensure_tor_socks(address: str, *, timeout: float = 30.0) -> None:
    """Start the installed Tor Browser when its SOCKS proxy is not ready."""
    proxy = urlparse(address if "://" in address else f"socks5h://{address}")
    if proxy.hostname is None or proxy.port is None:
        raise RuntimeError(f"invalid Tor SOCKS address: {address}")

    def is_ready() -> bool:
        try:
            with socket.create_connection((proxy.hostname, proxy.port), timeout=0.5):
                return True
        except OSError:
            return False

    if is_ready():
        return
    if not Path(TOR_BROWSER_APP).exists():
        raise RuntimeError(
            f"Tor SOCKS proxy {proxy.hostname}:{proxy.port} is unavailable and "
            "Tor Browser is not installed"
        )

    try:
        subprocess.run(
            # -g keeps the app in the background; -j launches it hidden.
            ["open", "-g", "-j", "-a", TOR_BROWSER_APP],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"could not start Tor Browser: {exc}") from exc

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if is_ready():
            return
        time.sleep(0.25)
    raise RuntimeError(
        f"Tor Browser started, but its SOCKS proxy did not become ready at "
        f"{proxy.hostname}:{proxy.port}"
    )


def ensure_qbittorrent(address: str, *, timeout: float = 30.0) -> None:
    """Start local qBittorrent in the background when its Web UI is unavailable."""
    endpoint = urlparse(address if "://" in address else f"http://{address}")
    if endpoint.hostname is None or endpoint.port is None:
        raise RuntimeError(f"invalid qBittorrent URL: {address}")

    def is_ready() -> bool:
        try:
            with socket.create_connection(
                (endpoint.hostname, endpoint.port), timeout=0.5
            ):
                return True
        except OSError:
            return False

    if is_ready():
        return
    if endpoint.hostname not in {"127.0.0.1", "localhost", "::1"}:
        raise RuntimeError(f"qBittorrent Web UI is unavailable at {address}")
    if not Path(QBITTORRENT_APP).exists():
        raise RuntimeError(
            f"qBittorrent Web UI is unavailable at {address} and qBittorrent is not installed"
        )
    try:
        subprocess.run(
            ["open", "-g", "-j", "-a", QBITTORRENT_APP],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        raise RuntimeError(f"could not start qBittorrent: {exc}") from exc

    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if is_ready():
            return
        time.sleep(0.25)
    raise RuntimeError(
        f"qBittorrent started, but its Web UI did not become ready at {address}"
    )


def fetch_text(url: str, *, tor_socks: str) -> str:
    """Fetch the catalogue through Tor's SOCKS proxy when configured."""
    command = [
        "curl",
        "--fail",
        "--silent",
        "--show-error",
        "--location",
        "--max-time",
        "30",
        "--user-agent",
        USER_AGENT,
        "--header",
        "Accept: application/json,text/html,application/xhtml+xml",
    ]
    if tor_socks:
        proxy = urlparse(tor_socks if "://" in tor_socks else f"socks5h://{tor_socks}")
        if proxy.hostname is None or proxy.port is None:
            raise RuntimeError(f"invalid Tor SOCKS address: {tor_socks}")
        command += ["--socks5-hostname", f"{proxy.hostname}:{proxy.port}"]
    command.append(url)
    try:
        completed = subprocess.run(command, check=True, capture_output=True, timeout=35)
        return completed.stdout.decode("utf-8", errors="replace")
    except FileNotFoundError as exc:
        raise RuntimeError(
            "curl is required to fetch the catalogue through Tor"
        ) from exc
    except subprocess.CalledProcessError as exc:
        detail = exc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(
            f"could not reach the catalogue through Tor: {detail}"
        ) from exc
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError("The Legal Bay request timed out through Tor") from exc


class QBittorrent:
    def __init__(self, base_url: str, username: str, password: str | None) -> None:
        self.base = base_url.rstrip("/")
        jar = http.cookiejar.CookieJar()
        self.opener = build_opener(HTTPCookieProcessor(jar))
        if password is not None:
            body = urlencode({"username": username, "password": password}).encode()
            request = Request(
                self.base + "/api/v2/auth/login",
                data=body,
                headers={"User-Agent": USER_AGENT},
            )
            try:
                with self.opener.open(request, timeout=10) as response:
                    reply = response.read().decode(errors="replace").strip()
            except (HTTPError, URLError) as exc:
                raise RuntimeError(f"qBittorrent login failed: {exc}") from exc
            if reply != "Ok.":
                raise RuntimeError("qBittorrent rejected the username or password")

    def _request(self, endpoint: str, values: dict[str, str] | None = None) -> Any:
        data = urlencode(values).encode() if values is not None else None
        request = Request(
            self.base + endpoint,
            data=data,
            headers={"User-Agent": USER_AGENT},
        )
        try:
            with self.opener.open(request, timeout=20) as response:
                payload = response.read()
                if not payload:
                    return None
                text = payload.decode(errors="replace").strip()
                try:
                    return json.loads(text)
                except json.JSONDecodeError:
                    return text
        except HTTPError as exc:
            if exc.code == 403 and endpoint != "/api/v2/auth/login":
                raise RuntimeError(
                    "qBittorrent requires Web UI authentication; set QBIT_PASSWORD "
                    "or enable localhost auth bypass in qBittorrent"
                ) from exc
            raise RuntimeError(
                f"qBittorrent API error on {endpoint}: HTTP {exc.code}"
            ) from exc
        except (URLError, json.JSONDecodeError) as exc:
            raise RuntimeError(f"qBittorrent API error on {endpoint}: {exc}") from exc

    def preferences(self) -> dict[str, Any]:
        result = self._request("/api/v2/app/preferences")
        if not isinstance(result, dict):
            raise RuntimeError("qBittorrent returned invalid application preferences")
        return result

    def set_preferences(self, values: dict[str, Any]) -> None:
        request = Request(
            self.base + "/api/v2/app/setPreferences",
            data=urlencode({"json": json.dumps(values, separators=(",", ":"))}).encode(),
            headers={"User-Agent": USER_AGENT},
        )
        try:
            with self.opener.open(request, timeout=20):
                pass
        except (HTTPError, URLError) as exc:
            raise RuntimeError(f"qBittorrent could not update preferences: {exc}") from exc

    def _peer_safety_problems(
        self,
        prefs: dict[str, Any],
        proxy: PeerProxy | None,
        interface: str | None,
    ) -> list[str]:
        problems: list[str] = []
        if proxy is not None:
            proxy_type = str(prefs.get("proxy_type", "")).lower()
            valid_types = {str(proxy.qbit_type), proxy.scheme}
            if proxy.scheme == "socks5":
                valid_types.update({"socks5h", "socks5 proxy"})
            if proxy_type not in valid_types:
                problems.append("qBittorrent peer proxy is not enabled")
            if str(prefs.get("proxy_ip", "")) != proxy.host:
                problems.append("qBittorrent proxy host does not match QBIT_PROXY")
            if int(prefs.get("proxy_port", 0) or 0) != proxy.port:
                problems.append("qBittorrent proxy port does not match QBIT_PROXY")
            peer_proxy = prefs.get("proxy_bittorrent", prefs.get("proxy_peer_connections"))
            if peer_proxy is not True:
                problems.append("qBittorrent peer connections are not proxied")
            if "proxy_torrents_only" in prefs and prefs["proxy_torrents_only"] is not True:
                problems.append("qBittorrent non-torrent traffic is not restricted")

        if interface and prefs.get("current_network_interface") != interface:
            problems.append("qBittorrent network interface does not match QBIT_INTERFACE")

        if prefs.get("dht") is not True:
            problems.append("qBittorrent DHT is not enabled")
        for key in ("pex", "lsd", "upnp", "web_ui_upnp"):
            if prefs.get(key) is not False:
                problems.append(f"qBittorrent {key} is still enabled")
        if prefs.get("anonymous_mode") is not True:
            problems.append("qBittorrent anonymous mode is not enabled")
        return problems

    def verify_peer_safety(
        self, proxy_url: str | None, interface: str | None
    ) -> None:
        proxy = parse_peer_proxy(proxy_url) if proxy_url else None
        problems = self._peer_safety_problems(self.preferences(), proxy, interface)
        if problems:
            raise RuntimeError(
                "refusing unbound or unverified peer traffic: " + "; ".join(problems)
            )

    def enforce_peer_safety(
        self, proxy_url: str | None, interface: str | None
    ) -> None:
        """Apply the safe baseline and verify any requested bindings."""
        validate_peer_safety_inputs(proxy_url, interface)
        proxy = parse_peer_proxy(proxy_url) if proxy_url else None
        changes: dict[str, Any] = {
            "dht": True,
            "pex": False,
            "lsd": False,
            "upnp": False,
            "web_ui_upnp": False,
            "anonymous_mode": True,
        }
        if proxy:
            changes.update(
                {
                    "proxy_type": 1 if proxy.scheme == "http" else proxy.qbit_type,
                    "proxy_ip": proxy.host,
                    "proxy_port": proxy.port,
                    "proxy_auth_enabled": bool(proxy.username),
                    "proxy_username": proxy.username or "",
                    "proxy_password": proxy.password or "",
                    # qBittorrent 5.x uses proxy_bittorrent; older versions use
                    # proxy_peer_connections. Sending both keeps the contract clear.
                    "proxy_bittorrent": True,
                    "proxy_peer_connections": True,
                    "proxy_torrents_only": True,
                    "proxy_hostname_lookup": proxy.scheme in {"socks5", "socks5h"},
                }
            )
        if interface:
            changes["current_network_interface"] = interface
        self.set_preferences(changes)
        self.verify_peer_safety(proxy_url, interface)

    def stop_torrent(self, torrent_hash: str) -> None:
        self._request("/api/v2/torrents/stop", {"hashes": torrent_hash})

    def add_magnet(self, magnet: str, save_path: Path) -> Any:
        try:
            params = magnet_params(magnet)
        except ValueError as exc:
            raise RuntimeError(f"selected result has an invalid magnet URI: {exc}") from exc
        if magnet.endswith("%"):
            raise RuntimeError(
                "this magnet is intentionally disabled; publish a valid lecture magnet first"
            )
        if not params.get("tr") and self.preferences().get("dht") is not True:
            raise RuntimeError(
                "magnet has no tracker and DHT is disabled; use a full magnet "
                "with tr= entries or a .torrent file"
            )
        save_path.mkdir(parents=True, exist_ok=True)
        reply = self._request(
            "/api/v2/torrents/add",
            {
                "urls": magnet,
                "savepath": str(save_path),
                "sequentialDownload": "true",
                "firstLastPiecePrio": "true",
            },
        )
        if isinstance(reply, dict):
            if reply.get("success_count", 0) > 0 and reply.get("failure_count", 0) == 0:
                return reply
            raise RuntimeError(f"qBittorrent rejected the magnet: {reply}")
        if reply in (None, "Ok."):
            return reply
        raise RuntimeError(f"qBittorrent rejected the magnet: {reply}")

    def add_torrent_file(self, path: Path, save_path: Path) -> None:
        save_path.mkdir(parents=True, exist_ok=True)
        payload = path.read_bytes()
        boundary = "----qbdl-boundary"
        fields = {
            "savepath": str(save_path),
            "sequentialDownload": "true",
            "firstLastPiecePrio": "true",
        }
        chunks: list[bytes] = []
        for key, value in fields.items():
            chunks.append(
                (
                    f'--{boundary}\r\nContent-Disposition: form-data; name="{key}"\r\n\r\n{value}\r\n'
                ).encode()
            )
        chunks.append(
            (
                f'--{boundary}\r\nContent-Disposition: form-data; name="torrents"; filename="{path.name}"\r\n'
                "Content-Type: application/x-bittorrent\r\n\r\n"
            ).encode()
        )
        chunks.extend([payload, f"\r\n--{boundary}--\r\n".encode()])
        request = Request(
            self.base + "/api/v2/torrents/add",
            data=b"".join(chunks),
            headers={
                "User-Agent": USER_AGENT,
                "Content-Type": f"multipart/form-data; boundary={boundary}",
            },
        )
        try:
            with self.opener.open(request, timeout=30):
                pass
        except (HTTPError, URLError) as exc:
            raise RuntimeError(f"qBittorrent could not add torrent: {exc}") from exc

    def torrents(self) -> list[dict[str, Any]]:
        result = self._request("/api/v2/torrents/info")
        return result if isinstance(result, list) else []

    def files(self, torrent_hash: str) -> list[dict[str, Any]]:
        result = self._request("/api/v2/torrents/files", {"hash": torrent_hash})
        return result if isinstance(result, list) else []

    def skip_movie_bloat(self, torrent_hash: str) -> set[int]:
        files = self.files(torrent_hash)
        unwanted = {
            int(item["index"])
            for item in files
            if isinstance(item, dict)
            and str(item.get("name", "")).lower().endswith(
                tuple(MOVIE_BLOAT_EXTENSIONS)
            )
        }
        if unwanted:
            self._request(
                "/api/v2/torrents/filePrio",
                {
                    "hash": torrent_hash,
                    "id": "|".join(str(index) for index in sorted(unwanted)),
                    "priority": "0",
                },
            )
        return unwanted


class TUI:
    def __init__(
        self, stdscr: "curses._CursesWindow", args: argparse.Namespace, password: str
    ) -> None:
        self.stdscr = stdscr
        self.args = args
        self.password = password
        self.results: list[Result] = []
        self.index = 0
        self.offset = 0
        self.query = ""
        if args.magnet:
            self.results = [Result(name=magnet_name(args.magnet), magnet=args.magnet)]
            self.query = "direct magnet"
        elif args.torrent:
            self.results = [
                Result(
                    name=args.torrent.stem,
                    size=format_size(args.torrent.stat().st_size),
                    torrent_path=args.torrent,
                )
            ]
            self.query = "torrent file"
        curses.curs_set(0)
        self.stdscr.keypad(True)
        self.palette: dict[str, int] = {}
        if curses.has_colors():
            curses.start_color()
            curses.use_default_colors()
            colors = {
                "header": (curses.COLOR_CYAN, -1),
                "subtitle": (curses.COLOR_WHITE, -1),
                "title": (curses.COLOR_WHITE, -1),
                "year": (curses.COLOR_MAGENTA, -1),
                "resolution": (curses.COLOR_CYAN, -1),
                "size": (curses.COLOR_YELLOW, -1),
                "seeders": (curses.COLOR_BLUE, -1),
                "leechers": (curses.COLOR_GREEN, -1),
                "muted": (curses.COLOR_WHITE, -1),
            }
            for pair, (name, (foreground, background)) in enumerate(
                colors.items(), start=1
            ):
                curses.init_pair(pair, foreground, background)
                self.palette[name] = curses.color_pair(pair)

    def style(self, name: str, attr: int = curses.A_NORMAL) -> int:
        return attr | self.palette.get(name, 0)

    def safe_add(self, y: int, x: int, text: str, attr: int = curses.A_NORMAL) -> None:
        if y < 0 or y >= curses.LINES or x >= curses.COLS:
            return
        try:
            self.stdscr.addnstr(y, x, text, max(0, curses.COLS - x - 1), attr)
        except curses.error:
            pass

    def header(self, subtitle: str) -> None:
        self.safe_add(
            0,
            0,
            " qbdl — The Legal Bay ",
            self.style("header", curses.A_REVERSE | curses.A_BOLD),
        )
        self.safe_add(1, 0, subtitle, self.style("subtitle"))
        self.safe_add(
            curses.LINES - 1,
            0,
            " q/Esc quit  •  arrows or j/k move  •  Enter select ",
            self.style("muted", curses.A_REVERSE),
        )

    def message(self, title: str, body: str) -> None:
        self.stdscr.erase()
        self.header(title)
        lines = []
        width = max(20, curses.COLS - 4)
        words = body.split()
        current = ""
        for word in words:
            candidate = f"{current} {word}".strip()
            if len(candidate) > width and current:
                lines.append(current)
                current = word
            else:
                current = candidate
        if current:
            lines.append(current)
        for i, line in enumerate(lines):
            self.safe_add(3 + i, 2, line)
        self.safe_add(5 + len(lines), 2, "Press any key to continue.", curses.A_DIM)
        self.stdscr.refresh()
        self.stdscr.getch()

    def prompt(self, label: str, initial: str = "") -> str | None:
        value = list(initial)
        while True:
            self.stdscr.erase()
            self.header("Search the authorized lecture catalogue")
            self.safe_add(4, 2, label, curses.A_BOLD)
            shown = "".join(value)
            max_width = max(1, curses.COLS - 6)
            self.safe_add(6, 2, shown[-max_width:] + " ", curses.A_UNDERLINE)
            self.safe_add(
                8,
                2,
                "Examples: lecture two, buffer overflow, public-key cryptography",
                curses.A_DIM,
            )
            self.stdscr.move(6, min(curses.COLS - 2, 2 + len(shown[-max_width:])))
            curses.curs_set(1)
            self.stdscr.refresh()
            key = self.stdscr.get_wch()
            if key in ("\n", "\r"):
                curses.curs_set(0)
                text = "".join(value).strip()
                if text:
                    return text
            elif key in ("\x1b",):
                curses.curs_set(0)
                return None
            elif key in ("\b", "\x7f") or key == curses.KEY_BACKSPACE:
                if value:
                    value.pop()
            elif isinstance(key, str) and key.isprintable():
                value.append(key)

    def draw_segments(
        self,
        y: int,
        x: int,
        segments: list[tuple[str, str, int]],
        end_x: int | None = None,
    ) -> None:
        for text, palette, attr in segments:
            right_edge = min(curses.COLS - 1, end_x) if end_x is not None else curses.COLS - 1
            if x >= right_edge:
                return
            width = right_edge - x
            try:
                self.stdscr.addnstr(y, x, text, width, self.style(palette, attr))
            except curses.error:
                return
            x += min(len(text), width)

    def search(self) -> bool:
        query = self.prompt("Search term:", self.query)
        if query is None:
            return False
        self.query = query
        self.stdscr.erase()
        self.header(f"Searching for: {query}")
        self.safe_add(4, 2, "Starting Tor / contacting The Legal Bay…")
        self.stdscr.refresh()
        try:
            if self.args.tor_socks:
                ensure_tor_socks(self.args.tor_socks)
            url = build_api_search_url(self.args.api, query)
            markup = fetch_text(
                url, tor_socks=self.args.tor_socks
            )
            self.results = parse_results(markup)
        except Exception as exc:
            self.message("Search failed", str(exc))
            return True
        if not self.results:
            self.message("No results", f"No lecture torrents matched “{query}”.")
            return True
        self.index = 0
        self.offset = 0
        return True

    def choose_result(self) -> Result | None | str:
        while True:
            self.stdscr.erase()
            self.header(
                f"Results for “{self.query}” — {len(self.results)} lecture torrent(s)"
            )
            visible = max(1, curses.LINES - 5)
            if self.index < self.offset:
                self.offset = self.index
            elif self.index >= self.offset + visible:
                self.offset = self.index - visible + 1
            for row, result in enumerate(
                self.results[self.offset : self.offset + visible], start=0
            ):
                absolute = self.offset + row
                selected = absolute == self.index
                row_attr = curses.A_REVERSE if selected else curses.A_NORMAL
                _, resolution = display_title(result.name)
                resolution_text = resolution or "-"
                size_text = str(result.size)
                seeders_text = str(result.seeders)
                leechers_text = str(result.leechers)
                metadata = [
                    (resolution_text.rjust(6), "resolution", row_attr | curses.A_BOLD),
                    ("  ", "", row_attr),
                    (size_text.rjust(10), "size", row_attr | curses.A_BOLD),
                    ("  S:", "", row_attr),
                    (seeders_text.rjust(4), "seeders", row_attr | curses.A_BOLD),
                    ("  L:", "", row_attr),
                    (leechers_text.rjust(4), "leechers", row_attr | curses.A_BOLD),
                ]
                metadata_width = sum(len(text) for text, _, _ in metadata)
                metadata_start = max(4, curses.COLS - 1 - metadata_width)
                title_start = 3
                marker = "▶ " if selected else "  "
                available_title_width = max(
                    1, metadata_start - title_start - 1 - len(marker)
                )
                cropped_title = crop_segments(
                    title_segments(result.name), available_title_width
                )
                title_segments_for_row = [
                    (marker, "title", row_attr | curses.A_BOLD)
                ] + [(text, palette, row_attr) for text, palette in cropped_title]
                self.draw_segments(
                    3 + row, title_start, title_segments_for_row, metadata_start
                )
                title_end = title_start + sum(
                    len(text) for text, _, _ in title_segments_for_row
                )
                if title_end < metadata_start:
                    self.safe_add(
                        3 + row,
                        title_end,
                        " " * (metadata_start - title_end),
                        row_attr,
                    )
                self.draw_segments(
                    3 + row,
                    metadata_start,
                    metadata,
                )
            self.safe_add(2, 1, "/ new search", self.style("muted", curses.A_DIM))
            self.stdscr.refresh()
            key = self.stdscr.getch()
            if key in (ord("q"), 27):
                return None
            if key == ord("/"):
                return "search"
            if key in (curses.KEY_DOWN, ord("j")):
                self.index = min(self.index + 1, len(self.results) - 1)
            elif key in (curses.KEY_UP, ord("k")):
                self.index = max(self.index - 1, 0)
            elif key in (curses.KEY_NPAGE,):
                self.index = min(self.index + visible, len(self.results) - 1)
            elif key in (curses.KEY_PPAGE,):
                self.index = max(self.index - visible, 0)
            elif key in (curses.KEY_HOME, ord("g")):
                self.index = 0
            elif key in (curses.KEY_END, ord("G")):
                self.index = len(self.results) - 1
            elif key in (curses.KEY_ENTER, 10, 13):
                return self.results[self.index]

    def choose_destination(self, result: Result) -> Path | None:
        choices = [
            ("Movies", Path.home() / "Movies"),
            ("Downloads", Path.home() / "Downloads"),
        ]
        index = 0
        while True:
            self.stdscr.erase()
            self.header(f"Destination for: {result.name}")
            for row, (label, path) in enumerate(choices):
                attr = curses.A_REVERSE if row == index else curses.A_NORMAL
                marker = "▶" if row == index else " "
                self.safe_add(4 + row, 2, f"{marker} {label:<12} {path}", attr)
            self.stdscr.refresh()
            key = self.stdscr.getch()
            if key in (ord("q"), 27):
                return None
            if key in (curses.KEY_DOWN, ord("j"), curses.KEY_UP, ord("k")):
                index = 1 - index
            elif key in (curses.KEY_ENTER, 10, 13):
                return choices[index][1]

    @staticmethod
    def format_rate(value: Any) -> str:
        try:
            rate = float(value)
        except (TypeError, ValueError):
            return "0 B/s"
        units = ["B/s", "KiB/s", "MiB/s", "GiB/s"]
        unit = units[0]
        for unit in units:
            if rate < 1024 or unit == units[-1]:
                break
            rate /= 1024
        return f"{rate:.1f} {unit}"

    @staticmethod
    def open_mpv(target: Path) -> None:
        mpv = shutil.which("mpv")
        if not mpv:
            raise RuntimeError("mpv is not installed or is not on PATH")
        try:
            subprocess.Popen(
                [mpv, "--directory-mode=recursive", str(target)],
                start_new_session=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except OSError as exc:
            raise RuntimeError(f"could not start mpv: {exc}") from exc

    @staticmethod
    def probe_mpv(target: Path) -> None:
        """Confirm that MPV can open and decode the first frame."""
        mpv = shutil.which("mpv")
        if not mpv:
            raise RuntimeError("mpv is not installed or is not on PATH")
        try:
            completed = subprocess.run(
                [
                    mpv,
                    "--no-config",
                    "--no-terminal",
                    "--really-quiet",
                    "--vo=null",
                    "--ao=null",
                    "--frames=1",
                    "--",
                    str(target),
                ],
                check=False,
                capture_output=True,
                timeout=MPV_PROBE_TIMEOUT,
            )
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("MPV probe timed out") from exc
        if completed.returncode != 0:
            detail = completed.stderr.decode(errors="replace").strip().splitlines()
            reason = detail[-1] if detail else "the file is not playable yet"
            raise RuntimeError(f"MPV probe failed: {reason}")

    @staticmethod
    def movie_file_path(
        current: dict[str, Any], file_info: dict[str, Any]
    ) -> Path | None:
        name = str(file_info.get("name") or "")
        if not name.lower().endswith(tuple(VIDEO_EXTENSIONS)):
            return None
        content_path = Path(str(current.get("content_path") or ""))
        if content_path.suffix.lower() in VIDEO_EXTENSIONS:
            return content_path
        save_path = Path(str(current.get("save_path") or ""))
        if name and str(save_path) not in ("", "."):
            return save_path / name
        return None

    def first_movie_file(
        self, qb: QBittorrent, current: dict[str, Any], skipped_file_ids: set[int]
    ) -> tuple[Path | None, float, int]:
        """Return the first video file, progress percentage, and downloaded bytes."""
        torrent_hash = str(current.get("hash") or "")
        if not torrent_hash:
            return None, 0.0, 0
        files = [
            item
            for item in qb.files(torrent_hash)
            if isinstance(item, dict)
            and int(item.get("index", -1)) not in skipped_file_ids
        ]
        video_files = [
            item
            for item in files
            if str(item.get("name") or "").lower().endswith(tuple(VIDEO_EXTENSIONS))
        ]
        if not video_files:
            return None, 0.0, 0
        file_info = min(video_files, key=lambda item: int(item.get("index", 0)))
        target = self.movie_file_path(current, file_info)
        if target is None:
            return None, 0.0, 0
        try:
            progress = float(file_info.get("progress", 0.0)) * 100
        except (TypeError, ValueError):
            progress = 0.0
        try:
            size = int(file_info.get("size", 0))
        except (TypeError, ValueError):
            size = 0
        downloaded = int(size * progress / 100)
        return target, progress, downloaded

    def monitor(
        self,
        qb: QBittorrent,
        result: Result,
        existing_hashes: set[str],
        movie_mode: bool,
    ) -> None:
        selected: dict[str, Any] | None = None
        skipped_file_ids: set[int] = set()
        mpv_requested = False
        mpv_started = False
        mpv_status = ""
        spinner = ("⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏")
        spinner_index = 0
        for _ in range(10):
            torrents = qb.torrents()
            new = [t for t in torrents if t.get("hash") not in existing_hashes]
            if new:
                selected = new[-1]
                break
            time.sleep(0.5)

        while True:
            self.stdscr.erase()
            self.header("Download started — press q to leave it running")
            try:
                qb.verify_peer_safety(
                    self.args.qbit_proxy,
                    self.args.qbit_interface,
                )
            except RuntimeError as exc:
                if selected and selected.get("hash"):
                    try:
                        qb.stop_torrent(str(selected["hash"]))
                    except RuntimeError as stop_exc:
                        raise RuntimeError(
                            f"peer-safety check failed and stopping the torrent also failed: {stop_exc}"
                        ) from exc
                raise RuntimeError(f"peer-safety check failed; torrent stopped: {exc}") from exc
            torrents = qb.torrents()
            if selected:
                torrent_hash = selected.get("hash")
                current = next(
                    (t for t in torrents if t.get("hash") == torrent_hash), selected
                )
            else:
                current = next(
                    (t for t in torrents if t.get("name") == result.name), None
                )

            if movie_mode and current and current.get("hash"):
                try:
                    skipped_file_ids.update(
                        qb.skip_movie_bloat(str(current["hash"]))
                    )
                except RuntimeError:
                    pass

            self.safe_add(3, 2, result.name, curses.A_BOLD)
            if current:
                progress = float(current.get("progress", 0.0)) * 100
                bar_width = max(10, curses.COLS - 10)
                filled = min(bar_width, int(bar_width * progress / 100))
                self.safe_add(
                    5, 2, "[" + "#" * filled + "-" * (bar_width - filled) + "]"
                )
                self.safe_add(
                    6, 2, f"{progress:6.2f}%   {current.get('state', 'unknown')}"
                )
                self.safe_add(
                    8, 2, f"Download: {self.format_rate(current.get('dlspeed'))}"
                )
                self.safe_add(
                    9, 2, f"Uploaded: {self.format_rate(current.get('upspeed'))}"
                )
                self.safe_add(
                    10,
                    2,
                    f"Peers: {current.get('num_leechs', '?')}   Seeds: {current.get('num_seeds', '?')}",
                )
                if movie_mode:
                    if mpv_started:
                        mpv_text = "MPV opened"
                    elif mpv_requested:
                        waiting_for = mpv_status or (
                            f"{MPV_START_FILE_PROGRESS:.1f}% or 20 MB of the first video file"
                        )
                        mpv_text = (
                            f"{spinner[spinner_index]} MPV queued — waiting for "
                            f"{waiting_for}"
                        )
                        spinner_index = (spinner_index + 1) % len(spinner)
                    else:
                        mpv_text = (
                            "M/Enter: open in MPV when the first video file reaches "
                            f"{MPV_START_FILE_PROGRESS:.1f}%"
                        )
                    self.safe_add(12, 2, mpv_text, curses.A_BOLD)
                    if mpv_requested and not mpv_started:
                        target, file_progress, file_downloaded = self.first_movie_file(
                            qb, current, skipped_file_ids
                        )
                        if target is not None and (
                            file_progress >= MPV_START_FILE_PROGRESS
                            or file_downloaded >= MPV_START_FILE_BYTES
                        ):
                            try:
                                self.probe_mpv(target)
                                self.open_mpv(target)
                                mpv_started = True
                            except RuntimeError as exc:
                                mpv_status = str(exc)
                                self.safe_add(13, 2, str(exc), curses.A_BOLD)
                if progress >= 100:
                    self.safe_add(
                        12,
                        2,
                        "Download complete. qBittorrent remains responsible for the torrent.",
                        curses.A_BOLD,
                    )
            else:
                self.safe_add(
                    5, 2, "qBittorrent accepted the torrent; waiting for metadata…"
                )
                if movie_mode:
                    self.safe_add(
                        7,
                        2,
                        "M/Enter: open in MPV when the first video file reaches "
                        f"{MPV_START_FILE_PROGRESS:.1f}% or 20 MB",
                        curses.A_BOLD,
                    )
            self.stdscr.timeout(1000)
            self.stdscr.refresh()
            key = self.stdscr.getch()
            if movie_mode and key in (ord("m"), ord("M"), 10, 13):
                mpv_requested = True
                continue
            if key in (ord("q"), 27):
                self.stdscr.timeout(-1)
                return

    def run(self) -> int:
        while True:
            if not self.results and not self.search():
                return 0
            choice = self.choose_result()
            if choice is None:
                return 0
            if choice == "search":
                if not self.search():
                    return 0
                continue
            assert isinstance(choice, Result)
            destination = self.choose_destination(choice)
            if destination is None:
                continue
            try:
                self.stdscr.erase()
                self.header("Connecting to qBittorrent")
                self.safe_add(4, 2, f"Adding {choice.name} to {destination}…")
                self.stdscr.refresh()
                validate_peer_safety_inputs(
                    self.args.qbit_proxy,
                    self.args.qbit_interface,
                )
                ensure_qbittorrent(self.args.qbit)
                qb = QBittorrent(self.args.qbit, self.args.user, self.password)
                qb.enforce_peer_safety(
                    self.args.qbit_proxy,
                    self.args.qbit_interface,
                )
                before = {str(t.get("hash")) for t in qb.torrents()}
                if choice.magnet:
                    qb.add_magnet(choice.magnet, destination)
                elif choice.torrent_path:
                    qb.add_torrent_file(choice.torrent_path, destination)
                else:
                    raise RuntimeError("selected result has no torrent input")
                self.monitor(
                    qb,
                    choice,
                    before,
                    destination == Path.home() / "Movies",
                )
                return 0
            except Exception as exc:
                self.message("Download failed", str(exc))


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="qbdl",
        description="Search the torrent catalogue and add results through qBittorrent",
    )
    parser.add_argument(
        "--api",
        default=os.environ.get("TPB_API_URL", "https://apibay.org"),
        help="The Pirate Bay-compatible search API base URL",
    )
    direct = parser.add_mutually_exclusive_group()
    direct.add_argument("--magnet", help="full magnet URI from an authorized source")
    direct.add_argument("--torrent", type=Path, help=".torrent file from an authorized source")
    parser.add_argument(
        "--qbit", default=os.environ.get("QBIT_URL", "http://127.0.0.1:8080")
    )
    parser.add_argument("--user", default=os.environ.get("QBIT_USER", "admin"))
    parser.add_argument("--password", default=os.environ.get("QBIT_PASSWORD"))
    parser.add_argument(
        "--tor-socks",
        default=os.environ.get("TOR_SOCKS") or "127.0.0.1:9150",
        help="Tor SOCKS5 address used for catalogue searches",
    )
    parser.add_argument(
        "--tor",
        dest="tor_socks",
        action="store",
        nargs="?",
        const=os.environ.get("TOR_SOCKS") or "127.0.0.1:9150",
        help="use Tor (optionally specify a SOCKS5 address)",
    )
    parser.add_argument(
        "--qbit-proxy",
        default=os.environ.get("QBIT_PROXY"),
        help="optional qBittorrent peer proxy URL",
    )
    parser.add_argument(
        "--qbit-interface",
        default=os.environ.get("QBIT_INTERFACE"),
        help="optional qBittorrent network interface to bind",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.magnet:
        magnet_params(args.magnet)
    if args.torrent:
        args.torrent = args.torrent.expanduser().resolve()
        if not args.torrent.is_file():
            raise RuntimeError(f"torrent file does not exist: {args.torrent}")
        if args.torrent.suffix.lower() != ".torrent":
            raise RuntimeError(f"input is not a .torrent file: {args.torrent}")
    return curses.wrapper(lambda stdscr: TUI(stdscr, args, args.password).run())


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(130)
    except Exception as exc:
        print(f"qbdl: {exc}", file=sys.stderr)
        raise SystemExit(1)
