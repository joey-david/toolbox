"""Beat grid, rhythmic quantization, string/fret assignment and notatable durations."""

from __future__ import annotations

from dataclasses import dataclass, field

import numpy as np

from .hints import Hints
from .transcribe import Note

TPB = 24  # ticks per quarter-note beat: 16ths = 6, 32nds = 3, 8th-triplets = 8, 16th-triplets = 4


@dataclass
class Grid:
    beat_times: np.ndarray  # song time of every beat; index 0 is beat 1 of bar 1
    bpb: int  # beats per bar

    def pos(self, t: float | np.ndarray) -> np.ndarray:
        """Fractional beat index of song time t (linear extrapolation outside)."""
        bt = self.beat_times
        i = np.arange(len(bt))
        t = np.asarray(t, float)
        p = np.interp(t, bt, i)
        p = np.where(t < bt[0], (t - bt[0]) / (bt[1] - bt[0]), p)
        p = np.where(t > bt[-1], len(bt) - 1 + (t - bt[-1]) / (bt[-1] - bt[-2]), p)
        return p

    def time(self, tick: float) -> float:
        b = tick / TPB
        i = np.arange(len(self.beat_times))
        return float(np.interp(b, i, self.beat_times))

    @property
    def bpm(self) -> float:
        return float(60 / np.median(np.diff(self.beat_times)))


@dataclass
class QNote:
    tick: int
    dur: int
    pitch: int
    string: int = 0  # 0 = lowest
    fret: int = 0
    pinned: bool = False
    src: Note | None = field(default=None, repr=False)


# ----------------------------------------------------------------------------- grid


def _extend(bt: list[float], period: float, t0: float, t1: float) -> list[float]:
    bt = list(bt)
    while bt[0] > t0:
        bt.insert(0, bt[0] - period)
    while bt[-1] < t1:
        bt.append(bt[-1] + period)
    return bt


def _beats_per_bar(beats: np.ndarray, downs: np.ndarray, period: float) -> int:
    if len(downs) < 3 or len(beats) < 3:
        return 4
    idx = np.searchsorted(beats, downs - period / 4)
    gaps = np.diff(idx)
    gaps = gaps[(gaps >= 2) & (gaps <= 12)]
    if not len(gaps):
        return 4
    hist = np.bincount(gaps, minlength=13)
    bpb = int(hist.argmax())
    if bpb == 2:  # "bars" of 2 are almost always half-bars of 4/4
        bpb = 4
    return bpb


def _one_metrical_level(bt: list[float], period: float) -> tuple[list[float], float]:
    """Beat trackers sometimes flip to half/double tempo for a section. Re-insert the
    missing beats (interval ≈ k·period) and drop extra ones (interval ≈ period/2)."""
    if len(bt) < 3:
        return bt, 0.0
    out = [bt[0]]
    slow = 0.0
    for b in bt[1:]:
        gap = b - out[-1]
        if gap < 0.6 * period:  # extra beat (double-time section): skip it
            continue
        k = int(round(gap / period))
        if k >= 2:
            out += [out[-1] + gap * j / k for j in range(1, k)]
            slow += gap
        out.append(b)
    return out, slow / max(out[-1] - out[0], 1e-9)


