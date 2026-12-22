#!/bin/bash
# Builds Spinform.app into ./build. (The Swift target is still called Transmute, the
# app's old name; the binary is renamed Spinform inside the bundle.)
#   ./build-app.sh             build for this Mac
#   ./build-app.sh --install   also copy it to /Applications and open it
# Environment:
#   UNIVERSAL=1        build one app that runs on both Apple Silicon and Intel Macs
#   FFMPEG_BIN=path    bundle this (static) ffmpeg binary inside the app
#   LINK_SERVICE=url LINK_TOKEN=token   turn on "Create link" (see server/links/README.md)
set -euo pipefail
cd "$(dirname "$0")"

ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi

# Apple Intelligence (the FoundationModels framework) comes with the macOS 26 SDK. It's linked
# weakly, so the app still opens on macOS 13-15, where the framework doesn't exist. With an older
# SDK the app is built without it and names screenshots from their text alone.
LINK_FLAGS=()
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
if [[ -n "$SDK_PATH" && -d "$SDK_PATH/System/Library/Frameworks/FoundationModels.framework" ]]; then
  LINK_FLAGS=(-Xlinker -weak_framework -Xlinker FoundationModels)
  echo "==> Apple Intelligence: built in (SDK $(xcrun --sdk macosx --show-sdk-version))"
else
  echo "==> Apple Intelligence: not built in (this macOS SDK has no FoundationModels)"
fi

echo "==> Compiling (release)…"
# The ${a[@]+...} form keeps macOS's bash 3.2 happy with an empty array under `set -u`.
swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} ${LINK_FLAGS[@]+"${LINK_FLAGS[@]}"}
BIN_DIR="$(swift build -c release ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} ${LINK_FLAGS[@]+"${LINK_FLAGS[@]}"} --show-bin-path)"

APP="build/Spinform.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Transmute" "$APP/Contents/MacOS/Spinform"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# CI passes its run number so each download has its own build number (shown in Settings
# and in feedback).
if [[ -n "${BUILD_NUMBER:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
fi

# The "Create link" service (server/links). Without both, Link stays off the wheels.
if [[ -n "${LINK_SERVICE:-}" && -n "${LINK_TOKEN:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :SpinformLinkService string $LINK_SERVICE" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :SpinformLinkToken string $LINK_TOKEN" "$APP/Contents/Info.plist"
  echo "==> Link service: $LINK_SERVICE"
fi

# App icon from a 1024x1024 PNG.
if [[ -f Resources/icon.png ]]; then
  ICONSET="build/AppIcon.iconset"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Optional bundled ffmpeg, found by the app at Contents/MacOS/ffmpeg.
if [[ -n "${FFMPEG_BIN:-}" ]]; then
  cp "$FFMPEG_BIN" "$APP/Contents/MacOS/ffmpeg"
  chmod +x "$APP/Contents/MacOS/ffmpeg"
  codesign --force --sign - "$APP/Contents/MacOS/ffmpeg"
  echo "==> Bundled ffmpeg"
fi

# Ad-hoc signature so macOS will launch it.
codesign --force --sign - "$APP"
echo "==> Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  # Replaces a copy installed under the app's old name too (same bundle identifier).
  rm -rf /Applications/Transmute.app /Applications/Spinform.app
  cp -R "$APP" /Applications/
  echo "==> Installed to /Applications/Spinform.app"
  open /Applications/Spinform.app
else
  echo "Run it with:  open $APP"
fi
