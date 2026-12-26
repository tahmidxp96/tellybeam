#!/bin/sh
# Builds Beltoile.app. Needs only the Xcode Command Line Tools.
#   ./build.sh            for this Mac
#   ./build.sh --release  for Apple silicon and Intel, plus dist/Beltoile.dmg and .zip
set -e
cd "$(dirname "$0")"
APP=Beltoile.app; ARCHS=$(uname -m)
if [ "$1" = "--release" ]; then ARCHS="arm64 x86_64"; rm -rf dist; mkdir -p dist; APP=dist/Beltoile.app; fi
python3 tests/page.py
# A browser that saved the old style must not use it with a new page.
CSS=$(shasum docs/style.css | cut -c1-8); sed -i '' -E "s/style\.css(\?v=[0-9a-f]*)?\"/style.css?v=$CSS\"/" docs/*.html
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
rm -f "$APP"/Contents/Resources/*.icns; cp AppIcon.icns "$APP/Contents/Resources/BeltoileIcon.icns"
O=$(mktemp -d); PIDS=
for A in $ARCHS; do (
  clang -O2 -fobjc-arc -target "$A-apple-macos14.0" -c Sources/VirtualDisplay.m -o "$O/VirtualDisplay-$A.o"
  swiftc -O -swift-version 5 -suppress-warnings -target "$A-apple-macos14.0" -module-cache-path "$O/cache-$A" \
    -import-objc-header Sources/VirtualDisplay.h Sources/*.swift "$O/VirtualDisplay-$A.o" -o "$O/Beltoile-$A"
) & PIDS="$PIDS $!"; done
for P in $PIDS; do wait "$P"; done
lipo -create "$O"/Beltoile-* -output "$APP/Contents/MacOS/Beltoile"
# A fixed local certificate lets macOS keep the Screen Recording permission across updates; without it, sign ad hoc.
ID=$(security find-identity -p codesigning | awk '/"CastMirror Local Signing"/ {print $2; exit}')
# The hardened runtime keeps other programs from loading code into the app and borrowing its Screen Recording permission.
codesign --force --options runtime --sign "${ID:--}" "$APP"
if [ "$1" = "--release" ]; then
  ditto -c -k --keepParent "$APP" dist/Beltoile.zip
  # Versions up to 2.20 look for TellyBeam.zip with TellyBeam.app in it. Publish it with every release: people update late.
  L=$(mktemp -d); ditto "$APP" "$L/TellyBeam.app"; ditto -c -k --keepParent "$L/TellyBeam.app" dist/TellyBeam.zip; rm -rf "$L"
  # The disk image is for people, the zip for install.sh and older links.
  D=$(mktemp -d); ditto "$APP" "$D/Beltoile.app"; ln -s /Applications "$D/Applications"
  hdiutil create -quiet -volname Beltoile -srcfolder "$D" -fs HFS+ -format UDZO -ov dist/Beltoile.dmg; rm -rf "$D"
  codesign --force --sign "${ID:--}" dist/Beltoile.dmg
  (cd dist && for F in Beltoile.zip Beltoile.dmg TellyBeam.zip; do shasum -a 256 $F > $F.sha256; cat $F.sha256; done)
fi
echo "Built $PWD/$APP"
