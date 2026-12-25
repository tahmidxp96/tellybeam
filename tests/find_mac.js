// node tests/find_mac.js path/to/TellyBeam     The Mac casts again on another port: the TV's open page has to find it, and the Mac still asks. Needs Google Chrome.
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),A=process.argv[2],P=18300,Q=8181,slp=ms=>new Promise(r=>setTimeout(r,ms)),kids=[];
let bad=0;const ok=(n,x,y)=>{console.log(x?'ok  ':'BAD ',n,y===undefined?'':y);if(!x)bad++};
const app=(port,...m)=>{const o={log:''};o.p=spawn(A,['--browser','--test-pattern','--port',''+port,'--seconds','55',...m]);kids.push(o.p);o.p.stderr.on('data',d=>o.log+=d);return o};
process.on('exit',()=>{try{kids.forEach(k=>k.kill())}catch(e){}});
const bye=x=>{kids.forEach(k=>k.kill());if(x)console.log(x);setTimeout(()=>process.exit(bad||x?1:0),300)};setTimeout(()=>bye('BAD  timed out'),56000);
(async()=>{const a=app(P,'--no-code','--answer','yes'),b=app(Q);
kids.push(spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+fs.mkdtempSync(path.join(os.tmpdir(),'tb-')),'--remote-debugging-port='+(P+1),'--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'}));
let t;for(let i=0;i<60&&!t;i++){await slp(200);try{t=(await(await fetch('http://127.0.0.1:'+(P+1)+'/json')).json()).find(x=>x.type==='page')}catch(e){}}
const ws=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w={};ws.onmessage=m=>{const d=JSON.parse(m.data);if(w[d.id])w[d.id](d)};
const send=(method,params={})=>new Promise(r=>{w[++id]=r;ws.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
const till=async(x,s)=>{const T=Date.now();while(Date.now()-T<s*1000){if(await ev(x))return ((Date.now()-T)/1000).toFixed(1)+' s';await slp(100)}return false};
await send('Page.enable');await send('Page.navigate',{url:'http://127.0.0.1:'+P+'/pair'});let r=await till("typeof state0!=='undefined'&&state0==='ok'",15);ok('the page plays',r,r);
ok('it knows every port',await ev("[8080,8090,8888,8000,8181,9090].every(function(p){return PORTS.indexOf(p)>=0})"),await ev('PORTS.join()'));
// Stay on this computer, and leave a TellyBeam alone that the person may be using on the first ports.
await ev("PORTS=[8000,8181,9090];USUAL=['127.0.0'];ownNets=function(cb){cb([])};macChoose()");
r=await till("found.length>1",20);ok('both copies are listed, each with its address',r,await ev("macRows().map(function(m){return m.sub}).join(' | ')"));await ev('macClose()');
a.p.kill();r=await till("location.port==='"+Q+"'",30);ok('the Mac stops, the page goes to the other port by itself',r,r);
r=await till("/Connect this TV/.test(document.body.textContent)&&!!document.getElementById('c')",5);ok('and the code is asked for',r);
ok('no device is let in before that',!/connected from|: allowed/.test(b.log));bye()})().catch(e=>bye('BAD  '+e.stack));
