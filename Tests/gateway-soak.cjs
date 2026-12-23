// Run from the repository root with the same dependencies as webrtc-browser-smoke.cjs.
const {chromium}=require('playwright-core');
const {randomBytes}=require('node:crypto');
const {spawn}=require('node:child_process');
const {once}=require('node:events');
const fs=require('node:fs');
const assert=require('node:assert/strict');
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));
const seconds=Number(process.env.SOAK_SECONDS||600);
const port=Number(process.env.GATEWAY_PORT||18885);
const impaired=process.env.TRTMP_TEST_IMPAIRMENT==='1';
const stall=impaired && process.env.TRTMP_TEST_STALL==='1';
const base='http://127.0.0.1:'+port;
const token=randomBytes(24).toString('hex');

function publishPattern(s){
  const canvas=document.createElement('canvas');
  canvas.width=1280;
  canvas.height=720;
  const c=canvas.getContext('2d');
  const osc=s.audio.createOscillator(), gain=s.audio.createGain();
  const destination=s.audio.createMediaStreamDestination();
  osc.connect(gain).connect(destination);
  gain.gain.value=0;
  osc.start();
  let n=0;
  s.animation=setInterval(()=>{
    const tick=Date.now();
    const flash=tick%2000<300;
    gain.gain.value=flash?0.35:0;
    c.fillStyle='#17425b';
    c.fillRect(0,0,1280,720);
    c.fillStyle='#89f5d6';
    c.fillRect(n++*10%1280,80,40,640);
    c.font='60px monospace';
    c.fillText(String(tick),200,400);
    // 24 low bits of the local wall clock in milliseconds, then one flash flag.
    for(let i=0;i<25;i++){
      c.fillStyle=(i===24?flash:tick&(1<<i))?'white':'black';
      c.fillRect(48*i,0,48,80);
    }
  },1000/30);
  s.stream=canvas.captureStream(30);
  s.stream.addTrack(destination.stream.getAudioTracks()[0]);
}
function monitor(){
  const v=document.querySelector('video');
  v.volume=0.001;
  const canvas=document.createElement('canvas');
  canvas.width=25;
  canvas.height=1;
  const c=canvas.getContext('2d',{willReadFrequently:true});
  const data=window.samples={latency:[],sound:[],flash:[],display:[],output:[],start:0,first:0};
  let lit=false, loud=false, tone=false;
  // Retain the original polling metric for comparisons. Also locate the
  // leading edge in the entire analyser window and map that sample from
  // the audio context to the same performance clock as expectedDisplayTime.
  let samples;
  const audio=new Float32Array(512);
  const poll=setInterval(()=>{
    if(!active) return clearInterval(poll);
    if(!data.start && active.pc.connectionState==='connected') data.start=Date.now();
    if(!active.meter) return;
    active.meter.getFloatTimeDomainData(audio);
    const on=audio.some(x=>Math.abs(x)>0.08);
    if(on && !loud) data.sound.push(Date.now());
    loud=on;
    if(!samples) samples=new Float32Array(active.meter.fftSize);
    active.meter.getFloatTimeDomainData(samples);
    const edge=samples.findIndex(x=>Math.abs(x)>0.08);
    if(edge>=0 && !tone) {
      const stamp=active.audio.getOutputTimestamp();
      const onset=active.audio.currentTime-(samples.length-edge)/active.audio.sampleRate;
      if(stamp.performanceTime>0)
        data.output.push(stamp.performanceTime+1000*(onset-stamp.contextTime));
    }
    tone=edge>=0;
  },10);
  function frame(_,metadata){
    if(!active) return;
    const now=Date.now();
    if(!data.first) data.first=now;
    const scale=v.videoWidth/1280;
    c.drawImage(v,0,0,1200*scale,80*scale,0,0,25,1);
    const pixels=c.getImageData(0,0,25,1).data;
    let tick=0;
    for(let i=0;i<24;i++) if(pixels[4*i]>128) tick|=1<<i;
    const delay=(now-tick)&0xffffff;
    if(now-data.first>2000) data.latency.push(delay);
    const on=pixels[96]>128;
    if(on && !lit){
      data.flash.push(now);
      data.display.push(metadata.expectedDisplayTime);
    }
    lit=on;
    v.requestVideoFrameCallback(frame);
  }
  v.requestVideoFrameCallback(frame);
}
function pairMarkers(video,audio){
  // Only complete periods, with a unique tone within half a period.
  const skew=[];
  let previous=-1, missing=0;
  for(const time of video.slice(1,-1)){
    const index=audio.findIndex((a,i)=>i>previous && Math.abs(time-a)<1000);
    if(index<0){missing++;continue}
    previous=index;
    skew.push(Math.abs(time-audio[index]));
  }
  return {skew:skew.sort((a,b)=>a-b),missing};
}
function report(data){
  if(process.env.SOAK_DETAIL) console.log('Flash offsets',data.flash.slice(1).map(t=>t-data.sound.reduce(
    (a,b)=>Math.abs(a-t)<Math.abs(b-t)?a:b,0)).slice(-30));
  const times=data.latency.sort((a,b)=>a-b);
  const skew=data.flash.slice(1).map(t=>Math.min(...data.sound.map(u=>Math.abs(t-u)))).sort((a,b)=>a-b);
  const paired=pairMarkers(data.display,data.output);
  const p95=a=>a[Math.floor(0.95*a.length)];
  console.log({paired:paired.skew.length,missing:paired.missing,
    outputP95Ms:p95(paired.skew),outputMaxMs:paired.skew.at(-1)});
  assert(paired.skew.length>=Math.floor(seconds/2)-3,'Missing synchronized markers');
  console.log({frames:times.length,firstMs:data.first-data.start,p95Ms:p95(times),
    flashes:skew.length,toneEdges:data.sound.length,absSkewP95Ms:p95(skew),maxSkewMs:skew.at(-1)});
  assert(data.start && data.first && times.length>(seconds-3)*10 && skew.length>=Math.floor(seconds/2)-2);
  assert(data.sound.length>=skew.length && p95(times)<10000 && p95(skew)<1000);
}
async function run(){
  const [exe,lib]=process.argv.slice(2);
  assert(exe && lib && Number.isInteger(seconds) && seconds>=10 && seconds<=3600);
  fs.mkdirSync('Temp',{recursive:true});
  const dir=fs.mkdtempSync('Temp/soak-');
  let child,browser;
  try {
    fs.writeFileSync(dir+'/token',token,{mode:0o600});
    child=spawn(exe,[lib,dir+'/token','Examples/WebRtcGateway.html',String(port)],
      {env:{...process.env,TRTMP_GATEWAY_BENCHMARK:'1'},timeout:(seconds+60)*1000,stdio:['ignore','pipe','inherit']});
    const done=once(child,'exit');
    child.on("exit",(code,signal)=>console.log("Gateway exit",code,signal));
    let ready=false,sessions;
    child.stdout.on('data',b=>{
      console.log(String(b).trim());if(String(b).includes('Ready ')) ready=true;
      for(const m of String(b).matchAll(/sessions=(\d+)/g)) sessions=Number(m[1]);
    });
    for(let i=0;i<100 && !ready;i++) await sleep(50);
    assert(ready);
    browser=await chromium.launch({executablePath:process.env.BROWSER_PATH,
      args:[...(impaired?['--disable-features=WebRtcHideLocalIpsWithMdns']:[]),'--autoplay-policy=no-user-gesture-required','--disable-background-timer-throttling']});
    console.log('Browser',browser.version(),'seconds',seconds);
    const pages=[];
    for(let i=0;i<4;i++){
      const page=await browser.newPage();
      pages.push(page);
      await page.goto(base);
      await page.fill('#token',token);
      if(!i) await page.evaluate('pattern='+publishPattern.toString());
      await page.evaluate(publish=>start(publish),i===0);
      if(i) await page.evaluate(monitor);
      await page.waitForFunction(()=>active.pc.connectionState==='connected',null,{timeout:8000});
      if(!i) {
        await page.evaluate(async()=>{
          const tx=active.pc.getSenders().find(x=>x.track.kind==='video');
          const cfg=tx.getParameters();
          cfg.encodings[0].maxBitrate=2000000;
          cfg.encodings[0].maxFramerate=30;
          await tx.setParameters(cfg);
        });
        await sleep(1500);
      }
    }
    if(impaired) {
      const port=await pages[1].evaluate(async()=>{
        const stats=await active.pc.getStats();
        const pair=stats.get([...stats.values()].find(s=>s.type==='transport').selectedCandidatePairId);
        return stats.get(pair.localCandidateId).port;
      });
      console.log('Viewer port',port);
    }
    const start=Date.now();
    for(let left=seconds;left>0;left-=30){
      await sleep(Math.min(left,30)*1000);
      const info=await Promise.all(pages.map(page=>page.evaluate(()=>stats())));
      assert(info.every((x,i)=>(stall && i===1) || x.state==='connected'),JSON.stringify(info));
      if(stall){
        assert(info[1].frames<300, 'Viewer still receiving media');
        for(const v of info.slice(2)) assert(v.frames>(Date.now()-start)/100, 'Healthy viewer stalled');
      }
      console.log(Math.round((Date.now()-start)/1000),'seconds',info.map(x=>x.frames));
      console.log('Mean jitter buffer delay in ms',await pages[1].evaluate(async()=>{
        const result={};
        for(const r of (await active.pc.getStats()).values())
          if(r.type==='inbound-rtp') result[r.kind]=Math.round(1000*r.jitterBufferDelay/r.jitterBufferEmittedCount);
        return result;
      }));
    }
    console.log('Encoder',await pages[0].evaluate(async()=>{
      for(const r of (await active.pc.getStats()).values())
        if(r.type==='outbound-rtp' && r.kind==='video')
          return [r.frameWidth,r.frameHeight,r.framesPerSecond,r.keyFramesEncoded];
    }));
    if(impaired){
      const samples=await pages[1].evaluate(()=>window.samples.latency.length);
      console.log('Impaired samples',samples);
      if(stall){
        assert(samples>0 && samples<300);
        const status=await fetch(base,{headers:{Authorization:'Bearer '+token}});
        assert(status.ok);
        for(let i=0;i<20 && sessions!==3;++i) await sleep(50);
        assert.equal(sessions,3);
        console.log('Stalled viewer isolated');
      } else assert(samples>100);
    }
    for(const page of pages.slice(impaired?2:1)) report(await page.evaluate(()=>samples));
    for(const page of pages.reverse()) await page.evaluate(()=>stop());
    await fetch(base+'/shutdown',{method:'POST',headers:{Authorization:'Bearer '+token}});
    assert.equal((await done)[0],0);
    assert.equal(sessions,0);
  } finally {
    if(child && child.exitCode===null) child.kill();
    await browser?.close();
    fs.rmSync(dir,{recursive:true,force:true});
  }
}
run().catch(e=>{console.error(e);process.exitCode=1;});
