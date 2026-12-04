#!/bin/bash
# Installs or updates Lenticular from the latest release, without Gatekeeper's quarantine prompt
# (files fetched with curl aren't quarantined, so the installer and the app open normally).
#   curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/get.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/get.sh | bash -s -- --silent
# --silent installs without the installer window (asks for your password in Terminal).
set -euo pipefail

SILENT=0
for a in "$@"; do
  case "$a" in
    --silent|-s) SILENT=1 ;;
    -h|--help) echo "get.sh [--silent]: install or update Lenticular from the latest release"; exit 0 ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then echo "Lenticular is a Mac app." >&2; exit 1; fi
# Ask the hardware, not uname: under Rosetta (an Intel-mode Terminal or shell) uname -m says x86_64
# even on an M-series Mac.
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != "1" ]]; then
  echo "Lenticular needs a Mac with Apple silicon (M1 or later)." >&2; exit 1
fi
MAJOR=$(sw_vers -productVersion | cut -d. -f1)
if (( MAJOR < 14 )); then echo "Lenticular needs macOS 14 Sonoma or later (this Mac has $(sw_vers -productVersion))." >&2; exit 1; fi

APP="/Applications/Lenticular.app"
if [[ -d "$APP" ]]; then
  OLD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo "?")
  echo "→ Updating Lenticular (installed: $OLD)"
else
  echo "→ Installing Lenticular"
fi

DEST="$HOME/Downloads/Lenticular.pkg"
echo "→ Downloading the latest installer to ~/Downloads…"
curl -fL --progress-bar -o "$DEST.part" "https://github.com/au12/Lenticular/releases/download/latest/Lenticular.pkg"
mv -f "$DEST.part" "$DEST"
xattr -d com.apple.quarantine "$DEST" >/dev/null 2>&1 || true

if pgrep -x Lenticular >/dev/null 2>&1; then
  echo "→ Quitting the running Lenticular"
  osascript -e 'tell application "Lenticular" to quit' >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x Lenticular >/dev/null 2>&1 || break; sleep 0.5; done
  pkill -x Lenticular 2>/dev/null || true
fi

if (( SILENT )); then
  echo "→ Installing (your password is needed to write to /Applications)"
  sudo installer -pkg "$DEST" -target / >/dev/null
  NEW=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo "?")
  echo "✓ Lenticular $NEW installed"
  open "$APP" >/dev/null 2>&1 || true
else
  echo "→ Opening the installer"
  open "$DEST"
fi
