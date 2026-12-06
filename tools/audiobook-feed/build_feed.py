#!/usr/bin/env python3
"""Build a private podcast RSS feed from ~/audiobooks for podcast apps.

Each audio file becomes an episode. Files in a subfolder are treated as one
book; "Name Part 3.mp3"-style files at the top level are grouped by name.
Run by audiobook-feed.path whenever ~/audiobooks changes.
"""
import email.utils
import os
import re
import struct
import sys
import time
import zlib
from pathlib import Path
from urllib.parse import quote
from xml.sax.saxutils import escape

library = Path(os.environ.get("AUDIOBOOKS", Path.home() / "audiobooks"))
public = Path(os.environ.get("FEED_PUBLIC_DIR", Path(__file__).resolve().parent / "public"))
base_url = os.environ.get("FEED_BASE_URL", "https://example.com/audiobooks").rstrip("/")
feed_title = os.environ.get("FEED_TITLE", "Audiobooks")
feed_author = os.environ.get("FEED_AUTHOR", "Private Library")
mime_types = {
    ".mp3": "audio/mpeg",
    ".m4a": "audio/x-m4a",
    ".m4b": "audio/x-m4a",
    ".aac": "audio/aac",
    ".wav": "audio/wav",
}


def natural_key(text):
    return [int(part) if part.isdigit() else part.lower() for part in re.split(r"(\d+)", text)]


def wait_until_stable(settle=20):
    """Don't publish files that are still being copied in."""
    def snapshot():
        return {
            p: (s.st_size, s.st_mtime)
            for p in library.rglob("*")
            if p.is_file() and (s := p.stat())
        }
    before = snapshot()
    while True:
        time.sleep(settle)
        after = snapshot()
        if after == before:
            return
        before = after


