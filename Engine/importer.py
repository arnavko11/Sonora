"""SONORA spotDL worker. Only protocol messages may reach stdout."""
import contextlib
from dataclasses import replace
import errno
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


def base_title(value):
    # Strip presentation labels and featured credits, never versions like "Remix" or "Live".
    return re.sub(r"\s*[\[(](?:(?:feat(?:uring)?|ft)\.?\s+[^)\]]+|official audio)[\])]\s*$",
                  "", value, flags=re.I).strip()


def matches(song, data):
    if not data:
        return False
    title = data.get("track") or data.get("title") or ""
    credits = data.get("artists") or [data.get("artist") or
                                     (data.get("uploader") or "").removesuffix(" - Topic")]
    if isinstance(credits, str):
        credits = [credits]
    known = {normalize(a) for a in (getattr(song, "artists", None) or [song.artist])}
    artists = []
    for credit in credits:
        if normalize(credit) in known:
            artists.append(normalize(credit))
        else:
            artists.extend(normalize(a) for a in re.split(
                r",\s*|\s+(?:&|and|feat\.?|ft\.?|x)\s+", credit, flags=re.I))
    if not artists or artists[0] != normalize(song.artist) or not set(artists) <= known:
        return False
    if not data.get("track"):
        title = re.sub(r"^" + re.escape(song.artist) + r"\s+[-–—]\s+", "", title, flags=re.I)
    # A missing featured credit is common, but an explicitly different guest is not.
    guest = re.search(r"[\[(](?:feat(?:uring)?|ft)\.?\s+([^)\]]+)[\])]\s*$", title, re.I)
    if guest and normalize(title) != normalize(song.name):
        guests = re.split(r",\s*|\s+(?:&|and)\s+", guest[1], flags=re.I)
        if not {normalize(a) for a in guests} <= known:
            return False
    try:
        duration = float(data.get("duration") or 0)
    except (TypeError, ValueError):
        return False
    return bool(title and duration > 0 and abs(duration - song.duration) <= 4
                and normalize(base_title(title)) == normalize(base_title(song.name)))


def candidates(song, downloader):
    try:
        first = downloader.search(song)
    except LookupError:
        first = None
    if first:
        yield first
    # Only request alternatives when the top result failed verification or download.
    provider = downloader.audio_providers[0]
    seen = {first}
    for result in provider.get_results(f"{song.artist} {base_title(song.name)}",
                                       filter="songs", limit=10):
        if result.verified and result.url not in seen:
            seen.add(result.url)
            yield result.url
            if len(seen) >= 4:
                break


def recover_tags(song):
    # spotDL may return None after conversion when fetching cover art failed.
    from spotdl.utils.metadata import embed_metadata

    if not re.fullmatch(r"[A-Za-z0-9]{22}", song.song_id or ""):
        return None
    file = Path(song.song_id + ".mp3")
    if not file.is_file() or file.is_symlink():
        return None
    try:
        # Mutagen rejects None for text frames, even for optional Spotify fields.
        tags = replace(song, publisher=song.publisher or "", date=song.date or "",
                       isrc=song.isrc or "")
        embed_metadata(file, tags, skip_album_art=True)
    except Exception:
        return None
    return file


def import_track(song, client):
    downloader = client.downloader
    provider = downloader.audio_providers[0]
    reason = None
    for url in candidates(song, downloader):
        try:
            data = provider.get_download_metadata(url, download=False)
        except Exception:
            reason = reason or "Couldn’t read source metadata"
            continue
        if not matches(song, data):
            continue
        song.download_url = url
        before = len(downloader.errors)
        try:
            _, path = client.download(song)
        except OSError as exc:
            if exc.errno == errno.ENOSPC:
                reason = "Not enough disk space"
                break
            reason = "Couldn’t write audio file"
            continue
        # spotDL records failures internally and returns None. Never expose raw URLs.
        errors = " ".join(downloader.errors[before:]).lower()
        if not path and "metadataerror:" in errors:
            path = recover_tags(song)
            if not path:
                reason = "Couldn’t save audio tags"
                break
        if path:
            file = Path(path)
            if (file.is_file() and file.resolve().parent == Path.cwd()
                    and re.fullmatch(r"[A-Za-z0-9]+\.mp3", file.name) and file.stat().st_size):
                emit("file", path=file.name, source=song.url, name=song.name)
                return
            reason = "Invalid audio output"
            break
        if "no space left" in errors:
            reason = "Not enough disk space"
            break
        if "ffmpeg" in errors or "convert" in errors:
            reason = "Audio conversion failed"
            break
        reason = "Verified source failed to download"
    if reason:
        emit("failed", name=song.name, reason=reason)
    else:
        emit("unavailable", name=song.name)


def metadata(link):
    from spotdl.utils.search import get_simple_songs

    # Spotdl.search also refreshes every track before returning the list.
    songs = get_simple_songs([canonical(link)])
    if not songs:
        raise LookupError("Empty collection")
    return songs


def run(link, client):
    from spotdl.utils.search import reinit_song

    songs = metadata(link)
    first = songs[0]
    emit("start", name=first.list_name or first.name, total=len(songs), cover=first.cover_url)
    for song in songs:
        emit("current", name=song.name)
        try:
            # Keep full metadata for matching and tags. Single links are already complete.
            if song.list_url:
                song = reinit_song(song)
            import_track(song, client)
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
                        "overwrite": "force", "only_verified_results": True, "load_config": False,
                    })
    if sys.argv[1] == "--check-runtime":
        emit("ready")
        return
    emit("lookup")
    if sys.argv[1] == "--metadata-only":
        songs = metadata(sys.argv[2])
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
