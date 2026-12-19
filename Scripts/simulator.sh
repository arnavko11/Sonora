#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
phone=$(xcrun simctl list devices available -j | jq -r '[.devices | to_entries | sort_by(.key) | reverse | .[] | select(.key|contains("iOS")) | .value[] | select(.name|startswith("iPhone"))] | first.udid')
test "$phone" != null
if [[ -n "${GITHUB_ENV:-}" ]]; then echo "PHONE=$phone" >> "$GITHUB_ENV"; fi
xcrun simctl boot "$phone"
xcodebuild -quiet -project SONORA.xcodeproj -scheme SONORAPhone -configuration Debug \
  -destination "platform=iOS Simulator,id=$phone" -derivedDataPath DerivedData build
app=DerivedData/Build/Products/Debug-iphonesimulator/SONORA.app
mkdir -p dist
ditto -c -k --keepParent "$app" dist/SONORA-Simulator.zip
xcrun simctl install "$phone" "$app"
xcrun simctl launch "$phone" com.arnavko11.sonora.phone
sleep 15
xcrun simctl io "$phone" screenshot dist/Launch.png
xcrun simctl launch --terminate-running-process "$phone" com.arnavko11.sonora.phone --preview-mini-player
sleep 5
xcrun simctl io "$phone" screenshot dist/MiniPlayer.png
xcrun simctl launch --terminate-running-process "$phone" com.arnavko11.sonora.phone --preview-mini-player --preview-album
sleep 5
xcrun simctl io "$phone" screenshot dist/Album.png
xcrun simctl launch --terminate-running-process "$phone" com.arnavko11.sonora.phone --preview-mini-player --preview-expanded
sleep 5
xcrun simctl io "$phone" screenshot dist/NowPlaying.png
xcrun simctl launch --terminate-running-process "$phone" com.arnavko11.sonora.phone --preview-mini-player --preview-playlists
sleep 5
xcrun simctl io "$phone" screenshot dist/PlaylistsEmpty.png
xcrun simctl launch --terminate-running-process "$phone" com.arnavko11.sonora.phone --preview-mini-player --preview-playlists --preview-populated
sleep 5
xcrun simctl io "$phone" screenshot dist/Playlists.png
