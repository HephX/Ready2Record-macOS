#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/transcription-tests
swiftc Sources/Ready2Record/DiagnosticLog.swift -swift-version 5 -parse-as-library Sources/Ready2Record/RecordingLocation.swift Sources/Ready2Record/Transcription.swift scripts/tests/TranscriptionSmoke.swift -o .build/transcription-tests/state-smoke
.build/transcription-tests/state-smoke
