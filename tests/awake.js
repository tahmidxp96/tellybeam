// node tests/awake.js path/to/TellyBeam     Quick mode has to keep the screen of the TV on, and let go when the Mac stops. Needs Google Chrome.
const {spawn,execSync}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),A=process.argv[2],P=18320,slp=ms=>new Promise(r=>setTimeout(r,ms));
let bad=0,log='';const ok=(n,x,y)=>{console.log(x?'ok  ':'BAD ',n,y===undefined?'':y);if(!x)bad++};
const a=spawn(A,['--browser','--test-pattern','--no-code','--answer','yes','--port',''+P,'--seconds','50']);a.stderr.on('data',d=>log+=d);
const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+fs.mkdtempSync(path.join(os.tmpdir(),'tb-')),'--remote-debugging-port='+(P+1),'--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'});
process.on('exit',()=>{try{a.kill();c.kill()}catch(e){}});
const bye=x=>{a.kill();c.kill();if(x)console.log(x);setTimeout(()=>process.exit(bad||x?1:0),300)};setTimeout(()=>bye('BAD  timed out'),50000);
const holds=()=>execSync('pmset -g assertions').toString().split('\n').filter(l=>l.includes('pid '+c.pid+'(')&&/Display/.test(l)).map(l=>l.trim()).join(' ');
(async()=>{let t;for(let i=0;i<60&&!t;i++){await slp(200);try{t=(await(await fetch('http://127.0.0.1:'+(P+1)+'/json')).json()).find(x=>x.type==='page')}catch(e){}}
const ws=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w={};ws.onmessage=m=>{const d=JSON.parse(m.data);if(w[d.id])w[d.id](d)};
const send=(method,params={})=>new Promise(r=>{w[++id]=r;ws.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
const till=async(f,s)=>{const T=Date.now();while(Date.now()-T<s*1000){if(await f())return ((Date.now()-T)/1000).toFixed(1)+' s';await slp(200)}return false};
await send('Page.enable');await send('Page.addScriptToEvaluateOnNewDocument',{source:"try{localStorage.setItem('pm0','quick');localStorage.setItem('pm1','quick')}catch(e){}"});await send('Page.navigate',{url:'http://127.0.0.1:'+P+'/pair'});
ok('quick mode shows',await till(()=>ev("typeof state0!=='undefined'&&state0==='ok'&&mode==='quick'"),15),await ev('mode'));
let r=await till(()=>ev("!!dozer&&!dozer.paused&&dozer.currentTime>1"),10);ok('the silent video plays',r,r);r=await till(()=>holds()!=='',6);ok('the display is kept on',r,holds());
ok('it is muted, black and behind the picture',await ev("dozer.muted&&document.body.firstChild===dozer&&(dozer.compareDocumentPosition(cv)&4)===4"));
const f=await ev('W0.n');await slp(5000);const n=(await ev('W0.n')-f)/5;ok('pictures keep coming',n>5,n.toFixed(0)+' a second');ok('no page errors',await ev('errs')===0);
a.kill();r=await till(()=>ev('off&&dozer.paused'),15);ok('it stops when the Mac stops',r,r);r=await till(()=>holds()==='',6);ok('and the display may sleep',r,r);bye()})().catch(e=>bye('BAD  '+e.stack));
