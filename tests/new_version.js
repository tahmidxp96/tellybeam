// node tests/new_version.js path/to/TellyBeam     The TV says once that a new version is out. Needs Google Chrome.
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),A=process.argv[2],P=+(process.argv[3]||18380),slp=ms=>new Promise(r=>setTimeout(r,ms));
const lan=[].concat(...Object.values(os.networkInterfaces())).find(x=>x.family==='IPv4'&&!x.internal).address;
let bad=0,log='';const ok=(n,x,y)=>{console.log(x?'ok  ':'BAD ',n,y===undefined?'':y);if(!x)bad++};
const a=spawn(A,['--browser','--test-pattern','--mouse-demo','--no-code','--answer','yes','--port',''+P,'--seconds','45','--new','9.9']);a.stderr.on('data',d=>log+=d);
const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+fs.mkdtempSync(path.join(os.tmpdir(),'tb-')),'--remote-debugging-port='+(P+1),'--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'});
process.on('exit',()=>{try{a.kill();c.kill()}catch(e){}});
const bye=x=>{a.kill();c.kill();if(x)console.log(x);setTimeout(()=>process.exit(bad||x?1:0),300)};setTimeout(()=>bye('BAD  timed out'),43000);
async function page(url,wide){const t=await(await fetch('http://127.0.0.1:'+(P+1)+'/json/new?about:blank',{method:'PUT'})).json(),ws=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w={};ws.onmessage=m=>{const d=JSON.parse(m.data);if(w[d.id])w[d.id](d)};
 const send=(method,params={})=>new Promise(r=>{w[++id]=r;ws.send(JSON.stringify({id,method,params}))});await send('Page.enable');await send('Emulation.setFocusEmulationEnabled',{enabled:true});await send('Emulation.setDeviceMetricsOverride',{width:wide,height:wide*9/16,screenWidth:wide,screenHeight:wide*9/16,deviceScaleFactor:1,mobile:false});await send('Page.navigate',{url});
 return Object.assign(async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value,{shot:async()=>(await send('Page.captureScreenshot',{format:'png'})).result.data})}
(async()=>{for(let i=0;i<60;i++){await slp(200);try{await fetch('http://127.0.0.1:'+(P+1)+'/json');break}catch(e){}}await slp(500);
const tv=await page('http://127.0.0.1:'+P+'/pair',1920);
const live=async()=>{for(let i=0;i<60&&!await tv("typeof state0!=='undefined'&&state0==='ok'");i++)await slp(200)};await live();
const seen="t.style.display!=='none'&&/9.9 is available/.test(s.textContent)";
await slp(4000);ok('not before OK is pressed',!await tv(seen));
await tv('armed=true;setSound(true)');let n=0;while(n<75&&!await tv(seen)){n++;await slp(200)}
ok('the TV says it',n<75,(n/5)+' s, '+await tv("s.textContent+' | '+el('sp').textContent"));
if(process.argv[4])fs.writeFileSync(process.argv[4],Buffer.from(await tv.shot(),'base64'));
await tv('location.reload()');await slp(1500);await live();await tv('armed=true');let again=false;for(let i=0;i<60;i++){again=again||await tv(seen);await slp(200)}
ok('and only once',!again);ok('no page errors',await tv('errs')===0);bye()})().catch(e=>bye('BAD  '+e.stack));
