#!/usr/bin/env bash
# Creates a distributable macOS .dmg containing standalone Pip.app + Applications symlink.
# Optional: set SIGN_IDENTITY="Developer ID Application: ..." and APPLE_NOTARY_PROFILE="..." for notarization.
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build-app.sh

# Portability gate: fail if any non-system Homebrew/local dylib path remains
if otool -L build/Pip.app/Contents/MacOS/Pip | grep -qE '/opt/homebrew|/usr/local'; then
    echo "ERROR: Non-portable dylib reference found in build/Pip.app/Contents/MacOS/Pip"
    otool -L build/Pip.app/Contents/MacOS/Pip
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
DMG="build/Pip-${VERSION}-arm64.dmg"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp -R build/Pip.app "$STAGE/Pip.app"
ln -s /Applications "$STAGE/Applications"

rm -f "$DMG"
hdiutil create -volname "Pip ${VERSION}" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

if [[ -n "${APPLE_NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
fi

shasum -a 256 "$DMG" > "${DMG}.sha256"
echo "Packaged $DMG (sha256 written to ${DMG}.sha256)"
