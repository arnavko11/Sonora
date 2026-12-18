"""SONORA spotDL worker. Only protocol messages may reach stdout."""
import contextlib
import importlib.metadata
import json
import os
from pathlib import Path
import re
import sys
import unicodedata

OUTPUT = sys.stdout


def failure_code(exc):
    """Keep provider messages, URLs and credentials out of the wire protocol."""
    status = getattr(exc, "http_status", None)
    if status == 401:
        return "access"
    if status in (403, 404):
        return "access"
    if status == 429:
        return "limited"
    if isinstance(exc, ImportError):
        return "dependencies"
    if isinstance(exc, LookupError) and str(exc) == "Empty collection":
        return "empty"
    if type(exc).__name__ in {"ConnectionError", "ReadTimeout", "ConnectTimeout", "SSLError"}:
        return "network"
    if type(exc).__name__ in {"RequestError", "SpotifyError", "QueryError"}:
        return "metadata"
    return "stopped"


def emit(kind, **fields):
    print(json.dumps(dict(kind=kind, **fields)), file=OUTPUT, flush=True)


def canonical(link):
    match = re.fullmatch(
        r"https://open\.spotify\.com/(?:intl-[a-z]{2}/)?(track|album|playlist)/([A-Za-z0-9]{22})(?:\?[^\s#]*)?",
        link.strip(),
    )
    if not match:
        raise ValueError("Expected a Spotify track, album or playlist")
    return "https://open.spotify.com/" + "/".join(match.groups())


def normalize(value):
    return "".join(c for c in unicodedata.normalize("NFKC", value or "").casefold() if c.isalnum())


def matches(song, data):
    artist = normalize(data.get("artist") or data.get("uploader", "").removesuffix(" - Topic"))
    title = normalize(data.get("track") or data.get("title"))
    return bool(artist and title and artist == normalize(song.artist)
                and title == normalize(song.name)
                and abs(float(data.get("duration") or 0) - song.duration) <= 4)


def run(link, client):
    songs = client.search([canonical(link)])
    if not songs:
        raise LookupError("Empty collection")
    first = songs[0]
    emit("start", name=first.list_name or first.name, total=len(songs), cover=first.cover_url)
    for song in songs:
        emit("current", name=song.name)
        try:
            url = client.downloader.search(song)
            candidate = client.downloader.audio_providers[0].get_download_metadata(url, download=False)
            if not matches(song, candidate):
                raise LookupError("No verified match")
            song.download_url = url
            _, path = client.download(song)
            if not path or not Path(path).is_file() or Path(path).resolve().parent != Path.cwd():
                raise OSError("No output")
            emit("file", path=Path(path).name, source=song.url, name=song.name)
        except LookupError:
            emit("unavailable", name=song.name)
        except Exception as exc:
            emit("failed", name=song.name, reason=type(exc).__name__)
    emit("done")


def main():
    if os.getpgrp() != os.getpid():
        os.setpgrp()
    emit("worker", pid=os.getpid())
    from spotdl import Spotdl
    from imageio_ffmpeg import get_ffmpeg_exe
    if importlib.metadata.version("spotdl") != "4.6.0":
        raise RuntimeError("Unexpected spotDL version")
    client = Spotdl("", "", use_official_api=False, user_auth=False,
                    no_cache=True, downloader_settings={
                        "threads": 1, "output": "{track-id}.{output-ext}", "format": "mp3",
                        "ffmpeg": get_ffmpeg_exe(), "lyrics_providers": [],
                        "only_verified_results": True, "load_config": False,
                    })
    if sys.argv[1] == "--check-runtime":
        emit("ready")
        return
    emit("lookup")
    if sys.argv[1] == "--metadata-only":
        songs = client.search([canonical(sys.argv[2])])
        if not songs:
            raise LookupError("Empty collection")
        emit("metadata", total=len(songs))
        return
    run(sys.argv[1], client)


if __name__ == "__main__":
    with contextlib.redirect_stdout(sys.stderr):
        try:
            main()
        except Exception as error:
            emit("fatal", reason=failure_code(error))
            sys.exit(1)
