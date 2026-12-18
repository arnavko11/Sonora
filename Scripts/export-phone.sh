#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${TEAM_ID:?Set TEAM_ID to the Apple Developer team identifier}"
: "${BUNDLE_ID:?Set BUNDLE_ID to your registered iOS App ID}"
mkdir -p dist
cat >dist/ExportOptions.plist <<PLIST
<plist version="1.0"><dict>
<key>method</key><string>${EXPORT_METHOD:-release-testing}</string>
<key>teamID</key><string>$TEAM_ID</string>
<key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
xcodebuild -project SONORA.xcodeproj -scheme SONORAPhone -configuration Release \
  -destination 'generic/platform=iOS' -archivePath dist/SONORA.xcarchive \
  -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="$BUNDLE_ID" archive
xcodebuild -exportArchive -archivePath dist/SONORA.xcarchive -exportOptionsPlist dist/ExportOptions.plist \
  -exportPath dist/Phone -allowProvisioningUpdates
cp dist/Phone/SONORA.ipa dist/
unzip -tq dist/SONORA.ipa
