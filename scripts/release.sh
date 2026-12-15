#!/bin/zsh
# Ready2Record release automation.
# Intentionally lives in scripts/ (not build/ or .build/) and is source-controlled.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

usage() {
    echo "Usage: ./scripts/release.sh <version>" >&2
    echo "Example: ./scripts/release.sh 0.1.2" >&2
    exit 2
}

[[ $# -eq 1 ]] || usage
VERSION="$1"

if ! print -r -- "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'; then
    echo "Fehler: Ungültige Versionsnummer: $VERSION" >&2
    exit 2
fi

ENV_FILE="$ROOT/.env"
if [[ ! -f "$ENV_FILE" ]]; then
    echo "Fehler: $ENV_FILE fehlt." >&2
    echo "Erstelle sie mit: cp .env.example .env" >&2
    exit 1
fi

set -a
source "$ENV_FILE"
set +a

require_env() {
    local name="$1"
    if [[ -z "${(P)name:-}" ]]; then
        echo "Fehler: $name fehlt in .env." >&2
        exit 1
    fi
}

require_env BUNNY_STORAGE_ZONE
require_env BUNNY_STORAGE_HOST
require_env BUNNY_STORAGE_KEY
require_env BUNNY_API_KEY
require_env BUNNY_PUBLIC_BASE_URL
require_env BUNNY_RELEASE_PATH

STORAGE_HOST="${BUNNY_STORAGE_HOST#https://}"
STORAGE_HOST="${STORAGE_HOST#http://}"
STORAGE_HOST="${STORAGE_HOST%/}"
PUBLIC_BASE="${BUNNY_PUBLIC_BASE_URL%/}"
RELEASE_PATH="${BUNNY_RELEASE_PATH#/}"
RELEASE_PATH="${RELEASE_PATH%/}"

APPCAST_URL="$PUBLIC_BASE/$RELEASE_PATH/appcast.xml"
ZIP_NAME="Ready2Record-$VERSION.zip"
ZIP_URL="$PUBLIC_BASE/$RELEASE_PATH/$ZIP_NAME"
INFO_PLIST="$ROOT/Resources/Info.plist"

if [[ -n "$(git status --porcelain --untracked-files=all)" ]]; then
    echo "Fehler: Der Git-Working-Tree ist nicht sauber." >&2
    echo "Codeänderungen zuerst committen oder verwerfen. .env ist absichtlich ignoriert." >&2
    git status --short >&2
    exit 1
fi

CURRENT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
CURRENT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST")"
FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$INFO_PLIST")"

if [[ "$FEED_URL" != "$APPCAST_URL" ]]; then
    echo "Fehler: SUFeedURL ($FEED_URL) stimmt nicht mit dem Release-Ziel ($APPCAST_URL) überein." >&2
    exit 1
fi

if [[ "$CURRENT_VERSION" == "$VERSION" ]]; then
    echo "Fehler: $VERSION ist bereits die Version in Resources/Info.plist." >&2
    echo "Für einen neuen Release eine höhere Version angeben." >&2
    exit 1
fi

if ! print -r -- "$CURRENT_BUILD" | grep -Eq '^[0-9]+$'; then
    echo "Fehler: CFBundleVersion ist nicht numerisch: $CURRENT_BUILD" >&2
    exit 1
fi

NEW_BUILD=$(( CURRENT_BUILD + 1 ))

if [[ "${SIGN_ID:-"-"}" == "-" || -z "${SIGN_ID:-}" ]]; then
    if [[ "${ALLOW_ADHOC_RELEASE:-false}" != "true" ]]; then
        echo "Fehler: Release wäre nur ad-hoc signiert." >&2
        echo "Setze Developer-ID SIGN_ID oder erlaube Test-Releases explizit mit ALLOW_ADHOC_RELEASE=true." >&2
        exit 1
    fi
    echo "WARNUNG: Dieser Release wird ad-hoc signiert (Testphase, nicht öffentliche Distribution)." >&2
fi

if remote_appcast="$(curl -fsS --max-time 10 "$APPCAST_URL" 2>/dev/null)"; then
    if print -r -- "$remote_appcast" | grep -Fq "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>"; then
        echo "Fehler: Version $VERSION ist im öffentlichen Appcast bereits veröffentlicht." >&2
        exit 1
    fi
fi

RELEASE_DIR="${TMPDIR:-/tmp}/ready2record-release-$VERSION"
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"
INFO_BACKUP="$RELEASE_DIR/Info.plist.before-release"
cp "$INFO_PLIST" "$INFO_BACKUP"

restore_on_failure() {
    local exit_code="$1"
    if (( exit_code != 0 )) && [[ -f "$INFO_BACKUP" ]]; then
        cp "$INFO_BACKUP" "$INFO_PLIST"
        echo "Release fehlgeschlagen; Resources/Info.plist wurde wiederhergestellt." >&2
    fi
}
trap 'restore_on_failure $?' EXIT

echo "==> Release vorbereiten: $CURRENT_VERSION (Build $CURRENT_BUILD) -> $VERSION (Build $NEW_BUILD)"

plutil -replace CFBundleShortVersionString -string "$VERSION" "$INFO_PLIST"
plutil -replace CFBundleVersion -string "$NEW_BUILD" "$INFO_PLIST"

echo "==> App bauen"
./build.sh

BUILT_PLIST="$ROOT/build/Ready2Record.app/Contents/Info.plist"
BUILT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILT_PLIST")"
BUILT_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$BUILT_PLIST")"
BUILT_FEED="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$BUILT_PLIST")"

[[ "$BUILT_VERSION" == "$VERSION" ]] || { echo "Fehler: Build-Version ist $BUILT_VERSION statt $VERSION." >&2; exit 1; }
[[ "$BUILT_BUILD" == "$NEW_BUILD" ]] || { echo "Fehler: Buildnummer ist $BUILT_BUILD statt $NEW_BUILD." >&2; exit 1; }
[[ "$BUILT_FEED" == "$APPCAST_URL" ]] || { echo "Fehler: Build verwendet falschen Update-Feed: $BUILT_FEED" >&2; exit 1; }

echo "==> ZIP erzeugen"
ditto -c -k --sequesterRsrc --keepParent     "$ROOT/build/Ready2Record.app"     "$RELEASE_DIR/$ZIP_NAME"

GENERATE_APPCAST="$(find "$ROOT/.build/artifacts" -path '*/Sparkle/bin/generate_appcast' -type f -print -quit)"
if [[ -z "$GENERATE_APPCAST" || ! -x "$GENERATE_APPCAST" ]]; then
    echo "Fehler: Sparkle generate_appcast wurde nicht gefunden." >&2
    exit 1
fi

echo "==> Sparkle-Appcast erzeugen und signieren"
"$GENERATE_APPCAST"     --download-url-prefix "$PUBLIC_BASE/$RELEASE_PATH/"     "$RELEASE_DIR"

APPCAST_FILE="$RELEASE_DIR/appcast.xml"
[[ -f "$APPCAST_FILE" ]] || { echo "Fehler: appcast.xml wurde nicht erzeugt." >&2; exit 1; }

grep -Fq "<sparkle:version>$NEW_BUILD</sparkle:version>" "$APPCAST_FILE" || {
    echo "Fehler: appcast.xml enthält nicht Build $NEW_BUILD." >&2
    exit 1
}
grep -Fq "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" "$APPCAST_FILE" || {
    echo "Fehler: appcast.xml enthält nicht Version $VERSION." >&2
    exit 1
}
grep -Fq "url=\"$ZIP_URL\"" "$APPCAST_FILE" || {
    echo "Fehler: appcast.xml enthält nicht die erwartete Bunny-URL." >&2
    exit 1
}
grep -Fq 'sparkle:edSignature=' "$APPCAST_FILE" || {
    echo "Fehler: Sparkle EdDSA-Signatur fehlt." >&2
    exit 1
}

STORAGE_BASE="https://$STORAGE_HOST/$BUNNY_STORAGE_ZONE/$RELEASE_PATH"

echo "==> ZIP zu Bunny Storage hochladen"
curl -fsS --retry 3 --request PUT     --url "$STORAGE_BASE/$ZIP_NAME"     --header "AccessKey: $BUNNY_STORAGE_KEY"     --header "Content-Type: application/octet-stream"     --upload-file "$RELEASE_DIR/$ZIP_NAME"     >/dev/null

echo "==> appcast.xml zu Bunny Storage hochladen"
curl -fsS --retry 3 --request PUT     --url "$STORAGE_BASE/appcast.xml"     --header "AccessKey: $BUNNY_STORAGE_KEY"     --header "Content-Type: application/xml"     --upload-file "$APPCAST_FILE"     >/dev/null

echo "==> CDN-Cache für appcast.xml leeren"
PURGE_URL="$(python3 -c 'import sys, urllib.parse; print("https://api.bunny.net/purge?url=" + urllib.parse.quote(sys.argv[1], safe=""))' "$APPCAST_URL")"
curl -fsS --retry 3 --request POST --url "$PURGE_URL" --header "AccessKey: $BUNNY_API_KEY" >/dev/null

echo "==> Öffentlichen Release prüfen"
verified=0
for attempt in {1..10}; do
    if published_appcast="$(curl -fsS --max-time 15 "$APPCAST_URL" 2>/dev/null)" &&        print -r -- "$published_appcast" | grep -Fq "<sparkle:version>$NEW_BUILD</sparkle:version>" &&        print -r -- "$published_appcast" | grep -Fq "<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>" &&        print -r -- "$published_appcast" | grep -Fq "url=\"$ZIP_URL\""; then
        verified=1
        break
    fi
    sleep 2
done

if (( verified != 1 )); then
    echo "Fehler: Öffentlicher appcast.xml zeigt nach dem Upload nicht auf Version $VERSION / Build $NEW_BUILD." >&2
    exit 1
fi

curl -fsS --max-time 30 --range 0-0 "$ZIP_URL" -o /dev/null

echo
echo "Release erfolgreich:"
echo "  Version: $VERSION"
echo "  Build:   $NEW_BUILD"
echo "  Appcast: $APPCAST_URL"
echo "  Archiv:  $ZIP_URL"
echo "  Lokal:   $RELEASE_DIR"
echo
echo "Resources/Info.plist bleibt absichtlich auf $VERSION / Build $NEW_BUILD."
echo "Der Agent soll diese Versionsänderung nach erfolgreichem Release committen und pushen."
