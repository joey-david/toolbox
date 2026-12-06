#!/usr/bin/env bash
# Downloads the prebuilt models MacGaze publishes (MIT): MediaPipe C dylib,
# BlazeGaze Core ML model, MediaPipe face landmarker with blendshapes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; mkdir -p "$ROOT/Assets"; cd "$ROOT/Assets"
R=https://github.com/AACTools/MacGaze/releases/download/v0.1.0-assets
[ -f libmediapipe.dylib ] || curl -fL "$R/libmediapipe.dylib" -o libmediapipe.dylib
[ -d blazegaze.mlmodelc ] || { curl -fL "$R/blazegaze.mlmodelc.zip" -o b.zip && unzip -qo b.zip && rm b.zip; }
[ -f face_landmarker_v2_with_blendshapes.task ] || curl -fL "$R/face_landmarker_v2_with_blendshapes.task" -o face_landmarker_v2_with_blendshapes.task
ls -la
