"""Render a test song with a known bass line (ground truth) using a GM soundfont.

usage: uv run python tests/make_synthetic.py OUT_DIR [--bpm 104] [--seed 0] [--program 33]
writes OUT_DIR/song.wav, OUT_DIR/bass_only.wav, OUT_DIR/truth.csv (start,end,midi,tick,dur)
"""

from __future__ import annotations

import argparse
import csv
import random
from pathlib import Path

import numpy as np
import soundfile as sf
import tinysoundfont

SF2 = Path(__file__).parent / "assets" / "sonivox.sf2"
SR = 44100
TPB = 24

E1, A1, D2, G2 = 28, 33, 38, 43


def bass_line(rng: random.Random, bars: int) -> list[tuple[int, int, int]]:
    """(tick, dur, midi) in 24-ticks-per-beat units; mixes 8ths, 16ths, rests, triplets, octaves."""
    roots = [E1 + 12 * 0, 31, 36, 38]  # E1 G1 C2 D2 (Em – G – C – D)
    out = []
    for b in range(bars):
        r = roots[b % 4]
        t0 = b * 4 * TPB
        style = b % 8
        if style in (0, 4):  # driving 8ths with octave pop
            pat = [(0, 12, r), (12, 12, r), (24, 12, r + 12), (36, 12, r), (48, 12, r), (60, 6, r + 7), (66, 6, r + 10), (72, 24, r + 12)]
        elif style in (1, 5):  # syncopated with rests
            pat = [(0, 18, r), (18, 6, r), (36, 12, r + 7), (48, 24, r + 5), (84, 12, r + 3)]
        elif style == 2:  # 16th run
            pat = [(0, 24, r)] + [(24 + 6 * i, 6, r + s) for i, s in enumerate([0, 3, 5, 7, 10, 12, 10, 7])] + [(72, 24, r + 5)]
        elif style == 3:  # triplet beat + long note
            pat = [(0, 8, r), (8, 8, r + 3), (16, 8, r + 5), (24, 36, r + 7), (60, 12, r + 5), (72, 24, r)]
        elif style == 6:  # repeated notes (re-plucks)
            pat = [(6 * i, 6, r) for i in range(8)] + [(48, 12, r + 12), (60, 12, r + 12), (72, 12, r + 10), (84, 12, r + 7)]
        else:  # half notes, legato
            pat = [(0, 48, r), (48, 48, r - 5 if r - 5 >= E1 else r + 7)]
        for tk, d, p in pat:
            out.append((t0 + tk, d, p))
    return out


