#!/usr/bin/env bash
# Builds Pip with SwiftPM (Swift 6), bundles whisper/ggml dylibs into build/Pip.app/Contents/Frameworks
# so Pip.app is portable without runtime Homebrew path coupling, and signs with entitlements.
# Usage: scripts/build-app.sh [--debug] [--no-embed]
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG=release
EMBED=1
for arg in "$@"; do
    case "$arg" in
        --debug) CONFIG=debug ;;
        --no-embed) EMBED=0 ;;
    esac
done

swift build -c "$CONFIG" --product Pip
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP=build/Pip.app
FRAMEWORKS="$APP/Contents/Frameworks"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$FRAMEWORKS"
cp "$BIN_DIR/Pip" "$APP/Contents/MacOS/Pip"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Embed non-system dylibs (libwhisper, libggml*, backend plugins) and rewrite rpaths to @executable_path/../Frameworks
if (( EMBED == 1 )); then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Pip" 2>/dev/null || true

    copy_and_fix() {
        local binary="$1"
        local dep base target
        while IFS= read -r dep; do
            [[ -z "$dep" ]] && continue
            [[ "$dep" == /System/* || "$dep" == /usr/lib/* || "$dep" == @* ]] && continue
            if [[ -f "$dep" ]]; then
                base="$(basename "$dep")"
                target="$FRAMEWORKS/$base"
                if [[ ! -f "$target" ]]; then
                    cp -L "$dep" "$target"
                    chmod 755 "$target"
                    install_name_tool -id "@rpath/$base" "$target" 2>/dev/null || true
                    copy_and_fix "$target"
                fi
                install_name_tool -change "$dep" "@rpath/$base" "$binary" 2>/dev/null || true
            fi
        done < <(otool -L "$binary" | tail -n +2 | awk '{print $1}')
    }

    copy_and_fix "$APP/Contents/MacOS/Pip"

    # Also bundle ggml dynamic backend plugins (Metal/CPU/BLAS) if present next to Homebrew ggml
    for plugin_dir in /opt/homebrew/opt/ggml/libexec /opt/homebrew/lib /usr/local/opt/ggml/libexec; do
        if [[ -d "$plugin_dir" ]]; then
            for so in "$plugin_dir"/libggml-*.so "$plugin_dir"/libggml-*.dylib; do
                if [[ -f "$so" ]]; then
                    base="$(basename "$so")"
                    if [[ ! -f "$FRAMEWORKS/$base" ]]; then
                        cp -L "$so" "$FRAMEWORKS/$base"
                        chmod 755 "$FRAMEWORKS/$base"
                        install_name_tool -id "@rpath/$base" "$FRAMEWORKS/$base" 2>/dev/null || true
                        copy_and_fix "$FRAMEWORKS/$base"
                    fi
                fi
            done
        fi
    done
fi

IDENTITY="${SIGN_IDENTITY:-Pip Local Signing}"
ENTITLEMENTS_FLAG=()
if [[ -f Resources/Pip.entitlements ]]; then
    ENTITLEMENTS_FLAG=(--entitlements Resources/Pip.entitlements)
fi

sign_target() {
    local item="$1"
    if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
        codesign --force --options runtime --sign "$IDENTITY" "${ENTITLEMENTS_FLAG[@]}" "$item" 2>/dev/null \
            || codesign --force --sign "$IDENTITY" "${ENTITLEMENTS_FLAG[@]}" "$item"
    else
        codesign --force --sign - "$item"
    fi
}

# Sign embedded frameworks first, then the main bundle
if (( EMBED == 1 )); then
    for lib in "$FRAMEWORKS"/*.dylib "$FRAMEWORKS"/*.so; do
        [[ -f "$lib" ]] || continue
        if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
            codesign --force --sign "$IDENTITY" "$lib"
        else
            codesign --force --sign - "$lib"
        fi
    done
fi

if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
    sign_target "$APP"
    SIGNED_WITH="$IDENTITY"
else
    codesign --force --sign - "$APP"
    SIGNED_WITH="ad-hoc (permissions reset on rebuild; run scripts/make-signing-cert.sh)"
fi

codesign --verify --strict --deep "$APP"
echo "Built $APP ($CONFIG, embed=$EMBED), signed: $SIGNED_WITH"
