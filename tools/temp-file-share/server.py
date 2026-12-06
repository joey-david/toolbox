#!/usr/bin/env python3
"""Serve PIN-protected file uploads and temporary expiring file links."""

import argparse
import errno
from email import policy
from email.parser import BytesParser
import fcntl
import hashlib
import hmac
import json
import mimetypes
import os
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
from functools import lru_cache
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlencode, urlparse


DATA_DIR = Path(os.environ.get("SHARE_STORAGE", Path.home() / ".local/share/temp-file-share"))
LEGACY_DIR = DATA_DIR / ".links"
UPLOAD_TEMP_DIR = DATA_DIR / ".tmp"
PAGE_PATH = Path(__file__).with_name("index.html")
THUMBNAIL_DIR = Path(os.environ.get("SHARE_THUMBNAILS", PAGE_PATH.parent / ".cache/thumbnails"))
TOKEN = re.compile(r"^[a-f0-9]{32}$")
EXPIRY_SECONDS = int(os.environ.get("SHARE_EXPIRY_SECONDS", str(24 * 60 * 60)))
MAX_UPLOAD_BYTES = 100 * 1024**3
MIN_FREE_BYTES = 512 * 1024**2
LEGACY_MULTIPART_LIMIT = 16 * 1024**2
UPLOAD_CHUNK_BYTES = 1024 * 1024
THUMBNAIL_SIZE = 240
UPLOAD_PIN = os.environ.get("SHARE_UPLOAD_PIN", "")
THUMBNAIL_LOCK = threading.Lock()


def read_meta(path):
    try:
        return json.loads(path.read_text())
    except (OSError, json.JSONDecodeError):
        return None


def write_meta(path, meta):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as handle:
        json.dump(meta, handle)
        handle.write("\n")
        temp_name = handle.name
    os.replace(temp_name, path)


def remove_expired():
    if not DATA_DIR.exists():
        return
    now = time.time()
    if UPLOAD_TEMP_DIR.is_dir():
        for path in UPLOAD_TEMP_DIR.iterdir():
            if path.is_file() and now - path.stat().st_mtime >= EXPIRY_SECONDS:
                path.unlink(missing_ok=True)
    if LEGACY_DIR.is_dir():
        for directory in LEGACY_DIR.iterdir():
            if not directory.is_dir() or not TOKEN.fullmatch(directory.name):
                continue
            meta = read_meta(directory / "meta.json")
            if meta and not meta.get("permanent") and meta.get("first_accessed_at"):
                if now - meta["first_accessed_at"] >= EXPIRY_SECONDS:
                    shutil.rmtree(directory)


def commit_upload(temporary_path, filename):
    filename = Path(filename).name or "upload"
    stem = Path(filename).stem
    suffix = Path(filename).suffix
    destination = DATA_DIR / filename
    copy_number = 2
    while True:
        try:
            os.link(temporary_path, destination)
            break
        except FileExistsError:
            destination = DATA_DIR / f"{stem} ({copy_number}){suffix}"
            copy_number += 1
    temporary_path.unlink()
    destination.chmod(0o600)
    return destination


@lru_cache(maxsize=1)
def ffmpeg_executable():
    configured = os.environ.get("SHARE_FFMPEG")
    if configured and os.access(configured, os.X_OK):
        return configured
    return shutil.which("ffmpeg")


def video_thumbnail(identifier, source):
    key = hashlib.sha256(identifier.encode("utf-8")).hexdigest()
    target = THUMBNAIL_DIR / f"{key}.jpg"
    with THUMBNAIL_LOCK:
        if target.is_file() and target.stat().st_mtime_ns >= source.stat().st_mtime_ns:
            return target
        ffmpeg = ffmpeg_executable()
        if not ffmpeg:
            raise ValueError("Video thumbnail support is unavailable")
        THUMBNAIL_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=THUMBNAIL_DIR, suffix=".jpg", delete=False) as temporary:
            temporary_path = Path(temporary.name)
        try:
            for seek in ("1", "0"):
                try:
                    result = subprocess.run(
                        [
                            ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-threads", "1",
                            "-ss", seek, "-i", str(source), "-map", "0:v:0", "-frames:v", "1", "-an",
                            "-vf", f"scale={THUMBNAIL_SIZE}:{THUMBNAIL_SIZE}:force_original_aspect_ratio=decrease",
                            "-q:v", "5", "-f", "image2", "-y", str(temporary_path),
                        ],
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        timeout=30,
                    )
                except (OSError, subprocess.TimeoutExpired):
                    continue
                if result.returncode == 0 and temporary_path.stat().st_size:
                    os.replace(temporary_path, target)
                    return target
            raise ValueError("Could not create video thumbnail")
        finally:
            temporary_path.unlink(missing_ok=True)


