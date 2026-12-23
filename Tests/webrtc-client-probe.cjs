const {chromium} = require('playwright-core');
const {spawn} = require('node:child_process');
const http = require('node:http');
const assert = require('node:assert/strict');

async function run() {
  const options=process.argv.slice(2);
  const counter=options[0]==='--counter';
  if (counter) options.shift();
  const video=options[0]==='--video';
  if (video) options.shift();
  const [command,...args] = options;
  if (!command || !args.length) throw Error('Pass WebRtcClientProbe and provider path');
  const numericHost=process.env.TRTMP_TEST_NUMERIC_HOST==='1';
  const browser = await chromium.launch({executablePath:process.env.BROWSER_PATH,
    args:['--autoplay-policy=no-user-gesture-required',
      ...(numericHost ? ['--disable-features=WebRtcHideLocalIpsWithMdns'] : [])]});
  const page = await browser.newPage();
  const deleted = [];
  const updated = [];
  const restarted = [];
  const restart=process.env.RESTART==='1';
  const trickle=process.env.TRICKLE==='1';
  let server;
  try {
    await page.evaluate(()=>{
      window.peers = [];
      window.audio = new AudioContext();
      window.peak = 0;
    });
    if(restart) await page.evaluate(require('./webrtc-restart.cjs'));
    async function handle(req,res) {
      const path = req.url;
      if (req.method==='DELETE') {
        deleted.push(path);
        res.writeHead(200).end();
        return;
      }
      let offer = '';
      for await (const chunk of req) offer += chunk;
      if (restart && req.method==='PATCH' && req.headers['if-match']==='*') {
        assert.equal(req.headers['content-type'],'application/trickle-ice-sdpfrag');
        if(process.env.TRTMP_TEST_STUN==='1'){
          if(!offer.includes(' 192.0.2.4 ')) throw Error('Missing replacement NAT mapping');
          offer=offer.split('\r\n').filter(line=>!line.startsWith('a=candidate:') ||
            line.includes(' typ srflx ')).join('\r\n');
        }
        const index=path==='/session/whep'?0:1;
        let fragment=await page.evaluate(async ({index,offer})=>{
          const pc=peers[index];
          await applyRestart(pc,offer,'offer');
          await pc.setLocalDescription(await pc.createAnswer());
          return restartFragment(pc);
        },{index,offer});
        if(process.env.TRTMP_TEST_STUN==='1')
          fragment=fragment.split('\r\n').filter(line=>!line.startsWith('a=candidate:')).join('\r\n');
        restarted.push(path);
        res.writeHead(200,{'Content-Type':'application/trickle-ice-sdpfrag',ETag:'"new"'}).end(fragment);
        return;
      }
      if (trickle && req.method==='PATCH' &&
          req.headers['content-type']==='application/trickle-ice-sdpfrag') {
        assert.equal(req.headers['if-match'],'"generation"');
        assert(offer.includes('a=end-of-candidates'));
        const index=path==='/session/whep'?0:1;
        await page.evaluate(async ({index,offer})=>{
          const lines=offer.split('\r\n');
          const sdpMid=lines.find(s=>s.startsWith('a=mid:')).slice(6);
          for (const line of lines.filter(s=>s.startsWith('a=candidate:')))
            await peers[index].addIceCandidate({candidate:line.slice(2),sdpMid});
          await peers[index].addIceCandidate(null);
        },{index,offer});
        updated.push(path);
        res.writeHead(204).end();
        return;
      }
      assert.equal(req.headers['content-type'],'application/sdp');
      if (counter && req.method==='PATCH') {
        assert.equal(path,'/session/whep');
        await page.evaluate(sdp=>peers[0].setRemoteDescription({type:'answer',sdp}),offer);
        res.writeHead(204).end();
        return;
      }
      assert.equal(req.method,'POST');
      if (path==='/whip') {
        res.writeHead(307,{Location:'publish'}).end();
        return;
      }
      assert(['/whep','/publish'].includes(path));
      if(process.env.TRTMP_TEST_STUN==='1'){
        offer=offer.split('\r\n').filter(line=>!line.startsWith('a=candidate:') ||
          line.includes(' typ srflx ')).join('\r\n');
        if(!offer.includes(' 192.0.2.3 ')) throw Error('Missing translated ICE address');
      }
      const makeOffer=counter && path==='/whep';
      let answer = await page.evaluate(async ({offer,send,makeOffer,video,ice})=>{
        const pc = new RTCPeerConnection({bundlePolicy:'max-bundle',...ice});
        peers.push(pc);
        if (send) {
          const sink = audio.createMediaStreamDestination();
          const tone = audio.createOscillator();
          tone.frequency.value=440;
          tone.connect(sink);
          tone.start();
          pc.addTrack(sink.stream.getAudioTracks()[0]);
          if (video) {
            const canvas=document.createElement('canvas');
            canvas.width=320;
            canvas.height=180;
            const ctx=canvas.getContext('2d');
            let frame=0;
            setInterval(()=>{
              ctx.fillStyle='navy';
              ctx.fillRect(0,0,320,180);
              ctx.fillStyle='white';
              ctx.fillRect(frame++ % 300,40,20,80);
            },50);
            pc.addTrack(canvas.captureStream(20).getVideoTracks()[0]);
          }
        } else {
          pc.ontrack=({track})=>{
            if (track.kind==='video') {
              window.screenVideo=document.createElement('video');
              screenVideo.muted=true;
              screenVideo.srcObject=new MediaStream([track]);
              screenVideo.play();
              return;
            }
            window.player = new Audio();
            player.srcObject = new MediaStream([track]);
            player.volume=0.001;
            player.play();
            const analyser = audio.createAnalyser();
            const source = audio.createMediaStreamSource(new MediaStream([track]));
            source.connect(analyser);
            window.source = source;
            const data = new Float32Array(analyser.frequencyBinCount);
            setInterval(()=>{
              analyser.getFloatFrequencyData(data);
              const max = Math.max(...data);
              if (max> -50) window.peak=data.indexOf(max)*audio.sampleRate/analyser.fftSize;
            },50);
          };
        }
        if (!makeOffer) await pc.setRemoteDescription({type:'offer',sdp:offer});
        for(const t of pc.getTransceivers()) t.direction=send?'sendonly':'recvonly';
        await pc.setLocalDescription(makeOffer ? await pc.createOffer() : await pc.createAnswer());
        for(let i=0;i<100 && pc.iceGatheringState!=='complete';i++)
          await new Promise(resolve=>setTimeout(resolve,30));
        const sdp=pc.localDescription.sdp;
        return makeOffer ? sdp.replace(/a=rtcp-mux\r\n/g,
          'a=rtcp-mux\r\na=rtcp-mux-only\r\n') : sdp;
      },{offer,send:path==='/whep',makeOffer,video,
        ice:process.env.TRTMP_TEST_TURN_PASSWORD && !numericHost ? {
          iceTransportPolicy:'relay',iceServers:[{urls:'turn:'+(process.env.TRTMP_TEST_LOOPBACK_PORT?
            '127.0.0.1:'+Number(process.env.TRTMP_TEST_LOOPBACK_PORT):'192.0.2.2:3478'),username:'probe',
            credential:process.env.TRTMP_TEST_TURN_PASSWORD}]
        } : {}});
      // Only a browser check to the signaled reflexive address can establish the pair.
      if(process.env.TRTMP_TEST_STUN==='1')
        answer=answer.split('\r\n').filter(line=>!line.startsWith('a=candidate:')).join('\r\n');
      const headers = {Location:'/session'+path,'Content-Type':'application/sdp'};
      if (trickle) headers.ETag='"generation"';
      if (path==='/publish') headers['Content-Length']=Buffer.byteLength(answer);
      res.writeHead(makeOffer ? 406 : 201,headers);
      res.write(answer.slice(0,20));
      res.end(answer.slice(20));
    }
    server=http.createServer((req,res)=>handle(req,res).catch(e=>{
      console.error(e.name);
      res.writeHead(500).end();
    }));
    await new Promise(resolve=>server.listen(0,'127.0.0.1',resolve));
    const child=spawn(command,[...args,String(server.address().port),...(video?['--video']:[])],
      {stdio:['ignore','pipe','inherit'],timeout:22000});
    child.stdout.pipe(process.stdout);
    if(restart && process.env.TRTMP_TEST_STUN==='1'){
      let log='';
      child.stdout.on('data',data=>{
        log+=data;
        if(log.includes('Ready for NAT remapping')){
          require('node:fs').writeFileSync(process.env.TRTMP_TEST_SWITCH,'ready',{flag:'wx'});
          log='';
        }
      });
    }
    const code=await new Promise((resolve,reject)=>{
      child.once('error',reject);
      child.once('exit',resolve);
    });
    assert.equal(code,0);
    assert.deepEqual(deleted,['/session/publish','/session/whep']);
    if (restart) assert.deepEqual(restarted,['/session/whep','/session/publish']);
    if (trickle) assert.deepEqual(updated,counter?['/session/publish']:['/session/whep','/session/publish']);
    const hz=await page.evaluate(()=>window.peak);
    assert(Math.abs(hz-440)<25,'Missing return tone '+hz);
    if(process.env.TRTMP_TEST_STUN==='1'){
      const addresses=await page.evaluate(async ()=>Promise.all(peers.map(async pc=>{
        const stats=await pc.getStats();
        const transport=[...stats.values()].find(s=>s.type==='transport');
        const pair=stats.get(transport.selectedCandidatePairId);
        const remote=stats.get(pair.remoteCandidateId);
        return [remote.address,remote.candidateType];
      })));
      const mapped=restart?'192.0.2.4':'192.0.2.3';
      assert.deepEqual(addresses,[[mapped,'srflx'],[mapped,'srflx']]);
      console.log('Both clients used STUN across static NAT');
    }
    if (process.env.RELAY_ONLY==='1') {
      const types = await page.evaluate(async ()=>Promise.all(peers.map(async pc=>{
        const stats=await pc.getStats();
        const transport=[...stats.values()].find(s=>s.type==='transport');
        const pair=stats.get(transport.selectedCandidatePairId);
        return [stats.get(pair.remoteCandidateId).candidateType,stats.get(pair.localCandidateId).candidateType];
      })));
      const expected=['relay',numericHost?'host':'relay'];
      assert.deepEqual(types,[expected,expected]);
      console.log('Both clients used TURN');
    }
    if (video) {
      const frames=await page.evaluate(()=>window.screenVideo?.getVideoPlaybackQuality().totalVideoFrames);
      assert(frames>10,'Missing return video '+frames);
      console.log('Returned H.264 frames',frames);
    }
    console.log('WHEP to WHIP client probe PASS',hz,'Hz');
  } finally {
    server?.close();
    await browser.close();
  }
}
run().catch(e=>{console.error(e);process.exitCode=1;});
