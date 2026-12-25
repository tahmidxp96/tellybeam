"""The TV page must parse, and must not use anything newer than TV browsers know."""
import re, shutil, subprocess, sys, tempfile
s = open(sys.argv[1] if len(sys.argv) > 1 else 'Sources/Browser.swift').read()
s = s[s.index('private let viewerPage'):]
s = s[s.index('<script>') + 8:s.index('</script>')].replace('\\\\', '\\')
if re.search(r'=>|`|\blet |\bconst |\basync ', s): sys.exit('error: the TV page uses JavaScript too new for TVs')
names = re.findall(r'^function (\w+)\(', s, re.M); twice = {n for n in names if names.count(n) > 1}
if twice: sys.exit('error: the TV page defines these functions twice: ' + ', '.join(twice))
if shutil.which('node'):
    with tempfile.NamedTemporaryFile('w', suffix='.js') as f:
        f.write(s); f.flush()
        if subprocess.run(['node', '--check', f.name]).returncode: sys.exit('error: the TV page does not parse')
