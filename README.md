# SONORA

Native personal music library for macOS 15+ and iOS 18+. Build with Xcode 26 and Swift 6.2. The interfaces use native Liquid Glass on version 26 and system material on earlier releases.

[Builds and downloadable artifacts](https://github.com/arnavko11/Sonora/actions/workflows/apple.yml)

## iOS 15 compatibility build

[Builds for older iPhones](https://github.com/arnavko11/Sonora/actions/workflows/phone15.yml) use the same audio engine, AutoMix, Wi-Fi sync and import code with a simpler SwiftUI interface and SQLite storage. The app has a separate identifier and library. Import audio from Files or pair with a Mac in Settings.

Run `Scripts/phone15.sh` with Xcode 26 to build `dist/SONORA-iOS15-unsigned.ipa`. Sign and provision it before installation. Run `Scripts/phone15.sh simulator` to check import, persistence and a track handoff on an available simulator. The device job checks the iOS 15.0 deployment target in both the plist and the ARM64 binary.

## Start listening

Open **SONORA.xcodeproj** and choose **SONORAMac** or **SONORAPhone**. Xcode resolves the local Swift package automatically. Select My Mac or an iPhone simulator, then Run. To install on an iPhone, set your team and a unique identifier in Signing & Capabilities.

On Mac, use ⌘O or drop audio files and folders onto the window. On iPhone, open Library → Import from Files. SONORA copies each playable file into Application Support and uses the SHA-256 of its contents for duplicate detection. It recognizes MP3, M4A, AAC, ALAC, AIFF, WAV, CAF, FLAC and MP4 containers subject to AVFoundation codec support. Keep original files backed up. Deleting a library track removes the private copy and its playlist references. Deleting a playlist keeps the audio.

On iPhone, tap a Recently Added cover in Library to open its album. The mini-player shares the floating bar when scrolling on iOS 26. Shuffle and repeat are in the Now Playing options menu. Select a track to play. Tap the mini-player for Now Playing, queue, repeat, shuffle, AirPlay, scrubbing and lyrics. Use the song menu to edit metadata, favorite, queue or add to playlists. On Mac, create lists in All Playlists. On iPhone, tap + in Playlists, then open a playlist and choose Add Music. Use the sort and view menus to reorder playlists or switch to a grid. Flick left or right on the mini-player or Now Playing artwork to change tracks. Use the context menu to rename a playlist or move tracks within it. A subsequent sync can replace edits to Mac-managed metadata on iPhone. Favorites and playback history on existing iPhone songs stay local.

## Spotify on Mac

1. Open Import Activity. SONORA uses spotDL’s default public metadata lookup. No Spotify login, developer account, client ID or secret is required. The importer does not read previously saved Spotify credentials. Private, restricted and unavailable items cannot be imported.
2. Open Import Activity. Paste a full HTTPS open.spotify.com track, album or playlist link. Use this only for material you have permission to download from the matched source and where platform terms permit it. A Spotify subscription alone does not grant download rights.
3. Confirm permission and start. The packaged Mac build includes uv 0.9.18. It provisions Python 3.12 and installs spotDL 4.6.0 and imageio-ffmpeg 0.6.0 on demand. First use requires network access and local cache space. For a direct Xcode build install uv with Homebrew at /opt/homebrew/bin/uv or use the packaging script. iPhone contains no Python or importer.
4. SONORA searches YouTube Music first. When that fails, it sends the artist and title to SoundCloud and checks public tracks from verified accounts. It skips previews and checks artist, title and duration before downloading, then checks the MP3 duration again. Strict checks can reject valid collaborations and alternate versions. Matching is not proof of licensing. The worker emits JSON lines, uses argument arrays and runs with standard input disabled. An import failure leaves previously imported tracks intact. The importer ranks verified sources consistently, checks the resulting MP3 duration and retries transient failures once. Playlist retries reuse existing copies with matching Spotify URLs and file sizes. Spotify and source availability, API limits and upstream changes can prevent imports.

The Python worker is the only automated audio acquisition path. Local imports never invoke spotDL, lyrics lookup or alignment. Dependency pins are in Engine/requirements.txt. The two uv wheel hashes in Scripts/package-mac.sh pin the bundled executable. Review [uv](https://github.com/astral-sh/uv), [spotDL](https://github.com/spotDL/spotify-downloader) and [imageio-ffmpeg](https://github.com/imageio/imageio-ffmpeg) licenses and FFmpeg redistribution terms before distribution.

## Lyrics

With the endpoint blank, opening the lyrics panel for a Spotify import or choosing **Look up lyrics** searches LRCLIB by title and artist. No key is needed. Sync looks up missing lyrics for each selected track, including existing iPhone tracks. Title, artist and sometimes album and duration go to the provider. Timed or plain lyrics are saved with the song for offline use. Missing lyrics never prevent audio transfer.

### Optional licensed endpoint

Configure a licensed provider that authorizes offline storage and transfer to your own iPhone. No lyrics license or hosted endpoint is bundled. Add an optional Genius API token for metadata search. Only Genius receives this bearer token. The configured HTTPS endpoint must accept GET query fields artist, title and, on a validated search match, geniusID. It should return HTTP 404 for an unavailable song or HTTP 200 with JSON in this shape.

```json
{
  "artist": "Example Artist",
  "title": "Example Track",
  "offlineAndTransferAllowed": true,
  "lyrics": {
    "source": "Licensed provider attribution",
    "lines": [{ "text": "Example line" }]
  }
}
```

Each line can include a numeric seconds field. SONORA discards timing when values are missing, unordered or beyond track duration. Only a matching title and artist with explicit permission are saved. Spotify imports start a lookup automatically. With a blank endpoint, lookup happens when viewing lyrics or syncing. Use the song menu or lyrics view to retry. Genius search does not grant reproduction rights and the app never scrapes Genius pages.

No audio is sent to an AI service. On-device speech transcription can diverge from sung words and accompaniment. A reliable aligner would need a vocal model, confidence calibration and licensed evaluation recordings. This version uses provider line timing only and leaves untimed lyrics readable without synthetic timestamps.

## Wi-Fi setup

1. Enable wireless sync in Connected Devices on Mac and Library → Connected Devices on iPhone. Allow Local Network access and incoming connections. Use the same trusted LAN. Disable Require Wi-Fi interface on the Mac if it connects by Ethernet. Guest network isolation or a blocked Bonjour service can prevent discovery.
2. Update both devices to beta 6 or later. Tap the Mac on iPhone, compare the six digits on both screens, and choose Confirm on each device only if they match. No typing or copying is needed. SONORA remembers the approved device in Keychain. Choose Forget device to require confirmation again.
3. Select songs, albums, artists or playlists on Mac and press Sync. Expand any category for Select All or Deselect All. The four selections combine, so a song chosen through multiple categories transfers once. Optionally enable sync on connection and inclusion of new imports. Keep the iPhone app open until both devices report completion. iOS can suspend network work in the background. Reconnect and sync again to resume. The iPhone stores full original files, artwork and authorized lyrics and can play them with Wi-Fi disabled.
4. Pruning is off by default. With confirmation enabled, review deselected songs in the phone's Wi-Fi Sync screen. Only previously synchronized songs qualify. Locally imported copies of identical files are protected. Sync replaces Mac-managed playlists, preserving phone-created lists.

Bonjour advertises _sonora._tcp. Network.framework uses TCP with ephemeral Curve25519, a commit-and-reveal exchange for comparison on first use, a device-local Keychain credential for reconnects, HKDF-SHA256 and directional ChaChaPoly keys. Authenticated message counters reject replay. Each sync sends selected IDs and playlist order, refreshes metadata, checks existing files, resumes partial files by byte offset and verifies SHA-256 before an atomic rename. The protocol supports one active phone and one selection set per Mac. It has not had a third-party security audit.

## Build, test and export

The GitHub Actions workflow runs on pushes to main/work and manual dispatch. It builds a universal Mac application, checks signatures and DMG integrity, packages the physical-device target as SONORA-unsigned.ipa (requires signing before installation), and builds and launches a separate simulator app. Download artifacts from a successful run while retained by GitHub. An iPhone simulator app cannot be installed on a physical device.

```sh
swift test
python3 -m unittest discover Engine
xcodebuild -project SONORA.xcodeproj -scheme SONORAMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath DerivedData \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO build
Scripts/package-mac.sh
Scripts/simulator.sh
```

On Linux, SwiftPM builds and tests SonoraCore only. Apple runners also compile SonoraKit. For simulator package tests, use the package-only working directory and scheme selection in .github/workflows/apple.yml. For a device acceptance test, import a tagged local WAV and an authorized Spotify playlist. Check match failures and retry, pair devices, interrupt a large transfer, reconnect, then play offline after relaunch. Verify headset pause, AirPlay, screen lock, timed lyrics and preservation of phone imports during pruning.

**Mac distribution.** The default DMG in dist uses ad hoc signing and an Applications shortcut. Gatekeeper can block it. For public distribution install a Developer ID Application certificate and private key, create a notarytool Keychain profile, and set MAC_IDENTITY and NOTARY_PROFILE before running Scripts/package-mac.sh. Confirm notarization, validate the staple and test on a clean Mac.

**iPhone distribution.** Sign in to Xcode with an Apple Developer Program account. Register the App ID, ensure access to a distribution certificate with private key and a matching profile, and register device UDIDs for release testing. Automatic signing needs permission to manage profiles. The project declares background audio and local network privacy settings in Apps/Phone/Info.plist. No iCloud capability is required. Run on a configured Mac.

```sh
TEAM_ID=YOURTEAMID BUNDLE_ID=com.example.sonora EXPORT_METHOD=release-testing Scripts/export-phone.sh
```

The script archives and exports dist/SONORA.ipa. Use app-store-connect for App Store Connect distribution with a corresponding app record. Never commit certificates, credentials, tokens or provisioning profiles.

## Scope

This is a development build. Spotify links must be publicly readable. Licensed lyrics require a configured provider. No production signing identities are included. Sync preserves original quality without transcoding. Both AutoMix tracks use a shared AVAudioEngine output. Standard queue playback advances on completion and does not guarantee gapless transitions. Lock screen and system Now Playing surfaces use MediaPlayer. There is no separate Live Activity or word-level karaoke. Storage totals count media payloads, excluding database overhead and incomplete downloads.
