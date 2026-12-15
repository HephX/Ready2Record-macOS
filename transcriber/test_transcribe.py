"""Offline regression tests; run using the packaged interpreter."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import urllib.error

spec = importlib.util.spec_from_file_location("transcribe", Path(__file__).with_name("transcribe.py"))
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)


class TranscriptionProgressTests(unittest.TestCase):
    def test_streams_monotonic_percentages_without_transcript_text(self):
        output = io.StringIO()

        def segments():
            yield SimpleNamespace(text="  Gespräch ", end=5.1)
            # The first update must already be readable before the next segment.
            self.assertEqual(json.loads(output.getvalue().splitlines()[-1])["percent"], 25)
            yield SimpleNamespace(text=" ", end=5.15)
            yield SimpleNamespace(text="Müller", end=4.8)
            yield SimpleNamespace(text="", end=float("nan"))
            yield SimpleNamespace(text="Ende", end=21)

        with contextlib.redirect_stdout(output):
            transcript = helper.collect_transcript(segments(), 20)
        self.assertEqual(transcript, "Gespräch\nMüller\nEnde")
        self.assertEqual([json.loads(line) for line in output.getvalue().splitlines()],
                         [{"event": "progress", "percent": n} for n in (0, 25, 99)])

    def test_unknown_duration_and_silence_never_report_completion(self):
        for duration in (None, 0, float("inf"), float("nan")):
            with patch.object(helper, "emit") as emit:
                segment = SimpleNamespace(text="Text", end=1)
                self.assertEqual(helper.collect_transcript([segment], duration), "Text")
                emit.assert_not_called()
        with patch.object(helper, "emit") as emit:
            self.assertEqual(helper.collect_transcript([], 5), "")
            emit.assert_called_once_with("progress", percent=0)


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        helper.ROOT = root
        helper.MODELS = root / "models"
        helper.MANIFEST = root / "manifest.json"
        (root / "transcription").mkdir()
        self.data = b"model fixture"
        helper.MANIFEST.write_text(json.dumps({"repository": "fixture", "revision": "fixed", "files": {
            "model.bin": {"size": len(self.data), "sha256": hashlib.sha256(self.data).hexdigest()}}}))

    def run_setup(self, download):
        with contextlib.redirect_stdout(io.StringIO()):
            return helper.prepare_model(download)

    def test_fresh_offline_probe_never_downloads(self):
        with patch.object(helper.urllib.request, "urlopen") as network:
            with self.assertRaises(SystemExit) as error:
                self.run_setup(False)
            self.assertEqual(error.exception.code, 14)
            network.assert_not_called()

    def test_success_second_use_and_corruption(self):
        with patch.object(helper.urllib.request, "urlopen", return_value=io.BytesIO(self.data)) as network:
            self.run_setup(True)
            self.run_setup(False)
            self.assertEqual(network.call_count, 1)
        (helper.MODELS / "model.bin").write_bytes(b"wrong fixture")
        with self.assertRaises(SystemExit):
            self.run_setup(False)

    def test_network_failure_partial_download_and_retry(self):
        helper.MODELS.mkdir()
        (helper.MODELS / "model.bin.partial").write_bytes(b"partial")
        with patch.object(helper.urllib.request, "urlopen", side_effect=urllib.error.URLError("offline")):
            with self.assertRaises(urllib.error.URLError):
                self.run_setup(True)
        with self.assertRaises(SystemExit):
            self.run_setup(False)
        with patch.object(helper.urllib.request, "urlopen", return_value=io.BytesIO(self.data)):
            self.run_setup(True)
        self.assertFalse((helper.MODELS / "model.bin.partial").exists())

    def test_verified_legacy_cache_migration(self):
        cache = helper.ROOT / ".cache/huggingface/hub/models--Systran--faster-whisper-small/snapshots/old"
        cache.mkdir(parents=True)
        (cache / "model.bin").write_bytes(self.data)
        with patch.object(helper.Path, "home", return_value=helper.ROOT), patch.object(helper.urllib.request, "urlopen") as network:
            self.run_setup(True)
            network.assert_not_called()
        self.run_setup(False)

    def test_second_process_lock(self):
        with (helper.ROOT / "transcription/setup.lock").open("w") as lock:
            helper.fcntl.flock(lock, helper.fcntl.LOCK_EX | helper.fcntl.LOCK_NB)
            with self.assertRaises(SystemExit) as error:
                self.run_setup(True)
            self.assertEqual(error.exception.code, 15)
        with patch.object(helper.urllib.request, "urlopen", return_value=io.BytesIO(self.data)):
            self.run_setup(True)

    def test_friendly_disk_and_network_errors(self):
        self.assertIn("Speicherplatz", helper.friendly_error(OSError(28, "full")))
        self.assertIn("Internetverbindung", helper.friendly_error(urllib.error.URLError("offline")))


if __name__ == "__main__":
    unittest.main()
