from pathlib import Path
import os
import signal
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import importer


class ImportTests(unittest.TestCase):
    def test_failure_codes(self):
        for status, code in [(401, "access"), (403, "access"), (404, "access"), (429, "limited")]:
            error = Exception("private provider details")
            error.http_status = status
            self.assertEqual(importer.failure_code(error), code)
        self.assertEqual(importer.failure_code(ImportError()), "dependencies")
        self.assertEqual(importer.failure_code(ConnectionError()), "network")
        self.assertEqual(importer.failure_code(LookupError("Empty collection")), "empty")

    def test_public_import_does_not_require_credentials(self):
        link = "https://open.spotify.com/playlist/" + "a" * 22
        with patch.dict(sys.modules, {"spotdl": unittest.mock.MagicMock(),
                                      "imageio_ffmpeg": unittest.mock.MagicMock()}), \
             patch.object(importer.importlib.metadata, "version", return_value="4.6.0"), \
             patch.object(sys, "argv", ["importer.py", link]), \
             patch.object(importer.os, "setpgrp"), patch.object(importer, "emit"), \
             patch.object(importer, "run") as run:
            importer.main()
            constructor = sys.modules["spotdl"].Spotdl
            self.assertEqual(constructor.call_args.args, ("", ""))
            self.assertFalse(constructor.call_args.kwargs["use_official_api"])
            self.assertFalse(constructor.call_args.kwargs["user_auth"])
            run.assert_called_once_with(link, constructor.return_value)

    def test_url(self):
        for kind in ("track", "album", "playlist"):
            url = "https://open.spotify.com/" + kind + "/" + "a"*22
            self.assertEqual(importer.canonical(url+"?si=abc"), url)
        for link in ("file:///etc/hosts", "https://open.spotify.com.invalid/track/abc", "; echo bad"):
            with self.assertRaises(ValueError):
                importer.canonical(link)

    def test_playlist_rejects_wrong_artist_and_duration(self):
        song = SimpleNamespace(name="Echo", artist="Artist", duration=100,
                               list_name="Mix", cover_url=None, url="id")
        provider = SimpleNamespace(get_download_metadata=lambda *a, **k: dict(
            title="Echo", artist="Other", duration=100))
        downloader = SimpleNamespace(audio_providers=[provider], search=lambda s: "match")
        client = SimpleNamespace(search=lambda q: [song], downloader=downloader)
        with patch.object(importer, "emit") as emit:
            importer.run("https://open.spotify.com/playlist/"+"x"*22, client)
            self.assertEqual([c.args[0] for c in emit.call_args_list],
                             ["start", "current", "unavailable", "done"])
        self.assertFalse(importer.matches(song, dict(title="Echo", artist="Artist", duration=150)))
        self.assertTrue(importer.matches(song, dict(title="Echo", artist="Artist", duration=101)))

    def test_worker_cancellation(self):
        with tempfile.TemporaryDirectory() as root, subprocess.Popen(
            [sys.executable, str(Path(importer.__file__).resolve()), "invalid"],
            cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
        ) as worker:
            try:
                self.assertIn("worker",worker.stdout.readline())
                self.assertEqual(os.getpgid(worker.pid),worker.pid)
                os.killpg(worker.pid,signal.SIGTERM)
                self.assertEqual(worker.wait(timeout=5),-signal.SIGTERM)
            finally:
                if worker.poll() is None:
                    worker.kill()
