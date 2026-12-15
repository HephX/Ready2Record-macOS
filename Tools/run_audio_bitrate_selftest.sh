#!/bin/bash
set -euo pipefail
r2r_project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-bitrate.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library \
  -target "$(uname -m)-apple-macosx14.2" \
  "$r2r_project_dir/Sources/Ready2Record/RecorderError.swift" \
  "$r2r_project_dir/Sources/Ready2Record/AudioTimeline.swift" \
  "$r2r_project_dir/Sources/Ready2Record/AudioBitrate.swift" \
  "$r2r_project_dir/Sources/Ready2Record/Exporter.swift" \
  "$r2r_project_dir/Tools/audio_bitrate_selftest.swift" \
  -o "$r2r_test_dir/audio_bitrate_selftest"
"$r2r_test_dir/audio_bitrate_selftest"
