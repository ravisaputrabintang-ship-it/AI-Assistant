#!/usr/bin/env bash
# Builds Pip with SwiftPM and wraps it into build/Pip.app (ad-hoc signed).
# Usage: scripts/build-app.sh [--debug]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
if [[ "${1:-}" == "--debug" ]]; then CONFIG=debug; fi

swift build -c "$CONFIG" --product Pip
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP=build/Pip.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Pip" "$APP/Contents/MacOS/Pip"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Ad-hoc signature: changes on every build, so macOS may ask for permissions again
# after a rebuild (PLAN.md R7). Stable signing comes with the Xcode project (M11).
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP ($CONFIG)"