def check_pin(candidate):
    if not UPLOAD_PIN:
        return None
    return hmac.compare_digest(candidate.encode("utf-8"), UPLOAD_PIN.encode("utf-8"))


class ShareServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64


class IPv6ShareServer(ShareServer):
    address_family = socket.AF_INET6


class ShareHandler(BaseHTTPRequestHandler):
    def request_path(self):
        path = urlparse(self.path).path.rstrip("/")
        if path.startswith("/upload/"):
            path = path.removeprefix("/upload")
        return path

    def do_POST(self):
        path = self.request_path()
        if path == "/api/unlock":
            length = int(self.headers.get("Content-Length", "0"))
            pin = parse_qs(self.rfile.read(length).decode()).get("pin", [""])[0]
            ok = check_pin(pin)
            if ok is None:
                self.send_json(HTTPStatus.SERVICE_UNAVAILABLE, {"error": "No upload PIN is configured on the server."})
            elif ok:
                self.send_json(HTTPStatus.OK, {"unlocked": True})
            else:
                self.send_json(HTTPStatus.FORBIDDEN, {"error": "Incorrect PIN."})
            return
        if path == "/api/upload":
            self.receive_stream_upload()
            return
        if path in ("", "/upload"):
            self.receive_upload()
            return
        self.send_error(HTTPStatus.NOT_FOUND)

    def do_GET(self):
        path = self.request_path()
        if path.startswith("/files/"):
            filename = unquote(path.removeprefix("/files/"))
            self.path = "/api/view?" + urlencode({"id": "f:" + filename})
            self.serve_public_file(False)
            return
        if path in ("", "/upload"):
            self.serve_upload_page()
            return
        if path == "/api/files":
            self.send_json(HTTPStatus.OK, {"items": self.public_files()})
            return
        if path == "/api/thumb":
            self.serve_thumbnail()
            return
        if path in {"/api/view", "/api/download"}:
            self.serve_public_file(path == "/api/download")
            return
        self.serve_file(send_body=True)

    def do_HEAD(self):
        self.serve_file(send_body=False)

    def log_message(self, format, *args):
        print("%s - %s" % (self.address_string(), format % args), flush=True)

    def public_files(self):
        records = []
        if DATA_DIR.is_dir():
            for path in DATA_DIR.iterdir():
                if path.is_file() and not path.name.startswith("."):
                    records.append(self.file_record(f"f:{path.name}", path, path.name))
        return sorted(records, key=lambda item: item["modified"], reverse=True)

    @staticmethod
    def legacy_expired(meta):
        first_accessed = meta.get("first_accessed_at")
        return bool(first_accessed and not meta.get("permanent") and time.time() - first_accessed >= EXPIRY_SECONDS)

    @staticmethod
    def file_record(identifier, path, name):
        content_type = mimetypes.guess_type(name)[0] or "application/octet-stream"
        return {
            "id": identifier,
            "name": name,
            "size": path.stat().st_size,
            "modified": path.stat().st_mtime,
            "type": content_type,
            "media": "video" if content_type.startswith("video/") else "image" if content_type.startswith("image/") else "",
        }

    def public_path(self, identifier):
        if identifier.startswith("f:"):
            name = identifier[2:]
            path = DATA_DIR / name
            if Path(name).name != name or name.startswith(".") or not path.is_file():
                return None
            return path, name, mimetypes.guess_type(name)[0] or "application/octet-stream"
        if identifier.startswith("s:") and TOKEN.fullmatch(identifier[2:]):
            directory = LEGACY_DIR / identifier[2:]
            meta = read_meta(directory / "meta.json") or {}
            path = directory / "content"
            if not path.is_file() or self.legacy_expired(meta):
                return None
            name = meta.get("filename", directory.name)
            return path, name, mimetypes.guess_type(name)[0] or "application/octet-stream"
        return None

    def serve_public_file(self, attachment):
        query = parse_qs(urlparse(self.path).query)
        target = self.public_path(query.get("id", [""])[0])
        if not target:
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        path, name, content_type = target
        size = path.stat().st_size
        start = 0
        end = size - 1
        range_header = self.headers.get("Range")
        if range_header:
            match = re.fullmatch(r"bytes=(\d*)-(\d*)", range_header)
            if not match:
                self.send_error(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                return
            start_text, end_text = match.groups()
            if start_text:
                start = int(start_text)
                if end_text:
                    end = int(end_text)
            elif end_text:
                start = max(0, size - int(end_text))
            else:
                self.send_error(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                return
            if start >= size or end < start:
                self.send_response(HTTPStatus.REQUESTED_RANGE_NOT_SATISFIABLE)
                self.send_header("Content-Range", f"bytes */{size}")
                self.end_headers()
                return
            end = min(end, size - 1)
            self.send_response(HTTPStatus.PARTIAL_CONTENT)
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        else:
            self.send_response(HTTPStatus.OK)
        length = end - start + 1
        self.send_header("Content-Type", content_type)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if attachment:
            safe_name = name.replace('"', "")
            self.send_header("Content-Disposition", f'attachment; filename="{safe_name}"')
        self.end_headers()
        try:
            with path.open("rb") as source:
                source.seek(start)
                remaining = length
                while remaining:
                    chunk = source.read(min(64 * 1024, remaining))
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    remaining -= len(chunk)
        except (BrokenPipeError, ConnectionResetError):
            return

    def serve_thumbnail(self):
        query = parse_qs(urlparse(self.path).query)
        identifier = query.get("id", [""])[0]
        resolved = self.public_path(identifier)
        if not resolved or not resolved[2].startswith("video/"):
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        try:
            thumbnail = video_thumbnail(identifier, resolved[0])
            encoded = thumbnail.read_bytes()
        except (OSError, ValueError):
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "image/jpeg")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Cache-Control", "private, max-age=31536000, immutable")
        try:
            self.end_headers()
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            return

    def serve_upload_page(self):
        try:
            encoded = PAGE_PATH.read_bytes()
        except OSError:
            self.send_error(HTTPStatus.INTERNAL_SERVER_ERROR)
            return
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Cache-Control", "no-store, max-age=0")
        self.send_header("Pragma", "no-cache")
        try:
            self.end_headers()
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            return

    def receive_stream_upload(self):
        temporary_path = None
        ok = check_pin(self.headers.get("X-Upload-Pin", ""))
        if ok is None:
            self.close_connection = True
            self.send_json(HTTPStatus.SERVICE_UNAVAILABLE, {"error": "No upload PIN is configured on the server."})
            return
        if not ok:
            self.close_connection = True
            self.send_json(HTTPStatus.FORBIDDEN, {"error": "Incorrect PIN."})
            return
        try:
            content_length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            content_length = -1
        if content_length < 0:
            self.close_connection = True
            self.send_json(HTTPStatus.LENGTH_REQUIRED, {"error": "The browser did not provide the file size."})
            return
        if content_length > MAX_UPLOAD_BYTES:
            self.close_connection = True
            self.send_json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {"error": "This file is larger than the 100 GB upload limit."})
            return
        available = shutil.disk_usage(DATA_DIR).free
        if content_length + MIN_FREE_BYTES > available:
            self.close_connection = True
            self.send_json(HTTPStatus.INSUFFICIENT_STORAGE, {"error": "There is not enough free space to save this file."})
            return
        filename = parse_qs(urlparse(self.path).query).get("filename", [""])[0]
        if not filename:
            self.close_connection = True
            self.send_json(HTTPStatus.BAD_REQUEST, {"error": "The file name is missing."})
            return

        try:
            with tempfile.NamedTemporaryFile(dir=UPLOAD_TEMP_DIR, prefix=".upload-", delete=False) as temporary:
                temporary_path = Path(temporary.name)
                remaining = content_length
                while remaining:
                    chunk = self.rfile.read(min(UPLOAD_CHUNK_BYTES, remaining))
                    if not chunk:
                        raise ValueError("Upload stopped before all bytes arrived.")
                    temporary.write(chunk)
                    remaining -= len(chunk)
            destination = commit_upload(temporary_path, filename)
            temporary_path = None
            self.send_json(HTTPStatus.CREATED, {
                "message": f"Uploaded {destination.name}.",
                "filename": destination.name,
                "id": f"f:{destination.name}",
            })
        except (BrokenPipeError, ConnectionResetError):
            if temporary_path:
                temporary_path.unlink(missing_ok=True)
        except ValueError as error:
            if temporary_path:
                temporary_path.unlink(missing_ok=True)
            self.send_json(HTTPStatus.BAD_REQUEST, {"error": str(error)})
        except OSError as error:
            if temporary_path:
                temporary_path.unlink(missing_ok=True)
            status = HTTPStatus.INSUFFICIENT_STORAGE if error.errno == errno.ENOSPC else HTTPStatus.INTERNAL_SERVER_ERROR
            message = "The server ran out of space while saving this file." if error.errno == errno.ENOSPC else "The server could not save this file."
            self.send_json(status, {"error": message})

    def receive_upload(self):
        temporary_path = None
        try:
            content_length = int(self.headers.get("Content-Length", "0"))
            if content_length > LEGACY_MULTIPART_LIMIT:
                self.close_connection = True
                self.send_json(HTTPStatus.REQUEST_ENTITY_TOO_LARGE, {
                    "error": "This upload client is outdated. Refresh the page and try again."
                })
                return
            body = self.rfile.read(content_length)
            if len(body) != content_length:
                raise ValueError("Upload stopped before all bytes arrived.")
            message = BytesParser(policy=policy.default).parsebytes(
                b"MIME-Version: 1.0\r\nContent-Type: "
                + self.headers.get("Content-Type", "").encode("ascii")
                + b"\r\n\r\n" + body
            )
            fields = {
                part.get_param("name", header="content-disposition"): part
                for part in message.iter_parts()
                if part.get_param("name", header="content-disposition")
            }
            pin = fields.get("pin").get_content() if fields.get("pin") else ""
            upload = fields.get("file")
            filename = upload.get_filename() if upload else None
            ok = check_pin(pin)
            if ok is None:
                self.send_json(HTTPStatus.SERVICE_UNAVAILABLE, {"error": "No upload PIN is configured on the server."})
                return
            if not ok:
                self.send_json(HTTPStatus.FORBIDDEN, {"error": "Incorrect PIN."})
                return
            if not upload or not filename:
                self.send_json(HTTPStatus.BAD_REQUEST, {"error": "Choose a file first."})
                return

            with tempfile.NamedTemporaryFile(dir=UPLOAD_TEMP_DIR, prefix=".upload-", delete=False) as temporary:
                temporary.write(upload.get_payload(decode=True) or b"")
                temporary_path = Path(temporary.name)
            destination = commit_upload(temporary_path, filename)
            temporary_path = None
            self.send_json(HTTPStatus.CREATED, {
                "message": f"Uploaded {destination.name}.",
                "filename": destination.name,
                "id": f"f:{destination.name}",
            })
        except (OSError, ValueError, TypeError):
            if temporary_path:
                temporary_path.unlink(missing_ok=True)
            self.send_json(HTTPStatus.INTERNAL_SERVER_ERROR, {"error": "The upload could not be saved."})

    def send_json(self, status, payload):
        encoded = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(encoded)))
        self.send_header("Cache-Control", "no-store")
        try:
            self.end_headers()
            self.wfile.write(encoded)
        except (BrokenPipeError, ConnectionResetError):
            return

    def serve_file(self, send_body):
        token = urlparse(self.path).path.removeprefix("/share/").strip("/")
        if not TOKEN.fullmatch(token):
            self.send_error(HTTPStatus.NOT_FOUND)
            return

        directory = LEGACY_DIR / token
        meta_path = directory / "meta.json"
        lock_path = directory / ".lock"
        try:
            with lock_path.open("a+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                meta = read_meta(meta_path)
                if not meta:
                    self.send_error(HTTPStatus.NOT_FOUND)
                    return
                first_accessed = meta.get("first_accessed_at")
                if not meta.get("permanent") and first_accessed:
                    if time.time() - first_accessed >= EXPIRY_SECONDS:
                        self.send_error(HTTPStatus.GONE, "This link has expired.")
                        return
                if not first_accessed:
                    meta["first_accessed_at"] = time.time()
                    write_meta(meta_path, meta)
        except OSError:
            self.send_error(HTTPStatus.NOT_FOUND)
            return

        content = directory / "content"
        if not content.is_file():
            self.send_error(HTTPStatus.NOT_FOUND)
            return
        content_type = mimetypes.guess_type(meta.get("filename", ""))[0] or "application/octet-stream"
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(content.stat().st_size))
        if not (content_type.startswith(("image/", "video/")) or content_type == "application/pdf"):
            filename = meta.get("filename", "download").replace('"', "")
            self.send_header("Content-Disposition", f'attachment; filename="{filename}"')
        self.end_headers()
        if send_body:
            try:
                with content.open("rb") as source:
                    shutil.copyfileobj(source, self.wfile)
            except (BrokenPipeError, ConnectionResetError):
                return


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=6084)
    parser.add_argument("--cleanup", action="store_true")
    args = parser.parse_args()
    if args.cleanup:
        remove_expired()
        return
    DATA_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    UPLOAD_TEMP_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    remove_expired()
    server_class = IPv6ShareServer if ":" in args.bind else ShareServer
    server_class((args.bind, args.port), ShareHandler).serve_forever()


if __name__ == "__main__":
    main()
