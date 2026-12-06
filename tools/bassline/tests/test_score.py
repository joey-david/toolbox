"""Fast checks of the notation/tab logic (no audio). Run: uv run pytest -q"""

import random

import numpy as np
import pytest

from bassline.hints import Hints
from bassline.score import TPB, Grid, QNote, assign_frets, bar_chunks, build_grid, parse_key, quantize
from bassline.transcribe import Note

TICKS = {(1, False): 96, (2, True): 72, (2, False): 48, (4, True): 36, (4, False): 24, (8, True): 18,
         (8, False): 12, (16, True): 9, (16, False): 6, (32, False): 3}


def chunk_ticks(c):
    if c.triplet:
        return {4: 16, 8: 8, 16: 4}[c.base]
    return TICKS[(c.base, c.dotted)]


@pytest.mark.parametrize("seed", range(30))
def test_bars_are_complete_and_notatable(seed):
    rng = random.Random(seed)
    bpb = rng.choice([3, 4, 5])
    trip = [rng.random() < 0.2 for _ in range(64)]
    notes, t = [], 0
    while t < 40 * TPB:
        b = t // TPB
        step = 8 if trip[b] else 6
        t = ((t + step - 1) // step) * step
        if t // TPB != b:  # moved into another beat: realign to its grid
            continue
        dur = step * rng.randint(1, 6)
        notes.append(QNote(t, dur, 40))
        t += dur + step * rng.randint(0, 2)
    # clip notes so triplet/straight boundaries stay on their own grid
    for n in notes:
        end = n.tick + n.dur
        eb = end // TPB
        if end % TPB and end % (8 if trip[eb] else 6):
            n.dur = eb * TPB - n.tick if eb * TPB > n.tick else n.dur
    notes = [n for n in notes if n.dur > 0]
    for a, b in zip(notes, notes[1:]):
        a.dur = min(a.dur, b.tick - a.tick)
    n_bars = max(n.tick + n.dur for n in notes) // (bpb * TPB) + 1
    bars = bar_chunks(notes, trip, bpb, n_bars)
    for i, bar in enumerate(bars):
        assert sum(c.dur for c in bar) == bpb * TPB, f"bar {i} length"
        for c in bar:
            assert c.dur == chunk_ticks(c), (c.tick, c.dur, c.base, c.dotted, c.triplet)
        for a, b in zip(bar, bar[1:]):
            assert a.tick + a.dur == b.tick


def test_frets_valid_and_in_first_position():
    tuning = [28, 33, 38, 43]
    pitches = [28, 31, 33, 35, 36, 38, 40, 43, 45, 47, 48]
    notes = [QNote(i * 12, 12, p) for i, p in enumerate(pitches)]
    assign_frets(notes, tuning, 24, None)
    for n in notes:
        assert tuning[n.string] + n.fret == n.pitch
        assert n.fret <= 5
    hi = [QNote(i * 12, 12, p) for i, p in enumerate(pitches)]
    assign_frets(hi, tuning, 24, position=7)
    assert np.median([n.fret for n in hi if n.fret]) >= 6


def test_pinned_string_respected():
    notes = [QNote(0, 12, 40, string=0, pinned=True)]  # E2 on the E string = fret 12
    assign_frets(notes, [28, 33, 38, 43], 24, None)
    assert (notes[0].string, notes[0].fret) == (0, 12)


def test_quantize_straight_and_triplets():
    bt = np.arange(0, 20) * 0.5
    grid = Grid(bt, 4)
    h = Hints()
    notes = [Note(0.0, 0.24, 40), Note(0.25, 0.49, 40),  # two 8ths
             Note(1.0, 1.16, 40), Note(1.1667, 1.33, 42), Note(1.3333, 1.49, 43)]  # triplet beat
    q, trip = quantize(notes, grid, h)
    assert [n.tick for n in q] == [0, 12, 48, 56, 64]
    assert trip[2] and not trip[0]


def test_grid_bar_alignment_and_bpm_fix():
    beats = list(np.arange(0.3, 30, 1.0))  # detected at half tempo (60 bpm)
    info = {"beats": beats, "downbeats": beats[::4]}
    g, _ = build_grid(info, Hints(bpm=120), 0.3, 20, 0.0)
    assert abs(g.bpm - 120) < 1
    assert len(g.beat_times) % 4 == 0


def test_parse_key():
    assert parse_key("E minor") == (4, True)
    assert parse_key("Bb major") == (10, False)
    assert parse_key("F#m") == (6, True)


def test_offbeat_eighth_inside_beat_is_one_eighth():
    bars = bar_chunks([QNote(6, 12, 40), QNote(18, 6, 40)], [False] * 8, 4, 1)
    assert [(c.dur, c.tied) for c in bars[0] if c.note is not None][:2] == [(12, False), (6, False)]
    assert all(c.dur % 6 == 0 for c in bars[0])  # no 32nd fragments on a 16th grid
