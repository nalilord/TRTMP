const {chromium} = require('playwright-core');
const fs = require('node:fs');
const {spawn} = require('node:child_process');
const crypto = require('node:crypto');
const assert = require('node:assert/strict');
const sleep = n => new Promise(resolve => setTimeout(resolve, n));

async function run() {
  const options=process.argv.slice(2);
  const cycles = Number(process.env.GATEWAY_CYCLES || 0);
  assert(Number.isInteger(cycles) && cycles>=0 && cycles<=1000);
  const rtsp = options[0] === '--rtsp';
  if (rtsp) options.shift();
  const bridge = options[0] === '--rtmp';
  if (bridge) options.shift();
  const audioBridge = bridge && options[0] === '--audio';
  if (audioBridge) options.shift();
  const counter = options[0] === '--counter';
  if (counter) options.shift();
  const [command,...args] = options;
  if (!command || !args.length) throw Error('Pass the gateway executable and absolute library path');
  const token = crypto.randomBytes(24).toString('hex');
  const dir = fs.mkdtempSync('Temp/browser-');
  const port = Number(process.env.GATEWAY_PORT || 18881);
  const base = 'http://127.0.0.1:' + port;
  const trickle = process.env.TRICKLE === '1';
  const rtmp = [port+1,port+2,port+3];
  const helpers = [];
  const rtspRoot='rtsp://127.0.0.1:'+rtmp[0]+'/live/';
  function ffmpeg(params) {
    const wsl = command.toLowerCase().endsWith('wsl.exe');
    const bin = process.env.FFMPEG || 'ffmpeg';
    const cmd = wsl ? command : bin;
    const prefix = wsl ? [...args.slice(0,-2),bin] : [];
    const proc = spawn(cmd,[...prefix,'-hide_banner','-loglevel',
      audioBridge && params.includes('-listen')?'info':'error','-nostdin',
      '-progress','pipe:1','-nostats',...params],{stdio:['ignore','pipe','pipe'],timeout:45000});
    const state = {proc,frames:0,log:''};
    proc.on('error',e=>state.log=e.message);
    proc.stdout.on('data',data=>{
      for (const match of String(data).matchAll(/frame=(\d+)/g))
        state.frames=Math.max(state.frames, Number(match[1]));
    });
    proc.stderr.on('data',b=>{
      const log=state.log+String(b);
      for (const match of log.matchAll(/Parsed_(a?showinfo)_.*?\bpts_time:\s*([\d.]+)/g)) {
        const key=match[1]==='showinfo'?'video':'audio';
        state[key]=Math.max(state[key]||0,Number(match[2]));
      }
      state.log=log.slice(-1024);
    });
    helpers.push(state);
    return state;
  }
  async function frames(state, target) {
    for(let i=0; i<120; ++i) {
      if (state.frames>=target) return;
      if (state.proc.exitCode!==null) break;
      await sleep(100);
    }
    throw Error('FFmpeg frames '+state.frames+' of '+target+' '+state.log.replaceAll(token,'[redacted]'));
  }
  function listener(port, name) {
    return ffmpeg(['-listen','1','-threads','1','-analyzeduration','300000','-probesize','32768',
      '-i','rtmp://127.0.0.1:'+port+'/live/'+name,'-map','0:v:0',
      ...(audioBridge?['-vf','showinfo']:[]),'-an','-f','null','-',
      ...(audioBridge ? ['-map','0:a:0','-af','ashowinfo','-ac','1','-ar','8000','-flush_packets','1',
        '-f','s16le',dir+'/'+name+'.pcm'] : [])]);
  }
  function checkTone(name, expected) {
    const data=fs.readFileSync(dir+'/'+name+'.pcm');
    assert(data.length>=16000,'Short audio '+name);
    let re=0, im=0;
    for(let i=0;i<8000;++i) {
      const sample=data.readInt16LE(data.length-16000+i*2);
      const angle=2*Math.PI*expected*i/8000;
      re+=sample*Math.cos(angle);
      im+=sample*Math.sin(angle);
    }
    const amplitude=2*Math.hypot(re,im)/8000;
    assert(amplitude>100,'Missing '+name+' tone '+amplitude);
    console.log(name,expected,'Hz amplitude',Math.round(amplitude));
  }
  const headers = {Authorization:'Bearer '+token,'Content-Type':'application/sdp'};
  const browser = await chromium.launch({executablePath:process.env.BROWSER_PATH,
    args:['--autoplay-policy=no-user-gesture-required']});
  let child, sessions;
  try {
    fs.writeFileSync(dir+'/token', token, {mode:0o600});
    if(rtsp){
      const gateway=args.at(-2)||command;
      const server=(gateway.includes('WebRtcGatewayConsole')?gateway:command).replace('WebRtcGatewayConsole','RtspServerConsole');
      const wsl=command.toLowerCase().endsWith('wsl.exe');
      const proc=spawn(wsl?command:server,[...(wsl?[...args.slice(0,-2),server]:[]),String(rtmp[0]),'45'],
        {stdio:['ignore','inherit','inherit'],timeout:50000});
      helpers.push({proc});
      await sleep(600);
      assert.equal(proc.exitCode,null);
    }
    const direct = bridge && listener(rtmp[2],'direct');
    const returned = bridge && listener(rtmp[1],'browser');
    if (bridge) await sleep(500);
    child = spawn(command,[...args,dir+'/token','Examples/WebRtcGateway.html',String(port),
      ...(bridge ? rtmp.map(String) : rtsp ? ['--rtsp',String(rtmp[0])] : []), ...(counter ? ['--counter'] : [])],
      {stdio:['ignore','pipe','inherit'],timeout:60000+cycles*10000});
    const done = new Promise(resolve => {
      child.once('error', resolve);
      child.once('exit', code => resolve(code === 0 ? null : Error('Gateway exit '+code)));
    });
    let ready = false;
    child.stdout.on('data', b => {
      for(const match of String(b).matchAll(/sessions=(\d+)/g)) sessions=Number(match[1]);
      if(!cycles) console.log(String(b).trim());
      if (String(b).includes('Ready ')) ready = true;
    });
    for (let i=0; i<100 && !ready && child.exitCode === null; i++) await sleep(50);
    assert(ready, 'Gateway startup');
    const post = (body, h=headers) => fetch(base+'/whip/live/test',{method:'POST',headers:h,body});
    // WSL localhost forwarding can lag behind the listener's bind.
    for (let attempt=0; ; ++attempt) {
      try {
        assert.equal((await post('',{})).status,401);
        break;
      } catch (e) {
        if (e.cause?.code !== 'ECONNREFUSED' || attempt >= 30) throw e;
        await sleep(100);
      }
    }
    assert.equal((await post('v=0')).status,422);
    async function open(publish) {
      const p = await browser.newPage();
      p.on('pageerror', e => console.error(e.message));
      const responses=[];
      p.on('response', r=>responses.push(r.status()));
      await p.goto(base+(trickle?'/?trickle':''));
      await p.fill('#token',token);
      await p.evaluate(async publish => {
        document.querySelector('video').volume = 0.001;
        await start(publish);
      },publish);
      if (!publish && counter) assert(responses.includes(406) && responses.includes(204));
      else assert(responses.includes(201) && (!trickle || responses.includes(204)));
      return p;
    }
    async function playing(p, floor=8) {
      for (let i=0; i<70; ++i) {
        const s = await p.evaluate(()=>stats());
        if (s.frames > floor && Math.abs(s.hz-440) < 25 &&
            s.codecs.includes('video/H264') && s.codecs.includes('audio/opus')) {
          if(!cycles) console.log(s);
          return s.frames;
        }
        if (i===69) throw Error('Missing decoded media '+JSON.stringify(s));
        await sleep(100);
      }
    }
    const invalid = await browser.newPage();
    await invalid.goto(base);
    await invalid.evaluate(async headers => {
      const pc = new RTCPeerConnection({bundlePolicy:'max-bundle'});
      try {
        pc.addTransceiver('video',{direction:'sendonly'});
        await pc.setLocalDescription(await pc.createOffer());
        for(let i=0; i<100 && pc.iceGatheringState!=='complete'; ++i)
          await new Promise(resolve=>setTimeout(resolve,50));
        const body = pc.localDescription.sdp.replace(/a=rtcp-mux\r\n/g,
          'a=rtcp-mux\r\na=rtcp-mux-only\r\n').replace(/(a=fingerprint:sha-256 )([0-9A-F])/gi,
            (_,prefix,ch)=>prefix+(ch==='0'?'1':'0'));
        const reply = await fetch('/whip/live/test',{method:'POST',headers,body});
        if (reply.status!==201) throw Error('Fingerprint test negotiation '+reply.status);
        await pc.setRemoteDescription({type:'answer',sdp:await reply.text()});
        const location = reply.headers.get('Location');
        for(let i=0; i<60; ++i) {
          await new Promise(resolve=>setTimeout(resolve,100));
          const check = await fetch(location,{method:'DELETE',headers:{Authorization:'Bearer wrong'}});
          if (check.status===404) return;
          if (check.status!==403) throw Error('Unexpected resource response');
        }
        throw Error('Provider failed to reject fingerprint mismatch');
      } finally { pc.close(); }
    },headers);
    await invalid.close();
    let camera;
    if (bridge || rtsp) {
      if (bridge && process.env.TRTMP_OBS) {
        assert(process.platform==='linux');
        const proc=require('./webrtc-obs-source.cjs')(process.env.TRTMP_OBS,dir,rtmp[0],token);
        helpers.push({proc,obs:true});
        await frames(direct,15);
      } else {
        const source = ffmpeg(['-re','-f','lavfi','-i','testsrc2=size=480x270:rate=20',
          ...(rtsp?['-f','lavfi','-i','sine=frequency=660:sample_rate=48000','-c:a','libopus']:audioBridge?['-f','lavfi','-i','sine=frequency=660:sample_rate=44100','-c:a','aac']:['-an']),
          '-t','32','-c:v','libx264','-preset','ultrafast','-tune','zerolatency',
          '-profile:v','baseline','-level:v','3.1','-g','20','-f',...(rtsp?['rtsp','-rtsp_transport','tcp',rtspRoot+'test']:['flv',
          'rtmp://127.0.0.1:'+rtmp[0]+'/live/camera?token='+token])]);
        await frames(source,15);
      }
      if(rtsp) await sleep(2000);
      camera=await browser.newPage();
      await camera.goto(base);
      await camera.fill('#token',token);
      await camera.evaluate(()=>start(false,true));
      let video;
      for (let i=0;i<80;i++) {
        video=await camera.evaluate(()=>stats());
        if (video.frames>8 && (!(audioBridge||rtsp) || Math.abs(video.hz-660)<25)) break;
        await sleep(100);
      }
      assert(video.frames>8,JSON.stringify(video));
      if (audioBridge || rtsp) {
        assert.deepEqual(video.codecs.sort(),['audio/opus','video/H264']);
        assert(Math.abs(video.hz-660)<25,JSON.stringify(video));
      } else assert.deepEqual(video.codecs,['video/H264']);
      if(bridge) await frames(direct,10);
    }
    const a=await open(true);
    if (trickle) {
      const statuses=await a.evaluate(async ()=>{
        const patch=async tag=>{
          const response=await fetch(active.location,{method:'PATCH',body:active.fragment,
            headers:{...active.headers,'Content-Type':'application/trickle-ice-sdpfrag','If-Match':tag}});
          if (response.headers.get('ETag') || (await response.text())!=='') throw Error('Unexpected ICE payload');
          return response.status;
        };
        return Promise.all([patch(active.iceTag),patch('"stale"'),patch(active.iceTag)]);
      });
      assert.deepEqual(statuses,[204,412,204]);
    }
    await a.waitForFunction(()=>active.pc.connectionState==='connected',null,{timeout:8000});
    await sleep(1200);
    const offer=await a.evaluate(()=>active.pc.localDescription.sdp.replace(/a=rtcp-mux\r\n/g,
        'a=rtcp-mux\r\na=rtcp-mux-only\r\n'));
    assert.equal((await post(offer)).status,403);
    const b=await open(false);
    await playing(b);
    const c=await open(false);
    const count=await playing(c);
    if(process.env.RESTART==='1'){
      for(const p of [a,b]){
        await p.evaluate(require('./webrtc-restart.cjs'));
        await p.evaluate(async ()=>{
          const {pc,location,headers,iceTag}=active;
          await pc.setLocalDescription(await pc.createOffer({iceRestart:true}));
          const body=await restartFragment(pc);
          const patch=tag=>fetch(location,{method:'PATCH',body,headers:{
            ...headers,'Content-Type':'application/trickle-ice-sdpfrag','If-Match':tag}});
          const r=await patch('*');
          const tag=r.headers.get('etag');
          if(r.status!==200 || !tag || tag===iceTag) throw Error('Restart failed '+r.status);
          await applyRestart(pc,await r.text(),'answer');
          if(iceTag && (await patch(iceTag)).status!==412) throw Error('Accepted stale ICE tag');
          if((await patch(tag)).status!==204) throw Error('Rejected current ICE tag');
          active.iceTag=tag;
        });
      }
      await playing(b,(await b.evaluate(()=>stats())).frames+40);
      await playing(c,count+40);
      console.log('WHIP and WHEP ICE restart PASS');
    }
    const resource=await b.evaluate(()=>active.location);
    assert.equal((await fetch(base+resource,{method:'DELETE',headers:{Authorization:'Bearer wrong'}})).status,403);
    await b.evaluate(()=>stop());
    await b.evaluate(()=>start(false));
    await playing(b);
    await playing(c,count+5);
    if(cycles){
      assert(!rtsp && !bridge);
      const baseline=await c.evaluate(()=>stats());
      const resources=()=>{
        const path='/proc/'+child.pid;
        if(process.platform!=='linux'|| !fs.existsSync(path)) return {};
        const status=fs.readFileSync(path+'/status','utf8');
        return {rssKB:Number(/VmRSS:\s+(\d+)/.exec(status)[1]),
          threads:Number(/Threads:\s+(\d+)/.exec(status)[1]),fds:fs.readdirSync(path+'/fd').length};
      };
      const start=resources();
      console.log('Initial gateway',start);
      let previous=baseline.frames;
      for(let i=1;i<=cycles;i++){
        await b.evaluate(async()=>{await stop(); await start(false)});
        await playing(b,1);
        const info=await c.evaluate(()=>stats());
        assert(info.frames>previous && info.state==='connected','Other viewer stalled at '+i);
        previous=info.frames;
        const now=resources();
        if(now.fds){
          assert(now.rssKB<start.rssKB+65536 && now.threads<=start.threads+5 && now.fds<=start.fds+8,
            'Resource ceiling exceeded '+JSON.stringify(now));
        }
        if(i%10===0) console.log('Cycle',i,now);
      }
      for(const p of [b,c,a]) await p.evaluate(()=>stop());
      await a.evaluate(()=>start(true));
      await a.waitForFunction(()=>active.pc.connectionState==='connected',null,{timeout:8000});
      await sleep(1200);
      await c.evaluate(()=>start(false));
      await playing(c);
      console.log('Publisher replacement PASS');
    }
    if(rtsp){
      const player=ffmpeg(['-rtsp_transport','tcp','-analyzeduration','300000','-threads','1',
        '-i',rtspRoot+'return','-map','0:v:0','-an','-f','null','-',
        '-map','0:a:0','-ac','1','-ar','8000','-flush_packets','1','-f','s16le',dir+'/player.pcm']);
      await frames(player,50);
      checkTone('player',440);
      const view=await camera.evaluate(()=>stats());
      assert(view.frames>30 && view.state==='connected');
      console.log('RTSP/WHEP and WHIP/RTSP frames',view.frames,player.frames);
      await camera.evaluate(()=>stop());
    }
    if (bridge) {
      const baseline=direct.frames;
      await frames(returned,20);
      await frames(direct,baseline+10);
      const view=await camera.evaluate(()=>stats());
      assert(view.frames>30 && view.state==='connected');
      if (audioBridge) {
        assert(Math.abs(view.hz-660)<25,JSON.stringify(view));
        checkTone('browser',440);
        checkTone('direct',660);
        for(const state of [returned,direct]) {
          const skew=Math.abs(state.video-state.audio);
          console.log('FFmpeg latest A/V timestamp difference (ms)',Math.round(skew*1000),state.video,state.audio);
          assert(skew<0.25,'Audio/video skew '+skew);
        }
      }
      console.log('Decoded frames', {camera:view.frames, browser:returned.frames, direct:direct.frames});
      await camera.evaluate(()=>stop());
    }
    for(const p of [b,c,a]) await p.evaluate(()=>stop());
    await fetch(base+'/shutdown',{method:'POST',headers});
    const error=await done;
    if (error) throw error;
    assert.equal(sessions,0);
    console.log('WHIP to WHEP browser smoke PASS');
  } finally {
    for (const {proc,obs} of helpers) if (proc.exitCode===null && proc.signalCode===null) {
      proc.kill();
      if(obs){
        for(let i=0;i<20 && proc.exitCode===null && proc.signalCode===null;i++) await sleep(50);
        if(proc.exitCode===null && proc.signalCode===null) proc.kill("SIGKILL");
      }
    }
    if (child && child.exitCode === null)
      await fetch(base+'/shutdown',{method:'POST',headers}).catch(()=>child.kill());
    await browser.close();
    fs.rmSync(dir,{recursive:true,force:true});
  }
}
run().catch(e=>{console.error(e);process.exitCode=1;});
