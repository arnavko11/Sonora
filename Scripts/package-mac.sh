#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p dist
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
volume="$scratch/SONORA"
mkdir -p "$volume"
app="$volume/SONORA.app"
ditto DerivedData/Build/Products/Release/SONORA.app "$app"
fetch() {
    curl --retry 3 -fsSL "https://files.pythonhosted.org/packages/$2" -o "$scratch/$1.whl"
    echo "$3  $scratch/$1.whl" | shasum -a 256 -c -
    unzip -p "$scratch/$1.whl" '*/scripts/uv' > "$scratch/$1"
}
fetch intel 81/b1/b0e5808e05acb54aa118c625d9f7b117df614703b0cbb89d419d03d117f3/uv-0.9.18-py3-none-macosx_10_12_x86_64.whl d91abfd2649987996e3778729140c305ef0f6ff5909f55aac35c3c372544a24f
fetch arm b7/0b/9487d83adf5b7fd1e20ced33f78adf84cb18239c3d7e91f224cedba46c08/uv-0.9.18-py3-none-macosx_11_0_arm64.whl cf33f4146fd97e94cdebe6afc5122208eea8c55b65ca4127f5a5643c9717c8b8
uv="$app/Contents/MacOS/uv"
lipo -create "$scratch/intel" "$scratch/arm" -output "$uv"
chmod +x "$uv"
identity="${MAC_IDENTITY:--}"
codesign --force --options runtime --sign "$identity" "$uv"
codesign --force --options runtime --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
"$uv" --version
test -f "$app/Contents/Resources/importer.py"
test -f "$app/Contents/Resources/requirements.txt"
# Exercise the shipped launcher, isolated Python and spotDL without a Spotify request.
(
    cd "$scratch"
    "$uv" run --no-config --no-project --isolated --managed-python --python 3.12 \
      --with-requirements "$app/Contents/Resources/requirements.txt" \
      "$app/Contents/Resources/importer.py" --check-runtime \
      </dev/null | grep '"kind": "ready"'
)
"$uv" run --no-config --no-project --isolated --managed-python --python 3.12 \
  --with-requirements "$app/Contents/Resources/requirements.txt" Engine/check_audio.py
ln -s /Applications "$volume/Applications"
hdiutil create -ov -volname SONORA -srcfolder "$volume" -format UDZO dist/SONORA.dmg
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit dist/SONORA.dmg --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple dist/SONORA.dmg
fi
hdiutil verify dist/SONORA.dmg
shasum -a 256 dist/SONORA.dmg > dist/SONORA.dmg.sha256
