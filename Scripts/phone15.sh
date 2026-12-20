#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/Apps/Shared" "$stage/Sources/SonoraKit" "$root/dist"
cp -R SONORA.xcodeproj Apps/Phone15/Package.swift "$stage/"
cp -R Apps/Phone "$stage/Apps/"
cp -R Apps/Shared/Assets.xcassets Apps/Phone15/App.swift "$stage/Apps/Shared/"
cp -R Sources/{CAutoMix,SonoraCore} "$stage/Sources/"
cp Sources/SonoraKit/{AudioOutput,AutoMix,MixAnalysis,Player,Store,Sync,Vault,Wire}.swift \
  Sources/SonoraKit/AutoMix-LICENSE.txt Apps/Phone15/Kit/*.swift "$stage/Sources/SonoraKit/"
cd "$stage"
build() {
  xcodebuild -quiet -project SONORA.xcodeproj -scheme SONORAPhone -derivedDataPath DerivedData \
    IPHONEOS_DEPLOYMENT_TARGET=15.0 PRODUCT_BUNDLE_IDENTIFIER=com.arnavko11.sonora.phone15 \
    CODE_SIGNING_ALLOWED=NO "$@" build
}
if [[ ${1:-} == simulator ]]; then
  phone=$(xcrun simctl list devices available -j | jq -r '[.devices[][] | select(.name|startswith("iPhone"))] | first.udid')
  xcrun simctl bootstatus "$phone" -b
  build -configuration Debug -destination "platform=iOS Simulator,id=$phone"
  xcrun simctl install "$phone" DerivedData/Build/Products/Debug-iphonesimulator/SONORA.app
  xcrun simctl launch "$phone" com.arnavko11.sonora.phone15 --check-playback
  data=$(xcrun simctl get_app_container "$phone" com.arnavko11.sonora.phone15 data)
  for i in {1..45}; do
    if [[ -f "$data/Documents/playback-ok" ]]; then
      cat "$data/Documents/playback-ok"
      xcrun simctl io "$phone" screenshot "$root/dist/SONORA-iOS15.png"
      exit 0
    fi
    sleep 1
  done
  echo "Playback smoke test timed out" >&2
  exit 1
fi
build -configuration Release -destination 'generic/platform=iOS'
app=DerivedData/Build/Products/Release-iphoneos/SONORA.app
test "$(plutil -extract MinimumOSVersion raw "$app/Info.plist")" = 15.0
xcrun vtool -show-build "$app/SONORA" | grep -E 'minos 15\.0$'
lipo "$app/SONORA" -verify_arch arm64
mkdir Payload
ditto "$app" Payload/SONORA.app
ditto -c -k --norsrc --keepParent Payload "$root/dist/SONORA-iOS15-unsigned.ipa"
cd "$root/dist"
unzip -tq SONORA-iOS15-unsigned.ipa
shasum -a 256 SONORA-iOS15-unsigned.ipa > SONORA-iOS15-unsigned.ipa.sha256