def build_grid(beat_info: dict, hints: Hints, t_first: float, t_last: float, offset: float) -> tuple[Grid, dict]:
    """Beat times are in *song* time here (offset added)."""
    beats = np.asarray(beat_info["beats"]) + offset
    downs = np.asarray(beat_info["downbeats"]) + offset
    ts = hints.time_sig()
    info = {}

    if len(beats) >= 2:
        period = float(np.median(np.diff(beats)))
    else:
        period = 60 / (hints.bpm or 120)

    # bpb from downbeat spacing
    if ts:
        bpb = ts[0]
    else:
        bpb = _beats_per_bar(beats, downs, period)
    info["time_signature"] = f"{bpb}/4"
    info["bpm"] = round(60 / period, 1)

    if hints.constant_tempo:
        if not hints.bpm:
            raise SystemExit("constant_tempo needs bpm")
        period = 60 / hints.bpm
        anchor = hints.first_downbeat if hints.first_downbeat is not None else (downs[0] if len(downs) else t_first)
        k0 = int(np.floor((t_first - anchor) / (period * bpb) - 1e-9)) * bpb
        k1 = int(np.ceil((t_last - anchor) / period)) + bpb
        bt = anchor + np.arange(k0, k1 + 1) * period
        return Grid(bt, bpb), info

    bt, slow_frac = _one_metrical_level(beats.tolist(), period)
    period = float(np.median(np.diff(bt))) if len(bt) >= 2 else period
    if not hints.bpm and 60 / period > 170 and slow_frac > 0.2:
        # The tracker itself heard half-time for a good part of the song: notate at that
        # level (e.g. 98 bpm with 16ths rather than 196 bpm with 8ths).
        par = [int(np.argmin(np.abs(np.asarray(bt) - d))) % 2 for d in downs] or [0]
        bt = bt[int(np.bincount(par).argmax()) :: 2]
        period = float(np.median(np.diff(bt)))
        info["level"] = "half-time (tracker disagreed with itself)"
    if hints.bpm and len(bt) >= 2:  # repair half/double tempo detections
        ratio = (60 / hints.bpm) / period
        if ratio < 0.7:  # detected too slow → insert midpoints
            n = int(round(1 / ratio))
            bt = [a + (b - a) * k / n for a, b in zip(bt[:-1], bt[1:]) for k in range(n)] + [bt[-1]]
        elif ratio > 1.4:  # detected too fast → keep every n-th, aligned to downbeats
            n = int(round(ratio))
            first = int(np.argmin(np.abs(beats - downs[0]))) if len(downs) else 0
            bt = bt[first % n :: n]
        period = float(np.median(np.diff(bt)))
        downs = np.asarray(downs)

    if not ts:
        bpb = _beats_per_bar(np.asarray(bt), downs, period)
        info["time_signature"] = f"{bpb}/4"
    info["bpm"] = round(60 / period, 1)

    # Which beat index is a downbeat?
    bt = _extend(bt, period, t_first - period * bpb, t_last + period * bpb)
    bta = np.asarray(bt)
    if hints.first_downbeat is not None:
        phase = int(np.argmin(np.abs(bta - hints.first_downbeat))) % bpb
    elif len(downs):
        ph = [int(np.argmin(np.abs(bta - d))) % bpb for d in downs]
        phase = int(np.bincount(ph).argmax())
    else:
        phase = 0
    # first bar = the downbeat at or before the first note
    first_db = max((i for i in range(len(bt)) if i % bpb == phase and bt[i] <= t_first + period / 4), default=phase)
    bt = bt[first_db:]
    while len(bt) % bpb:
        bt.append(bt[-1] + period)
    return Grid(np.asarray(bt), bpb), info


# ----------------------------------------------------------------------------- quantize


def quantize(notes: list[Note], grid: Grid, hints: Hints) -> tuple[list[QNote], list[bool]]:
    """Snap to a per-beat straight or triplet grid. Returns notes and triplet flag per beat."""
    n_s = {8: 2, 16: 4, 32: 8}[hints.grid]
    n_t = 6 if hints.grid == 32 else 3
    if not notes:
        return [], []
    on = grid.pos([n.start for n in notes])
    off = grid.pos([n.end for n in notes])
    n_beats = int(np.ceil(max(off.max(), on.max()))) + 1
    trip = [False] * (n_beats + 1)

    if hints.triplets != "off":
        by_beat: dict[int, list[float]] = {}
        for p in on:
            by_beat.setdefault(int(np.floor(p)), []).append(p - np.floor(p))
        for b, fr in by_beat.items():
            if b < 0 or b >= len(trip):
                continue
            fr = np.asarray(fr)
            fr = fr[(fr > 0.04) & (fr < 0.96)]  # on-the-beat onsets fit both grids: no evidence
            if not len(fr):
                continue
            es = np.abs(fr * n_s - np.round(fr * n_s)).mean() / n_s
            et = np.abs(fr * n_t - np.round(fr * n_t)).mean() / n_t
            # Triplets must beat straight 16ths by a margin that is real time (20 ms), not
            # just beat fractions — at fast tempos jitter alone looks "triplet-ish".
            bt = grid.beat_times
            beat_s = bt[min(b + 1, len(bt) - 1)] - bt[min(b, len(bt) - 2)] if len(bt) > 1 else 0.5
            margin = max(0.03, 0.02 / max(beat_s, 1e-3)) * (2 if len(fr) == 1 else 1)
            if hints.triplets == "on" or et < es - margin:
                trip[b] = True

    def snap(p: float) -> int:
        b = int(np.floor(p))
        n = n_t if 0 <= b < len(trip) and trip[b] else n_s
        return int(round(b * TPB + round((p - b) * n) * TPB / n))

    def unit(tick: int) -> int:
        b = tick // TPB
        return TPB // (n_t if 0 <= b < len(trip) and trip[b] else n_s)

    q: list[QNote] = []
    for n, a, b in zip(notes, on, off):
        ta, tb = max(snap(a), 0), snap(b - 0.35 / n_s)  # decays/release tails make ends late
        q.append(QNote(ta, max(tb - ta, unit(ta)), n.pitch, src=n, pinned=n.string is not None, string=n.string or 0))

    # Monophonic clean-up: one note per onset (keep the more confident/longer), no overlaps.
    q.sort(key=lambda x: (x.tick, -(x.src.conf * x.dur)))
    out: list[QNote] = []
    for x in q:
        if out and out[-1].tick == x.tick:
            continue
        out.append(x)
    for a, b in zip(out[:-1], out[1:]):
        end = a.tick + a.dur
        if end > b.tick:
            a.dur = b.tick - a.tick
        elif hints.fill_gaps and b.tick - end <= unit(end):
            a.dur = b.tick - a.tick
    return [x for x in out if x.dur > 0], trip


