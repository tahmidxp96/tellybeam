// Casts the test pattern through a pretend slow network into a throwaway headless Chrome, and measures the sound that is really played.
// node tests/slow_net.js APP quick|auto|smooth SPEED [SECONDS] [PORT]   SPEED: good | slow (3 Mbps, 40 ms) | verylow (1.8 Mbps, 60 ms) | stalls (12 Mbps, nothing for 1.3 s every 7 s) | better (3, then 80 Mbps after 25 s) | worse. WAY=2 in the environment plays like an older TV.
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),net=require('net');
const [APP,MODE,SPEED,SECS='40',PORT='18210']=process.argv.slice(2),P=+PORT,T=+SECS;
const N={good:{mbps:80,lag:3},slow:{mbps:3,lag:40},verylow:{mbps:1.8,lag:60},stalls:{mbps:12,lag:15,every:7,out:1.3},better:{mbps:3,lag:10,then:80,at:25},worse:{mbps:80,lag:3,then:3,at:25}}[SPEED];
const dir=fs.mkdtempSync(path.join(os.tmpdir(),'slownet-')),wait=ms=>new Promise(r=>setTimeout(r,ms)),log=dir+'/app.log';
// All connections share one line, turn by turn, with a small queue like a router's.
const lines=[];let room=0,last=Date.now(),t0=Date.now(),sent=0,turn=0;
const proxy=net.createServer(a=>{const b=net.connect(P,'127.0.0.1'),l={q:[],n:0,a,b};lines.push(l);a.setNoDelay(true);b.setNoDelay(true);
 a.on('data',d=>setTimeout(()=>b.destroyed||b.write(d),N.lag));
 b.on('data',d=>{l.q.push(d);l.n+=d.length;if(l.n>48000)b.pause()});
 const end=()=>{const i=lines.indexOf(l);if(i>=0)lines.splice(i,1);a.destroy();b.destroy()};
 a.on('close',end).on('error',end);b.on('error',end).on('close',()=>{l.closed=true;if(!l.n)end()})}).listen(P+1,'127.0.0.1');
setInterval(()=>{const now=Date.now(),s=(now-t0)/1000;if(N.then&&s>N.at){N.mbps=N.then;N.then=0}room=Math.min(N.mbps*125*30,room+N.mbps*125*(now-last));last=now;
 if(N.every&&s>6&&s%N.every<N.out){room=0;return}
 let idle=0;while(room>0&&lines.length&&idle<lines.length){const l=lines[turn++%lines.length];if(!l.n){idle++;continue}idle=0;
  let d=l.q[0];if(d.length>1400){l.q[0]=d.subarray(1400);d=d.subarray(0,1400)}else l.q.shift();l.n-=d.length;room-=d.length;sent+=d.length;
  setTimeout(()=>{if(!l.a.destroyed)l.a.write(d)},N.lag);if(l.n<24000&&l.b.isPaused())l.b.resume()}},4);
