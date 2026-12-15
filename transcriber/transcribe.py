#!/usr/bin/env python3
"""Lokaler Whisper-Helfer für Ready2Record (adaptiert aus HephX/transcripter, backend/app/services/transcription.py).

Ausgabe: JSON-Zeilen auf stdout. Exit-Codes: 0 ok, 3 keine Sprache, 10 Abhängigkeiten fehlen,
11 Modell nicht ladbar, 12 Audio nicht lesbar/verarbeitbar, 13 TXT nicht schreibbar,
14 Modell fehlt/beschädigt, 15 Einrichtung bereits aktiv, 2 Aufruffehler.
"""
import argparse
import json
import math
import os
import sys

import errno
import fcntl
import hashlib
import shutil
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(os.environ.get("R2R_DATA_DIR", Path.home() / "Library/Application Support/Ready2Record"))
MODELS = ROOT / "models" / "faster-whisper-small"
MANIFEST = Path(__file__).with_name("model-manifest.json")


def valid_file(path, spec):
    if not path.is_file() or path.stat().st_size != spec["size"]:
        return False
    digest = hashlib.sha256() if "sha256" in spec else hashlib.sha1()
    if "git_sha1" in spec:
        digest.update(f"blob {spec['size']}\0".encode())
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest() == spec.get("sha256", spec.get("git_sha1"))


def prepare_model(download):
    manifest = json.loads(MANIFEST.read_text())
    MODELS.mkdir(parents=True, exist_ok=True)
    # Kernel releases this lock on cancellation, crash and app termination.
    with (ROOT / "transcription" / "setup.lock").open("w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            fail(15, "Die Transkription wird bereits in einem anderen Fenster eingerichtet.")
        for name, spec in manifest["files"].items():
            target = MODELS / name
            if valid_file(target, spec):
                continue
            if not download:
                fail(14, "Das Sprachmodell fehlt oder ist beschädigt. Bitte die Einrichtung erneut starten.")
            # Reuse a verified legacy Hugging Face cache without executing the old venv.
            legacy = Path.home() / ".cache/huggingface/hub/models--Systran--faster-whisper-small/snapshots"
            partial = target.with_suffix(target.suffix + ".partial")
            reused = False
            for candidate in legacy.glob(f"*/{name}"):
                if valid_file(candidate, spec):
                    shutil.copyfile(candidate, partial)
                    reused = True
                    break
            if not reused:
                emit("downloading_model")
                url = f"https://huggingface.co/{manifest['repository']}/resolve/{manifest['revision']}/{name}"
                with urllib.request.urlopen(url, timeout=30) as response, partial.open("wb") as output:
                    shutil.copyfileobj(response, output, 1024 * 1024)
            if not valid_file(partial, spec):
                partial.unlink(missing_ok=True)
                fail(11, "Die heruntergeladenen Modelldateien sind beschädigt. Bitte erneut versuchen.")
            os.replace(partial, target)
    return MODELS


def friendly_error(error):
    if isinstance(error, OSError) and error.errno == errno.ENOSPC:
        return "Nicht genügend Speicherplatz. Bitte Speicherplatz freigeben und erneut versuchen."
    if isinstance(error, (urllib.error.URLError, TimeoutError, ConnectionError)):
        return "Der Download ist fehlgeschlagen. Bitte die Internetverbindung prüfen und erneut versuchen."
    if isinstance(error, PermissionError):
        return "Die Transkriptionsdaten konnten nicht gespeichert werden. Bitte die Zugriffsrechte prüfen."
    return "Das Sprachmodell konnte nicht geladen werden. Bitte die Einrichtung erneut versuchen."




def emit(event, **kw):
    print(json.dumps({"event": event, **kw}, ensure_ascii=False), flush=True)


def collect_transcript(segments, duration):
    # faster-whisper restores segment timestamps to the original timeline after VAD.
    # Report whole percentages only, reserving completion for a successful save.
    measured = duration is not None and math.isfinite(duration) and duration > 0
    percent = 0
    if measured:
        emit("progress", percent=percent)
    parts = []
    for segment in segments:
        text = segment.text.strip()
        if text:
            parts.append(text)
        if measured and math.isfinite(segment.end):
            current = min(99, int(100 * min(segment.end, duration) / duration))
            if current > percent:
                percent = current
                emit("progress", percent=percent)
    return "\n".join(parts).strip()


def fail(code, message):
    emit("error", message=message)
    sys.exit(code)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--audio")
    ap.add_argument("--output")
    ap.add_argument("--prefetch", action="store_true", help="nur Modell laden/herunterladen")
    ap.add_argument("--check", action="store_true", help="Offline-Selbsttest mit Modellprüfung")
    ap.add_argument("--runtime-check", action="store_true")
    args = ap.parse_args()
    for folder in (ROOT / "transcription", ROOT / "models"):
        folder.mkdir(parents=True, exist_ok=True)
    os.environ["HF_HOME"] = str(ROOT / "models" / "huggingface")
    os.environ["HF_HUB_CACHE"] = str(ROOT / "models" / "huggingface" / "hub")
    os.environ["XDG_CACHE_HOME"] = str(ROOT / "transcription" / "cache")
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

    try:
        from faster_whisper import WhisperModel
        from faster_whisper.vad import get_vad_model
        import av, ctranslate2, tokenizers
        get_vad_model()
    except Exception:
        fail(10, "Die Installationsdateien sind beschädigt. Bitte Ready2Record erneut installieren.")
    emit("runtime_ready")
    if args.runtime_check:
        emit("done")
        return
    if args.prefetch:
        emit("setup_start")
    try:
        model_path = prepare_model(args.prefetch)
        emit("verifying_model" if args.prefetch or args.check else "loading_model")
        model = WhisperModel(str(model_path), device="cpu", compute_type="int8", local_files_only=True)
    except Exception as error:
        fail(11, friendly_error(error))
    if args.prefetch or args.check:
        emit("model_ready")
        emit("setup_done" if args.prefetch else "done")
        return

    if not args.audio or not args.output:
        fail(2, "--audio und --output sind erforderlich.")
    if not os.path.isfile(args.audio) or not os.access(args.audio, os.R_OK):
        fail(12, "Die Audiodatei ist nicht lesbar.")

    emit("transcribing")
    try:
        segments, info = model.transcribe(args.audio, beam_size=5, vad_filter=True)
        text = collect_transcript(segments, info.duration)
    except Exception:
        fail(12, "Die Audiodatei konnte nicht verarbeitet werden.")

    if not text:
        emit("no_speech")
        sys.exit(3)

    tmp = args.output + ".partial"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(text + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, args.output)
    except OSError as e:
        try:
            os.remove(tmp)
        except OSError:
            pass
        fail(13, "Das Transkript konnte nicht gespeichert werden. Bitte Speicherplatz und Zugriffsrechte prüfen.")
    emit("done", language=getattr(info, "language", None))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        fail(11, friendly_error(error))
