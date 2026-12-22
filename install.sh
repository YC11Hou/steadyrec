#!/usr/bin/env bash
# Build SteadyRec, link the command into ~/.local/bin and ask macOS for the two permissions it needs.
# Uses only the standard macOS permission dialogs: no sudo, no changes to system files or security settings.
# Usage: ./install.sh [--no-setup]
set -euo pipefail
cd "$(dirname "$0")"
die() { echo "install: $*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "SteadyRec runs on macOS only."
[ "$(uname -m)" = arm64 ] || die "SteadyRec needs a Mac with Apple silicon."
IFS=. read -r major minor _ <<<"$(sw_vers -productVersion).0"
(( major > 14 || (major == 14 && minor >= 4) )) || die "SteadyRec needs macOS 14.4 or later."
xcrun --find swiftc >/dev/null 2>&1 || die "Swift compiler not found. Run: xcode-select --install"
command -v ffmpeg >/dev/null || [ -x /opt/homebrew/bin/ffmpeg ] || die "ffmpeg not found. Run: brew install ffmpeg"

# macOS ties a permission to the exact build, so an unchanged recorder is kept and a new build has to be approved again.
BIN=build/SteadyRec.app/Contents/MacOS/steadyrecd
SUM=$(cat recorder/SteadyRec.swift recorder/Info.plist recorder/build.sh | shasum -a 256 | cut -d' ' -f1)
if [ ! -x "$BIN" ] || [ "$(cat build/source.sha256 2>/dev/null)" != "$SUM" ]; then
  recorder/build.sh
  echo "$SUM" > build/source.sha256
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$PWD/build/SteadyRec.app" || true
  for service in ScreenCapture Microphone; do
    tccutil reset "$service" io.github.yc11hou.steadyrec >/dev/null 2>&1 ||
      echo "could not clear the old $service approval; if recording stays blocked, remove SteadyRec from System Settings > Privacy & Security and add it again"
  done
fi

mkdir -p "$HOME/.local/bin"
ln -sfn "$PWD/bin/steadyrec" "$HOME/.local/bin/steadyrec"
echo "linked ~/.local/bin/steadyrec"
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo "add this line to ~/.zshrc:  export PATH=\"\$HOME/.local/bin:\$PATH\"";; esac
[ "${1:-}" = --no-setup ] || bin/steadyrec setup
