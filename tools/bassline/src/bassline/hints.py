"""User hints: everything you know about the song that the algorithms might get wrong.

Hints live in `<workdir>/hints.toml`. Times are always in seconds of the
*original* file, so you can read them straight off any audio player.
"""

from __future__ import annotations

import tomllib
from dataclasses import asdict, dataclass, field, fields
from pathlib import Path

import librosa

TUNINGS = {
    "standard": "E1 A1 D2 G2",
    "drop-d": "D1 A1 D2 G2",
    "d-standard": "D1 G1 C2 F2",
    "eb-standard": "Eb1 Ab1 Db2 Gb2",
    "5-string": "B0 E1 A1 D2 G2",
    "6-string": "B0 E1 A1 D2 G2 C3",
}

Range = list[float]  # [start_s, end_s]


@dataclass
class Hints:
    # --- what to process -------------------------------------------------
    start: float | None = None  # crop: seconds into the original file
    end: float | None = None

    # --- separation ------------------------------------------------------
    # One model or several (several = ensemble average of the bass stems).
    models: list[str] = field(default_factory=lambda: ["BS-Roformer-SW.ckpt"])
    silent: list[Range] = field(default_factory=list)  # bass is NOT playing here

    # --- instrument ------------------------------------------------------
    tuning: str = "standard"  # a name from TUNINGS or notes low->high, e.g. "B0 E1 A1 D2 G2"
    max_fret: int = 24
    position: int | None = None  # preferred fretting-hand position (fret number)
    lowest: str | None = None  # lowest note actually played (default: lowest open string)
    highest: str | None = None

    # --- pitch -----------------------------------------------------------
    octave_up: list[Range] = field(default_factory=list)  # force notes here up an octave
    octave_down: list[Range] = field(default_factory=list)
    tuning_cents: float | None = None  # recording's offset from A440; None = auto-detect
    voicing: float = 0.35  # CREPE periodicity needed to count as a note (0-1); lower = more notes
    gate_db: float = 35.0  # ignore anything this many dB below the stem's loud parts
    onset_sensitivity: float = 1.0  # >1 finds more re-plucked repeated notes, <1 fewer
    min_note_ms: float = 45.0

    # --- rhythm ----------------------------------------------------------
    bpm: float | None = None  # fixes half/double tempo; exact grid if constant_tempo
    constant_tempo: bool = False  # True = metronomic grid from bpm (+ first_downbeat)
    first_downbeat: float | None = None  # time of any "beat 1"
    time_signature: str | None = None  # "4/4", "3/4", ... (quarter-note beats)
    grid: int = 16  # finest straight note: 8, 16 or 32
    triplets: str = "auto"  # "off", "auto" (per beat), "on"
    fill_gaps: bool = True  # extend notes over tiny gaps (cleaner reading)

    # --- notation --------------------------------------------------------
    key: str | None = None  # e.g. "E minor", "Bb major"; None = estimate
    title: str | None = None

    def tuning_midi(self) -> list[int]:
        spec = TUNINGS.get(self.tuning.lower(), self.tuning)
        return [int(librosa.note_to_midi(n)) for n in spec.replace(",", " ").split()]

    def pitch_range(self) -> tuple[int, int]:
        tun = self.tuning_midi()
        lo = int(librosa.note_to_midi(self.lowest)) if self.lowest else min(tun)
        hi = int(librosa.note_to_midi(self.highest)) if self.highest else max(tun) + self.max_fret
        return lo, hi

    def time_sig(self) -> tuple[int, int] | None:
        if not self.time_signature:
            return None
        n, d = self.time_signature.split("/")
        return int(n), int(d)


def load(path: Path) -> Hints:
    if not path.exists():
        return Hints()
    data = tomllib.loads(path.read_text())
    known = {f.name for f in fields(Hints)}
    unknown = set(data) - known
    if unknown:
        raise SystemExit(f"{path}: unknown hint(s): {', '.join(sorted(unknown))}")
    if isinstance(data.get("models"), str):
        data["models"] = [data["models"]]
    return Hints(**data)


def _toml_value(v) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, str):
        return f'"{v}"'
    if isinstance(v, list):
        return "[" + ", ".join(_toml_value(x) for x in v) + "]"
    if isinstance(v, float):
        return f"{v:g}"
    return str(v)


COMMENTS = {
    "start": "crop start (s)",
    "end": "crop end (s)",
    "models": 'separation model(s); several = ensemble, e.g. ["BS-Roformer-SW.ckpt", "htdemucs_ft.yaml"]',
    "silent": "[[start, end], ...] ranges where the bass is NOT playing (removes bleed)",
    "tuning": "standard | drop-d | d-standard | eb-standard | 5-string | 6-string | \"B0 E1 A1 D2 G2\"",
    "max_fret": "highest fret on your bass",
    "position": "preferred hand position, e.g. 5 to keep lines around the 5th fret",
    "lowest": "lowest note played, e.g. \"E1\" (helps octave errors)",
    "highest": "highest note played",
    "octave_up": "[[start, end], ...] ranges whose notes come out an octave too low",
    "octave_down": "[[start, end], ...] ranges whose notes come out an octave too high",
    "tuning_cents": "recording's detuning vs A440 in cents (auto if unset)",
    "voicing": "0-1 pitch confidence needed for a note; lower = more (ghost) notes",
    "gate_db": "ignore stem content this many dB below its loud parts",
    "onset_sensitivity": ">1 splits more repeated notes, <1 fewer",
    "min_note_ms": "drop detected notes shorter than this",
    "bpm": "tempo; fixes half/double-time detection",
    "constant_tempo": "true = exact metronome grid from bpm (good for click-track recordings)",
    "first_downbeat": "time (s) of any bar's beat 1, if bars come out shifted",
    "time_signature": "\"4/4\", \"3/4\", ...",
    "grid": "finest straight note value: 8, 16 or 32",
    "triplets": "off | auto | on",
    "fill_gaps": "extend notes over gaps shorter than one grid step",
    "key": "\"E minor\", \"Bb major\", ... (sets key signature/spelling)",
    "title": "score title",
}


def write_template(path: Path, hints: Hints, detected: dict[str, str]) -> None:
    """Write hints.toml with every option listed; unset ones commented out."""
    lines = [
        "# bassline hints — edit and re-run `bassline run <this folder>`.",
        "# Times are seconds in the ORIGINAL audio file.",
        "",
    ]
    defaults = Hints()
    for f in fields(Hints):
        v = getattr(hints, f.name)
        comment = COMMENTS.get(f.name, "")
        if f.name in detected:
            comment += f"  [first run: {detected[f.name]}]"
        if v is None:
            lines.append(f"# {f.name} = ?".ljust(34) + f"  # {comment}")
        else:
            prefix = "" if v != getattr(defaults, f.name) or f.name in ("tuning", "models") else "# "
            lines.append(f"{prefix}{f.name} = {_toml_value(v)}".ljust(34) + f"  # {comment}")
    path.write_text("\n".join(lines) + "\n")


def as_dict(h: Hints) -> dict:
    return asdict(h)
