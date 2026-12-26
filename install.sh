#!/bin/sh
# Installs or updates Beltoile from its newest GitHub release.
# Checks that the download is complete and undamaged.
set -eu
URL=https://github.com/tahmidxp96/beltoile/releases/latest/download
DIR=${BELTOILE_DIR:-/Applications}
stop() { echo "Beltoile was not installed: $1" >&2; exit 1; }

[ "$(uname)" = Darwin ] || stop "it needs a Mac."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || stop "it needs macOS 14 or later."
if pgrep -f "^$DIR/(Beltoile|TellyBeam).app/" >/dev/null; then stop "it is open. Quit it, then run this again."; fi

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "Downloading Beltoile..."
curl -fsSL "$URL/Beltoile.zip" -o "$T/Beltoile.zip"
curl -fsSL "$URL/Beltoile.zip.sha256" -o "$T/Beltoile.zip.sha256"
(cd "$T" && shasum -a 256 -c Beltoile.zip.sha256 >/dev/null) || stop "the download is damaged."
ditto -x -k "$T/Beltoile.zip" "$T/new"
codesign --verify --strict --all-architectures "$T/new/Beltoile.app" || stop "the app is damaged."

[ ! -e "$DIR/Beltoile.app" ] || mv "$DIR/Beltoile.app" "$T/old"
if ! ditto "$T/new/Beltoile.app" "$DIR/Beltoile.app"; then
  rm -rf "$DIR/Beltoile.app"; [ ! -e "$T/old" ] || mv "$T/old" "$DIR/Beltoile.app"
  stop "could not write to $DIR."
fi
# Up to 2.20 the app was called TellyBeam.
OLD="$DIR/TellyBeam.app"
if [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$OLD/Contents/Info.plist" 2>/dev/null)" = local.tellybeam ]; then mv "$OLD" "$T/old-name" || true; fi
echo "Beltoile $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$DIR/Beltoile.app/Contents/Info.plist") is in $DIR."
echo "Open it with: open \"$DIR/Beltoile.app\""
