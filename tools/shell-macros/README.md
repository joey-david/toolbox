<p align="center"><strong>shell-macros</strong> — Small macOS shell, Hammerspoon, and LaunchAgent macros.</p>

## Quickstart

Pick only the files you want:

```sh
source agy-resume.zsh                          # adds `agy resume` fzf picker (needs fzf, sqlite3)
cat hammerspoon-mailto.lua >> ~/.hammerspoon/init.lua   # copy mailto: addresses instead of opening Mail
cp yt1440 ~/.local/bin/yt1440 && chmod +x ~/.local/bin/yt1440  # yt-dlp capped at 1440p
cp dictation-key-remap.plist ~/Library/LaunchAgents/ && launchctl load ~/Library/LaunchAgents/dictation-key-remap.plist
```

`dictation-key-remap.plist` remaps the macOS Dictation key to F18 via `hidutil` at login.
