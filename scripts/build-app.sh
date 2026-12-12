#!/usr/bin/env bash
# Builds Pip with SwiftPM and wraps it into build/Pip.app, signed with the local
# "Pip Local Signing" certificate if the login keychain has it, else ad-hoc.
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

# A fixed certificate keeps the app's identity the same across rebuilds, so macOS keeps the
# microphone and Screen Recording permissions (PLAN.md R7). Without it, sign ad-hoc: that
# identity changes on every build and macOS asks again. scripts/make-signing-cert.sh makes it.
IDENTITY="Pip Local Signing"
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
    codesign --force --sign "$IDENTITY" "$APP"
    SIGNED_WITH="$IDENTITY"
else
    codesign --force --sign - "$APP"
    SIGNED_WITH="ad-hoc (permissions reset on rebuild; run scripts/make-signing-cert.sh)"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($CONFIG), signed: $SIGNED_WITH"
