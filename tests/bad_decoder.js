// node tests/bad_decoder.js path/to/TellyBeam [port]     A TV whose video decoder refuses to start, for a while or in the middle of a film.
// Auto has to stay on, show quick pictures meanwhile, and find its way back to smooth video. Needs Google Chrome.
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),A=process.argv[2],P=+(process.argv[3]||18260),slp=ms=>new Promise(r=>setTimeout(r,ms));
let log='',bad=0;const a=spawn(A,['--browser','--no-code','--answer','yes','--test-pattern','--port',''+P,'--seconds','90']);a.stderr.on('data',d=>log+=d);
const dir=fs.mkdtempSync(path.join(os.tmpdir(),'tb-')),c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+dir,'--remote-debugging-port='+(P+1),'--no-first-run','--mute-audio','--autoplay-policy=no-user-gesture-required','about:blank'],{stdio:'ignore'});
process.on('exit',()=>{try{a.kill();c.kill()}catch(e){}});
const bye=x=>{a.kill();c.kill();if(x)console.log(x);setTimeout(()=>process.exit(bad||x?1:0),300)};setTimeout(()=>bye('BAD  timed out'),85000);
const ok=(n,x,y)=>{console.log(x?'ok  ':'BAD ',n,y===undefined?'':y);if(!x)bad++};
(async()=>{let t;for(let i=0;i<60&&!t;i++){await slp(200);try{t=(await(await fetch('http://127.0.0.1:'+(P+1)+'/json')).json()).find(x=>x.type==='page')}catch(e){}}
const ws=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w={};ws.onmessage=m=>{const d=JSON.parse(m.data);if(w[d.id])w[d.id](d)};
const send=(method,params={})=>new Promise(r=>{w[++id]=r;ws.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
const till=async(x,s)=>{const T=Date.now();while(Date.now()-T<s*1000){if(await ev(x))return ((Date.now()-T)/1000).toFixed(1)+' s';await slp(100)}return false};
await send('Page.enable');await send('Page.addScriptToEvaluateOnNewDocument',{source:"window.FAIL=false;(function(){var d=Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype,'error');Object.defineProperty(HTMLMediaElement.prototype,'error',{get:function(){return window.FAIL?{code:3}:d.get.call(this)}})})()"});
await send('Page.navigate',{url:'http://127.0.0.1:'+P+'/pair'});
const smooth="auto&&top0==='v'&&!v.paused&&v.currentTime>0.5",quick="auto&&mode==='auto'&&top0==='c'&&cv.style.visibility==='visible'";
// The Mac follows its real mouse, which somebody may be using: from here on the test says what Auto shows.
await till("auto&&top0==='c'",10);await ev('window.go=turn;turn=function(){};go(false)');
let r=await till(smooth,22);ok('Auto reaches smooth video',r,r);await ev("window.WAITS&&(WAITS=[1500,1500,1500,1500]);window.REST&&(REST=3000)");
// a short failure in the middle of a film
await ev('FAIL=true');r=await till(quick,4);ok('quick pictures take over',r,r);const n0=await ev('W0.n');await slp(700);ok('and keep coming',await ev('W0.n')>n0);
await ev('FAIL=false');r=await till(smooth,18);ok('smooth video comes back',r,r);ok('with the same way of playing',await ev('way')===0,await ev('way'));
// a long one, until every way has failed
await ev('WAITS=[50,50,50,50];FAIL=true');{const T=Date.now();while(!/video rests/.test(log)&&Date.now()-T<32000)await slp(200)}ok('every way failed',/video rests/.test(log));ok('Auto stays on after a long failure',await ev(quick),await ev("mode+' way '+way+' top '+top0"));
ok('the Mac still says Auto',!/auto: off/.test(log));
await ev('FAIL=false');r=await till(smooth,18);ok('smooth video comes back by itself',r,r);
ok('no page errors',await ev('errs')===0,await ev('errs'));bye()})().catch(e=>bye('BAD  '+e.stack));
