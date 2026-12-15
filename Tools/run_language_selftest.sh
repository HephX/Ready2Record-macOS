#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
r2r_test_dir="$(mktemp -d "${TMPDIR:-/tmp}/ready2record-language-test.XXXXXX")"
trap 'rm -rf "$r2r_test_dir"' EXIT
swiftc -parse-as-library Sources/Ready2Record/AppLanguage.swift Tools/language_selftest.swift -o "$r2r_test_dir/test"
"$r2r_test_dir/test"
