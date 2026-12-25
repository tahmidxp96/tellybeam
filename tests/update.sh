#!/bin/sh
# Asks a pretend GitHub on this Mac for updates. Needs a built app: tests/update.sh [APP]
cd "$(dirname "$0")/.."; A=${1:-TellyBeam.app}; T=$(mktemp -d); PORT=18160; bad=0
NOW=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$A/Contents/Info.plist")
feed() { mkdir -p "$T/$1/tag"; echo "v$2" > "$T/$1/latest"; echo page > "$T/$1/tag/v$2"; }
try() { "$A/Contents/MacOS/TellyBeam" --check-update --feed "http://127.0.0.1:$PORT/$1/latest" 2>/dev/null; }
ok() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "BAD  $1: got '$2', wanted '$3'"; bad=1; fi; }
feed same "$NOW"; feed older 2.9; feed newer 2.100; mkdir "$T/none"; echo x > "$T/none/latest"
python3 tests/fake_github.py $PORT "$T" >/dev/null 2>&1 & W=$!; sleep 1
ok "same version" "$(try same)" "up to date, $NOW"
ok "older version ignored" "$(try older)" "up to date, $NOW"
ok "newer version, with its page" "$(try newer)" "available 2.100 http://127.0.0.1:$PORT/newer/tag/v2.100"
ok "no answer worth using" "$(try none | cut -c1-6)" "failed"
kill $W; wait $W 2>/dev/null; rm -rf "$T"
ok "no connection" "$(try same | cut -c1-6)" "failed"
exit $bad
