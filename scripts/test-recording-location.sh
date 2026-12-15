#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/location-tests
swiftc -swift-version 5 -parse-as-library -D R2R_SELFTEST \
  Sources/Ready2Record/DiagnosticLog.swift \
    Sources/Ready2Record/RecordingLocation.swift Sources/Ready2Record/Library.swift \
    Sources/Ready2Record/Player.swift Tests/Support/RecordingLocationChecks.swift \
    scripts/tests/RecordingLocationSmoke.swift -o .build/location-tests/location-smoke
.build/location-tests/location-smoke
