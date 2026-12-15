#!/bin/bash
set -euo pipefail
r2r_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/r2r-call-session.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
xcrun swiftc -swift-version 5 -parse-as-library -D R2R_SELFTEST \
  "$r2r_root/Sources/Ready2Record/DiagnosticLog.swift" \
 "$r2r_root/Sources/Ready2Record/RecorderError.swift" \
 "$r2r_root/Sources/Ready2Record/CallSessionState.swift" \
 "$r2r_root/Sources/Ready2Record/NativeCallActivity.swift" \
 "$r2r_root/Sources/Ready2Record/ShortRecordingPolicy.swift" \
 "$r2r_root/Sources/Ready2Record/RecorderViewModel.swift" \
 "$r2r_root/Tests/Support/CallSessionChecks.swift" \
 "$r2r_root/Tools/call_session_selftest.swift" -o "$r2r_test_dir/check"
"$r2r_test_dir/check"
