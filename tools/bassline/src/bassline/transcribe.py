"""Turn frame-level f0/onsets into discrete notes (seconds, MIDI pitch)."""

from __future__ import annotations

import csv
from dataclasses import dataclass
from pathlib import Path

import librosa
import numpy as np
from scipy.ndimage import median_filter

from .analysis import FS, HOP
from .hints import Hints


ONSET_LAG = 0.02  # the onset envelope peaks ~2 frames after the actual pluck
OCTAVE_BLIP = 12  # frames: octave-displaced runs shorter than this are attack artifacts


@dataclass
class Note:
    start: float  # song time, s
    end: float
    pitch: int  # MIDI
    conf: float = 1.0
    string: int | None = None  # 0 = lowest string; None = choose automatically

    @property
    def name(self) -> str:
        return librosa.midi_to_note(self.pitch, unicode=False)


def _octaveish(d: int) -> bool:
    """Whole octaves apart, ±1 semitone (attack harmonics are rarely exactly in tune)."""
    return abs(d) >= 11 and d % 12 in (0, 1, 11)


def _in_ranges(t: np.ndarray, ranges, offset: float) -> np.ndarray:
    m = np.zeros(len(t), bool)
    for a, b in ranges:
        m |= (t >= a - offset) & (t < b - offset)
    return m


def _runs(mask: np.ndarray, bridge: int = 0) -> list[tuple[int, int]]:
    """[start, end) index pairs of True runs; gaps of <= bridge frames are bridged."""
    idx = np.flatnonzero(mask)
    if len(idx) == 0:
        return []
    out, s, p = [], idx[0], idx[0]
    for i in idx[1:]:
        if i - p > bridge + 1:
            out.append((s, p + 1))
            s = i
        p = i
    out.append((s, p + 1))
    return out


def estimate_tuning(midi: np.ndarray, weight: np.ndarray) -> float:
    """Global offset (in semitones, −0.5..0.5) of the recording from A440, circular mean."""
    if len(midi) == 0:
        return 0.0
    z = np.sum(weight * np.exp(2j * np.pi * midi))
    return float(np.angle(z) / (2 * np.pi))


