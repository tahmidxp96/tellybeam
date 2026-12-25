#!/bin/sh
# Updates throwaway copies of dist/TellyBeam.app from a pretend GitHub on this Mac. Needs the signing certificate.
cd "$(dirname "$0")/.."; T=$(mktemp -d); T=$(cd "$T" && pwd -P); PORT=18160; bad=0
SRC=dist/TellyBeam.app; NEW=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' $SRC/Contents/Info.plist)
v() { /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$1/Contents/Info.plist"; }
old() { mkdir -p "$1"; ditto $SRC "$1/TellyBeam.app"; /usr/libexec/PlistBuddy -c 'Set CFBundleShortVersionString 1.9' "$1/TellyBeam.app/Contents/Info.plist"; codesign --force --sign "${2:-CastMirror Local Signing}" "$1/TellyBeam.app" 2>/dev/null; }
feed() { mkdir -p "$T/web/$1/download/v$2" "$T/web/$1/tag"; echo "v$2" > "$T/web/$1/latest"; echo page > "$T/web/$1/tag/v$2"; }
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "BAD  $1: got '$2', wanted '$3'"; bad=1; fi; }
try() { "$1/TellyBeam.app/Contents/MacOS/TellyBeam" --self-update --feed "http://127.0.0.1:$PORT/$2/latest" $3 2>/dev/null | tail -1; }

feed good "$NEW"; ditto -c -k --keepParent $SRC "$T/web/good/download/v$NEW/TellyBeam.zip"
feed fake "$NEW"; old "$T/f" -; /usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $NEW" "$T/f/TellyBeam.app/Contents/Info.plist"; codesign --force --sign - "$T/f/TellyBeam.app" 2>/dev/null
ditto -c -k --keepParent "$T/f/TellyBeam.app" "$T/web/fake/download/v$NEW/TellyBeam.zip"
feed lie 99.0; cp "$T/web/good/download/v$NEW/TellyBeam.zip" "$T/web/lie/download/v99.0/"; feed same 1.9; feed broken "$NEW"; echo nonsense > "$T/web/broken/download/v$NEW/TellyBeam.zip"
python3 tests/fake_github.py $PORT "$T/web" >/dev/null 2>&1 & W=$!; sleep 1

old "$T/a"; ok "same version: nothing to do" "$(try "$T/a" same)" "up to date, 1.9"
for c in fake lie broken; do r=$(try "$T/a" $c); case "$r" in failed*) r=refused;; esac; ok "$c update refused" "$r/$(v "$T/a/TellyBeam.app")" "refused/1.9"; done
ok "good update installs" "$(try "$T/a" good)" "installed $NEW"; ok "new version in place" "$(v "$T/a/TellyBeam.app")" "$NEW"
codesign --verify --strict "$T/a/TellyBeam.app"; ok "signature still good" $? 0; ok "nothing left behind" "$(ls -A "$T/a")" "TellyBeam.app"
old "$T/ro"; chmod a-w "$T/ro"; r=$(try "$T/ro" good); case "$r" in failed*) r=refused;; esac
ok "locked folder: old app kept" "$r/$(v "$T/ro/TellyBeam.app")" "refused/1.9"; chmod u+w "$T/ro"
old "$T/i"; I=$(try "$T/i" good --image | sed -n 's/^image //p'); M="$T/mount"; mkdir "$M"; hdiutil attach -quiet -nobrowse -readonly -mountpoint "$M" "$I"
ok "image has the app and Applications" "$(v "$M/TellyBeam.app") $(readlink "$M/Applications")" "$NEW /Applications"; hdiutil detach -quiet "$M"; rm -f "$I"
kill $W; wait $W 2>/dev/null; chmod -R u+w "$T"; rm -rf "$T"; [ $bad = 0 ] && echo "all update checks ok"; exit $bad