def mp3_duration(path):
    """Seconds, from the Xing/Info/VBRI frame count or else the CBR bitrate."""
    bitrates = {
        1: [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
        2: [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    }
    rates = {3: [44100, 48000, 32000], 2: [22050, 24000, 16000], 0: [11025, 12000, 8000]}
    size = path.stat().st_size
    with path.open("rb") as stream:
        head = stream.read(10)
        offset = 0
        if head[:3] == b"ID3":
            offset = 10 + (head[6] << 21 | head[7] << 14 | head[8] << 7 | head[9])
            if head[5] & 0x10:
                offset += 10
        stream.seek(offset)
        data = stream.read(64 * 1024)
    for i in range(len(data) - 4):
        if data[i] != 0xFF or data[i + 1] & 0xE0 != 0xE0:
            continue
        version, layer = data[i + 1] >> 3 & 3, data[i + 1] >> 1 & 3
        bitrate_index, rate_index = data[i + 2] >> 4, data[i + 2] >> 2 & 3
        if version == 1 or layer != 1 or bitrate_index in (0, 15) or rate_index == 3:
            continue  # only MPEG layer III
        rate = rates[version][rate_index]
        samples = 1152 if version == 3 else 576
        mono = data[i + 3] >> 6 == 3
        xing = i + 4 + ((17 if mono else 32) if version == 3 else (9 if mono else 17))
        for start in (xing, i + 36):
            tag = data[start:start + 4]
            if tag in (b"Xing", b"Info") and data[start + 7] & 1:
                return struct.unpack(">I", data[start + 8:start + 12])[0] * samples / rate
            if tag == b"VBRI":
                return struct.unpack(">I", data[start + 14:start + 18])[0] * samples / rate
        kbps = bitrates[1 if version == 3 else 2][bitrate_index]
        return (size - offset - i) * 8 / (kbps * 1000)
    return None


def mp4_duration(path):
    """Seconds, from the moov/mvhd atom of an .m4a/.m4b."""
    with path.open("rb") as stream:
        end = path.stat().st_size

        def atoms(start, stop):
            while start + 8 <= stop:
                stream.seek(start)
                length, kind = struct.unpack(">I4s", stream.read(8))
                header = 8
                if length == 1:
                    length, header = struct.unpack(">Q", stream.read(8))[0], 16
                elif length == 0:
                    length = stop - start
                if length < header:
                    return
                yield kind, start + header, start + length
                start += length

        for kind, body, stop in atoms(0, end):
            if kind != b"moov":
                continue
            for kind, body, _ in atoms(body, stop):
                if kind == b"mvhd":
                    stream.seek(body)
                    version = stream.read(1)[0]
                    stream.seek(body + (20 if version == 1 else 12))
                    if version == 1:
                        scale, duration = struct.unpack(">IQ", stream.read(12))
                    else:
                        scale, duration = struct.unpack(">II", stream.read(8))
                    return duration / scale if scale else None
    return None


def duration_of(path):
    try:
        return mp3_duration(path) if path.suffix.lower() == ".mp3" else mp4_duration(path)
    except (OSError, struct.error, IndexError):
        return None


def hms(seconds):
    seconds = round(seconds)
    return f"{seconds // 3600}:{seconds // 60 % 60:02d}:{seconds % 60:02d}"


def write_cover(path, size=1400):
    """A plain gradient PNG; podcast apps want a square JPEG/PNG >= 1400px."""
    rows = []
    for y in range(size):
        row = bytearray([0])
        for x in range(size):
            t = (x + y) / (2 * size)
            row += bytes((int(40 + 60 * t), int(30 + 40 * t), int(90 + 120 * t)))
        rows.append(bytes(row))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
        + chunk(b"IEND", b"")
    )
    path.write_bytes(png)


def episodes():
    files = sorted(
        (
            p for p in library.rglob("*")
            if p.is_file() and p.suffix.lower() in mime_types
            and not any(part.startswith(".") for part in p.relative_to(library).parts)
        ),
        key=lambda p: natural_key(str(p.relative_to(library))),
    )

    def book(path):
        relative = path.relative_to(library)
        if len(relative.parts) > 1:
            return relative.parts[0]
        stem = re.sub(r"\s*\(\d+\)$", "", path.stem)
        return re.sub(r"[\s_-]*(part|pt|disc|cd|chapter|ch)?[\s_.-]*\d+$", "", stem, flags=re.I) or stem

    groups = {}
    for path in files:
        groups.setdefault(book(path), []).append(path)
    for name, paths in groups.items():
        # Parts of a book share the time its first file arrived, so they stay in order.
        added = min(p.stat().st_mtime for p in paths)
        for index, path in enumerate(paths):
            relative = path.relative_to(library)
            title = re.sub(r"\s*\(\d+\)$", "", path.stem).replace("_", " ")
            if len(relative.parts) > 1:
                title = f"{relative.parts[0]} — {title}"
            yield {
                "path": path,
                "relative": relative.as_posix(),
                "title": title,
                "book": name,
                "published": added + index * 60,
            }


def build():
    public.mkdir(parents=True, exist_ok=True)
    cover = public / "cover.png"
    if not cover.exists():
        write_cover(cover)
    items = []
    for episode in sorted(episodes(), key=lambda e: e["published"], reverse=True):
        path, stat = episode["path"], episode["path"].stat()
        url = f"{base_url}/files/{quote(episode['relative'])}"
        duration = duration_of(path)
        items.append(
            f"""    <item>
      <title>{escape(episode['title'])}</title>
      <itunes:title>{escape(episode['title'])}</itunes:title>
      <description>{escape(episode['book'])}</description>
      <guid isPermaLink="false">audiobooks:{escape(episode['relative'])}</guid>
      <pubDate>{email.utils.formatdate(episode['published'], usegmt=True)}</pubDate>
      <enclosure url="{escape(url)}" length="{stat.st_size}" type="{mime_types[path.suffix.lower()]}"/>
"""
            + (f"      <itunes:duration>{hms(duration)}</itunes:duration>\n" if duration else "")
            + "    </item>"
        )
    feed = f"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
  <channel>
    <title>{escape(feed_title)}</title>
    <link>{escape(base_url)}/</link>
    <description>Private audiobook feed.</description>
    <language>en</language>
    <itunes:author>{escape(feed_author)}</itunes:author>
    <itunes:image href="{escape(base_url)}/cover.png"/>
    <itunes:explicit>false</itunes:explicit>
    <itunes:block>Yes</itunes:block>
    <itunes:type>episodic</itunes:type>
{chr(10).join(items)}
  </channel>
</rss>
"""
    target = public / "feed.xml"
    if target.exists() and target.read_text() == feed:
        return len(items), False
    temporary = target.with_suffix(".tmp")
    temporary.write_text(feed)
    temporary.replace(target)
    return len(items), True


if __name__ == "__main__":
    if "--now" not in sys.argv:
        wait_until_stable()
    count, changed = build()
    print(f"{count} episodes, feed {'updated' if changed else 'unchanged'}")
