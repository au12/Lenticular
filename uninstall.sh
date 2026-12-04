#!/bin/bash
# Removes Lenticular, its command, its settings, debug logs and the installer receipts
# (asks for your password). Your RAW files and the merges you saved are left alone.
#   curl -fsSL https://raw.githubusercontent.com/au12/Lenticular/main/uninstall.sh | bash
set -uo pipefail

osascript -e 'tell application "Lenticular" to quit' >/dev/null 2>&1 || true
pkill -x Lenticular 2>/dev/null || true

sudo rm -rf /Applications/Lenticular.app
# only remove the command if it's ours (a link into the app, or a copy we put there)
if [[ -L /usr/local/bin/lenticular || -f /usr/local/bin/lenticular ]]; then sudo rm -f /usr/local/bin/lenticular; fi
for id in app launch; do sudo pkgutil --forget "com.au12.lenticular.$id" >/dev/null 2>&1 || true; done

rm -rf "$HOME/Applications/Lenticular.app" "$HOME/Library/Application Support/Lenticular" \
  "$HOME/Library/Caches/com.au12.lenticular" "$HOME/Library/Saved Application State/com.au12.lenticular.savedState" \
  "$HOME/Library/HTTPStorages/com.au12.lenticular"
rm -f "$HOME/Downloads/Lenticular.pkg"
defaults delete com.au12.lenticular >/dev/null 2>&1 || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
  -u /Applications/Lenticular.app >/dev/null 2>&1 || true
echo "✓ Lenticular removed"
