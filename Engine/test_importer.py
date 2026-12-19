from dataclasses import dataclass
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
    def setUp(self):
        fallback = patch.object(importer, "soundcloud_provider")
        self.cloud = fallback.start().return_value
        self.cloud.client.search_tracks.return_value = []
        self.addCleanup(fallback.stop)
        sleeper = patch.object(importer.time, "sleep")
        sleeper.start()
        self.addCleanup(sleeper.stop)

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
                               list_name="Mix", list_url="playlist", cover_url=None, url="id")
        provider = SimpleNamespace(get_results=lambda *a, **k: [], get_download_metadata=lambda *a, **k: dict(
            title="Echo", artist="Other", duration=100))
        downloader = SimpleNamespace(audio_providers=[provider], search=lambda s: "match")
        client = SimpleNamespace(downloader=downloader)
        search = unittest.mock.Mock()
        search.get_simple_songs.return_value = [song]
        search.reinit_song.return_value = song
        with patch.dict(sys.modules, {"spotdl.utils.search": search}), \
             patch.object(importer, "emit") as emit:
            importer.run("https://open.spotify.com/playlist/"+"x"*22, client)
            self.assertEqual([c.args[0] for c in emit.call_args_list],
                             ["start", "current", "unavailable", "done"])
        self.assertFalse(importer.matches(song, dict(title="Echo", artist="Artist", duration=150)))
        self.assertTrue(importer.matches(song, dict(title="Echo", artist="Artist", duration=101)))

    def test_collection_starts_before_track_lookups(self):
        for kind in ("album", "playlist", "track"):
            link = f"https://open.spotify.com/{kind}/" + "x" * 22
            collection = kind != "track"
            songs = [SimpleNamespace(name=name, artist="Nova", list_name="Mix" if collection else None,
                                     list_url=link if collection else None, cover_url=None)
                     for name in (["A", "B"] if collection else ["A"])]
            events = []
            search = unittest.mock.Mock()
            search.get_simple_songs.return_value = songs

            def refresh(song):
                events.append(("refresh", song.name))
                return song

            search.reinit_song.side_effect = refresh
            client = unittest.mock.Mock()
            client.downloader.search.side_effect = LookupError()
            client.downloader.audio_providers = [unittest.mock.Mock()]
            client.downloader.audio_providers[0].get_results.return_value = []
            with patch.dict(sys.modules, {"spotdl.utils.search": search}), \
                 patch.object(importer, "emit", lambda kind, **data:
                              events.append((kind, data.get("name")))):
                importer.run(link + "?si=abc", client)
            search.get_simple_songs.assert_called_once_with([link])
            expected = [("start", "Mix" if collection else "A")]
            for song in songs:
                expected.append(("current", song.name))
                if collection:
                    expected.append(("refresh", song.name))
                expected.append(("unavailable", song.name))
            self.assertEqual(events, expected + [("done", None)])

    def test_collaboration_preserves_version_and_checks_guests(self):
        song = SimpleNamespace(name="Echo (Remix) (feat. Guest)", artist="Nova",
                               artists=["Nova", "Guest"], duration=100)
        data = dict(track="Echo (Remix)", artist="Nova & Guest", duration=101)
        self.assertTrue(importer.matches(song, data))
        self.assertTrue(importer.matches(song, dict(data, artists=["Nova", "Guest"])))
        self.assertFalse(importer.matches(song, dict(data, track="Echo")))
        self.assertFalse(importer.matches(song, dict(data, artist="Nova & Stranger")))
        self.assertFalse(importer.matches(song, dict(data, track="Echo (Remix) (ft. Other)")))

    @patch.object(importer, "valid_audio", return_value=True)
    def test_alternate_verified_sources(self, validate):
        song = SimpleNamespace(name="Echo", artist="Nova", duration=100, url="source")
        provider = unittest.mock.Mock()
        provider.get_results.return_value = [
            SimpleNamespace(verified=verified, url=url, name="Echo", artists=("Nova",),
                            author="Nova", duration=102 if url=="correct" else 100)
            for verified, url in [(True, "first"), (False, "unverified"),
                                  (True, "wrong"), (True, "correct")]]
        provider.get_download_metadata.side_effect = [
            dict(track="Echo", artist=artist, duration=100) for artist in ["Nova", "Other", "Nova"]]
        client = unittest.mock.Mock()
        client.downloader.errors = []
        client.downloader.audio_providers = [provider]
        client.downloader.search.return_value = "first"
        with tempfile.TemporaryDirectory() as root, patch.object(Path, "cwd", return_value=Path(root).resolve()), \
             patch.object(importer, "emit") as emit:
            file = Path(root) / "test.mp3"
            file.write_bytes(b"audio")
            client.download.side_effect = [(song, None), (song, file)]
            importer.import_track(song, client)
            self.assertEqual(client.download.call_count, 2)
            self.assertEqual(song.download_url, "correct")
            self.assertEqual([c.args[0] for c in provider.get_download_metadata.call_args_list],
                             ["first", "wrong", "correct"])
            emit.assert_called_once_with("file", path="test.mp3", source="source", name="Echo")

    def test_no_output_reports_safe_reason(self):
        song = SimpleNamespace(name="Echo", artist="Nova", duration=100)
        client = unittest.mock.Mock()
        provider = unittest.mock.Mock()
        client.downloader.audio_providers = [provider]
        client.downloader.errors = []
        provider.get_download_metadata.return_value = dict(track="Echo", artist="Nova", duration=100)
        provider.get_results.return_value = []

        def failed_download(song):
            client.downloader.errors.append("private URL - FFmpegError: failed to convert")
            return song, None

        client.download.side_effect = failed_download
        with patch.object(importer, "emit") as emit:
            importer.import_track(song, client)
            emit.assert_called_once_with("failed", name="Echo", reason="Audio conversion failed")

    def test_missing_tag_fields(self):
        @dataclass
        class Track:
            song_id: str = "a" * 22
            publisher: str = None
            date: str = None
            isrc: str = None

        metadata = unittest.mock.Mock()
        with patch.dict(sys.modules, {"spotdl.utils.metadata": metadata}), \
             patch.object(Path, "is_file", return_value=True), \
             patch.object(Path, "is_symlink", return_value=False):
            song = Track()
            self.assertEqual(importer.recover_tags(song), Path(song.song_id + ".mp3"))
            tags = metadata.embed_metadata.call_args.args[1]
            self.assertEqual((tags.publisher, tags.date, tags.isrc), ("", "", ""))
            self.assertIsNone(song.publisher)

    def test_retry_recovers_temporary_failure(self):
        song = SimpleNamespace(name="Echo", url="track")
        with patch.object(importer, "attempt_track", side_effect=[
                ConnectionError(), (Path("track.mp3"), None)]) as attempt, patch.object(
                    importer, "emit") as emit:
            importer.import_track(song, object())
            self.assertEqual(attempt.call_count, 2)
            emit.assert_called_once_with("file", path="track.mp3", source="track", name="Echo")

    def test_existing_track_skips_network_and_preserves_position(self):
        song = SimpleNamespace(name="Echo", url="source", list_name="Mix", cover_url=None)
        with patch.dict(sys.modules, {"spotdl.utils.search": unittest.mock.Mock()}), \
             patch.object(importer, "metadata", return_value=[song]), \
             patch.object(Path, "exists", return_value=True), \
             patch.object(Path, "read_text", return_value='["source"]'), \
             patch.object(importer, "import_track") as download, patch.object(importer, "emit") as emit:
            importer.run("playlist", object())
            download.assert_not_called()
            self.assertEqual([c.args[0] for c in emit.call_args_list], ["start", "existing", "done"])

    def test_alternates_are_stable_and_ignore_unrelated_results(self):
        song = SimpleNamespace(name="Echo", artist="Nova", duration=100)
        downloader = unittest.mock.Mock()
        downloader.search.side_effect = LookupError()
        provider = unittest.mock.Mock()
        downloader.audio_providers = [provider]
        rows = [SimpleNamespace(name="Echo", artists=[artist], author=artist, verified=True,
                                url=str(i), duration=100)
                for i, artist in enumerate(["Other"] * 8 + ["Nova", "Nova"])]
        for results in (rows, rows[::-1]):
            provider.get_results.return_value = results
            self.assertEqual([url for url, _ in importer.candidates(song, downloader)], ["8", "9"])

    def test_soundcloud_recovers_only_verified_full_tracks(self):
        song = SimpleNamespace(name="Echo", artist="Nova", url="spotify", duration=100)

        def track(name, verified=True, policy="ALLOW", snipped=False, artist="Nova"):
            return SimpleNamespace(
                public=True, streamable=True, policy=policy, full_duration=100000,
                user=SimpleNamespace(verified=verified, username=artist), title="Nova - Echo",
                media=SimpleNamespace(transcodings=[SimpleNamespace(snipped=snipped, url="audio")]),
                permalink_url="https://soundcloud.com/nova/" + name)

        rows = [track("fake", verified=False), track("limited", policy="SNIP"),
                track("short", snipped=True), track("wrong", artist="Other"), track("real")]
        self.cloud.client.search_tracks.return_value = rows
        self.cloud.get_download_metadata.return_value = dict(title="Echo", artist="Nova", duration=100)
        with patch.object(importer, "attempt_track", side_effect=ConnectionError()), \
             patch.object(importer, "save_verified", return_value=Path("file.mp3")), \
             patch.object(importer, "emit") as emit:
            importer.import_track(song, object())
            self.cloud.get_download_metadata.assert_called_once_with(rows[-1].permalink_url,
                                                                     download=False)
            emit.assert_called_once_with("file", name="Echo", path="file.mp3", source="spotify",
                                         provider="SoundCloud")

    def test_no_secondary_search_after_success_or_storage_error(self):
        song = SimpleNamespace(name="Echo", url="spotify")
        with patch.object(importer, "attempt_track", side_effect=[
                (Path("song.mp3"), None), (None, "Not enough disk space")]), \
             patch.object(importer, "emit"):
            importer.import_track(song, object())
            importer.import_track(song, object())
            self.cloud.client.search_tracks.assert_not_called()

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
