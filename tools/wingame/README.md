<p align="center"><strong>wingame</strong> — Install and play sandboxed Windows games on Apple Silicon.</p>

## Quickstart

Install Game Porting Toolkit (`brew install --cask gcenx/wine/game-porting-toolkit`) and `unar` (`brew install unar icoutils`), then install and launch a game:

```sh
chmod +x wingame
./wingame add /path/to/installer-or-iso
./wingame list
./wingame play "Game Name"
```

Prefixes, logs, and automatic save backups live under `~/Games` (override with `WINGAME_HOME`), and app launchers are written to `~/Applications/Windows Games`.
