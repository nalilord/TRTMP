// Run from the repository root with the probe executable and library paths.
// For a remote WSL target pass wsl.exe, its arguments and Linux paths instead.
const fs = require('node:fs');
const { spawn } = require('node:child_process');
const { chromium } = require('playwright-core');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

async function run() {
  const [command, ...args] = process.argv.slice(2);
  if (!command || !args.length) throw Error('Expected probe and library paths');
  const consent=process.env.TRTMP_TEST_CONSENT==='1';
  const isolated=consent || process.env.TRTMP_TEST_DUPLICATES==='1';
  const browser = await chromium.launch({ executablePath: process.env.BROWSER_PATH,
    args:isolated?['--disable-features=WebRtcHideLocalIpsWithMdns']:[] });
  const dir = fs.mkdtempSync('Temp/rtc-exchange-');
  let child;
  try {
    child = spawn(command, args, { cwd: dir, stdio: 'inherit', timeout: consent?60000:35000 });
    const done = new Promise(resolve => {
      child.on('error', resolve);
      child.on('exit', code => resolve(code === 0 ? null : Error('Probe exited ' + code)));
    });
    const page = await browser.newPage();
    const until = Date.now() + 18000;
    while (!fs.existsSync(dir + '/offer.sdp')) {
      if (Date.now() > until || child.exitCode !== null) throw Error('Missing offer');
      await delay(50);
    }
    const answer = await page.evaluate(async sdp => {
      const pc = window.peer = new RTCPeerConnection({ bundlePolicy: 'max-bundle' });
      await pc.setRemoteDescription({ type: 'offer', sdp });
      const context = window.audioContext = new AudioContext();
      const tone = context.createOscillator();
      const destination = context.createMediaStreamDestination();
      tone.connect(destination);
      tone.start();
      await context.resume();
      const player = document.body.appendChild(document.createElement("audio"));
      player.srcObject = new MediaStream([pc.getReceivers().find(r => r.track.kind === "audio").track]);
      player.volume = 0.001;
      player.play();
      const sink = context.createMediaStreamSource(new MediaStream([
        pc.getReceivers().find(r => r.track.kind === "audio").track
      ]));
      const mute = context.createGain();
      mute.gain.value = 0;
      const analyser = window.meter = context.createAnalyser();
      sink.connect(analyser).connect(mute).connect(context.destination);
      const canvas = document.createElement('canvas');
      const ctx = canvas.getContext('2d');
      let n = 0;
      setInterval(() => {
        ctx.fillStyle = 'hsl(' + (++n * 7) + ' 90% 50%)';
        ctx.fillRect(0, 0, canvas.width, canvas.height);
      }, 50);
      pc.addTrack(destination.stream.getAudioTracks()[0]);
      pc.addTrack(canvas.captureStream(20).getVideoTracks()[0]);
      await pc.setLocalDescription(await pc.createAnswer());
      for (let i = 0; i < 100 && pc.iceGatheringState !== 'complete'; i++)
        await new Promise(resolve => setTimeout(resolve, 50));
      return pc.localDescription.sdp;
    }, fs.readFileSync(dir + '/offer.sdp', 'utf8'));
    fs.writeFileSync(dir + '/answer.tmp', answer);
    fs.renameSync(dir + '/answer.tmp', dir + '/answer.sdp');
    await delay(5000);
    const stats = await page.evaluate(async () => Array.from((await peer.getStats()).values())
      .filter(s => s.type === 'inbound-rtp')
      .map(s => ({kind:s.kind, packets:s.packetsReceived, frames:s.framesDecoded,
        energy:s.totalAudioEnergy, samples:s.totalSamplesReceived})));
    console.log(stats);
    const peak = await page.evaluate(() => {
      const bins = new Float32Array(meter.frequencyBinCount);
      meter.getFloatFrequencyData(bins);
      return bins.indexOf(Math.max(...bins)) * audioContext.sampleRate / meter.fftSize;
    });
    if (consent) console.log('Browser UDP port',await page.evaluate(async()=>{
      const stats=await peer.getStats();
      const pair=stats.get([...stats.values()].find(s=>s.type==='transport').selectedCandidatePairId);
      return stats.get(pair.localCandidateId).port;
    }));
    console.log("Returned audio peak (Hz)", peak);
    const error = await done;
    if (error) throw error;
    if (Math.abs(peak - 440) > 25 || !stats.some(s => s.kind === 'video' && s.frames > 5) ||
        !stats.some(s => s.kind === 'audio' && s.energy > 0))
      throw Error('Expected decoded video and non-silent audio');
  } finally {
    if (child && child.exitCode === null) child.kill();
    await browser.close();
    fs.rmSync(dir, {recursive:true, force:true});
  }
}
run().catch(error => { console.error(error); process.exitCode = 1; });