# ----------------------------------------------------------------------------- frets


def assign_frets(notes: list[QNote], tuning: list[int], max_fret: int, position: int | None) -> None:
    """Viterbi over (string, fret, hand position). The hand (index finger at fret h) covers
    frets h..h+3; open strings leave it where it is. Costs: hand shifts (cheaper across rests),
    string skips, high positions, distance from the preferred `position`."""
    if not notes:
        return
    H = np.arange(1, max_fret + 1)

    def fold(p: int) -> int:
        while p < tuning[0]:
            p += 12
        while p > tuning[-1] + max_fret:
            p -= 12
        return p

    states_per_note = []
    for n in notes:
        cands = [(s, n.pitch - o) for s, o in enumerate(tuning) if 0 <= n.pitch - o <= max_fret]
        if n.pinned:
            cands = [c for c in cands if c[0] == n.string] or cands
        if not cands:
            n.pitch = fold(n.pitch)
            cands = [(s, n.pitch - o) for s, o in enumerate(tuning) if 0 <= n.pitch - o <= max_fret]
        st = []
        for s, f in cands:
            hs = H if f == 0 else H[(H <= f) & (H >= f - 3)]
            st += [(s, f, int(h)) for h in hs]
        states_per_note.append(np.array(st))

    def unary(st: np.ndarray) -> np.ndarray:
        f, h = st[:, 1], st[:, 2]
        c = 0.05 * (h - 1) + 0.05 * ((f - h) == 3)
        if position is not None:
            c = c + 0.3 * np.maximum(0, np.abs(h - position) - 1)
        return c

    cost = unary(states_per_note[0])
    backs = []
    for i in range(1, len(notes)):
        a, b = states_per_note[i - 1], states_per_note[i]
        gap = max(0, notes[i].tick - notes[i - 1].tick - notes[i - 1].dur) / TPB
        dh = np.abs(a[:, None, 2] - b[None, :, 2])
        shift = np.where(dh > 0, (1.0 + 0.15 * dh) / (1 + gap), 0.0)
        skip = 0.12 * np.maximum(0, np.abs(a[:, None, 0] - b[None, :, 0]) - 1)
        tot = cost[:, None] + shift + skip
        j = tot.argmin(axis=0)
        backs.append(j)
        cost = tot[j, np.arange(len(b))] + unary(b)
    k = int(cost.argmin())
    for i in range(len(notes) - 1, -1, -1):
        s_, f_, _ = states_per_note[i][k]
        notes[i].string, notes[i].fret = int(s_), int(f_)
        if i:
            k = int(backs[i - 1][k])


# ----------------------------------------------------------------------------- notation


@dataclass
class Chunk:
    tick: int  # absolute
    dur: int
    note: QNote | None  # None = rest
    tied: bool  # continuation of the previous chunk of the same note
    base: int  # 1, 2, 4, 8, 16, 32
    dotted: bool
    triplet: bool


STRAIGHT = [  # (ticks, base, dotted)
    (96, 1, False), (72, 2, True), (48, 2, False), (36, 4, True), (24, 4, False),
    (18, 8, True), (12, 8, False), (9, 16, True), (6, 16, False), (3, 32, False),
]
TRIPLET = [(16, 4, False), (8, 8, False), (4, 16, False)]


