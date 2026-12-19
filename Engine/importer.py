"""SONORA spotDL worker. Only protocol messages may reach stdout."""
import contextlib
from dataclasses import replace
import errno
from functools import cache
import importlib.metadata
from itertools import islice
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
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
    provider = downloader.audio_providers[0]
    seen = set()
    # Verified catalog rows carry structured credits that generic upload pages often omit.
    results = provider.get_results(f"{song.artist} {base_title(song.name)}",
                                   filter="songs", limit=25)
    # Stabilize ties when the provider shuffles the same search results.
    def priority(result):
        return (normalize(getattr(result, "album", None)) != normalize(getattr(song, "album_name", None)),
                normalize(result.name) != normalize(song.name),
                abs((result.duration or 0) - song.duration), result.url)

    for result in sorted(results, key=priority):
        if not result.verified or result.url in seen:
            continue
        row = dict(track=result.name, artists=result.artists, artist=result.author,
                   duration=result.duration)
        if not matches(song, row):
            continue
        seen.add(result.url)
        yield result.url, row
        if len(seen) >= 4:
            break

    # Let spotDL try its other strategies (including ISRC) only after the ranked list.
    try:
        alternative = downloader.search(song)
    except LookupError:
        return
    if alternative and alternative not in seen:
        yield alternative, None


def verified_audio(song, data, row):
    if matches(song, data):
        return True
    if not row or not data:
        return False
    # Fill gaps only for this exact verified URL. Keep explicit conflicting tags.
    enriched = dict(data)
    if not data.get("artist") and not data.get("artists"):
        enriched["artists"] = row["artists"] or [row["artist"]]
    if not data.get("duration"):
        enriched["duration"] = row["duration"]
    if not data.get("track") and not data.get("title"):
        enriched["track"] = row["track"]
    return matches(song, enriched)


def valid_audio(path, song):
    from mutagen import MutagenError
    from mutagen.mp3 import MP3

    try:
        duration = MP3(path).info.length
        return duration > 0 and abs(duration - song.duration) <= 4
    except (OSError, MutagenError):
        return False


def save_verified(song, data):
    """Reuse the verified format in an isolated directory if spotDL returns no file."""
    from imageio_ffmpeg import get_ffmpeg_exe
    from spotdl.utils.metadata import embed_metadata
    from yt_dlp import YoutubeDL

    if not re.fullmatch(r"[A-Za-z0-9]{22}", song.song_id or ""):
        raise ValueError("Invalid track id")
    with tempfile.TemporaryDirectory(dir=Path.cwd()) as folder:
        root = Path(folder)
        options = dict(quiet=True, noprogress=True, no_warnings=True, noplaylist=True, retries=2,
                       socket_timeout=15, format="bestaudio/best",
                       outtmpl=str(root / "audio.%(ext)s"))
        with YoutubeDL(options) as ydl:
            info = ydl.process_ie_result(dict(data), download=True)
        source = Path(info["requested_downloads"][0]["filepath"])
        if not source.is_file() or source.resolve().parent != root:
            raise ValueError("Invalid audio source")
        output = root / "converted.mp3"
        subprocess.run([get_ffmpeg_exe(), "-nostdin", "-loglevel", "error",
                        "-i", str(source), "-map", "0:a:0", "-vn", "-c:a", "libmp3lame",
                        "-q:a", "2", str(output)], check=True, timeout=180)
        if not valid_audio(output, song):
            raise ValueError("Incomplete audio")
        tags = replace(song, publisher=song.publisher or "", date=song.date or "",
                       isrc=song.isrc or "")
        try:
            embed_metadata(output, tags)
        except Exception:
            embed_metadata(output, tags, skip_album_art=True)
        return output.replace(Path.cwd() / (song.song_id + ".mp3"))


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


def attempt_track(song, client):
    downloader = client.downloader
    provider = downloader.audio_providers[0]
    reason = None
    for url, row in candidates(song, downloader):
        try:
            data = provider.get_download_metadata(url, download=False)
        except Exception:
            reason = reason or "Couldn’t read source metadata"
            continue
        if not verified_audio(song, data, row):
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
        if "no space left" in errors:
            reason = "Not enough disk space"
            break
        if not path and data.get("formats"):
            try:
                path = save_verified(song, data)
            except (subprocess.SubprocessError, ValueError):
                reason = "Incomplete or invalid audio"
                continue
            except Exception:
                reason = "Source audio unavailable after retry"
                continue
        if path:
            file = Path(path)
            if (file.is_file() and file.resolve().parent == Path.cwd()
                    and re.fullmatch(r"[A-Za-z0-9]+\.mp3", file.name) and file.stat().st_size):
                if not valid_audio(file, song):
                    reason = "Audio duration does not match"
                    continue
                return file, None
            reason = "Invalid audio output"
            break
        if "ffmpeg" in errors or "convert" in errors:
            reason = "Audio conversion failed"
            break
        reason = "Verified source failed to download"
    return None, reason


