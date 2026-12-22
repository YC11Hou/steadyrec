#!/usr/bin/env bash
# Build build/SteadyRec.app, a background app without a window, signed ad hoc on this Mac.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=build/SteadyRec.app
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library -suppress-warnings -target arm64-apple-macos14.4 \
  -o "$APP/Contents/MacOS/steadyrecd" recorder/SteadyRec.swift \
  -framework ScreenCaptureKit -framework AVFoundation -framework CoreAudio -framework CoreMedia -framework IOKit
cp recorder/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "built $APP"
