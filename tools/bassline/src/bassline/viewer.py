"""Practice viewer: alphaTab score + the separated stems, synced to the recording's beat grid."""

from importlib.resources import files
from pathlib import Path


def write_viewer(path: Path) -> None:
    path.write_text(files("bassline").joinpath("viewer.html").read_text())
