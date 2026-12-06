<p align="center"><strong>Wink-to-click gaze control for macOS that personalizes itself from everyday use.</strong></p>

## Quickstart

```sh
scripts/fetch-assets.sh
scripts/build-app.sh --install
open ~/Applications/GazeMac.app
```

Grant Camera, Accessibility, and Screen Recording permissions, then press `⌥⇧W` for wink setup and `⌥⇧C` for calibration; `scripts/fetch-assets.sh` downloads the MediaPipe dylib and Core ML models (~55 MB) omitted from this repo.
