"""Offline integration test using the packaged dependencies and generated audio."""
from contextlib import chdir
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
from threading import Thread
from unittest.mock import Mock, patch

from imageio_ffmpeg import get_ffmpeg_exe
from mutagen import File
from spotdl.types.song import Song
from yt_dlp import YoutubeDL

import importer


def check():
    with TemporaryDirectory() as folder, chdir(folder):
        subprocess.run([get_ffmpeg_exe(), "-loglevel", "error", "-f", "lavfi", "-i",
                        "sine=frequency=440:duration=8", "tone.m4a"], check=True)
        song = Song.from_missing_data(name="Tone", artist="Example", artists=["Example"],
                                      duration=8, song_id="a"*22, url="https://example.org",
                                      track_number=1, tracks_count=1, disc_number=1, disc_count=1)
        handler = partial(SimpleHTTPRequestHandler, directory=folder)
        with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
            Thread(target=server.serve_forever, daemon=True).start()
            try:
                url = f"http://127.0.0.1:{server.server_port}/tone.m4a"
                with YoutubeDL({"quiet": True}) as ydl:
                    data = ydl.extract_info(url, download=False)
                data.update(duration=8, artist=song.artist, track=song.name)
                provider = Mock()
                provider.get_download_metadata.return_value = data
                provider.get_results.return_value = []
                client = Mock()
                client.downloader.audio_providers = [provider]
                client.downloader.search.return_value = url
                client.downloader.errors = []
                client.download.return_value = (song, None)
                with patch.object(importer, "emit") as emit:
                    importer.import_track(song, client)
                    path = Path(song.song_id + ".mp3")
                    emit.assert_called_once_with("file", path=path.name, source=song.url, name=song.name)
                    assert File(path, easy=True)["title"] == ["Tone"]
                    assert importer.valid_audio(path, song)
                    # Simulate a primary outage and route a verified secondary row
                    # through the real local transfer, conversion and tag writer.
                    song.song_id = "b" * 22
                    emit.reset_mock()
                    row = {"title": song.name, "artist": song.artist, "duration": 8}
                    with patch.object(importer, "attempt_track", return_value=(None, None)), \
                         patch.object(importer, "soundcloud_provider", return_value=provider), \
                         patch.object(importer, "soundcloud_matches", return_value=[(url, row)]):
                        importer.import_track(song, client)
                    path = Path(song.song_id + ".mp3")
                    emit.assert_called_once_with("file", path=path.name, source=song.url,
                                                 name=song.name, provider="SoundCloud")
                    assert File(path, easy=True)["title"] == ["Tone"]
                    assert importer.valid_audio(path, song)
                    song.duration = 30
                    assert not importer.valid_audio(path, song)
            finally:
                server.shutdown()


if __name__ == "__main__":
    check()
