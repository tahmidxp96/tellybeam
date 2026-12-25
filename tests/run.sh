#!/bin/sh
# End-to-end check with a test pattern against fake receivers. Needs ffmpeg and python3.
cd "$(dirname "$0")/.."; T=$(mktemp -d); B=${1:-TellyBeam.app}/Contents/MacOS/TellyBeam
python3 tests/fake_tv.py $T/dlna.ts 18099 > $T/tv.log 2>&1 & P1=$!
python3 tests/fake_miracast.py $T/mira.ts > $T/sink.log 2>&1 & P2=$!
sleep 1
$B --dlna http://127.0.0.1:18099/dmr.xml --test-pattern --seconds 6 2> $T/a.log & A=$!
$B --miracast 127.0.0.1 --test-pattern --seconds 8 2> $T/b.log & M=$!
wait $A; echo "dlna exit $?"; wait $M; echo "miracast exit $?"; sleep 0.5; kill $P1 $P2 2>/dev/null
for f in tv a sink b; do echo "--- $f"; cat $T/$f.log; done
for f in dlna mira; do echo "=== $f $(stat -f %z $T/$f.ts) bytes"
  ffprobe -v error -show_entries stream=codec_name,profile,level,width,height,avg_frame_rate,sample_rate,start_time,duration -of compact $T/$f.ts
  ffmpeg -v warning -i $T/$f.ts -f null - 2>&1 | sort | uniq -c | head
  ffmpeg -y -v error -ss 2 -i $T/$f.ts -frames:v 1 -vf scale=640:-1 $T/$f.png; done
echo "OUT $T"
