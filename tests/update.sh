#!/bin/sh
# Finds and installs updates from a pretend GitHub on this Mac, on throwaway copies. Needs a built app: tests/update.sh [APP]
cd "$(dirname "$0")/.."; A=${1:-Beltoile.app}; T=$(mktemp -d); T=$(cd "$T" && pwd -P); PORT=18160; bad=0; F="http://127.0.0.1:$PORT"
ID=$(security find-identity -p codesigning | awk '/"CastMirror Local Signing"/ {print $2; exit}'); ID=${ID:--}
ver() { /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$1/Contents/Info.plist"; }
NOW=$(ver "$A")
feed() { mkdir -p "$T/$1/tag" "$T/$1/download/v$2"; echo "v$2" > "$T/$1/latest"; echo page > "$T/$1/tag/v$2"; }
try() { "$A/Contents/MacOS/Beltoile" --check-update --feed "$F/$1/latest" 2>/dev/null; }
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "BAD  $1: got '$2', wanted '$3'"; bad=1; fi; }
# release NAME VERSION-IN-THE-NAME VERSION-INSIDE SIGNER [IDENTIFIER]
release() { feed "$1" "$2"; D="$T/$1/download/v$2"; mkdir "$T/b-$1"; ditto "$A" "$T/b-$1/Beltoile.app"; /usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $3" "$T/b-$1/Beltoile.app/Contents/Info.plist"
  codesign --force --options runtime ${5:+--identifier "$5"} --sign "$4" "$T/b-$1/Beltoile.app" 2>/dev/null; pack "$1" "$2"; }
