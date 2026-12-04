#!/bin/bash
# Builds dist/Lenticular.pkg, a standard macOS Installer package, from build/Lenticular.app:
#   LenticularApp     /Applications/Lenticular.app + /usr/local/bin/lenticular   (required)
#   LenticularLaunch  opens Lenticular when the install finishes                  (hidden)
# Set SIGN_IDENTITY="Developer ID Installer: …" to sign it.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Lenticular.app"
[[ -d "$APP" ]] || { echo "Run ./build.sh first" >&2; exit 1; }
VERSION="${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")}"
WORK="build/pkg"
rm -rf "$WORK"
mkdir -p "$WORK/root/Applications" "$WORK/packages" "$WORK/resources" dist

ditto "$APP" "$WORK/root/Applications/Lenticular.app"
chmod 755 pkg/scripts/*/*

# Never let Installer "relocate" the app onto some other copy with the same bundle ID.
pkgbuild --analyze --root "$WORK/root" "$WORK/app.plist" >/dev/null
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$WORK/app.plist"

pkgbuild --quiet --root "$WORK/root" --component-plist "$WORK/app.plist" --identifier com.au12.lenticular.app \
  --version "$VERSION" --install-location / --ownership recommended --scripts pkg/scripts/app "$WORK/packages/LenticularApp.pkg"
pkgbuild --quiet --nopayload --identifier com.au12.lenticular.launch --version "$VERSION" \
  --scripts pkg/scripts/launch "$WORK/packages/LenticularLaunch.pkg"

sed "s/__VERSION__/$VERSION/g" pkg/Distribution.xml > "$WORK/Distribution.xml"
cp pkg/resources/* "$WORK/resources/"
SIGN=()
[[ -n "${SIGN_IDENTITY:-}" ]] && SIGN=(--sign "$SIGN_IDENTITY")
productbuild --quiet --distribution "$WORK/Distribution.xml" --resources "$WORK/resources" \
  --package-path "$WORK/packages" --version "$VERSION" "${SIGN[@]+"${SIGN[@]}"}" dist/Lenticular.pkg
echo "✓ dist/Lenticular.pkg ($VERSION, $(du -h dist/Lenticular.pkg | cut -f1 | tr -d ' '))"
