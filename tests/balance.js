// Pretend TVs with one weakness each. TellyBeam has to find the real reason and leave the rest alone. node tests/balance.js APP [PORT]   (needs Chrome)
const {spawn}=require('child_process'),fs=require('fs'),os=require('os'),path=require('path'),net=require('net');
const [APP,PORT='18910']=process.argv.slice(2),P=+PORT,wait=ms=>new Promise(r=>setTimeout(r,ms)),dir=fs.mkdtempSync(path.join(os.tmpdir(),'balance-')),kids=[];let bad=0;
const ok=(n,c,x='')=>{console.log((c?'ok   ':'BAD  ')+n+(c?'':'  '+x));if(!c)bad++};
// delay: ms each way. mbps: how much fits.
function line(from,to,{delay=2,mbps=300}){const lines=[];let room=0,last=Date.now(),turn=0;
 net.createServer(a=>{const b=net.connect(to,'127.0.0.1'),l={q:[],n:0,a,b,due:[0,0]};lines.push(l);a.setNoDelay(true);b.setNoDelay(true);
  const later=(s,d,k)=>{l.due[k]=Math.max(l.due[k],Date.now()+delay);setTimeout(()=>{if(!s.destroyed)s.write(d)},l.due[k]-Date.now())};l.later=later;
  a.on('data',d=>later(b,d,0));b.on('data',d=>{l.q.push(d);l.n+=d.length;if(l.n>300000)b.pause()});const end=()=>{const i=lines.indexOf(l);if(i>=0)lines.splice(i,1);a.destroy();b.destroy()};a.on('close',end).on('error',end);b.on('error',end).on('close',()=>{if(!l.n)end()})}).listen(from,'127.0.0.1');
 setInterval(()=>{const now=Date.now();room=Math.min(mbps*3750,room+mbps*125*(now-last));last=now;let idle=0;while(room>0&&lines.length&&idle<lines.length){const l=lines[turn++%lines.length];if(!l.n){idle++;continue}idle=0;
  let d=l.q[0];if(d.length>8000){l.q[0]=d.subarray(8000);d=d.subarray(0,8000)}else l.q.shift();l.n-=d.length;room-=d.length;l.later(l.a,d,1);if(l.n<100000&&l.b.isPaused())l.b.resume()}},3)}
async function tv(p,net,mode,pattern,secs,before='',query=''){const o={L:''};const app=spawn(APP,['--browser','--no-code','--answer','yes','--test-pattern',...pattern,'--port',''+p,'--seconds','55']);kids.push(app);app.stderr.on('data',d=>o.L+=d);line(p+1,p,net);await wait(300);
 const c=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--host-rules=MAP *:8080 ~NOTFOUND,MAP *:8090 ~NOTFOUND,MAP *:8888 ~NOTFOUND,MAP *:8000 ~NOTFOUND,MAP *:9090 ~NOTFOUND','--user-data-dir='+dir+'/'+p,'--remote-debugging-port='+(p+2),'--no-first-run','--mute-audio','--autoplay-policy=no-user-gesture-required','about:blank'],{stdio:'ignore'});kids.push(c);
 let t;for(let i=0;i<50&&!t;i++){await wait(150);try{t=(await(await fetch('http://127.0.0.1:'+(p+2)+'/json')).json()).find(x=>x.type==='page')}catch(e){}}
 const s=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>s.onopen=r);let id=0;const q={};s.onmessage=m=>{const d=JSON.parse(m.data);if(q[d.id])q[d.id](d)};const send=(method,params={})=>new Promise(r=>{q[++id]=r;s.send(JSON.stringify({id,method,params}))}),ev=async x=>(await send('Runtime.evaluate',{expression:x,returnByValue:true})).result?.result?.value;
 await send('Page.enable');if(before)await send('Page.addScriptToEvaluateOnNewDocument',{source:before});await send('Emulation.setDeviceMetricsOverride',{width:1920,height:1080,screenWidth:1920,screenHeight:1080,deviceScaleFactor:1,mobile:false});await send('Emulation.setFocusEmulationEnabled',{enabled:true});
 await send('Page.navigate',{url:'http://127.0.0.1:'+(p+1)+'/pair/ask'});for(let i=0;i<100&&!await ev("typeof state0!=='undefined'&&state0==='ok'&&!!top0");i++)await wait(150);
 if(query)await ev("history.replaceState(null,'',location.pathname+'"+query+"')");await ev("setMode('"+mode+"')");await wait(secs*1000);await ev('hi(function(){})');await wait(400);
 Object.assign(o,JSON.parse(await ev("JSON.stringify({h:v.videoHeight,e:errs,vg:vg.style.visibility,can:vgCan,cost:cost,s:sharpN,late:Math.round(((last||{}).late||0)*1000)})")));o.shot=async f=>fs.writeFileSync(f,Buffer.from((await send('Page.captureScreenshot',{format:'png'})).result.data,'base64'));
 o.trips=[...o.L.matchAll(/all changes (\d+) ms/g)].map(m=>+m[1]);o.close=()=>{app.kill();c.kill()};return o}
