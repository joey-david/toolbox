#!/usr/bin/env bash
# Builds GazeMac.app (release) with models bundled. No Xcode needed.
#   scripts/build-app.sh            -> build/GazeMac.app
#   scripts/build-app.sh --install  -> also copy to ~/Applications
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
for f in Assets/libmediapipe.dylib Assets/face_landmarker_v2_with_blendshapes.task Assets/blazegaze.mlmodelc; do
  [ -e "$f" ] || { echo "missing $f — run scripts/fetch-assets.sh"; exit 1; }
done
swift build -c release --product GazeMac
APP=build/GazeMac.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/GazeMac "$APP/Contents/MacOS/GazeMac"
cp -R Assets/libmediapipe.dylib Assets/face_landmarker_v2_with_blendshapes.task Assets/blazegaze.mlmodelc "$APP/Contents/Resources/"
cp scripts/Info.plist "$APP/Contents/Info.plist"
# Sign with a stable local identity so macOS privacy permissions (Camera,
# Accessibility, Screen Recording) survive rebuilds. Ad-hoc signatures are
# identified by binary hash, so every rebuild looked like a new app.
"$ROOT/scripts/signing-identity.sh"
SIGN_DIR="$HOME/Library/Application Support/GazeMac/signing"
KC="$SIGN_DIR/gazemac.keychain-db"
security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password")" "$KC"
SIGN=(codesign --force --keychain "$KC" --sign "GazeMac Local Signing")
"${SIGN[@]}" "$APP/Contents/Resources/libmediapipe.dylib"
"${SIGN[@]}" --identifier dev.local.gazemac "$APP"
codesign -d -r- "$APP" 2>&1 | grep designated
echo "built $APP"
if [ "${1:-}" = "--install" ]; then
  mkdir -p "$HOME/Applications"; rm -rf "$HOME/Applications/GazeMac.app"
  cp -R "$APP" "$HOME/Applications/"; echo "installed ~/Applications/GazeMac.app"
fi
