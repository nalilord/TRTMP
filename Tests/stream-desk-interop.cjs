// Win64 VCL route tests. See Docs/stream-desk.md.
const {chromium} = require('playwright-core');
const {spawn} = require('node:child_process');
const {randomBytes} = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const sleep = n => new Promise(resolve => setTimeout(resolve, n));
const [desk, dll, ...selected] = process.argv.slice(2);

async function test(browser, mode, port) {
  assert(['obs','rtsp','rtp'].includes(mode));
  const folder = fs.mkdtempSync('Temp/desk-');
  const key = folder + '/token';
  const token = randomBytes(24).toString('hex');
  const base = 'http://127.0.0.1:' + port;
  const rtsp = 'rtsp://127.0.0.1:' + (port+1) + '/live/';
  const tasks = [];
  function launch(bin, args) {
    const child = spawn(bin, args, {timeout:45000, windowsHide:true});
    const task = {child, log:''};
    tasks.push(task);
    const add = data => task.log = (task.log + data).slice(-2000);
    child.stdout.on('data', add);
    child.stderr.on('data', add);
    child.on('error', add);
    task.done = new Promise(resolve => child.once('close', resolve));
    return task;
  }
  function ffmpeg(...args) {
    return launch(process.env.FFMPEG || 'ffmpeg', ['-nostdin','-v','error',...args]);
  }
  async function waitFor(task, pattern) {
    for(let i=0; i<150 && !pattern.test(task.log); i++) {
      if(task.child.exitCode !== null) break;
      await sleep(100);
    }
    assert(pattern.test(task.log), 'Timed out waiting for ' + pattern);
  }
  function send(preview=false) {
    const target = mode==='rtp' ? ['-flags','+global_header','-payload_type','97','-ssrc','1234',
      '-f','rtp', ...(preview?['-sdp_file',key+'.sdp']:[]),
      'rtp://127.0.0.1:'+(port+1)+'?localrtpport='+(port+3)+'&localrtcpport='+(port+4)+'&pkt_size=1100']
      : mode==='rtsp' ? ['-c:a','libopus','-f','rtsp','-rtsp_transport','tcp',rtsp+'test']
      : ['-c:a','aac','-f','flv','rtmp://127.0.0.1:'+(port+1)+'/live/test?token='+token];
    return ffmpeg(...(preview?[]:['-re']),'-f','lavfi','-i','testsrc2=size=480x270:rate=20',
      ...(mode==='rtp'?[]:['-f','lavfi','-i','sine=frequency=660:sample_rate=48000']),
      '-t',preview?'0':'30','-c:v','libx264','-preset','ultrafast','-tune','zerolatency',
      '-profile:v','baseline','-level:v','3.1','-g','20',...target);
  }
  function receive(...source) {
    return ffmpeg(...source,'-map','0:v:0','-frames:v','20','-f','framemd5',folder+'/frames');
  }
  const page = await browser.newPage();
  try {
    fs.writeFileSync(key, token, {mode:0o600});
    let receiver;
    if(mode==='obs') {
      receiver = receive('-listen','1','-i','rtmp://127.0.0.1:'+(port+2)+'/live/return');
      await sleep(500);
    } else if(mode==='rtsp') {
      launch(path.join(path.dirname(desk),'RtspServerConsole.exe'),[String(port+1),'45']);
      await sleep(600);
      send();
      await sleep(1500);
    } else {
      assert.equal(await send(true).done,0);
      const sdp = fs.readFileSync(key+'.sdp','utf8');
      assert(sdp.includes('sprop-parameter-sets'));
      fs.writeFileSync(key+'.sdp',sdp.slice(sdp.indexOf('v=0')));
    }
    const app = launch(desk,[dll,key,'Examples/WebRtcGateway.html',String(port),mode]);
    await waitFor(app,/Ready http/);
    if(mode!=='rtsp') send();
    await waitFor(app,/Source live audio=[01]/);
    if(mode==='rtp') receiver = receive('-protocol_whitelist','file,udp,rtp','-i',key+'.out.sdp');
    if(mode==='rtsp') {
      await sleep(1200);
      receiver = receive('-rtsp_transport','tcp','-i',rtsp+'return');
    }
    await page.goto(base);
    await page.fill('#token',token);
    await page.evaluate(async () => {
      document.querySelector('video').volume = 0.001;
      await start(false);
    });
    const audio = app.log.includes('audio=1');
    let sample;
    for(let i=0; i<100; i++) {
      sample = await page.evaluate(()=>stats());
      if(sample.frames>8 && sample.codecs.includes('video/H264') &&
          (!audio || (sample.codecs.includes('audio/opus') && Math.abs(sample.hz-660)<25))) break;
      if(i===99) throw Error('Missing decoded media '+JSON.stringify(sample));
      await sleep(100);
    }
    assert.equal(await receiver.done,0);
    const decoded = fs.readFileSync(folder+'/frames','utf8').match(/^0,/gm);
    assert.equal(decoded?.length,20);
    await waitFor(app,/Live frames=/);
    console.log(mode, 'forwarded 20 frames, WHEP', sample);
    await page.evaluate(()=>stop());
    await fetch(base+'/shutdown',{method:'POST',headers:{Authorization:'Bearer '+token}});
    assert.equal(await app.done,0);
    assert.match(app.log,/Stream Desk PASS/);
  } catch(e) {
    console.error(tasks.map(t=>t.log.replaceAll(token,'[private]')));
    throw e;
  } finally {
    await page.close();
    for(const t of tasks) if(t.child.exitCode===null) t.child.kill();
    await Promise.all(tasks.map(t=>t.done));
    fs.rmSync(folder,{recursive:true,force:true});
  }
}

async function main() {
  assert(desk && dll,'Pass StreamDeskSmoke.exe and an absolute datachannel.dll path');
  const browser = await chromium.launch({executablePath:process.env.BROWSER_PATH,
    args:['--autoplay-policy=no-user-gesture-required']});
  try {
    let port=19831;
    for(const mode of selected.length?selected:['obs','rtsp','rtp']) {
      await test(browser,mode,port);
      port+=20;
    }
  } finally {
    await browser.close();
  }
}
main().catch(e=>{ console.error(e); process.exitCode=1; });
