#!/bin/sh
# The light sound: quality, and the same result in the TV page's script. Needs node.
cd "$(dirname "$0")/.."; T=$(mktemp -d)
swiftc -O -parse-as-library -o $T/c Sources/LightSound.swift tests/check_sound.swift && $T/c $T && node -e '
const fs=require("fs"),s=fs.readFileSync("Sources/Browser.swift","utf8"),i=s.indexOf("var ST=["),j=s.indexOf(" return o}",i)+10,unpack=new Function(s.slice(i,j)+";return unpack")();let bad=0;
for(let n=0;n<4;n++){const b=fs.readFileSync(process.argv[1]+"/"+n+".light"),w=fs.readFileSync(process.argv[1]+"/"+n+".pcm");let at=0;for(let p=0;p<b.length;p+=4808){const o=unpack(new Uint8Array(b.subarray(p,p+4808)).buffer);for(const v of o){if(v!==w.readInt16LE(at))bad++;at+=2}}if(at!==w.length)bad++}
console.log(bad?"BAD  the TV script differs in "+bad+" samples":"ok   the TV script gives the same samples");process.exit(bad?1:0)' $T; R=$?; rm -rf $T; exit $R