pack() { D="$T/$1/download/v$2"; rm -f "$D"/*; ditto -c -k --keepParent "$T/b-$1/Beltoile.app" "$D/Beltoile.zip"; (cd "$D" && shasum -a 256 Beltoile.zip > Beltoile.zip.sha256); }
# up NAME: updates a fresh copy; leaves the answer in $R and the version it has now in $V
up() { rm -rf "$T/apps"; mkdir "$T/apps"; ditto "$A" "$T/apps/Beltoile.app"; R=$("$T/apps/Beltoile.app/Contents/MacOS/Beltoile" --self-update --feed "$F/$1/latest" 2>/dev/null | tail -1); state; }
state() { V=$(ver "$T/apps/Beltoile.app"); codesign --verify --strict "$T/apps/Beltoile.app" 2>/dev/null || V="$V broken"; [ "$(ls -A "$T/apps")" = Beltoile.app ] || V="$V, leftovers"; }
refused() { up "$2"; ok "$1" "$(echo "$R" | cut -c1-6), $V" "failed, $NOW"; case "$R" in *"$3"*) ;; *) ok "  and says why" "$R" "...$3..." ;; esac; }

feed same "$NOW"; feed older 2.9; feed newer 2.100; mkdir "$T/none"; echo x > "$T/none/latest"
release good 2.100 2.100 "$ID"; release other 2.100 2.100 -; release wrong 2.100 2.099 "$ID"; release alien 2.100 2.100 "$ID" com.example.other
release sum 2.100 2.100 "$ID"; printf x >> "$T/sum/download/v2.100/Beltoile.zip"
release nosum 2.100 2.100 "$ID"; rm "$T/nosum/download/v2.100/Beltoile.zip.sha256"
release touched 2.100 2.100 "$ID"; echo x >> "$T/b-touched/Beltoile.app/Contents/Resources/BeltoileIcon.icns"; pack touched 2.100
python3 tests/fake_github.py $PORT "$T" >/dev/null 2>&1 & W=$!; sleep 1
ok "same version" "$(try same)" "up to date, $NOW"
ok "older version ignored" "$(try older)" "up to date, $NOW"
ok "newer version, with its page" "$(try newer)" "available 2.100 $F/newer/tag/v2.100"
ok "no answer worth using" "$(try none | cut -c1-6)" "failed"
up good; ok "a good update is installed" "$R, $V" "installed 2.100, 2.100"
Q=$(xattr -p com.apple.quarantine "$T/apps/Beltoile.app" 2>/dev/null); ok "and opens without a warning" "$Q" ""
[ "$ID" = - ] || { rm -rf "$T/apps"; mkdir "$T/apps"; ditto "$A" "$T/apps/Beltoile.app"; R=$("$T/apps/Beltoile.app/Contents/MacOS/Beltoile" --self-update --feed "$F/good/latest" 2>/dev/null | head -1); ok "the permission is kept" "$R" "ready 2.100, permission kept"; }
up other; ok "another signer works too" "$R, $V" "installed 2.100, 2.100"
refused "a wrong checksum is refused" sum "match its checksum"
refused "a missing checksum is refused" nosum "not be downloaded"
refused "a changed file is refused" touched "damaged"
refused "another version inside is refused" wrong "holds version"
refused "another app is refused" alien "damaged"
up same; ok "nothing to do" "$R, $V" "up to date, $NOW, $NOW"
rm -rf "$T/apps"; mkdir "$T/apps"; ditto "$A" "$T/apps/Beltoile.app"; chmod 555 "$T/apps"
R=$("$T/apps/Beltoile.app/Contents/MacOS/Beltoile" --self-update --feed "$F/good/latest" 2>/dev/null | tail -1 | cut -c1-6); state; chmod 755 "$T/apps"; ok "a locked folder changes nothing" "$R, $V" "failed, $NOW"
# Updates from TellyBeam (up to 2.20) land under the old name.
named() { "$T/apps/TellyBeam.app/Contents/MacOS/Beltoile" --take-new-name 2>/dev/null; }
rm -rf "$T/apps"; mkdir "$T/apps"; ditto "$A" "$T/apps/TellyBeam.app"; R=$(named); state; ok "an update from TellyBeam takes the new name" "$R, $V" "Beltoile.app, $NOW"
ditto "$A" "$T/apps/TellyBeam.app"; R=$(named); ok "but never over another app" "$R, $(ls "$T/apps" | tr '\n' ' ')" "unchanged, Beltoile.app TellyBeam.app "
rm -rf "$T/apps/Beltoile.app"; chmod 555 "$T/apps"; R=$(named); chmod 755 "$T/apps"; ok "nor in a locked folder" "$R, $(ls "$T/apps")" "unchanged, TellyBeam.app"
# Killed at any moment, there is always one complete app.
n=0; new=0; for t in 04 06 08 10 11 12 13 14 15 16 17 18 19 20 21 22 24 26 30 40; do rm -rf "$T/apps"; mkdir "$T/apps"; ditto "$A" "$T/apps/Beltoile.app"
  "$T/apps/Beltoile.app/Contents/MacOS/Beltoile" --self-update --feed "$F/good/latest" >/dev/null 2>&1 & P=$!; sleep 0.$t; kill -9 $P 2>/dev/null; wait $P 2>/dev/null
  state; case "$V" in "$NOW"|"$NOW, leftovers") ;; 2.100|"2.100, leftovers") new=$((new+1)) ;; *) n=$((n+1)); echo "     at 0.$t s: $V" ;; esac; done
ok "killed at 20 moments, the app is always whole ($new had finished)" "$n" 0
# As macOS opens apps, so that its own rules for changing apps count, and with the new version opened afterwards.
rm -rf "$T/apps"; mkdir "$T/apps"; ditto "$A" "$T/apps/Beltoile.app"; open -n -g -j "$T/apps/Beltoile.app" --args --self-update --reopen --feed "$F/good/latest" --out "$T/said"
i=0; while [ $i -lt 100 ] && ! grep -q "up to date\|failed" "$T/said" 2>/dev/null; do sleep 0.2; i=$((i+1)); done; state
ok "opened by macOS: updates and opens again" "$(tail -1 "$T/said"), $V" "up to date, 2.100, 2.100"
# The button: the app's own Updater in a small stand-in app. It never shows a window, opens a page or opens the app again: it prints that instead.
C="$T/c"; mkdir "$C"; sed -e "s|https://github.com/tahmidxp96/beltoile/releases/latest|$F/good/latest|" -e 's/Update.keepsPermission(new) || goAhead()/true/' -e 's/a\.runModal()/silent(a)/' -e 's/NSApp\.activate()//' -e 's/NSWorkspace\.shared\.open(r\.page)/out("PAGE")/' -e 's/Update\.reopenAfterQuit()/out("reopen")/' Sources/Updater.swift > "$C/Updater.swift"
if grep -q 'runModal\|NSWorkspace\|NSApp.activate' "$C/Updater.swift"; then ok "the button test shows nothing on the screen" no yes; fi; cp tests/check_updater.swift "$C/main.swift"
if swiftc -O -swift-version 5 -suppress-warnings "$C/Updater.swift" "$C/main.swift" -o "$C/app"; then
stand() { rm -rf "$1"; mkdir -p "$1/Beltoile.app/Contents/MacOS"; cp "$C/app" "$1/Beltoile.app/Contents/MacOS/Beltoile"
  printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>local.tellybeam.check</string><key>CFBundleExecutable</key><string>Beltoile</string><key>CFBundleShortVersionString</key><string>%s</string><key>LSUIElement</key><true/></dict></plist>' "$NOW" > "$1/Beltoile.app/Contents/Info.plist"
  codesign --force --sign - "$1/Beltoile.app" 2>/dev/null; }
press() { stand "$T/apps"; R=$("$T/apps/Beltoile.app/Contents/MacOS/Beltoile" $2 $3 2>/dev/null | tr '\n' ' '); state; ok "the button: $1" "$R$V" "$4"; }
Q="ASK:Quit Beltoile and update?"
press "agreed in the message, so no second question" agreed n "installed reopen 2.100"
press "in the window, asks before it closes" idle y "$Q=y installed reopen 2.100"
press "Later leaves everything" idle n "$Q=n too slow $NOW"
press "while casting, Quit and Update stops the cast first" now y "$Q=y stopped installed reopen 2.100"
press "Later while casting asks again after the cast" stop ny "$Q=n still $NOW $Q=y installed reopen 2.100"
press "Later, then quitting installs it" quit n "$Q=n still $NOW installed at quit 2.100"
# The new version closes the old one by itself, without a question.
stand "$T/o1"; stand "$T/o2"
for x in "o1 stay" "o2 stuck"; do set -- $x; open -n -g -j "$T/$1/Beltoile.app" --args $2; done; sleep 1.5
ok "two old copies are open" "$(pgrep -f "$T/o[12]/Beltoile.app" | wc -l | tr -d ' ')" 2
for x in o1 o2; do open -n -g -j "$T/$x/Beltoile.app" --args new "$T/$x.txt"; done
sleep 2; ok "an old copy closes at once" "$(cat "$T/o1.txt" 2>/dev/null)" "others 0"
i=0; while [ $i -lt 75 ] && [ ! -s "$T/o2.txt" ]; do sleep 0.2; i=$((i+1)); done; ok "a stuck one is ended" "$(cat "$T/o2.txt" 2>/dev/null)" "others 0"
pkill -f "$T/o[12]/Beltoile.app"
else ok "the button compiles" no yes; fi; defaults delete local.tellybeam.check 2>/dev/null
kill $W; wait $W 2>/dev/null
ok "no connection" "$(try same | cut -c1-6)" "failed"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$T/apps/Beltoile.app" 2>/dev/null; rm -rf "$T"
[ $bad = 0 ] && echo "all update checks ok"; exit $bad
