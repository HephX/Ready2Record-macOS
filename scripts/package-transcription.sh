#!/bin/zsh
# Build-time only. No user Python, pip, compiler or package manager is required at runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
DEST="${1:?Destination directory required}"
case "$(uname -m)" in
    arm64) TARGET=aarch64; SHA=f7bd4b224b5257a2530a9f798612239d9f95043a8432d44c93761a01c58492e9 ;;
    x86_64) TARGET=x86_64; SHA=2fa58b2877effd507b481f69be6fe9f1a7a4bcb5b9dc8ab2e8acc02b927b8e19 ;;
    *) echo 'Unsupported build architecture' >&2; exit 1 ;;
esac
CACHE=".build/transcription-$TARGET"
mkdir -p "$CACHE"
ARCHIVE="$CACHE/python.tar.gz"
if [[ ! -f "$ARCHIVE" ]]; then
    curl --fail --location --retry 3 "https://github.com/astral-sh/python-build-standalone/releases/download/20250918/cpython-3.12.11%2B20250918-$TARGET-apple-darwin-install_only.tar.gz" -o "$ARCHIVE.partial"
    mv "$ARCHIVE.partial" "$ARCHIVE"
fi
echo "$SHA  $ARCHIVE" | shasum -a 256 -c -
mkdir -p "$DEST"
tar -xzf "$ARCHIVE" -C "$DEST"
PY="$DEST/python/bin/python3"
"$PY" -I -m pip install --disable-pip-version-check --only-binary=:all: -r transcriber/requirements.txt
"$PY" -I -c 'import faster_whisper, av, ctranslate2, tokenizers, onnxruntime; from faster_whisper.vad import get_vad_model; get_vad_model()'
# Console launchers have build-path shebangs and are not needed by the app.
find "$DEST/python/bin" -mindepth 1 ! -name python3 ! -name python3.12 -delete
cp transcriber/PYTHON-LICENSE.txt "$DEST/python/LICENSE.txt"
# All nested native code must be signed before signing the host app.
find "$DEST/python" -type f -print0 | while IFS= read -r -d '' file; do
    if /usr/bin/file -b "$file" | grep -q 'Mach-O'; then
        if [[ "${SIGN_ID:--}" == "-" ]]; then
            codesign --force --sign - "$file"
        else
            codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$file"
        fi
    fi
done
# Catch signing/relocation errors before accepting the package.
"$PY" -I -B -c 'import faster_whisper, av, ctranslate2, tokenizers; from faster_whisper.vad import get_vad_model; get_vad_model()'