def render(events, total_s: float, sf_bytes: bytes, programs: dict[int, tuple[int, bool]], gain=-6.0) -> np.ndarray:
    syn = tinysoundfont.Synth(samplerate=SR, gain=gain)
    sfid = syn.sfload(sf_bytes)
    for ch, (prog, drums) in programs.items():
        syn.program_select(ch, sfid, 128 if drums else 0, prog, is_drums=drums)
    events = sorted(events)
    n_total = int(total_s * SR)
    buf = np.zeros((n_total, 2), np.float32)
    pos = 0
    for t, kind, ch, key, vel in events + [(total_s, "end", 0, 0, 0)]:
        n = min(int(t * SR), n_total) - pos
        if n > 0:
            mv = syn.generate(n)
            buf[pos : pos + n] = np.frombuffer(mv, dtype=np.float32).reshape(-1, 2)
            pos += n
        if kind == "on":
            syn.noteon(ch, key, vel)
        elif kind == "off":
            syn.noteoff(ch, key)
    return buf


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--bpm", type=float, default=104)
    ap.add_argument("--bars", type=int, default=16)
    ap.add_argument("--seed", type=int, default=0)
    ap.add_argument("--program", type=int, default=33, help="GM bass program (33 finger, 34 pick, 35 fretless)")
    ap.add_argument("--lead", type=float, default=0.73, help="seconds of silence before bar 1")
    ap.add_argument("--drift", type=float, default=0.0, help="tempo wobble, fraction (0.04 = ±4%%)")
    ap.add_argument("--thin", type=float, default=0.0, help="high-pass the bass at this Hz (weak fundamental)")
    a = ap.parse_args()
    rng = random.Random(a.seed)
    out = Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    spb = 60 / a.bpm
    tick_s = spb / TPB

    # tick → seconds, optionally with a slow sinusoidal tempo wobble
    n_ticks = a.bars * 4 * TPB + 8 * TPB
    k = np.arange(n_ticks + 1)
    local = tick_s / (1 + a.drift * np.sin(2 * np.pi * k / (8 * 4 * TPB)))
    tmap = a.lead + np.concatenate([[0], np.cumsum(local)])

    def T(tick: int) -> float:
        return float(tmap[tick])

    bass = bass_line(rng, a.bars)
    total = T(a.bars * 4 * TPB) + 2.0

    bass_ev = []
    truth = []
    for tk, d, p in bass:
        on, off = T(tk), T(tk + d) - 0.02  # slightly detached like a real player
        on += rng.gauss(0, 0.008)  # human timing jitter
        bass_ev += [(on, "on", 0, p, rng.randint(85, 115)), (off, "off", 0, p, 0)]
        truth.append((on, off, p, tk, d))

    other = []
    chords = [[52, 55, 59, 64], [55, 59, 62, 67], [48, 52, 55, 60], [50, 54, 57, 62]]
    for b in range(a.bars):
        ch = chords[b % 4]
        for beat in (0, 2):
            t0 = T((b * 4 + beat) * TPB)
            for k in ch:
                other += [(t0, "on", 1, k, 70), (t0 + 2 * spb - 0.05, "off", 1, k, 0)]
        # drums: kick 1 & 3 (+ the "and" of 3), snare 2 & 4, hats 8ths
        for i in range(8):
            t0 = T(b * 4 * TPB + i * 12)
            other += [(t0, "on", 9, 42, 70), (t0 + 0.05, "off", 9, 42, 0)]
        for tk in (0, 48, 60):
            t0 = T(b * 4 * TPB + tk)
            other += [(t0, "on", 9, 36, 110), (t0 + 0.1, "off", 9, 36, 0)]
        for tk in (24, 72):
            t0 = T(b * 4 * TPB + tk)
            other += [(t0, "on", 9, 38, 100), (t0 + 0.1, "off", 9, 38, 0)]
        # simple lead melody in the upper register
        for i in range(4):
            if rng.random() < 0.7:
                t0 = T(b * 4 * TPB + i * 24)
                k = rng.choice([64, 67, 71, 74, 76])
                other += [(t0, "on", 2, k, 80), (t0 + spb * 0.9, "off", 2, k, 0)]

    sfb = SF2.read_bytes()
    progs = {0: (a.program, False), 1: (0, False), 2: (81, False), 9: (0, True)}
    bass_audio = render(bass_ev, total, sfb, progs)
    rest_audio = render(other, total, sfb, progs)
    if a.thin:
        from scipy.signal import butter, sosfilt

        sos = butter(4, a.thin, "highpass", fs=SR, output="sos")
        bass_audio = sosfilt(sos, bass_audio, axis=0).astype(np.float32)
    mix = bass_audio + rest_audio
    peak = np.abs(mix).max() / 0.9
    sf.write(out / "song.wav", mix / peak, SR)
    sf.write(out / "bass_only.wav", bass_audio / peak, SR)
    with (out / "truth.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["start", "end", "midi", "tick", "dur"])
        for on, off, p, tk, d in truth:
            w.writerow([f"{on:.4f}", f"{off:.4f}", p, tk, d])
    print(f"wrote {out}/song.wav ({total:.1f}s, {len(truth)} bass notes, bar 1 at {a.lead}s, {a.bpm} bpm)")


if __name__ == "__main__":
    main()
