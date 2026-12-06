"""Writers: Guitar Pro 5 (tab + notation), ASCII tab, tempo-mapped MIDI."""

from __future__ import annotations

from pathlib import Path

import guitarpro as gp
import librosa
import mido

from .score import TPB, Chunk, Grid, QNote

GP_TPB = 960


def write_gp5(path: Path, bars: list[list[Chunk]], tuning: list[int], bpb: int, bpm: float,
              fifths: int, minor: bool, title: str, max_fret: int) -> None:
    song = gp.Song(title=title, tab="bassline (auto-transcribed)", tempo=int(round(bpm)), tempoName="")
    song.key = gp.KeySignature((fifths, int(minor)))
    track = song.tracks[0]
    track.name = "Bass"
    track.fretCount = max_fret
    track.channel.instrument = 33  # GM electric bass (finger)
    n_str = len(tuning)
    track.strings = [gp.GuitarString(number=i + 1, value=v) for i, v in enumerate(reversed(tuning))]

    song.measureHeaders.clear()
    track.measures.clear()
    for i, bar in enumerate(bars):
        h = gp.MeasureHeader(
            number=i + 1, start=GP_TPB + i * bpb * GP_TPB,
            timeSignature=gp.TimeSignature(numerator=bpb, denominator=gp.Duration(value=4)),
            keySignature=song.key,
        )
        song.measureHeaders.append(h)
        m = gp.Measure(track, h)
        track.measures.append(m)
        voice = m.voices[0]
        for c in bar:
            dur = gp.Duration(value=c.base, isDotted=c.dotted,
                              tuplet=gp.Tuplet(enters=3, times=2) if c.triplet else gp.Tuplet())
            beat = gp.Beat(voice, duration=dur)
            if c.note is None:
                beat.status = gp.BeatStatus.rest
            else:
                beat.status = gp.BeatStatus.normal
                note = gp.Note(beat, value=c.note.fret, string=n_str - c.note.string,
                               type=gp.NoteType.tie if c.tied else gp.NoteType.normal)
                beat.notes.append(note)
            voice.beats.append(beat)
    with path.open("wb") as f:
        gp.write(song, f, version=(5, 1, 0))


def _columns(bar: list[Chunk]) -> list[int]:
    """Tab columns: 16th steps in straight beats, triplet steps in triplet beats, plus every onset."""
    if not bar:
        return []
    b0, end = bar[0].tick, bar[-1].tick + bar[-1].dur
    cols = {c.tick for c in bar}
    for beat in range(b0 // TPB, end // TPB):
        in_beat = [c for c in bar if c.tick // TPB == beat]
        if any(c.triplet for c in in_beat):
            step = 8 if all(c.tick % 8 == 0 for c in in_beat) else 4
        else:
            step = 6 if all(c.tick % 6 == 0 for c in in_beat) else 3
        cols.update(range(beat * TPB, (beat + 1) * TPB, step))
    return sorted(cols)


def ascii_tab(bars: list[list[Chunk]], tuning: list[int], grid: Grid, bars_per_line: int = 4) -> str:
    names = [librosa.midi_to_note(p, octave=False, unicode=False) for p in tuning]
    w = max(len(n) for n in names)
    out = []
    for li in range(0, len(bars), bars_per_line):
        group = bars[li : li + bars_per_line]
        t0 = grid.time(group[0][0].tick) if group and group[0] else 0
        sign, a = ("-" if t0 < 0 else ""), abs(t0)
        out.append(f"bar {li + 1}  ({sign}{int(a // 60)}:{a % 60:05.2f})")
        rows = [names[s].ljust(w) + "|" for s in range(len(tuning))]
        for bar in group:
            starts = {c.tick: c for c in bar if c.note is not None and not c.tied}
            for col in _columns(bar):
                c = starts.get(col)
                cell = ["-" if c is None or c.note.string != s else str(c.note.fret) for s in range(len(tuning))]
                wid = max(len(x) for x in cell)
                for s in range(len(tuning)):
                    rows[s] += cell[s].ljust(wid, "-") + "-"
            for s in range(len(tuning)):
                rows[s] += "|"
        out += reversed(rows)  # highest string on top
        out.append("")
    return "\n".join(out)


def write_midi(path: Path, notes: list[QNote], grid: Grid) -> None:
    """Quantized notes with a per-beat tempo map, so it lines up with the recording."""
    k = 480 // TPB
    mid = mido.MidiFile(ticks_per_beat=480)
    meta, tr = mido.MidiTrack(), mido.MidiTrack()
    mid.tracks += [meta, tr]
    meta.append(mido.MetaMessage("time_signature", numerator=grid.bpb, denominator=4, time=0))
    bt = grid.beat_times
    lead = max(bt[0], 0.0)  # silence before bar 1, as a leading tempo segment
    if lead > 0.01:
        meta.append(mido.MetaMessage("set_tempo", tempo=int(lead * 1e6), time=0))
        shift = 480
    else:
        shift = 0
    last = 0
    for i in range(len(bt) - 1):
        tick = shift + i * 480
        meta.append(mido.MetaMessage("set_tempo", tempo=int((bt[i + 1] - bt[i]) * 1e6), time=tick - last))
        last = tick
    events = []
    for n in notes:
        events.append((shift + n.tick * k, 1, n.pitch))
        events.append((shift + (n.tick + n.dur) * k, 0, n.pitch))
    events.sort(key=lambda e: (e[0], e[1]))
    tr.append(mido.Message("program_change", program=33, time=0))
    last = 0
    for t, on, p in events:
        tr.append(mido.Message("note_on" if on else "note_off", note=int(p), velocity=90 if on else 0, time=t - last))
        last = t
    mid.save(path)


def to_jsonable_grid(grid: Grid) -> dict:
    return {"beat_times": [round(float(x), 4) for x in grid.beat_times], "bpb": grid.bpb, "tpb": TPB}


def chunks_to_rows(bars: list[list[Chunk]]) -> list[dict]:
    rows = []
    for bi, bar in enumerate(bars):
        for c in bar:
            if c.note is not None and not c.tied:
                rows.append({"bar": bi + 1, "tick": c.tick, "dur": c.note.dur, "pitch": c.note.pitch,
                             "string": c.note.string, "fret": c.note.fret})
    return rows