setTimeout(()=>{console.log('BAD  timed out');kids.forEach(k=>k.kill());process.exit(1)},75000);
const LOSS="(function(){var f=HTMLVideoElement.prototype.getVideoPlaybackQuality;HTMLVideoElement.prototype.getVideoPlaybackQuality=function(){var q=f.call(this);return{totalVideoFrames:q.totalVideoFrames,droppedVideoFrames:Math.round(q.totalVideoFrames*0.41)}}})()";
(async()=>{const note=(o,w)=>(o.L.match(new RegExp('Balance: .*'+w+'.*'))||[''])[0],last=o=>{const m=[...o.L.matchAll(/Quick mode: .*/g)];return m.length?m[m.length-1][0]:'(no large changes)'};
 const [far,loss,thin]=await Promise.all([tv(P+20,{delay:75},'quick',['--words'],26),tv(P+30,{},'smooth',[],40,LOSS),tv(P+40,{mbps:2.6},'smooth',['--busy'],36)]);
 console.log('     long way:    '+last(far)+'\n     '+note(far,'faster')+'\n     loses 41%:   '+note(loss,'any size'));
 const naps=async o=>o.L.match(/pictures ([\d.]+) per second/g);
 ok('it knows that this is waiting',+(last(far).match(/waiting (\d+)/)||[0,0])[1]>110,last(far));
 ok('a long way does not cost sharp pictures',/smaller pictures are not faster/.test(far.L)&&!/Pictures now (960|640)[^]*$/.test(far.L.split('smaller pictures')[1]||'Pictures now 640'),(far.L.match(/Pictures now.*/g)||[]).join());
 ok('a TV that loses pictures at any size keeps 1080p',loss.h===1080&&/any size/.test(loss.L),loss.h+' '+(loss.L.match(/Quality now.*/g)||[]).join());
 console.log('     thin line:   '+thin.h+'p, '+((thin.L.match(/sharpen: .*/g)||['no word about sharpening']).join('; ')));
 ok('a thin line gets less, sharpened by the TV',thin.h<=720&&/sharpen: on/.test(thin.L)&&thin.vg==='visible'&&thin.s>0,JSON.stringify([thin.h,thin.vg,thin.can,thin.cost,thin.s]));
 if(process.env.SHOT)await thin.shot(process.env.SHOT);ok('no page errors',![far,loss,thin].some(o=>o.e),'');if(process.env.KEEP)fs.writeFileSync(process.env.KEEP,[far,loss,thin].map(o=>o.L).join('\n=====\n'))
})().catch(e=>ok('ran to the end',false,e.stack)).then(()=>{kids.forEach(k=>k.kill());console.log(bad?bad+' BAD':'all balance checks ok');setTimeout(()=>{fs.rmSync(dir,{recursive:true,force:true});process.exit(bad?1:0)},400)});
