#!/bin/zsh
# Developer convenience only. End users use the native setup sheet in Ready2Record.
set -euo pipefail
cd "$(dirname "$0")"
APP="build/Ready2Record.app/Contents/Resources"
if [[ ! -x "$APP/TranscriptionRuntime/python/bin/python3" ]]; then
    echo 'Build the app with ./build.sh first.' >&2
    exit 1
fi
exec "$APP/TranscriptionRuntime/python/bin/python3" -I -B "$APP/transcribe.py" --prefetch