def segment(feat: dict[str, np.ndarray], hints: Hints, offset: float) -> tuple[list[Note], dict]:
    t, midi = feat["times"], feat["midi"]
    per = median_filter(feat["periodicity"], 3)
    rms_db, env = feat["rms_db"], feat["onset_env"]
    lo, hi = hints.pitch_range()

    loud = np.percentile(rms_db, 95)
    voiced = (per > hints.voicing) & (rms_db > loud - hints.gate_db)
    voiced &= (midi > lo - 13) & (midi < hi + 13)
    voiced &= ~_in_ranges(t, hints.silent, offset)

    if hints.tuning_cents is not None:
        tune = hints.tuning_cents / 100
    else:
        tune = estimate_tuning(midi[voiced], per[voiced])
    m = median_filter(midi - tune, 5)
    q = np.round(m).astype(int)

    # Onsets: adaptive peak picking on the normalized envelope.
    e = env / (np.percentile(env, 99) + 1e-9)
    delta = 0.08 / max(hints.onset_sensitivity, 1e-3)
    onsets = librosa.util.peak_pick(e, pre_max=3, post_max=3, pre_avg=15, post_avg=5, delta=delta, wait=6)
    onsets = onsets[e[onsets] > 0.08 / hints.onset_sensitivity]
    is_onset = np.zeros(len(t), bool)
    is_onset[onsets] = True

    min_frames = max(2, int(round(hints.min_note_ms / 1000 * FS / HOP)))
    stable = 4  # frames a pitch must hold to count as a pitch change (40 ms)
    notes: list[Note] = []
    detune: dict[int, float] = {}  # semitones off the tuned grid, per note

    for rs, re in _runs(voiced, bridge=2):
        # Voicing usually lags the pluck: pull the region start back to a nearby onset.
        back = [o for o in onsets if rs - 6 <= o < rs]
        if back:
            rs = back[0]
        cuts = [rs] + [o for o in onsets if rs + min_frames <= o <= re - min_frames] + [re]
        for a, b in zip(cuts[:-1], cuts[1:]):
            # Pitch runs inside this onset segment; short runs are glitches → merge.
            seg = q[a:b].copy()
            v = voiced[a:b]
            if v.sum() < min_frames:
                continue
            fill = seg[v]
            seg[~v] = int(np.median(fill))
            runs = []
            s = 0
            for i in range(1, len(seg) + 1):
                if i == len(seg) or seg[i] != seg[s]:
                    runs.append([s, i, seg[s]])
                    s = i
            # Absorb glitch runs: anything under 40 ms, and harmonic blips (a run up to 120 ms
            # sitting a whole number of octaves from a longer neighbour — CREPE locking onto
            # the 2nd/4th harmonic during the pick attack).
            def _len(r):
                return r[1] - r[0]

            def _weak(j, runs):
                if _len(runs[j]) < stable:
                    return True
                if _len(runs[j]) >= OCTAVE_BLIP:
                    return False
                # harmonics sit ABOVE the real note, however long each fragment is
                for nb in (j - 1, j + 1):
                    if 0 <= nb < len(runs) and runs[j][2] > runs[nb][2] and _octaveish(runs[j][2] - runs[nb][2]):
                        return True
                return False

            changed = True
            while changed and len(runs) > 1:
                changed = False
                weak = [j for j in range(len(runs)) if _weak(j, runs)]
                if not weak:
                    break
                k = min(weak, key=lambda j: _len(runs[j]))
                octave_nbs = [nb for nb in (k - 1, k + 1) if 0 <= nb < len(runs)
                              and runs[k][2] > runs[nb][2] and _octaveish(runs[k][2] - runs[nb][2])]
                if octave_nbs and _len(runs[k]) >= stable:
                    tgt = min(octave_nbs, key=lambda j: (runs[j][2], -_len(runs[j])))
                elif k == 0:
                    tgt = 1
                elif k == len(runs) - 1:
                    tgt = k - 1
                else:
                    tgt = k - 1 if _len(runs[k - 1]) >= _len(runs[k + 1]) else k + 1
                lo_i, hi_i = min(runs[k][0], runs[tgt][0]), max(runs[k][1], runs[tgt][1])
                runs[tgt][0], runs[tgt][1] = lo_i, hi_i
                del runs[k]
                # merge equal neighbours
                merged = [runs[0]]
                for r in runs[1:]:
                    if r[2] == merged[-1][2]:
                        merged[-1][1] = r[1]
                    else:
                        merged.append(r)
                runs = merged
                changed = True
            for ra, rb, label in runs:
                fa, fb = a + ra, a + rb
                if fb - fa < min_frames:
                    continue
                core = slice(min(fa + 3, fb - 1), fb)  # skip the attack for the pitch estimate
                w = per[core] * voiced[core]
                if w.sum() <= 0:
                    continue
                p = int(label)  # the run's own pitch; absorbed glitches don't get a vote
                start = float(t[fa]) - (ONSET_LAG if is_onset[fa] else 0.0)
                notes.append(Note(start, float(t[fb - 1] + HOP / FS), p, float(np.mean(per[fa:fb]))))
                detune[id(notes[-1])] = abs(float(np.median(m[core])) - p)

    # Attack fragments: a very short note butting into the next one is the same pluck.
    notes.sort(key=lambda n: n.start)
    merged: list[Note] = []
    for n in notes:
        if merged and merged[-1].end - merged[-1].start < 0.055 and n.start - merged[-1].end < 0.015:
            n.start = merged.pop().start
        merged.append(n)
    notes = merged

    # Harmonic blips that became their own note (a release click counted as an onset):
    # short, octave(s) above a touching neighbour, and two octaves up or out of tune.
    # In-tune single-octave pops (disco octaves) stay.
    i = 0
    while i < len(notes):
        n = notes[i]
        blip = n.end - n.start < 0.12 and detune.get(id(n), 0) > 0.3
        if n.end - n.start < 0.12:
            for j in (i - 1, i + 1):
                if not 0 <= j < len(notes):
                    continue
                nb = notes[j]
                gap = n.start - nb.end if j < i else nb.start - n.end
                d = n.pitch - nb.pitch
                if gap < 0.03 and d > 0 and _octaveish(d) and (blip or d >= 23):
                    if j < i:
                        nb.end = max(nb.end, n.end)
                    else:
                        nb.start = n.start
                    del notes[i]
                    i -= 1
                    break
        i += 1

    # Octave fixes: user ranges first, then fold into the playable range.
    for n in notes:
        mid = np.array([(n.start + n.end) / 2])
        if _in_ranges(mid, hints.octave_up, offset)[0]:
            n.pitch += 12
        if _in_ranges(mid, hints.octave_down, offset)[0]:
            n.pitch -= 12
        while n.pitch < lo:
            n.pitch += 12
        while n.pitch > hi:
            n.pitch -= 12
        n.start += offset
        n.end += offset

    info = {"tuning_cents": round(tune * 100, 1), "onsets": len(onsets)}
    return notes, info


def write_csv(path: Path, notes: list[Note]) -> None:
    with path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["start", "end", "note", "string", "confidence"])
        for n in notes:
            w.writerow([f"{n.start:.3f}", f"{n.end:.3f}", n.name, "" if n.string is None else n.string + 1, f"{n.conf:.2f}"])


def read_csv(path: Path) -> list[Note]:
    notes = []
    with path.open() as f:
        for row in csv.DictReader(f):
            if not row.get("note", "").strip():
                continue
            s = row.get("string", "").strip()
            notes.append(
                Note(
                    float(row["start"]), float(row["end"]), int(librosa.note_to_midi(row["note"].strip())),
                    float(row.get("confidence") or 1), int(s) - 1 if s else None,
                )
            )
    notes.sort(key=lambda n: n.start)
    return notes