@cache
def soundcloud_provider():
    # Lazy initialization keeps an unavailable secondary provider off the startup path.
    from spotdl.providers.audio.soundcloud import SoundCloud
    return SoundCloud()


def soundcloud_matches(song, provider):
    # Use the track-only API to avoid an extra album request per search result.
    tracks = provider.client.search_tracks(f"{song.artist} {base_title(song.name)}")
    choices = {}
    for track in islice(tracks, 20):
        if not (track.public and track.user.verified and track.streamable
                and track.policy in {"ALLOW", "MONETIZE"} and track.full_duration
                and any(not t.snipped and "/preview/" not in t.url
                        for t in track.media.transcodings)):
            continue
        url = track.permalink_url
        if not url.startswith("https://soundcloud.com/"):
            continue
        row = dict(title=track.title, artist=track.user.username,
                   duration=track.full_duration / 1000)
        if matches(song, row):
            choices[url] = row
    return sorted(choices.items(), key=lambda item: (
        abs(item[1]["duration"] - song.duration), item[0]))[:3]


def try_soundcloud(song):
    provider = soundcloud_provider()
    reason = None
    for url, row in soundcloud_matches(song, provider):
        try:
            data = provider.get_download_metadata(url, download=False)
            if not verified_audio(song, data, row):
                continue
            song.download_url = url
            return save_verified(song, data), None
        except OSError as exc:
            if exc.errno == errno.ENOSPC:
                return None, "Not enough disk space"
            reason = "Couldn’t save SoundCloud audio"
        except Exception:
            reason = "SoundCloud audio unavailable"
    return None, reason


def import_track(song, client):
    # One fresh search after a transient failure. Never retry disk or access failures.
    for attempt in range(2):
        try:
            path, reason = attempt_track(song, client)
        except Exception as exc:
            code = failure_code(exc)
            if code in ("access", "limited", "dependencies"):
                reason = {"access": "Source unavailable", "limited": "Rate limited",
                          "dependencies": "Missing dependency"}[code]
                break
            path, reason = None, "Source lookup failed"
        if path:
            emit("file", path=path.name, source=song.url, name=song.name)
            return
        if reason in ("Not enough disk space", "Audio conversion failed", "Couldn’t save audio tags"):
            break
        if not attempt:
            song.download_url = None
            time.sleep(1)
    if reason not in ("Not enough disk space", "Couldn’t save audio tags", "Missing dependency"):
        try:
            path, fallback_error = try_soundcloud(song)
            if path:
                emit("file", path=path.name, source=song.url, name=song.name, provider="SoundCloud")
                return
            reason = fallback_error or reason
        except Exception:
            reason = reason or "SoundCloud search unavailable"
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
    manifest = Path("existing.json")
    existing = set(json.loads(manifest.read_text())) if manifest.exists() else set()
    for song in songs:
        if getattr(song, "url", None) in existing:
            emit("existing", name=song.name, source=song.url)
            continue
        emit("current", name=song.name)
        try:
            # Keep full metadata for matching and tags. Single links are already complete.
            if song.list_url:
                try:
                    song = reinit_song(song)
                except Exception as exc:
                    if failure_code(exc) in ("access", "limited", "dependencies"):
                        raise
                    time.sleep(1)
                    try:
                        song = reinit_song(song)
                    except Exception as retry_error:
                        # Collection rows already have a title, artist, ID and duration.
                        # Missing optional Spotify details needn't block provider lookup.
                        if failure_code(retry_error) in ("access", "limited", "dependencies"):
                            raise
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
    if sys.argv[1] == "--check-soundcloud":
        results = soundcloud_provider().client.search_tracks("Rick Astley Never Gonna Give You Up")
        tracks = list(islice(results, 10))
        if not tracks:
            raise LookupError("Empty collection")
        emit("soundcloud", total=len(tracks), verified=sum(bool(t.user.verified) for t in tracks))
        return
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
