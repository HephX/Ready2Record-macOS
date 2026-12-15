#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-close-test.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
swiftc -swift-version 5 -parse-as-library \
  Sources/Ready2Record/DiagnosticLog.swift Sources/Ready2Record/RecordingLocation.swift \
  Sources/Ready2Record/Library.swift Sources/Ready2Record/CloseIntegration.swift \
  Tools/close_integration_selftest.swift -o "$r2r_test_dir/close-test"
"$r2r_test_dir/close-test"
