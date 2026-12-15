#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-meeting.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
src=Sources/Ready2Record
xcrun swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.2" \
    "$src/AppLanguage.swift" "$src/RecorderError.swift" "$src/AudioTimeline.swift" "$src/TrackWriter.swift" \
    "$src/DiagnosticLog.swift" "$src/ShortRecordingPolicy.swift" \
    "$src/MeetingWindow.swift" "$src/MeetingCapture.swift" Tools/meeting_video_selftest.swift -o "$r2r_test_dir/check"
"$r2r_test_dir/check" "$r2r_test_dir" "$@"
