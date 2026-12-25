// Connects a new TV the way a person does: number and Allow, or the typed code, with the keys of a remote. node tests/pairing.js APP [picture folder]   (test pattern only; needs Chrome)
const os=require('os'),fs=require('fs'),path=require('path'),{spawn}=require('child_process');
const APP=process.argv[2],OUT=process.argv[3],wait=ms=>new Promise(r=>setTimeout(r,ms)),kids=[];let bad=0;
const ok=(n,c,x='')=>{console.log((c?'ok   ':'BAD  ')+n+(c?'':'  '+x));if(!c)bad++};
async function until(f,ms=9000){const t=Date.now();while(Date.now()-t<ms){let x;try{x=await f()}catch(e){}if(x)return x;await wait(100)}return null}
async function tv(port,w,h,...more){const a={log:''},p=spawn(APP,['--browser','--test-pattern','--port',''+port,'--seconds','30',...more]);kids.push(p);p.stderr.on('data',d=>a.log+=d);
 a.code=await until(()=>(a.log.match(/code (\d{4})/)||[])[1]);
 const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+fs.mkdtempSync(path.join(os.tmpdir(),'pair-')),'--remote-debugging-port='+(port+2),'--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'});kids.push(c);
 const t=await until(async()=>(await(await fetch('http://127.0.0.1:'+(port+2)+'/json')).json()).find(x=>x.type==='page'));const s=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>s.onopen=r);let id=0;const q={};s.onmessage=m=>{const d=JSON.parse(m.data);if(q[d.id])q[d.id](d)};
 a.send=(method,params={})=>new Promise(r=>{q[++id]=r;s.send(JSON.stringify({id,method,params}))});a.ev=async x=>(await a.send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
 a.key=async(k,code,text)=>{await a.send('Input.dispatchKeyEvent',{type:'keyDown',key:k,code:k,windowsVirtualKeyCode:code,text});await a.send('Input.dispatchKeyEvent',{type:'keyUp',key:k,code:k,windowsVirtualKeyCode:code})};
 a.pic=async n=>{if(OUT)fs.writeFileSync(path.join(OUT,n+'.png'),Buffer.from((await a.send('Page.captureScreenshot',{})).result.data,'base64'))};
 a.plays=()=>until(()=>a.ev("location.pathname==='/'&&typeof state0!=='undefined'&&state0==='ok'"));
 a.number=()=>a.ev("document.getElementById('n').textContent");
 a.fits=()=>a.ev("document.documentElement.scrollHeight<=innerHeight&&document.documentElement.scrollWidth<=innerWidth");
 await a.send('Page.enable');await a.send('Emulation.setDeviceMetricsOverride',{width:w,height:h,deviceScaleFactor:1,mobile:false});await a.send('Page.navigate',{url:'http://127.0.0.1:'+port+'/'});await until(()=>a.ev("!!document.getElementById('n')"));return a}
const seen=a=>(a.log.match(/NUMBER (\d+)/)||[])[1];
async function allow(){const a=await tv(18410,1920,1080,'--answer','late');const n=await a.number();ok('the plain address shows a number, the same as the Mac',!!n&&n===seen(a),n+' '+seen(a));
 ok('no code field in the way',await a.ev("document.getElementById('f').offsetHeight===0"));ok('it fits the screen',await a.fits());ok('the button is ready for OK on the remote',await a.ev("document.activeElement.id==='u'"));await a.pic('tv-number');ok('after Allow it plays by itself',!!await a.plays())}
async function typed(){const a=await tv(18420,960,540);await a.key('Enter',13,'\r');ok('OK on the remote opens the code field',!!await until(()=>a.ev("document.activeElement.id==='c'&&document.getElementById('f').offsetHeight>0")));
 ok('the number stays in sight, and it fits',await a.number()===seen(a)&&await a.fits());await a.pic('tv-code');const type=async c=>{for(const d of c)await a.key(d,d.charCodeAt(0),d)};
 await type(String((+a.code+1)%10000).padStart(4,'0'));ok('a wrong code says so',!!await until(()=>a.ev("/not the code/.test(document.getElementById('p').textContent)")));await type(a.code);ok('the right code plays, without a click',!!await a.plays())}
async function off(){const a=await tv(18430,800,1280,'--no-code');ok('with the code off there is only the number',await a.number()===seen(a)&&await a.ev("!document.getElementById('u')&&!document.getElementById('f')"));ok('it fits a tall screen',await a.fits());await a.pic('tv-tall')}
setTimeout(()=>{console.log('BAD  timed out');kids.forEach(k=>k.kill());process.exit(1)},50000);
Promise.all([allow(),typed(),off()]).catch(e=>ok('ran to the end',false,e.stack)).then(()=>{kids.forEach(k=>k.kill());console.log(bad?bad+' BAD':'all pairing checks ok');setTimeout(()=>process.exit(bad?1:0),300)});
