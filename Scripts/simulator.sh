#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
phone=$(xcrun simctl list devices available -j | jq -r '[.devices | to_entries[] | select(.key|contains("iOS")) | .value[] | select(.name|startswith("iPhone"))] | last.udid')
test "$phone" != null
if [[ -n "${GITHUB_ENV:-}" ]]; then echo "PHONE=$phone" >> "$GITHUB_ENV"; fi
xcrun simctl bootstatus "$phone" -b
xcodebuild -quiet -project SONORA.xcodeproj -scheme SONORAPhone -configuration Debug \
  -destination "platform=iOS Simulator,id=$phone" -derivedDataPath DerivedData build
app=DerivedData/Build/Products/Debug-iphonesimulator/SONORA.app
mkdir -p dist
ditto -c -k --keepParent "$app" dist/SONORA-Simulator.zip
xcrun simctl install "$phone" "$app"
xcrun simctl launch "$phone" com.arnavko11.sonora.phone
sleep 5
xcrun simctl io "$phone" screenshot dist/Launch.png
