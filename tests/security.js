// Tries to get in without permission. node tests/security.js APP   (test pattern only; needs Chrome for the last part)
const http=require('http'),net=require('net'),os=require('os'),fs=require('fs'),path=require('path'),{spawn}=require('child_process');
const APP=process.argv[2],wait=ms=>new Promise(r=>setTimeout(r,ms)),kids=[];let bad=0;
const ok=(n,c,x='')=>{console.log((c?'ok   ':'BAD  ')+n+(c?'':'  '+x));if(!c)bad++};
const lan=Object.values(os.networkInterfaces()).flat().find(i=>i.family==='IPv4'&&!i.internal)?.address;
function app(port,...more){const a={log:''},p=spawn(APP,['--browser','--test-pattern','--port',''+port,'--seconds','50',...more]);kids.push(p);p.stderr.on('data',d=>a.log+=d);a.p=p;return a}
async function until(f,ms=8000){const t=Date.now();while(Date.now()-t<ms){const x=await f();if(x)return x;await wait(100)}return null}
const get=(port,p,o={})=>new Promise(r=>{const q=http.get({host:o.host||'127.0.0.1',port,path:p,headers:o.headers||{},agent:false,timeout:4000},s=>{const b=[];s.on('data',d=>b.push(d));s.on('end',()=>r({code:s.statusCode,h:s.headers,b:Buffer.concat(b).toString('latin1')}))});q.on('timeout',()=>q.destroy());q.on('error',()=>r({code:0,h:{},b:''}))});
const ws=(port,h={})=>new Promise(r=>{const c=net.connect(port,'127.0.0.1',()=>c.write('GET /ws HTTP/1.1\r\n'+Object.entries({Host:'127.0.0.1:'+port,Origin:'http://127.0.0.1:'+port,Upgrade:'websocket',Connection:'Upgrade','Sec-WebSocket-Key':'dGhlIHNhbXBsZSBub25jZQ==',...h}).map(x=>x.join(': ')).join('\r\n')+'\r\n\r\n'));let b='';const s={c,open:true,get b(){return b}};c.on('data',d=>{b+=d.toString('latin1');r(s)});c.on('close',()=>{s.open=false;r(s)});c.on('error',()=>{})});
const key=r=>(String(r.h['set-cookie']||'').match(/tb=([0-9a-f]+)/)||[])[1],ck=k=>({headers:{Cookie:'tb='+k}});
const priv=['/hi','/seg?0','/frame?1','/pcm?0','/aac?0','/note?x','/seat?on=1'];
async function strangers(){const a=app(18310),url=await until(()=>(a.log.match(/CASTING.*:18310 code (\d{4})/)||[])[1]);ok('code is on by default',!!url,a.log);const C=url;
 let r=[];for(const p of priv)r.push(await get(18310,p),await get(18310,'/'+C+p),await get(18310,p,ck('ab'.repeat(32))));ok('no picture, sound or controls without a key, also with the right code',r.every(x=>x.code===403||x.code===404&&!x.b),r.map(x=>x.code).join());
 ok('socket refused without a key',(await ws(18310)).b.startsWith('HTTP/1.1 403'));
 r=await get(18310,'/');ok('page holds no code and no Mac name',r.code===200&&!r.b.includes(C)&&!r.b.includes(os.hostname().split('.')[0]));
 r=await get(18310,'/'+C,{headers:{Host:'evil.example:18310'}});ok('a foreign host name is refused',r.code===403);
 r=await get(18310,'/'+C,{headers:{Referer:'http://evil.example/','Sec-Fetch-Site':'cross-site','Sec-Fetch-Mode':'no-cors'}});ok('another web site cannot make the Mac ask',r.code===403&&!/ASK/.test(a.log));
 r=await get(18310,'/pair',{headers:{'User-Agent':'Mozilla/5.0 (Linux; Android 9; BRAVIA 4K GB Build/PTT1; wv) <script>'}});const k=key(r);
 ok('opening the plain address asks the Mac and offers the code',!!k&&a.log.includes('ASK Sony BRAVIA 4K GB\n')&&/id="f"/.test(r.b)&&!r.b.includes(C),a.log.slice(-200));
 const num=x=>(x.b.match(/id="n">(\d\d)</)||[])[1],n1=num(r),asked=()=>[...a.log.matchAll(/NUMBER (\d+) (\S+)/g)].map(x=>x[1]);
 ok('the TV and the Mac show the same number',!!n1&&asked().pop()===n1,n1+' '+asked());
 ok('it stays the same when the page loads again',num(await get(18310,'/pair',ck(k)))===n1);
 ok('the number opens nothing, also typed as a code',JSON.parse((await get(18310,'/pair/code/00'+n1,ck(k))).b).s!=='yes'&&(await get(18310,'/hi',ck(k))).code===404);
 ok('the key does nothing before the answer',(await get(18310,'/hi',ck(k))).code===404&&JSON.parse((await get(18310,'/pair/state',ck(k))).b).s==='wait');
 ok('cookie is closed to scripts and other sites',/HttpOnly/.test(r.h['set-cookie'])&&/SameSite=Lax/.test(r.h['set-cookie']));
 const code=async(c,o)=>JSON.parse((await get(18310,'/pair/code/'+c,o)).b).s;
 ok('a wrong code does nothing',await code(String((+C+1)%10000).padStart(4,'0'),ck(k))==='wrong'&&(await get(18310,'/hi',ck(k))).code===404);
 ok('the right code is enough, without a click',await code(C,ck(k))==='yes'&&(await get(18310,'/hi',ck(k))).code===200&&/allowed with the code/.test(a.log));
 ok('a code without a cookie gives nothing',await code(C)==='cookie');
 const xr=await get(18310,'/pair',{host:lan}),x=key(xr);ok('another device gets a number of its own',!!num(xr)&&num(xr)!==n1);const o={...ck(x),host:lan};let all=[];for(let i=1;i<8;i++)all.push(await code(String((+C+i)%10000).padStart(4,'0'),o));all.push(await code(C,o));
 ok('guessing stops after 5 codes, then also the right one is refused',all.join()==='wrong,wrong,wrong,wrong,wrong,closed,closed,closed'&&(await get(18310,'/'+C,o)).code===200&&(await get(18310,'/hi',o)).code===404,all.join());
 const idle=net.connect(18310,'127.0.0.1');let gone=false;idle.on('close',()=>gone=true);idle.on('error',()=>{});const many=Array.from({length:30},()=>{const c=net.connect(18310,'127.0.0.1');c.alive=true;c.on('close',()=>c.alive=false);c.on('error',()=>{});return c});await wait(700);
 ok('a flood of connections is cut',many.filter(c=>c.alive).length<=16);many.forEach(c=>c.destroy());await wait(16000);ok('silent connections are closed',gone)}
