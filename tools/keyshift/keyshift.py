#!/usr/bin/env python3
"""Translate input text by shifting keys along their keyboard rows."""

from __future__ import annotations

import argparse
import sys
from typing import Dict, Tuple


ROWS = [
    "`1234567890-=",
    "qwertyuiop[]\\",
    "asdfghjkl;'",
    "zxcvbnm,./",
]


def build_char_positions() -> Dict[str, Tuple[str, int]]:
    """Map each key (lower and upper) to its row string and position."""
    positions: Dict[str, Tuple[str, int]] = {}
    for row in ROWS:
        for idx, char in enumerate(row):
            positions[char] = (row, idx)

        upper_row = row.upper()
        if upper_row != row:
            for idx, char in enumerate(upper_row):
                positions[char] = (upper_row, idx)

    return positions


CHAR_POSITIONS = build_char_positions()


def shift_char(char: str, shift: int) -> str:
    """Shift a single character along its keyboard row by ``shift`` steps."""
    if shift == 0:
        return char

    row_info = CHAR_POSITIONS.get(char)
    if row_info is None:
        return char

    row, idx = row_info
    row_len = len(row)
    target = (idx + shift) % row_len
    return row[target]


def shift_text(text: str, shift: int) -> str:
    """Shift each character using ``shift`` steps, leaving unknown chars untouched."""
    return "".join(shift_char(ch, shift) for ch in text)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "text",
        nargs="?",
        help="text to shift (reads from stdin if omitted)",
    )
    parser.add_argument(
        "-s",
        "--shift",
        type=int,
        default=1,
        help="how many keys to shift (positive=right, negative=left)",
    )
    args = parser.parse_args(argv)

    if args.text is not None:
        print(shift_text(args.text, args.shift))
        return 0

    # Read from stdin when no positional text is provided.
    for line in sys.stdin:
        print(shift_text(line.rstrip("\n"), args.shift))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
