// Two TVs watch the same test pattern, one on a fast line and one on a slow one. Each has to get the best picture of its own line. node tests/two_tvs.js APP smooth|quick|shared [PORT]   shared: both on one stream, as when there are too many TVs (needs Chrome)
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),net=require('net');
const [APP,MODE='smooth',PORT='18710']=process.argv.slice(2),P=+PORT,wait=ms=>new Promise(r=>setTimeout(r,ms)),dir=fs.mkdtempSync(path.join(os.tmpdir(),'two-')),kids=[];let bad=0,L='';
const ok=(n,c,x='')=>{console.log((c?'ok   ':'BAD  ')+n+(c?'':'  '+x));if(!c)bad++};
const lan=Object.values(os.networkInterfaces()).flat().find(i=>i.family==='IPv4'&&!i.internal).address;
// The slow line: 2.2 Mbps, 15 ms, to the Mac's network address, so that the Mac sees a second device.
const M=2.2,lines=[];let room=0,last=Date.now(),turn=0;
net.createServer(a=>{const b=net.connect({port:P,host:lan,localAddress:lan}),l={q:[],n:0,a,b};lines.push(l);a.setNoDelay(true);b.setNoDelay(true);a.on('data',d=>setTimeout(()=>b.destroyed||b.write(d),15));
 b.on('data',d=>{l.q.push(d);l.n+=d.length;if(l.n>48000)b.pause()});const end=()=>{const i=lines.indexOf(l);if(i>=0)lines.splice(i,1);a.destroy();b.destroy()};
 a.on('close',end).on('error',end);b.on('error',end).on('close',()=>{if(!l.n)end()})}).listen(P+1,'127.0.0.1');
setInterval(()=>{const now=Date.now();room=Math.min(M*3750,room+M*125*(now-last));last=now;let idle=0;while(room>0&&lines.length&&idle<lines.length){const l=lines[turn++%lines.length];if(!l.n){idle++;continue}idle=0;
 let d=l.q[0];if(d.length>1400){l.q[0]=d.subarray(1400);d=d.subarray(0,1400)}else l.q.shift();l.n-=d.length;room-=d.length;setTimeout(()=>{if(!l.a.destroyed)l.a.write(d)},15);if(l.n<24000&&l.b.isPaused())l.b.resume()}},4);
const app=spawn(APP,['--browser','--no-code','--answer','yes','--test-pattern','--busy','--port',''+P,'--seconds','75',...(MODE==='shared'?['--films','1']:[])]);kids.push(app);app.stderr.on('data',d=>L+=d);
async function tv(dbg,url){const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+dir+'/'+dbg,'--remote-debugging-port='+dbg,'--no-first-run','--mute-audio','--autoplay-policy=no-user-gesture-required','about:blank'],{stdio:'ignore'});kids.push(c);
 let t;for(let i=0;i<50&&!t;i++){await wait(200);try{t=(await(await fetch('http://127.0.0.1:'+dbg+'/json')).json()).find(x=>x.type==='page')}catch(e){}}
 const s=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>s.onopen=r);let id=0;const q={};s.onmessage=m=>{const d=JSON.parse(m.data);if(q[d.id])q[d.id](d)};const send=(method,params={})=>new Promise(r=>{q[++id]=r;s.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
 await send('Page.enable');await send('Emulation.setDeviceMetricsOverride',{width:1920,height:1080,screenWidth:1920,screenHeight:1080,deviceScaleFactor:1,mobile:false});await send('Emulation.setFocusEmulationEnabled',{enabled:true});
 await send('Page.navigate',{url:url+'/pair/ask'});for(let i=0;i<80&&!await ev("typeof state0!=='undefined'&&state0==='ok'&&!!top0");i++)await wait(200);
 await ev("setMode('"+(MODE==='shared'?'smooth':MODE)+"')");await ev("window.S=[];setInterval(function(){S.push([v.videoHeight,Math.round(v.currentTime*10)/10,top0])},1000)");return{ev}}
setTimeout(()=>{console.log('BAD  timed out');kids.forEach(k=>k.kill());process.exit(1)},72000);
(async()=>{const A=tv(P+2,'http://127.0.0.1:'+P),B=tv(P+3,'http://127.0.0.1:'+(P+1)),[a,b]=await Promise.all([A,B]);await wait(48000);
 const see=async t=>JSON.parse(await t.ev('JSON.stringify({s:S,e:errs})')),x=await see(a),y=await see(b),of=ip=>[...L.matchAll(/(?:Quality|Pictures) now (.*?), for (\S+)/g)].filter(m=>m[2]===ip).map(m=>m[1]);
 const fa=of('127.0.0.1'),sl=of(lan),end=s=>s.slice(-15);console.log('     fast line: '+(fa.join(' > ')||'first step'));console.log('     slow line: '+(sl.join(' > ')||'first step'));
 if(MODE==='smooth'){const h=s=>end(s).map(p=>p[0]),run=s=>{const e=end(s);return e[e.length-1][1]-e[0][1]};
  ok('the fast TV has the best picture, 1080p at 10 Mbps',Math.min(...h(x.s))===1080&&/1080p.* 10 Mbps/.test(fa[fa.length-1]),h(x.s)+' '+fa);ok('at the same time the slow TV has a smaller one',Math.max(...h(y.s))<=720,h(y.s).join());
  ok('the fast TV never went down',!fa.some(q=>!/1080p/.test(q)),fa.join());ok('the fast TV plays on',run(x.s)>12.5,run(x.s));ok('the slow TV plays on',run(y.s)>11,run(y.s));
  ok('each has a stream of its own',new Set([...L.matchAll(/stream (\d+) is for/g)].map(m=>m[1])).size===2)}
 else if(MODE==='shared'){const run=s=>{const e=end(s);return e[e.length-1][1]-e[0][1]};ok('one stream for both',[...L.matchAll(/stream \d+ is for/g)].length===1);ok('both play on',run(x.s)>11&&run(y.s)>11,run(x.s)+' '+run(y.s));ok('at the size of the slower one',Math.max(...end(x.s).concat(end(y.s)).map(p=>p[0]))<=720)}
 else{ok('the fast TV keeps its large pictures',!fa.length||/1600|1280/.test(fa[fa.length-1]),fa.join());ok('the slow TV gets smaller ones',/960|640/.test(sl[sl.length-1]||''),sl.join())}
 ok('no page errors',!x.e&&!y.e,x.e+' '+y.e)})().catch(e=>ok('ran to the end',false,e.stack)).then(()=>{kids.forEach(k=>k.kill());if(process.env.KEEP)fs.writeFileSync(process.env.KEEP,L);console.log(bad?bad+' BAD':'all two-TV checks ok');setTimeout(()=>{fs.rmSync(dir,{recursive:true,force:true});process.exit(bad?1:0)},400)});
