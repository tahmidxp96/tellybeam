#!/bin/sh
# Installs or updates TellyBeam from its newest GitHub release.
# Checks the download's checksum and that it is signed with TellyBeam's own certificate.
set -eu
URL=https://github.com/tahmidxp96/tellybeam/releases/latest/download
DIR=${TELLYBEAM_DIR:-/Applications}
SIGNER='identifier "local.tellybeam" and certificate leaf = H"a946cd71b7a993482a95825aa83f6287b4a274f7"'
stop() { echo "TellyBeam was not installed: $1" >&2; exit 1; }

[ "$(uname)" = Darwin ] || stop "it needs a Mac."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || stop "it needs macOS 14 or later."
if pgrep -f "^$DIR/TellyBeam.app/" >/dev/null; then stop "it is open. Quit it, then run this again."; fi

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
echo "Downloading TellyBeam..."
curl -fsSL "$URL/TellyBeam.zip" -o "$T/TellyBeam.zip"
curl -fsSL "$URL/TellyBeam.zip.sha256" -o "$T/TellyBeam.zip.sha256"
(cd "$T" && shasum -a 256 -c TellyBeam.zip.sha256 >/dev/null) || stop "the download is damaged."
ditto -x -k "$T/TellyBeam.zip" "$T/new"
codesign --verify --strict --all-architectures -R="$SIGNER" "$T/new/TellyBeam.app" || stop "the signature is not TellyBeam's."

[ ! -e "$DIR/TellyBeam.app" ] || mv "$DIR/TellyBeam.app" "$T/old"
if ! ditto "$T/new/TellyBeam.app" "$DIR/TellyBeam.app"; then
  rm -rf "$DIR/TellyBeam.app"; [ ! -e "$T/old" ] || mv "$T/old" "$DIR/TellyBeam.app"
  stop "could not write to $DIR."
fi
echo "TellyBeam $(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$DIR/TellyBeam.app/Contents/Info.plist") is in $DIR."
echo "Open it with: open \"$DIR/TellyBeam.app\""
