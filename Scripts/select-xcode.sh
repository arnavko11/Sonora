#!/bin/bash
set -euo pipefail
sudo xcode-select -s "$(ls -d /Applications/Xcode_26*.app | sort -V | tail -1)"
xcodebuild -version
