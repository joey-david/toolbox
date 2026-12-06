"""Score a bassline output folder against a synthetic song's truth.csv.

usage: uv run python tests/evaluate.py SYNTH_DIR WORK_DIR
"""

from __future__ import annotations

import csv
import json
import sys
from pathlib import Path

import librosa
import numpy as np
import soundfile as sf


def sdr(ref: np.ndarray, est: np.ndarray) -> float:
    n = min(len(ref), len(est))
    ref, est = ref[:n], est[:n]
    return float(10 * np.log10((ref**2).sum() / (((ref - est) ** 2).sum() + 1e-12)))


def main() -> None:
    synth, work = Path(sys.argv[1]), Path(sys.argv[2])
    truth = [(float(r["start"]), float(r["end"]), int(r["midi"]), int(r["tick"]), int(r["dur"]))
             for r in csv.DictReader((synth / "truth.csv").open())]
    est = [(float(r["start"]), float(r["end"]), int(librosa.note_to_midi(r["note"])))
           for r in csv.DictReader((work / "notes.csv").open())]

    # note-level: onset within 50 ms, pitch exact (and octave-agnostic for diagnosis)
    def match(tol: float, octave_ok: bool):
        used = set()
        hits = 0
        for ts, _, tp, *_ in truth:
            best = None
            for j, (es, _, ep) in enumerate(est):
                if j in used or abs(es - ts) > tol:
                    continue
                if ep == tp or (octave_ok and (ep - tp) % 12 == 0):
                    if best is None or abs(es - ts) < abs(est[best][0] - ts):
                        best = j
            if best is not None:
                used.add(best)
                hits += 1
        p, r = hits / max(len(est), 1), hits / max(len(truth), 1)
        return p, r, 2 * p * r / max(p + r, 1e-9)

    p, r, f = match(0.05, False)
    _, _, fo = match(0.05, True)
    print(f"notes: truth {len(truth)}, detected {len(est)}")
    print(f"onset+pitch  P {p:.3f}  R {r:.3f}  F1 {f:.3f}   (octave-agnostic F1 {fo:.3f})")

    # rhythm: compare quantized ticks from the viewer data (relative to the first note)
    data = json.loads((work / "viewer" / "data.json").read_text())
    q = data["notes"]
    if q:
        t_by_tick = {n["tick"]: n for n in q}  # assumes bar 1 was found (printed below)
        base = 0
        ok = sum(1 for *_, tk, d in truth if (tk - base) in t_by_tick)
        dur_ok = sum(1 for *_, tk, d in truth if (tk - base) in t_by_tick and abs(t_by_tick[tk - base]["dur"] - d) <= 6)
        print(f"rhythm: {ok}/{len(truth)} onsets on the right grid tick, {dur_ok} with duration within a 16th")
        beat_times = data["grid"]["beat_times"]
        print(f"grid: bar 1 at {beat_times[0]:.3f}s, {60 / np.median(np.diff(beat_times)):.1f} bpm, {data['grid']['bpb']}/4")

    ref, _ = sf.read(synth / "bass_only.wav")
    est_a, _ = sf.read(work / "stems" / "bass_raw.flac")
    print(f"bass stem SDR {sdr(ref.mean(1), est_a.mean(1)):.1f} dB")


if __name__ == "__main__":
    main()
