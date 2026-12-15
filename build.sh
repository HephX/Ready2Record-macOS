#!/bin/zsh
# Baut build/Ready2Record.app (ohne Xcode-IDE; Command Line Tools genügen).
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Ready2Record"

APP="build/Ready2Record.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/Ready2Record"
cp Resources/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp transcriber/transcribe.py "$APP/Contents/Resources/transcribe.py"
cp transcriber/model-manifest.json "$APP/Contents/Resources/model-manifest.json"
cp transcriber/THIRD-PARTY-NOTICES.txt "$APP/Contents/Resources/THIRD-PARTY-NOTICES.txt"
zsh scripts/package-transcription.sh "$APP/Contents/Resources/TranscriptionRuntime"

# Sparkle is a binary SwiftPM dependency. The CLI build links it, but unlike Xcode
# does not embed Sparkle.framework in the finished .app for us.
SPARKLE_FRAMEWORK="$(find .build/artifacts -path '*/Sparkle.xcframework/*/Sparkle.framework' -type d -print -quit 2>/dev/null || true)"
if [[ -z "$SPARKLE_FRAMEWORK" ]]; then
    echo "Fehler: Sparkle.framework wurde in .build/artifacts nicht gefunden." >&2
    exit 1
fi
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"

# Ensure the executable resolves embedded frameworks from Contents/Frameworks.
if ! otool -l "$APP/Contents/MacOS/Ready2Record" | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$APP/Contents/MacOS/Ready2Record"
fi

# Optional local overrides for update testing without changing committed production values.
if [[ -n "${R2R_UPDATE_FEED_URL:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :SUFeedURL $R2R_UPDATE_FEED_URL" "$APP/Contents/Info.plist"
fi
if [[ -n "${R2R_SPARKLE_PUBLIC_KEY:-}" ]]; then
    /usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $R2R_SPARKLE_PUBLIC_KEY" "$APP/Contents/Info.plist"
fi

# Ad-hoc-Signatur; für die öffentliche Distribution wird später Developer ID verwendet.
# Sparkle's shipped nested helpers are already signed for development; do not re-sign them
# recursively here. Sign the finished host app after all bundle modifications are complete.
codesign --force --sign "${SIGN_ID:--}" --identifier de.ready2record.app "$APP"
codesign --deep --strict --verify "$APP"
echo "Fertig: $APP"
