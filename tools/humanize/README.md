<p align="center"><strong>humanize</strong> — Local Apple Silicon rewriter that lightly edits AI-sounding text.</p>

## Quickstart

Install `uv` (`brew install uv`), then run the TUI or pipe text through it:

```sh
chmod +x humanize
./humanize
pbpaste | ./humanize | pbcopy
```

Requires Apple Silicon; the first run downloads ~2.3 GB (`HUMANIZE_MODEL`, `HUMANIZE_THRESHOLD`, `HUMANIZE_CHUNK_WORDS`, and `HUMANIZE_TRIES` configure it).