const out=fs.openSync(log,'w'),app=spawn(APP,['--browser','--no-code','--answer','yes','--test-pattern','--port',''+P,'--seconds',''+(T+15),...(MODE==='auto'?['--mouse-demo']:[]),...(process.env.EXTRA||'').split(' ').filter(Boolean)],{stdio:['ignore',out,out]});
const chrome=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+dir+'/p','--remote-debugging-port='+(P+2),'--no-first-run','--mute-audio','--autoplay-policy=no-user-gesture-required','about:blank'],{stdio:'ignore'});
const bye=(x,c=0)=>{app.kill();chrome.kill();if(x)console.log(x);setTimeout(()=>{try{fs.rmSync(dir,{recursive:true,force:true})}catch(e){}process.exit(c)},500)};
setTimeout(()=>bye('timed out',1),(T+18)*1000);
const HOOK=`window.H={at:0,play:0,gap:0,gaps:0};(function(){var A=AudioBufferSourceNode.prototype,s=A.start;A.start=function(t){var d=this.buffer.duration;
if(H.at&&t-H.at>0.003){H.gap+=t-H.at;H.gaps++}H.at=t+d;H.play+=d;return s.apply(this,arguments)}})();`;
(async()=>{let t;for(let i=0;i<50;i++){await wait(200);try{t=(await(await fetch('http://127.0.0.1:'+(P+2)+'/json')).json()).find(x=>x.type==='page');if(t)break}catch(e){}}
 const ws=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w={};ws.onmessage=m=>{const d=JSON.parse(m.data);if(w[d.id])w[d.id](d)};
 const send=(method,params={})=>new Promise(r=>{w[++id]=r;ws.send(JSON.stringify({id,method,params}))});
 const ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result.result.value;
 await send('Page.enable');await send('Emulation.setDeviceMetricsOverride',{width:1920,height:1080,screenWidth:1920,screenHeight:1080,deviceScaleFactor:1,mobile:false});await send('Emulation.setFocusEmulationEnabled',{enabled:true});await send('Page.addScriptToEvaluateOnNewDocument',{source:HOOK});
 t0=last=Date.now();sent=0;await send('Page.navigate',{url:'http://127.0.0.1:'+(P+1)+'/pair/ask'});for(let i=0;i<60&&await ev("location.pathname+(typeof base)")!=='/string';i++)await wait(150);
 if(process.env.WAY)await ev("localStorage.setItem('way4','"+process.env.WAY+"');localStorage.setItem('way4At',Date.now());way="+process.env.WAY);
 for(let i=0;i<50&&!await ev("typeof state0!=='undefined'&&state0==='ok'&&!!top0");i++)await wait(200);if(MODE==='smooth')await ev("setMode('smooth')");
 await ev("window.S={sizes:[],empty:0,still:0,at:0};(function f(){var h=v.videoHeight,t=performance.now()/1000;if(top0==='v'){if(!S.sizes.length||S.sizes[S.sizes.length-1][1]!==h)S.sizes.push([Math.round(t),h]);if(v.currentTime===S.c){if(S.at&&t-S.at>0.25){S.still+=t-S.last}}else S.at=t;S.c=v.currentTime;if(cv.style.visibility!=='visible'&&v.readyState<2&&!(typeof ice!=='undefined'&&ice&&ice.style.display!=='none'))S.empty++}S.last=t;requestAnimationFrame(f)})()");
 t0=last=Date.now();if(MODE==='quick')await send('Page.navigate',{url:'http://127.0.0.1:'+(P+1)+'/?simple'});await wait(5000);
 await ev('H.gap=H.gaps=H.play=0');const s1=sent,t1=Date.now();await wait((T-5)*1000);
 const r=JSON.parse(await ev('JSON.stringify({play:H.play,gap:H.gap,gaps:H.gaps,lag:soundLag,snd:W0.snd,n:W0.n,top:top0,err:errs,S:S})')),L=fs.readFileSync(log,'utf8');
 const c=x=>(L.match(x)||[]).length;
 console.log([MODE.padEnd(5),SPEED.padEnd(7),'silent '+r.gap.toFixed(2)+' s in '+r.gaps+' gaps','jumps '+c(/sound jumped/g),'played '+r.play.toFixed(1)+'/'+(T-5)+' s','line '+((sent-s1)*8/1e6/((Date.now()-t1)/1000)).toFixed(1)+' Mbps','pictures/pieces '+r.n,'video waits '+Math.max(0,...[...L.matchAll(/ waits (\d+)/g)].map(m=>+m[1])),'restarts '+c(/problem way|catching up|sound restart/g),'page errors '+r.err,'sizes '+r.S.sizes.map(x=>x[1]+' at '+x[0]+' s').join(', '),'starts '+c(/playing way/g),'changed without restart '+c(/without a restart/g),'empty frames '+r.S.empty,'picture still '+r.S.still.toFixed(1)+' s','last '+(L.match(/Quality now .*/g)||['first step']).pop()].join(' | '));
 if(process.env.KEEP)fs.copyFileSync(log,process.env.KEEP);bye()})().catch(e=>bye('ERR '+e,1));