def _fits(v: int, dotted: bool, p: int, end: int, bar: int) -> bool:
    if p + v > end:
        return False
    if (p + v) % 6 and p + v != end:  # never leave a 32nd remainder behind on a 16th grid
        return False
    if v == 96:
        return p == 0 and bar == 96
    if not dotted:
        if v == 12 and p % 6 == 0 and (p % TPB) + v <= TPB:
            return True  # syncopated 8th inside a beat (16th–8th–16th)
        return p % v == 0
    if v >= 72:
        return p % 48 == 0
    if v == 36:
        return p % TPB == 0
    return p % (v // 3) == 0 and (p % TPB) + v <= TPB  # dotted 8th/16th stay inside the beat


def bar_chunks(notes: list[QNote], trip: list[bool], bpb: int, n_bars: int) -> list[list[Chunk]]:
    bar = bpb * TPB
    bars: list[list[Chunk]] = [[] for _ in range(n_bars)]
    # timeline of (start, end, note) incl. rests
    events = []
    t = 0
    for n in notes:
        if n.tick > t:
            events.append((t, n.tick, None))
        events.append((n.tick, n.tick + n.dur, n))
        t = n.tick + n.dur
    if t < n_bars * bar:
        events.append((t, n_bars * bar, None))

    for a, b, n in events:
        first = True
        while a < b:
            bi = a // bar
            if bi >= n_bars:
                break
            m0 = bi * bar
            beat = a // TPB
            is_t = beat < len(trip) and trip[beat]
            # region: up to the event end, the bar line, or a straight/triplet switch
            if is_t:
                r_end = min(b, (beat + 1) * TPB)
            else:
                k = beat + 1
                while k * TPB < min(b, m0 + bar) and not (k < len(trip) and trip[k]):
                    k += 1
                r_end = min(b, m0 + bar, k * TPB)
            p, e = a - m0, r_end - m0
            if is_t:
                rel = a - beat * TPB
                opts = [(v, bs, d) for v, bs, d in TRIPLET if rel % v == 0 and rel + v <= r_end - beat * TPB]
                v, bs, d = opts[0] if opts else (r_end - a, 16, False)
            else:
                opts = [(v, bs, d) for v, bs, d in STRAIGHT if _fits(v, d, p, e, bar)]
                v, bs, d = opts[0] if opts else (min(3, r_end - a), 32, False)
            bars[bi].append(Chunk(a, v, n, n is not None and not first, bs, d, is_t))
            a += v
            first = False
    # merge consecutive whole-beat rests is already handled by greedy; done
    return bars


def estimate_key(notes: list[QNote], mix_chroma: np.ndarray | None = None) -> tuple[int, bool]:
    """Krumhansl-Schmuckler on the mix chroma plus the bass notes (duration-weighted,
    downbeats doubled) → (tonic pitch class, is_minor)."""
    major = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
    minor = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])
    h = np.zeros(12)
    for n in notes:
        h[n.pitch % 12] += n.dur * (2 if n.tick % TPB == 0 else 1)
    if h.sum():
        h /= h.sum()
    if mix_chroma is not None and mix_chroma.sum() > 0:
        h = 0.1 * h + mix_chroma / mix_chroma.sum()  # bass alone over-weights chord roots
    if h.sum() == 0:
        return 0, False
    best = max(
        (np.corrcoef(h, np.roll(prof, k))[0, 1], k, mi) for k in range(12) for mi, prof in ((False, major), (True, minor))
    )
    tonic, minor = best[1], best[2]
    # Major vs minor: distorted power chords have no third and their harmonics fake a major
    # one, so trust the bass line's own thirds/sixths when it is clear about them.
    hb = np.zeros(12)
    for n in notes:
        hb[n.pitch % 12] += n.dur
    if hb.sum():
        hb /= hb.sum()
        mi = hb[(tonic + 3) % 12] + hb[(tonic + 8) % 12]
        ma = hb[(tonic + 4) % 12] + hb[(tonic + 9) % 12]
        if max(mi, ma) > 0.05 and max(mi, ma) > 2.5 * min(mi, ma):
            minor = mi > ma
    return tonic, minor


KEY_NAMES = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
MAJOR_FIFTHS = {0: 0, 7: 1, 2: 2, 9: 3, 4: 4, 11: 5, 6: 6, 5: -1, 10: -2, 3: -3, 8: -4, 1: -5}


def key_fifths(tonic: int, minor: bool) -> int:
    return MAJOR_FIFTHS[(tonic + 3) % 12 if minor else tonic]


def parse_key(s: str) -> tuple[int, bool]:
    """'E minor', 'Em', 'Bb major', 'F#' → (tonic pitch class, is_minor)."""
    import librosa

    parts = s.strip().split()
    root, minor = parts[0], False
    if len(parts) > 1:
        minor = parts[1].lower().startswith("min")
    elif len(root) > 1 and root.endswith("m"):
        root, minor = root[:-1], True
    return int(librosa.note_to_midi(root + "4")) % 12, minor
