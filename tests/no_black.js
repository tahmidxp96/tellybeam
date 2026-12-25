// node tests/no_black.js path/to/TellyBeam     Two viewers, one better than the other, switch between quick and smooth: no frame may be empty. Needs Google Chrome.
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),A=process.argv[2],P=+(process.argv[3]||18360),slp=ms=>new Promise(r=>setTimeout(r,ms));
const lan=[].concat(...Object.values(os.networkInterfaces())).find(x=>x.family==='IPv4'&&!x.internal).address;
let bad=0,log='';const ok=(n,x,y)=>{console.log(x?'ok  ':'BAD ',n,y===undefined?'':y);if(!x)bad++};
const a=spawn(A,['--browser','--test-pattern','--mouse-demo','--no-code','--answer','yes','--port',''+P,'--seconds','70']);a.stderr.on('data',d=>log+=d);
const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+fs.mkdtempSync(path.join(os.tmpdir(),'tb-')),'--remote-debugging-port='+(P+1),'--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'});
process.on('exit',()=>{try{a.kill();c.kill()}catch(e){}});
const bye=x=>{a.kill();c.kill();if(x)console.log(x);setTimeout(()=>process.exit(bad||x?1:0),300)};setTimeout(()=>bye('BAD  timed out'),68000);
async function page(url,wide){const t=await(await fetch('http://127.0.0.1:'+(P+1)+'/json/new?about:blank',{method:'PUT'})).json(),ws=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w={};ws.onmessage=m=>{const d=JSON.parse(m.data);if(w[d.id])w[d.id](d)};
 const send=(method,params={})=>new Promise(r=>{w[++id]=r;ws.send(JSON.stringify({id,method,params}))});await send('Page.enable');await send('Emulation.setFocusEmulationEnabled',{enabled:true});await send('Emulation.setDeviceMetricsOverride',{width:wide,height:wide*9/16,screenWidth:wide,screenHeight:wide*9/16,deviceScaleFactor:1,mobile:false});await send('Page.navigate',{url});
 return async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value}
(async()=>{for(let i=0;i<60;i++){await slp(200);try{await fetch('http://127.0.0.1:'+(P+1)+'/json');break}catch(e){}}await slp(500);
const tv=await page('http://127.0.0.1:'+P+'/pair',960),mac=await page('http://'+lan+':'+P+'/pair',1920);
for(let i=0;i<60&&!(await tv("typeof state0!=='undefined'&&state0==='ok'")&&await mac("typeof state0!=='undefined'&&state0==='ok'"));i++)await slp(200);
ok('both viewers play',await tv("state0==='ok'")&&await mac("state0==='ok'"));
await tv("window.E={empty:0,all:0,runs:[],last:0};(function f(){E.all++;var ice0=typeof ice!=='undefined'&&ice&&ice.style.display!=='none';if(cv.style.visibility!=='visible'&&!ice0&&(v.readyState<2||v.style.display==='none')){E.empty++;if(Date.now()-E.last>200)E.runs.push(mode+(simple?' quick':' smooth'));E.last=Date.now()}requestAnimationFrame(f)})()");
await slp(26000);const sw=(log.match(/127\.0\.0\.1: auto: smooth/g)||[]).length,sizes=(log.match(/Quality now (\d+p)/g)||[]);ok('Auto switched to smooth',sw>0,sw+' times');
const first=log.search(/127\.0\.0\.1: auto: smooth/);ok('the size was settled before the first switch',!/Quality now/.test(log.slice(first)),sizes.join(', '));let e=await tv('JSON.stringify(E)');ok('no empty frame in Auto',JSON.parse(e).empty===0,e);
// A new size in the middle of a film, in Auto and with smooth video alone.
await tv("note('catching up from 9s')");await slp(1000);await tv("E.empty=0;E.runs=[];if(auto)smooth()");await slp(300);await tv('E.empty=0;E.runs=[]');for(let i=0;i<50&&!await tv("v.readyState>2&&!v.paused&&v.currentTime>1");i++)await slp(200);
await tv('E.empty=0;E.runs=[];restart()');await slp(3500);e=await tv('JSON.stringify(E)');ok('no empty frame when smooth video starts again',JSON.parse(e).empty===0,e);
let q=0;while(q<40&&!await tv("!v.paused&&v.currentTime>0.5&&(!ice||ice.style.display==='none')")){q++;await slp(100)}ok('and it plays on',q<40,(3.5+q/10).toFixed(1)+' s');
await tv("E.empty=0;E.runs=[];autoStart()");await slp(9000);await tv("window.go=turn;turn=function(){};go(false)");for(let i=0;i<60&&await tv("top0")!=='v';i++)await slp(200);await tv('E.empty=0;E.runs=[];restart()');await slp(4000);e=await tv('JSON.stringify(E)');ok('no empty frame when Auto starts the video again',JSON.parse(e).empty===0,e);
ok('no page errors',await tv('errs')===0);if(process.argv[4])console.log(log.split('\n').filter(l=>/127.0.0.1: (way|playing|problem|catching|auto|video)|Quality|Auto:/.test(l)).join('\n'));bye()})().catch(e=>bye('BAD  '+e.stack));
