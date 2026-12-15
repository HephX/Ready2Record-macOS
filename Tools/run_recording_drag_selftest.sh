#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-drag.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
swiftc -swift-version 5 -parse-as-library Sources/Ready2Record/RecordingDrag.swift \
    Tools/recording_drag_selftest.swift -o "$r2r_test_dir/check"
"$r2r_test_dir/check"
