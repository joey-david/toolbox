"""Bass stem extraction with python-audio-separator (BS-RoFormer / Demucs / MDX models).

Disk policy: the decoded mix is a temp file; the separation cache is one 16-bit FLAC
(lossless so mix − bass stays sample-exact); user-facing stems are compact AAC.
"""

from __future__ import annotations

import json
import logging
import shutil
import subprocess
import tempfile
from pathlib import Path

import numpy as np
import soundfile as sf

MODEL_DIR = Path.home() / ".cache" / "bassline" / "models"
SR = 44100
AAC_BITRATE = "96k"


def prepare_mix(src: Path, dst: Path, start: float | None, end: float | None) -> None:
    """Decode anything ffmpeg understands to 44.1 kHz stereo 16-bit WAV, optionally cropped."""
    cmd = ["ffmpeg", "-v", "error", "-y"]
    if start:
        cmd += ["-ss", f"{start}"]
    if end:
        cmd += ["-to", f"{end}"]
    cmd += ["-i", str(src), "-ac", "2", "-ar", str(SR), "-c:a", "pcm_s16le", str(dst)]
    subprocess.run(cmd, check=True)


def _run_model(mix: Path, model: str, out_dir: Path) -> Path:
    from audio_separator.separator import Separator

    out_dir.mkdir(parents=True, exist_ok=True)
    sep = Separator(
        log_level=logging.WARNING,
        model_file_dir=str(MODEL_DIR),
        output_dir=str(out_dir),
        output_format="WAV",
        output_single_stem="Bass",
    )
    sep.load_model(model_filename=model)
    outputs = sep.separate(str(mix))
    bass = [o for o in outputs if "(bass)" in o.lower()]
    if not bass:
        raise RuntimeError(f"{model} produced no bass stem (got {outputs}); pick a model with a bass output")
    return out_dir / Path(bass[0]).name


def _key_ok(meta: Path, key: dict) -> bool:
    return meta.exists() and json.loads(meta.read_text()) == key


def separate(mix: Path, work: Path, models: list[str], crop_key: dict) -> Path:
    """Return path to the raw (ungated) bass stem, cached per models + source/crop."""
    raw = work / "stems" / "bass_raw.flac"
    meta = work / "stems" / "bass_raw.json"
    key = {"models": models, **crop_key}
    if raw.exists() and _key_ok(meta, key):
        return raw

    mixture, sr = sf.read(mix, dtype="float32", always_2d=True)
    acc = np.zeros_like(mixture)
    with tempfile.TemporaryDirectory(prefix="bassline-") as tmp:
        for m in models:
            print(f"  separating with {m} …", flush=True)
            stem_path = _run_model(mix, m, Path(tmp) / m)
            stem, ssr = sf.read(stem_path, dtype="float32", always_2d=True)
            assert ssr == sr, (ssr, sr)
            n = min(len(stem), len(acc))
            acc[:n] += stem[:n, :2] if stem.shape[1] >= 2 else np.repeat(stem[:n], 2, axis=1)
            stem_path.unlink()
    acc /= len(models)
    sf.write(raw, np.clip(acc, -1, 1), sr, subtype="PCM_16")
    meta.write_text(json.dumps(key))
    return raw


def _range_mask(n: int, sr: int, ranges: list[list[float]], offset: float, fade: float = 0.03) -> np.ndarray:
    """1 where kept, 0 inside ranges (song time), short linear fades at the edges."""
    g = np.ones(n, dtype=np.float32)
    f = int(fade * sr)
    for a, b in ranges:
        i, j = int((a - offset) * sr), int((b - offset) * sr)
        i, j = max(i, 0), min(j, n)
        if j <= i:
            continue
        g[i:j] = 0
        if f:
            lo = max(i - f, 0)
            g[lo:i] = np.minimum(g[lo:i], np.linspace(1, 0, i - lo, dtype=np.float32))
            hi = min(j + f, n)
            g[j:hi] = np.minimum(g[j:hi], np.linspace(0, 1, hi - j, dtype=np.float32))
    return g


def _to_aac(x: np.ndarray, sr: int, dst: Path) -> None:
    with tempfile.NamedTemporaryFile(suffix=".wav") as tmp:
        sf.write(tmp.name, x, sr, subtype="PCM_16")
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", tmp.name, "-c:a", "aac", "-b:a", AAC_BITRATE,
                        "-movflags", "+faststart", str(dst)], check=True)


def finalize_stems(mix: Path, bass_raw: Path, work: Path, silent: list[list[float]], offset: float,
                   key: dict) -> tuple[Path, Path]:
    """Apply user 'silent' ranges; write stems/bass.m4a and stems/backing.m4a (= mix − bass)."""
    out_b, out_k = work / "stems" / "bass.m4a", work / "stems" / "backing.m4a"
    meta = work / "stems" / "stems.json"
    key = {**key, "silent": silent}
    if out_b.exists() and out_k.exists() and _key_ok(meta, key):
        return out_b, out_k
    mixture, sr = sf.read(mix, dtype="float32", always_2d=True)
    bass, _ = sf.read(bass_raw, dtype="float32", always_2d=True)
    n = min(len(mixture), len(bass))
    mixture, bass = mixture[:n], bass[:n]
    bass = bass * _range_mask(n, sr, silent, offset)[:, None]
    backing = mixture - bass
    peak = max(np.abs(backing).max(), np.abs(bass).max(), 1.0)
    _to_aac(bass / peak, sr, out_b)
    _to_aac(backing / peak, sr, out_k)
    meta.write_text(json.dumps(key))
    return out_b, out_k


def migrate_legacy(work: Path) -> None:
    """Shrink folders made by older versions: keep the separation (as FLAC), drop big WAVs."""
    st = work / "stems"
    old_raw = st / "bass_raw.wav"
    if old_raw.exists() and not (st / "bass_raw.flac").exists():
        y, sr = sf.read(old_raw, dtype="float32", always_2d=True)
        sf.write(st / "bass_raw.flac", np.clip(y, -1, 1), sr, subtype="PCM_16")
        meta, crop = st / "bass_raw.json", st / "mix.json"
        if meta.exists() and crop.exists():  # old key: models + mix mtime → new key: models + crop
            models = json.loads(meta.read_text()).get("models")
            meta.write_text(json.dumps({"models": models, **json.loads(crop.read_text())}))
    for f in ("bass_raw.wav", "bass.wav", "backing.wav", "mix.wav", "mix.json"):
        (st / f).unlink(missing_ok=True)
    for f in ("bass.m4a", "backing.m4a", "bass.gp5"):
        (work / "viewer" / f).unlink(missing_ok=True)
    shutil.rmtree(st / "tmp", ignore_errors=True)