async function allowed(){const a=app(18320,'--answer','yes','--forget','9');const C=await until(()=>(a.log.match(/CASTING.*:18320 code (\d{4})/)||[])[1]);const k=key(await get(18320,'/pair'));await wait(300);
 let r=await get(18320,'/hi',ck(k));ok('allowed device gets in, and is on the list',r.code===200&&!!await until(()=>/GUESTS .*=on/.test(a.log),3000),r.code);
 ok('it needs no code next time',(await get(18320,'/0000',ck(k))).h.location==='/');
 const s=await ws(18320,{Cookie:'tb='+k});ok('its socket opens',s.b.startsWith('HTTP/1.1 101'));ok('not for a page of another site',(await ws(18320,{Cookie:'tb='+k,Origin:'http://evil.example'})).b.startsWith('HTTP/1.1 403'));
 if(lan)ok('a copied key fails from another address',(await get(18320,'/hi',{...ck(k),host:lan})).code===403&&/also used from/.test(a.log));
 const t=setInterval(()=>get(18320,'/hi',ck(k)),1500);await until(()=>!s.open,12000);clearInterval(t);ok('Remove closes its open socket at once',!s.open);ok('and its key is worthless',(await get(18320,'/hi',ck(k))).code===404)}
async function refused(){const a=app(18330,'--answer','no','--no-code');await until(()=>/CASTING/.test(a.log));let r=await get(18330,'/pair');const k=key(r);ok('with the code off, only Allow is offered',/click Allow/.test(r.b)&&!/id="[fu]"/.test(r.b));await wait(300);ok('Don\'t Allow keeps it out',JSON.parse((await get(18330,'/pair/state',ck(k))).b).s==='no'&&(await get(18330,'/hi',ck(k))).code===404);
 const n=(a.log.match(/ASK/g)||[]).length;await get(18330,'/pair/ask');await wait(200);ok('and it cannot keep asking',(a.log.match(/ASK/g)||[]).length===n)}
async function browser(){const a=app(18340,'--answer','once','--cut','12'),dir=fs.mkdtempSync(path.join(os.tmpdir(),'sec-'));const C=await until(()=>(a.log.match(/CASTING.*:18340 code (\d{4})/)||[])[1]);
 const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+dir,'--remote-debugging-port=18342','--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'});kids.push(c);
 const t=await until(async()=>{try{return(await(await fetch('http://127.0.0.1:18342/json')).json()).find(x=>x.type==='page')}catch(e){}});const w=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>w.onopen=r);let id=0;const q={};w.onmessage=m=>{const d=JSON.parse(m.data);if(q[d.id])q[d.id](d)};
 const send=(method,params={})=>new Promise(r=>{q[++id]=r;w.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
 await send('Page.enable');await send('Page.navigate',{url:'http://127.0.0.1:18340/'});ok('after Allow it plays by itself',!!await until(()=>ev("location.pathname==='/'&&typeof state0!=='undefined'&&state0==='ok'")));
 ok('Disconnect takes the picture away and says so',!!await until(()=>ev("location.pathname==='/pair'&&/Disconnected/.test(document.body.textContent)"),20000));ok('allowed once is marked as such',/=on once/.test(a.log));
 await ev("document.querySelector('button').click()");ok('and it may ask again',!!await until(()=>ev("location.pathname==='/'&&typeof state0!=='undefined'&&state0==='ok'")))}
setTimeout(()=>{console.log('BAD  timed out');kids.forEach(k=>k.kill());process.exit(1)},55000);
Promise.all([strangers(),allowed(),refused(),browser()]).catch(e=>ok('ran to the end',false,e.stack)).then(()=>{kids.forEach(k=>k.kill());console.log(bad?bad+' BAD':'all security checks ok');setTimeout(()=>process.exit(bad?1:0),300)});
