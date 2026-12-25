// A TV page left open by an older version must find its way into the new one. node tests/old_page.js OLDAPP NEWAPP
const os=require('os'),fs=require('fs'),path=require('path'),{spawn}=require('child_process');
const [,,OLD,NEW]=process.argv,wait=ms=>new Promise(r=>setTimeout(r,ms)),kids=[];let bad=0;const ok=(n,c,x='')=>{console.log((c?'ok   ':'BAD  ')+n+(c?'':'  '+x));if(!c)bad++};
async function until(f,ms=20000){const t=Date.now();while(Date.now()-t<ms){const x=await f();if(x)return x;await wait(150)}return null}
function app(a,port,...m){const o={log:''},p=spawn(a,['--browser','--test-pattern','--port',''+port,'--seconds','50',...m]);kids.push(p);p.stderr.on('data',d=>o.log+=d);o.p=p;return o}
async function run(name,port,code){const flag=code?[]:['--no-code'],dir=fs.mkdtempSync(path.join(os.tmpdir(),'old-'));let a=app(OLD,port,...flag);
 const url=async a=>(await until(()=>(a.log.match(/CASTING.*:\d+(?:\/| code )?(\d{4})?/)||0)))[1]||'';const c0=await url(a);
 kids.push(spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+dir,'--remote-debugging-port='+(port+2),'--no-first-run','--mute-audio','about:blank'],{stdio:'ignore'}));
 const t=await until(async()=>{try{return(await(await fetch('http://127.0.0.1:'+(port+2)+'/json')).json()).find(x=>x.type==='page')}catch(e){}});const w=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>w.onopen=r);let id=0;const q={};w.onmessage=m=>{const d=JSON.parse(m.data);if(q[d.id])q[d.id](d)};
 const send=(method,params={})=>new Promise(r=>{q[++id]=r;w.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
 const plays="typeof state0!=='undefined'&&state0==='ok'",go=u=>send('Page.navigate',{url:'http://127.0.0.1:'+port+u});await go('/'+c0);ok(name+': old page plays',!!await until(()=>ev(plays)));
 a.p.kill();await until(()=>ev('off===true'));a=app(NEW,port,...(code?[]:['--answer','late']),...flag);const c1=await url(a);
 ok(name+': it reaches the connect page by itself',!!await until(()=>ev("/Connect this TV/.test(document.body.textContent)")),await ev('location.href+document.body.innerText.slice(0,200)'));
 fs.writeFileSync(path.join(os.tmpdir(),'connect-'+port+'.png'),Buffer.from((await send('Page.captureScreenshot')).result.data,'base64'));
 if(code){const type=async c=>{await ev("document.getElementById('c').value='"+c+"';document.querySelector('#f button').click()");await wait(500)};await type(c1==='1111'?'2222':'1111');ok(name+': a wrong code says so',await ev("/not the code/.test(document.body.textContent)"));await type(c1)}
 ok(name+(code?': plays after typing the code, no click':': plays after Allow, no code'),!!await until(()=>ev("location.pathname==='/'&&"+plays)));
 await ev("window.same=1;off=true;macOpen(location.host)");ok(name+': pressing the Mac at the same address opens it',!!await until(()=>ev("!window.same&&"+plays)));
 const mouse=(x,y)=>send('Input.dispatchMouseEvent',{type:'mouseMoved',x,y}),key=async(k,c)=>{await send('Input.dispatchKeyEvent',{type:'rawKeyDown',key:k,windowsVirtualKeyCode:c});await send('Input.dispatchKeyEvent',{type:'keyUp',key:k,windowsVirtualKeyCode:c})};
 await ev("LOOK.ctl=1;hide();movedAt=0;cursor()");ok(name+': pointer rests hidden',await ev("document.body.style.cursor")==='none');await mouse(200,200);await wait(100);await mouse(200,260);await wait(100);
 ok(name+': pointer shows when moved, also for an arrow remote',await ev("document.body.style.cursor")==='');await ev("hide()");await ev("setFull=function(){};isFull=function(){return true};cursor()");ok(name+': but not in full screen',await ev("document.body.style.cursor")==='none');
 const hist=(await send('Page.getNavigationHistory')).result.entries.map(e=>e.url);ok(name+': Back never leads to the approval step',!hist.some(u=>/pair|\/\d{4}$/.test(u.replace('/'+c0,'/'))),hist.join(' '));
 await key('Backspace',8);await wait(200);ok(name+': Back offers Exit',await ev("shown()&&sel===4&&/Exit/.test(bt[4].textContent)"));fs.writeFileSync(path.join(os.tmpdir(),'exit-menu-'+port+'.png'),Buffer.from((await send('Page.captureScreenshot')).result.data,'base64'));
 await key('Enter',13);await wait(600);ok(name+': Exit leaves a plain page with a pointer',await ev("/You have left/.test(document.body.textContent)&&getComputedStyle(document.body).cursor!=='none'"));
 fs.writeFileSync(path.join(os.tmpdir(),'exit-page-'+port+'.png'),Buffer.from((await send('Page.captureScreenshot')).result.data,'base64'));
 await wait(4000);ok(name+': and it stays that way',await ev("/You have left/.test(document.body.textContent)"));await ev("document.querySelector('button').click()");ok(name+': Watch again works',!!await until(()=>ev(plays)));
 await ev("off=true;choosing=false;found=[];msel=0;el('o').style.display='block';macList()");ok(name+': Exit is there too when no Mac casts',await ev("/Exit/.test(el('ol').textContent)"));await ev("macGo()");ok(name+': and works',await ev("/You have left/.test(document.body.textContent)"))}
setTimeout(()=>{console.log('BAD  timed out');kids.forEach(k=>k.kill());process.exit(1)},58000);
Promise.all([run('no code',18410,false),run('code',18420,true)]).catch(e=>ok('ran',false,e.stack)).then(()=>{kids.forEach(k=>k.kill());setTimeout(()=>process.exit(bad?1:0),300)});
