#!/bin/bash
set -euo pipefail
r2r_project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-drift.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
xcrun --sdk macosx swiftc -O -swift-version 5 -parse-as-library -D R2R_SELFTEST \
  -target "$(uname -m)-apple-macosx14.2" \
  "$r2r_project_dir/Sources/Ready2Record/AudioSampleBufferConversion.swift" \
  "$r2r_project_dir/Sources/Ready2Record/MicFormatNormalizer.swift" \
  "$r2r_project_dir/Sources/Ready2Record/RecorderError.swift" \
  "$r2r_project_dir/Sources/Ready2Record/AudioTimeline.swift" \
  "$r2r_project_dir/Sources/Ready2Record/TrackWriter.swift" \
  "$r2r_project_dir/Sources/Ready2Record/AudioBitrate.swift" \
  "$r2r_project_dir/Sources/Ready2Record/Exporter.swift" \
  "$r2r_project_dir/Tests/Support/AudioDriftChecks.swift" \
  "$r2r_project_dir/Tools/audio_drift_selftest.swift" \
  -o "$r2r_test_dir/audio_drift_selftest"
"$r2r_test_dir/audio_drift_selftest"
