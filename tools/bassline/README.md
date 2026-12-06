<p align="center"><strong>Isolate the bass line from a song and transcribe it to tab, Guitar Pro, MIDI, and a synced practice viewer.</strong></p>

## Quickstart

```sh
uv sync
uv run bassline run song.mp3 --view
```

Outputs land in `out/<song>/` (`bass.gp5`, `tab.txt`, `bass.mid`, isolated stems, and `viewer/`); models (~600 MB) download on first run.
