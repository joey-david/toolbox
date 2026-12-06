"""bassline — isolate the bass from a song and transcribe it to tab + notation.

  bassline run song.mp3            full pipeline → out/song/
  bassline run out/song            re-run after editing out/song/hints.toml (cached steps skipped)
  bassline render out/song         re-render after hand-editing out/song/notes.csv
  bassline view out/song           open the practice viewer (score + synced audio)
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

from . import hints as H


def _slug(p: Path) -> str:
    return re.sub(r"[^A-Za-z0-9_-]+", "-", p.stem).strip("-").lower() or "song"


def _workdir(target: Path, out_root: Path) -> tuple[Path, Path | None]:
    """(workdir, source audio or None if target is an existing workdir)."""
    if target.is_dir():
        if not (target / "source.json").exists():
            sys.exit(f"{target} is not a bassline folder (no source.json)")
        return target, None
    if not target.exists():
        sys.exit(f"no such file: {target}")
    return out_root / _slug(target), target


def _crop_offset(h: H.Hints) -> float:
    return float(h.start or 0.0)


def cmd_run(args) -> None:
    work, src = _workdir(Path(args.target), Path(args.out))
    work.mkdir(parents=True, exist_ok=True)
    for d in ("stems", "analysis", "viewer"):
        (work / d).mkdir(exist_ok=True)
    meta_p = work / "source.json"
    if src is not None:
        prev = json.loads(meta_p.read_text()) if meta_p.exists() else {}
        if prev.get("source") != str(src.resolve()):
            meta_p.write_text(json.dumps({"source": str(src.resolve())}))
    source = Path(json.loads(meta_p.read_text())["source"])
    hints_p = work / "hints.toml"
    h = H.load(hints_p)
    for k in ("start", "end", "tuning", "bpm", "key", "time_signature"):
        v = getattr(args, k, None)
        if v is not None:
            setattr(h, k, v)
    if args.model:
        h.models = args.model
    if h.title is None:
        h.title = source.stem

    from . import analysis, separate

    T = time.time()
    legacy = (work / "stems" / "bass_raw.wav").exists()
    separate.migrate_legacy(work)
    crop = {"start": h.start, "end": h.end, "source": str(source)}
    sep_key = {"models": h.models, **crop}
    if legacy:  # analysis from the old version is still valid: adopt it instead of recomputing
        for f, k in (("beats.json", crop), ("chroma.npy", crop), ("f0.npz", sep_key)):
            if (work / "analysis" / f).exists():
                analysis._stamp(work / "analysis" / f, k)

    # The decoded mix only lives for this run (re-decoding an mp3 takes a second).
    with tempfile.TemporaryDirectory(prefix="bassline-") as tmp:
        mix = Path(tmp) / "mix.wav"
        print("• decoding audio")
        separate.prepare_mix(source, mix, h.start, h.end)
        cached = (work / "stems" / "bass_raw.flac").exists() and separate._key_ok(work / "stems" / "bass_raw.json", sep_key)
        print("• separating bass" + (" (cached)" if cached else ""))
        raw = separate.separate(mix, work, h.models, crop)
        separate.finalize_stems(mix, raw, work, h.silent, _crop_offset(h), sep_key)
        print("• tracking beats")
        beats = analysis.beats(mix, work, crop)
        analysis.chroma(mix, work, crop)
    print("• tracking pitch (CREPE)")
    feat = analysis.f0(raw, work, sep_key)

    from . import transcribe

    notes, info = transcribe.segment(feat, h, _crop_offset(h))
    csv_p, stamp = work / "notes.csv", work / "analysis" / "notes_written"
    if csv_p.exists() and stamp.exists() and csv_p.stat().st_mtime > stamp.stat().st_mtime + 1:
        bak = work / f"notes.edited-{time.strftime('%Y%m%d-%H%M%S')}.csv"
        shutil.copy(csv_p, bak)
        print(f"  your edited notes.csv was saved as {bak.name} (run regenerates notes.csv)")
    transcribe.write_csv(csv_p, notes)
    stamp.touch()
    print(f"• {len(notes)} notes detected  (recording tuned {info['tuning_cents']:+.0f} cents from A440)")

    detected = render(work, h, notes, beats)
    detected["tuning_cents"] = f"{info['tuning_cents']:+.0f}"
    if not hints_p.exists():
        H.write_template(hints_p, h, detected)
    print(f"done in {time.time() - T:.0f}s → {work}")
    _summary(work, detected)
    if args.view:
        cmd_view(argparse.Namespace(target=str(work), port=args.port))


def render(work: Path, h: H.Hints, notes, beats: dict) -> dict:
    from . import export, score
    from . import transcribe as tr

    offset = _crop_offset(h)
    tuning = h.tuning_midi()
    if not notes:
        sys.exit("no notes found — try lowering `voicing` / `gate_db` in hints.toml, or another model")
    grid, ginfo = score.build_grid(beats, h, notes[0].start, notes[-1].end, offset)
    q, trip = score.quantize(notes, grid, h)
    score.assign_frets(q, tuning, h.max_fret, h.position)
    if h.key:
        tonic, minor = score.parse_key(h.key)
    else:
        ch = work / "analysis" / "chroma.npy"
        tonic, minor = score.estimate_key(q, np.load(ch) if ch.exists() else None)
    fifths = score.key_fifths(tonic, minor)
    n_bars = (len(grid.beat_times) + grid.bpb - 1) // grid.bpb
    last_tick = max(n.tick + n.dur for n in q)
    n_bars = min(n_bars, last_tick // (grid.bpb * score.TPB) + 1)
    bars = score.bar_chunks(q, trip, grid.bpb, n_bars)

    export.write_gp5(work / "bass.gp5", bars, tuning, grid.bpb, grid.bpm, fifths, minor, h.title or "", h.max_fret)
    (work / "tab.txt").write_text(export.ascii_tab(bars, tuning, grid))
    export.write_midi(work / "bass.mid", q, grid)

    key_name = f"{score.KEY_NAMES[tonic]} {'minor' if minor else 'major'}"
    viewer_data = {
        "title": h.title, "grid": export.to_jsonable_grid(grid), "offset": offset,
        "key": key_name, "tuning": [tr.Note(0, 0, p).name for p in tuning],
        "notes": [{"t": n.src.start, "e": n.src.end, "p": n.pitch, "s": n.string, "f": n.fret, "tick": n.tick, "dur": n.dur} for n in q],
    }
    (work / "viewer" / "data.json").write_text(json.dumps(viewer_data))
    _viewer_assets(work)
    first_db = float(grid.beat_times[0])
    return {
        "bpm": f"{grid.bpm:.1f}", "time_signature": ginfo["time_signature"], "key": key_name,
        "first_downbeat": f"{first_db:.2f}", "bars": str(n_bars),
        "triplet_beats": str(sum(trip)),
    }


def _viewer_assets(work: Path) -> None:
    from .viewer import write_viewer

    write_viewer(work / "viewer" / "index.html")  # reads ../stems/*.m4a and ../bass.gp5


def _summary(work: Path, d: dict) -> None:
    print(f"  tempo ≈ {d['bpm']} bpm, {d['time_signature']}, key {d['key']}, {d['bars']} bars, "
          f"bar 1 at {d['first_downbeat']}s, {d['triplet_beats']} triplet beats")
    print(f"  {work}/bass.gp5   tab + notation (MuseScore, TuxGuitar, Guitar Pro)")
    print(f"  {work}/tab.txt    ASCII tab")
    print(f"  {work}/bass.mid   MIDI, tempo-mapped to the recording")
    print(f"  {work}/stems/     bass.m4a, backing.m4a (play-along, bass removed)")
    print(f"  {work}/notes.csv  editable notes → `bassline render {work}`")
    print(f"  {work}/hints.toml everything you can tell it → `bassline run {work}`")


def cmd_render(args) -> None:
    from . import transcribe

    work, _ = _workdir(Path(args.target), Path("out"))
    h = H.load(work / "hints.toml")
    if h.title is None:
        h.title = Path(json.loads((work / "source.json").read_text())["source"]).stem
    beats = json.loads((work / "analysis" / "beats.json").read_text())
    notes = transcribe.read_csv(work / "notes.csv")
    d = render(work, h, notes, beats)
    _summary(work, d)


def cmd_view(args) -> None:
    import functools
    import http.server
    import threading
    import webbrowser

    work, _ = _workdir(Path(args.target), Path("out"))
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(work))
    http.server.ThreadingHTTPServer.allow_reuse_address = True
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), handler)
    url = f"http://127.0.0.1:{srv.server_address[1]}/viewer/"
    print(f"viewer at {url}  (Ctrl-C to stop)")
    threading.Timer(0.5, lambda: webbrowser.open(url)).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


def main() -> None:
    p = argparse.ArgumentParser(prog="bassline", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run", help="separate + transcribe (song file or existing out/ folder)")
    r.add_argument("target")
    r.add_argument("--out", default="out", help="root folder for results (default ./out)")
    r.add_argument("--start", type=float)
    r.add_argument("--end", type=float)
    r.add_argument("--tuning", help="standard, drop-d, 5-string, … or 'B0 E1 A1 D2 G2'")
    r.add_argument("--bpm", type=float)
    r.add_argument("--key")
    r.add_argument("--time-signature", dest="time_signature")
    r.add_argument("--model", action="append", help="separation model (repeat to ensemble)")
    r.add_argument("--view", action="store_true", help="open the viewer when done")
    r.add_argument("--port", type=int, default=8765)
    r.set_defaults(fn=cmd_run)
    s = sub.add_parser("render", help="rebuild tab/score from a hand-edited notes.csv")
    s.add_argument("target")
    s.set_defaults(fn=cmd_render)
    v = sub.add_parser("view", help="open the practice viewer")
    v.add_argument("target")
    v.add_argument("--port", type=int, default=8765)
    v.set_defaults(fn=cmd_view)
    args = p.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
