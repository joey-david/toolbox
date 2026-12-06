#!/usr/bin/env python3
"""Register phone uploads that Immich writes into a shared photo archive folder.

One copy on disk: Immich's storage template writes each upload straight into
the archive's photo folder with a configured prefix (default: immich_), and
the rest of the folder is scanned in place as an Immich external library
(excluding that prefix so nothing appears twice).

This job only registers new files with the archive app (byte digest and
thumbnail). It never moves or deletes anything.
"""
import fcntl
import hashlib
import os
import sys
import time
from pathlib import Path

CLOUD_APP_DIR = Path(os.environ.get("CLOUD_APP_DIR", ".")).expanduser().resolve()
sys.path.insert(0, str(CLOUD_APP_DIR))

from cloud_config import user_id  # noqa: E402
from cloud_storage import area_root, database, record_file  # noqa: E402
from cloud_thumbnails import thumbnail_file  # noqa: E402

OWNER = os.environ.get("ARCHIVE_OWNER", "default")
PREFIX = os.environ.get("IMMICH_PREFIX", "immich_")
SETTLE_SECONDS = int(os.environ.get("SETTLE_SECONDS", "60"))
ARCHIVE_DIR = os.environ.get("ARCHIVE_DIR", "")
STATE_DIR = Path(os.environ.get("STATE_DIR", Path.home() / ".local/state/archive-immich-sync"))


def log(message):
    print(time.strftime("%H:%M:%S"), message, flush=True)


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while chunk := handle.read(1024 * 1024):
            digest.update(chunk)
    return digest.hexdigest()


def register_uploads():
    photos = Path(ARCHIVE_DIR).expanduser() if ARCHIVE_DIR else area_root(OWNER, "photos")
    with database() as connection:
        known = {
            path
            for (path,) in connection.execute(
                "SELECT path FROM objects WHERE owner = ? AND area = 'photos'", (user_id(OWNER),)
            )
        }
    now = time.time()
    registered = 0
    for path in sorted(photos.glob(f"{PREFIX}*")):
        # Immich copies across the bind mount; wait until the file has stopped changing.
        if path.name in known or not path.is_file() or now - path.stat().st_ctime < SETTLE_SECONDS:
            continue
        record_file(OWNER, "photos", path, sha256_file(path))
        try:
            thumbnail_file(OWNER, path, path.name)
        except (OSError, ValueError):
            pass
        registered += 1
    if registered:
        log(f"registered {registered} new phone upload(s) with the archive")


def main():
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    with open(STATE_DIR / "lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return
        register_uploads()


if __name__ == "__main__":
    main()
