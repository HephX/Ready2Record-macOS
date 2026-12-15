#!/bin/bash
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  printf '%s\n' 'Der Audio-Selbsttest benötigt macOS und dessen Command Line Tools.' >&2
  exit 2
fi

r2r_project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-selftest.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT

xcrun --sdk macosx swiftc \
  -swift-version 5 -parse-as-library -D R2R_SELFTEST \
  -target "$(uname -m)-apple-macosx14.2" \
  "$r2r_project_dir/Sources/Ready2Record/AudioSampleBufferConversion.swift" \
  "$r2r_project_dir/Sources/Ready2Record/MicFormatNormalizer.swift" \
  "$r2r_project_dir/Sources/Ready2Record/RecorderError.swift" \
  "$r2r_project_dir/Sources/Ready2Record/AudioTimeline.swift" \
  "$r2r_project_dir/Sources/Ready2Record/TrackWriter.swift" \
  "$r2r_project_dir/Tests/Support/AudioConversionChecks.swift" \
  "$r2r_project_dir/Tests/Support/MicNormalizationChecks.swift" \
  "$r2r_project_dir/Tools/system_audio_conversion_selftest.swift" \
  -o "$r2r_test_dir/audio_selftest"

"$r2r_test_dir/audio_selftest"
