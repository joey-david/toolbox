"""Frame-level analysis: beats/downbeats (Beat This!) and bass f0 (CREPE), both cached."""

from __future__ import annotations

import json
from pathlib import Path

import librosa
import numpy as np
import soundfile as sf
import torch

FS = 16000  # analysis rate
HOP = 160  # 10 ms frames


def _device() -> str:
    return "mps" if torch.backends.mps.is_available() else "cpu"


def _cached(path: Path, key: dict) -> bool:
    k = path.with_name(path.name + ".key.json")
    return path.exists() and k.exists() and json.loads(k.read_text()) == key


def _stamp(path: Path, key: dict) -> None:
    path.with_name(path.name + ".key.json").write_text(json.dumps(key))


def beats(mix: Path, work: Path, key: dict) -> dict:
    out = work / "analysis" / "beats.json"
    if _cached(out, key):
        return json.loads(out.read_text())
    from beat_this.inference import File2Beats

    try:
        f2b = File2Beats(checkpoint_path="final0", device=_device(), dbn=False)
        b, d = f2b(str(mix))
    except Exception:  # MPS op gaps → CPU
        f2b = File2Beats(checkpoint_path="final0", device="cpu", dbn=False)
        b, d = f2b(str(mix))
    res = {"beats": [float(x) for x in b], "downbeats": [float(x) for x in d]}
    out.write_text(json.dumps(res))
    _stamp(out, key)
    return res


def chroma(mix: Path, work: Path, key: dict) -> np.ndarray:
    """Mean CQT chroma of the full mix (12,), for key estimation."""
    out = work / "analysis" / "chroma.npy"
    if _cached(out, key):
        return np.load(out)
    y = load_mono16(mix)
    c = librosa.feature.chroma_cqt(y=y, sr=FS, hop_length=512)
    res = c.mean(axis=1)
    np.save(out, res)
    _stamp(out, key)
    return res


def load_mono16(path: Path) -> np.ndarray:
    y, sr = sf.read(path, dtype="float32", always_2d=True)
    return librosa.resample(y.mean(axis=1), orig_sr=sr, target_sr=FS)


def f0(bass_raw: Path, work: Path, key: dict) -> dict[str, np.ndarray]:
    """CREPE-full pitch + periodicity, RMS and an onset envelope on a 10 ms grid."""
    # NB: CREPE's lowest bin is 31.7 Hz (fmin below that silently masks everything),
    # so a 5-string low B0 (30.9 Hz) is only reachable through octave correction.
    out = work / "analysis" / "f0.npz"
    if _cached(out, key):
        return dict(np.load(out))
    y = load_mono16(bass_raw)
    probs = _crepe_probs(y)
    bins, per = decode(probs, fmin=32.0, fmax=500.0)
    cents = _local_cents(probs, bins)
    pitch = 10 * 2 ** (cents / 1200)
    n = len(pitch)

    rms = librosa.feature.rms(y=y, frame_length=1024, hop_length=HOP, center=True)[0]
    rms_db = librosa.amplitude_to_db(np.pad(rms, (0, max(0, n - len(rms))))[:n], ref=1.0)

    # SuperFlux-style onset envelope: max-filter over frequency suppresses vibrato/slides.
    env = librosa.onset.onset_strength(
        y=y, sr=FS, hop_length=HOP, n_fft=2048, lag=2, max_size=3, n_mels=96, fmin=30, fmax=6000,
    )
    env = np.pad(env, (0, max(0, n - len(env))))[:n]

    res = {
        "times": np.arange(n) * HOP / FS,
        "midi": 69 + 12 * np.log2(np.maximum(pitch, 1e-3) / 440.0),
        "periodicity": per,
        "rms_db": rms_db,
        "onset_env": env,
    }
    np.savez_compressed(out, **{k: v.astype(np.float32) for k, v in res.items()})
    _stamp(out, key)
    return res


# ----------------------------------------------------------------------------- CREPE


def _crepe_probs(y: np.ndarray) -> np.ndarray:
    """Raw CREPE-full activations, (frames, 360)."""
    import torchcrepe

    audio = torch.from_numpy(y)[None]
    dev = _device()
    out = []
    try:
        for frames in torchcrepe.preprocess(audio, FS, HOP, 1024, dev, True):
            with torch.no_grad():
                out.append(torchcrepe.infer(frames, "full", dev).float().cpu())
    except Exception:
        out = []
        for frames in torchcrepe.preprocess(audio, FS, HOP, 1024, "cpu", True):
            with torch.no_grad():
                out.append(torchcrepe.infer(frames, "full", "cpu").float())
    return torch.cat(out).numpy()


def _bin_cents(b):
    return 1997.3794084376191 + 20 * np.asarray(b, float)  # CREPE bin → cents above 10 Hz


def decode(probs: np.ndarray, fmin: float, fmax: float, jump: float = 4.0, slope: float = 0.2,
           ) -> tuple[np.ndarray, np.ndarray]:
    """Viterbi over pitch bins. Moving d bins costs min(slope*|d|, jump) nats, so the path
    can leap an octave in one frame (octave pops, string skips) yet resists jitter.
    Returns (bins, periodicity = activation at the chosen bin)."""
    T, B = probs.shape
    cents = _bin_cents(np.arange(B))
    lo = int(np.searchsorted(cents, 1200 * np.log2(fmin / 10)))
    hi = int(np.searchsorted(cents, 1200 * np.log2(fmax / 10)))
    p = probs[:, lo:hi].astype(np.float64)
    nb = p.shape[1]
    emit = np.log(p / (p.sum(axis=1, keepdims=True) + 1e-9) + 1e-9)
    K = int(np.ceil(jump / slope))
    offs = np.arange(-K, K + 1)
    pen = slope * np.abs(offs)[:, None]  # (2K+1, 1)
    src = np.arange(nb)[None, :] + offs[:, None]  # source bin for each (offset, target)
    valid = (src >= 0) & (src < nb)
    srcc = np.clip(src, 0, nb - 1)
    back = np.empty((T, nb), np.int32)
    score = emit[0].copy()
    for t in range(1, T):
        cand = np.where(valid, score[srcc] - pen, -np.inf)
        k = cand.argmax(axis=0)
        best = cand[k, np.arange(nb)]
        g = int(score.argmax())
        far = score[g] - jump
        use_far = far > best
        back[t] = np.where(use_far, g, srcc[k, np.arange(nb)])
        score = np.maximum(best, far) + emit[t]
    path = np.empty(T, np.int64)
    path[-1] = int(score.argmax())
    for t in range(T - 1, 0, -1):
        path[t - 1] = back[t, path[t]]
    bins = path + lo
    return bins, probs[np.arange(T), bins]


def _local_cents(probs: np.ndarray, bins: np.ndarray, w: int = 4) -> np.ndarray:
    """Sub-bin pitch: activation-weighted mean of cents in a ±w window around each bin."""
    T, B = probs.shape
    idx = np.clip(bins[:, None] + np.arange(-w, w + 1)[None, :], 0, B - 1)
    a = probs[np.arange(T)[:, None], idx]
    return (a * _bin_cents(idx)).sum(1) / (a.sum(1) + 1e-9)
