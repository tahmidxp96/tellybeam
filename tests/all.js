// Runs the checks that a change can affect, side by side but never more than the Mac can carry, and prints only what failed.
// node tests/all.js [all | name ...]    Without a name: by the files changed since the last commit. SCRATCH: folder with old211, modes3.js and dev.js, if there is one.
const {spawn,execSync}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path');
process.chdir(path.join(__dirname,'..'));const APP=(process.env.APP||(fs.existsSync('dist/Beltoile.app')?'dist/Beltoile.app':'Beltoile.app')),A=path.resolve(APP,'Contents/MacOS/Beltoile'),S=process.env.SCRATCH||'',T=fs.mkdtempSync(path.join(os.tmpdir(),'all-'));
const page='Browser',video='Browser|Pipeline|Quality|FMP4',quick='Browser|Tiles|Quality|Pipeline',js=(f,...a)=>['node',['tests/'+f,A,...a]];
// name, load (browsers and apps at once), sources it covers, command, what the output has to hold when it does not judge itself
const tests=[['tiles',1,'Tiles',['sh',['-c',`printf 'import Foundation\\nenum PointerFeed { typealias Send = (Data, @escaping () -> Void) -> Void }\\n' > ${T}/s.swift && swiftc -O -parse-as-library Sources/Tiles.swift ${T}/s.swift tests/check_tiles.swift -o ${T}/tiles && ${T}/tiles`]],/checks bad: 0 [^]*moves bad: 0/],
 ['quality',1,'Quality',['sh',['-c',`swiftc -O -parse-as-library Sources/Quality.swift tests/check_quality.swift -o ${T}/q && ${T}/q`]]],
 ['header',1,'SPS|Pipeline',['sh',['-c',`swiftc -O -parse-as-library Sources/SPS.swift tests/check_sps.swift -o ${T}/sps && ${T}/sps ${T}`]]],
 ['settings',1,'Rename',['sh',['-c',`swiftc Sources/Rename.swift tests/check_rename.swift -parse-as-library -o ${T}/rename && ${T}/rename`]]],
 ['sound',1,'LightSound|MacSound',['sh',['tests/sound.sh']]],['update',2,'Updater|main',['sh',['tests/update.sh',APP]]],
 ['receivers',2,'DLNA|Miracast|Pipeline|TSMuxer',['sh',['tests/run.sh',APP]],/dlna exit 0[^]*miracast exit 0[^]*'lost': 0/],
 ['no_black',2,video,js('no_black.js')],['new_version',1,page,js('new_version.js')],['bad_decoder',2,video,js('bad_decoder.js','18280')],['awake',1,page,js('awake.js')],['pairing',1,'Browser|Trust|main',js('pairing.js')],
 ['security',1,'Browser|Trust|Net',js('security.js')],['find_mac',1,'Browser|Net',js('find_mac.js')],
 ['line_better',2,video,['env',['EXTRA=--busy','WAY=2','node','tests/slow_net.js',A,'smooth','better','60','18610']],/page errors 0 [^]*last Quality now 1080p/],['line_slow',1,quick,js('slow_net.js','auto','slow','35','18210'),/played (2[7-9]|30)[^]*page errors 0 /],
 ['two_smooth',3,video,js('two_tvs.js','smooth','18710')],['two_quick',3,quick,js('two_tvs.js','quick','18740')],['two_shared',3,video,js('two_tvs.js','shared','18760')],
 ['scroll',3,quick,js('scroll.js','18810')],['balance',4,quick,js('balance.js','18910')]];
if(S&&fs.existsSync(S+'/old211'))tests.push(['old_page',2,page,['node',['tests/old_page.js',S+'/old211/TellyBeam.app/Contents/MacOS/TellyBeam',A]]]);
if(S&&fs.existsSync(S+'/modes3.js'))tests.push(['modes',1,page,['node',[S+'/modes3.js',A,S]],/state=ok errors=0\s*$/],['dev',1,page,['node',[S+'/dev.js',A,S]],/errors 0\s*$/]);
const want=process.argv.slice(2),files=want.length?[]:execSync('git status --porcelain -uall').toString().split('\n').map(l=>l.slice(3)).filter(Boolean),names=files.map(f=>path.basename(f).replace(/\..*/,''));
let left=tests.filter(t=>want[0]==='all'||(want.length?want.includes(t[0]):names.some(n=>new RegExp('^('+t[2]+')$').test(n)||JSON.stringify(t[3][1]).includes('/'+n+'.'))));
// These use the same ports.
const same=[['security','awake'],['pairing','old_page']],now=[],clash=n=>same.some(g=>g.includes(n)&&g.some(x=>now.includes(x)));
const room=5,start=Date.now(),failed=[];let load=0,done=0;left.sort((a,b)=>b[1]-a[1]);if(!left.length)console.log('nothing to check');
function next(){for(const t of [...left])if(load+t[1]<=room&&!clash(t[0])){now.push(t[0]);left.splice(left.indexOf(t),1);load+=t[1];let out='';const c=spawn(t[3][0],t[3][1]);c.stdout.on('data',d=>out+=d);c.stderr.on('data',d=>out+=d);const kill=setTimeout(()=>{out+='\nBAD  took over 3 minutes';c.kill()},180000);
 c.on('close',code=>{clearTimeout(kill);load-=t[1];now.splice(now.indexOf(t[0]),1);done++;const good=t[4]?t[4].test(out):code===0&&!/^\s*BAD/m.test(out);if(!good){if(!t.again){t.again=1;done--;t[1]=room;left.push(t)}else failed.push(t[0]+'\n'+(out.split('\n').filter(l=>/BAD|rror/.test(l)).slice(0,6).join('\n')||out.slice(-500)).replace(/^/gm,'    '))}else if(t.again)again.push(t[0]);next()})}
 if(!load&&!left.length){for(const f of failed)console.log('FAILED '+f);console.log(done-failed.length+' of '+done+' ok in '+Math.round((Date.now()-start)/1000)+' s'+(again.length?'; passed only alone: '+again.join(', '):''));fs.rmSync(T,{recursive:true,force:true});process.exit(failed.length?1:0)}}
const again=[];next();
