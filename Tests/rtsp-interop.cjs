const assert = require('node:assert/strict');
const fs = require('node:fs');
const {spawn} = require('node:child_process');
const net = require('node:net');
const {once} = require('node:events');
const sleep = n=>new Promise(resolve=>setTimeout(resolve,n));
const ffmpeg = process.env.FFMPEG || 'ffmpeg';
const client = process.argv[2]==='client';
const schannel = process.argv[2]==='schannel';
const secure = process.argv[2]==='tls' || schannel;
const host = '127.0.0.1';
const port = client ? 18554 : 18555;
const root = (secure?'rtsps://':'rtsp://')+host+':'+port+'/live/';
const executable = process.argv[3] || (client?'Bin/linux/RtspRelayConsole':'Bin/linux/RtspServerConsole');
const children=new Set();

function start(command,args,timeout=24000) {
  const proc=spawn(command,args,{stdio:['ignore','pipe','pipe'],timeout});
  children.add(proc);
  proc.log='';
  for (const stream of [proc.stdout,proc.stderr])
    stream.on('data',data=>proc.log=(proc.log+data).slice(-4096));
  proc.done=new Promise(resolve=>{
    proc.once('error',e=>{proc.log=e.message;resolve(-1)});
    proc.once('exit',code=>{children.delete(proc);resolve(code)});
  });
  return proc;
}
async function ready(proc) {
  for(let i=0;i<100 && proc.exitCode===null;i++) {
    if (proc.log.includes('Ready')) return;
    await sleep(50);
  }
  throw Error('Startup '+proc.log);
}

async function controls() {
  const socket=net.connect(port,host);
  socket.setTimeout(3000,()=>socket.destroy());
  await once(socket,'connect');
  let pending=Buffer.alloc(0);
  const chunks=socket[Symbol.asyncIterator]();
  let seq=0, session='';
  async function read() {
    for(;;) {
      if (pending[0]===36) {
        if (pending.length>=4 && pending.length>=4+pending.readUInt16BE(2)) {
          const n=pending.readUInt16BE(2)+4;
          const frame=pending.subarray(0,n);
          pending=pending.subarray(n);
          return {frame};
        }
      } else {
        const end=pending.indexOf('\r\n\r\n');
        if (end>=0) {
          const head=pending.toString('ascii',0,end);
          const length=Number(/Content-Length: (\d+)/i.exec(head)?.[1]||0);
          if(pending.length>=end+4+length) {
            const body=pending.toString('ascii',end+4,end+4+length);
            pending=pending.subarray(end+4+length);
            return {head,body};
          }
        }
      }
      const chunk=await chunks.next();
      assert(!chunk.done,'Unexpected RTSP EOF');
      pending=Buffer.concat([pending,chunk.value]);
    }
  }
  async function call(method,status,extra='',track='',id=session,cseq=++seq) {
    socket.write(method+' '+root+'test'+track+' RTSP/1.0\r\nCSeq: '+cseq+'\r\n'+
      (id?'Session: '+id+'\r\n':'')+extra+'\r\n');
    let m;
    do {m=await read()} while(m.frame);
    assert(m.head.startsWith('RTSP/1.0 '+status+' '),m.head);
    assert.equal(Number(/CSeq: (\d+)/.exec(m.head)[1]),cseq);
    return m;
  }
  try {
    await call('PLAY',455);
    await call('OPTIONS',400,'','','',seq);
    const description=await call('DESCRIBE',200);
    const track='/'+/a=control:(trackID=\d+)/.exec(description.body)[1];
    const setup=await call('SETUP',200,'Transport: RTP/AVP/TCP;unicast;interleaved=6-7\r\n',track);
    session=/Session: ([^;\r]+)/.exec(setup.head)[1];
    await call('PLAY',454,'','','wrong');
    await call('PLAY',457,'Range: npt=15-\r\n');
    for(let i=0;i<2;i++) {
      const play=await call('PLAY',200);
      const info=/;seq=(\d+);rtptime=(\d+)/.exec(play.head);
      let m;
      do {m=await read()} while(m.frame?.[1]===7);
      assert.equal(m.frame[1],6);
      assert.equal(m.frame.readUInt16BE(6),Number(info[1]));
      assert.equal(m.frame.readUInt32BE(8),Number(info[2]));
      await call('GET_PARAMETER',200);
      await call('PAUSE',200);
      await sleep(100);
    }
    await call('TEARDOWN',200);
    console.log('RTSP control and RTP-Info PASS');
  } finally { socket.destroy(); }
}

async function run() {
  fs.mkdirSync('Temp',{recursive:true});
  const dir=fs.mkdtempSync('Temp/rtsp-');
  const cert=dir+'/local.pem', key=dir+'/key.pem';
  let server;
  try {
    if (client) {
      fs.writeFileSync(dir+'/mediamtx.yml',[
        'rtspAddress: 127.0.0.1:18554','rtspTransports: [udp, tcp]',
        'rtpAddress: 127.0.0.1:18000','rtcpAddress: 127.0.0.1:18001',
        'moq: false','rtmp: false','hls: false','webrtc: false','srt: false','paths:','  all_others:',''
      ].join('\n'));
      server=start(process.env.MEDIAMTX||'mediamtx',[dir+'/mediamtx.yml'],50000);
      await sleep(700);
      assert.equal(server.exitCode,null,server.log);
    } else {
      if(secure && !schannel) {
        const gen=start('openssl',['req','-x509','-newkey','rsa:2048','-nodes','-days','1',
          '-subj','/CN=localhost','-addext','subjectAltName=IP:127.0.0.1','-out',cert,'-keyout',key]);
        assert.equal(await gen.done,0,gen.log);
        const auth=start(process.execPath,['Tests/rtsp-auth.cjs',process.argv[4]||'Bin/linux/RtspRelayConsole',cert,key]);
        assert.equal(await auth.done,0,auth.log);
        console.log(auth.log.trim());
      }
      server=start(executable,[String(port),'45',...(schannel?[process.argv[4],'-']:secure?[cert,key]:[])],50000);
      await ready(server);
      if(schannel){
        const tls=require('node:tls');
        const socket=tls.connect({port,host,ca:fs.readFileSync(process.argv[5])});
        socket.setTimeout(3000,()=>socket.destroy(Error('RTSPS timeout')));
        try {
          await once(socket,'secureConnect');
          assert(socket.authorized);
          socket.write('OPTIONS '+root+'test RTSP/1.0\r\nCSeq: 1\r\n\r\n');
          assert(String((await once(socket,'data'))[0]).startsWith('RTSP/1.0 200'));
        } finally {socket.destroy();}
        console.log('Verified Schannel control PASS');
      }
    }
    for (const mode of (secure?['tcp']:['tcp','udp'])) {
      const pub=start(ffmpeg,['-hide_banner','-v','error','-re','-f','lavfi','-i','testsrc2=size=480x270:rate=20',
        '-f','lavfi','-i','sine=sample_rate=48000:frequency=440','-t','15','-c:v','libx264','-preset','ultrafast',
        '-tune','zerolatency','-profile:v','baseline','-level','3.1','-g','20','-c:a','libopus','-f','rtsp',
        '-rtsp_transport',mode,root+'test']);
      await sleep(1250);
      assert.equal(pub.exitCode,null,pub.log);
      if(!client && !secure && mode==='tcp') await controls();
      const relayPath=process.argv[4]||'Bin/linux/RtspRelayConsole';
      if(secure && !schannel) {
        const bad=start(relayPath,[mode,String(port),'']);
        assert.notEqual(await bad.done,0,bad.log);
        console.log('Untrusted TLS rejected');
      }
      const relay=secure&&!schannel?start(relayPath,[mode,String(port),cert]):client && start(executable,[mode,String(port)]);
      if(relay) await ready(relay);
      const play=start(ffmpeg,['-v','error','-rtsp_transport',mode,'-analyzeduration','500000','-threads','1',
        '-i',root+(relay?'return':'test'),'-map','0:v:0','-frames:v','35','-f','framemd5',dir+'/'+mode+'.video',
        '-map','0:a:0','-ac','1','-ar','48000','-t','1.5','-f','s16le',dir+'/'+mode+'.audio'],12000);
      assert.equal(await play.done,0,play.log);
      const video=fs.readFileSync(dir+'/'+mode+'.video','utf8');
      assert.equal(video.match(/^0,/gm)?.length,35);
      const pcm=fs.readFileSync(dir+'/'+mode+'.audio');
      assert(pcm.length>=96000,'Short audio');
      let re=0,im=0;
      for(let i=0;i<48000;i++){
        const s=pcm.readInt16LE(pcm.length-96000+i*2);
        re+=s*Math.cos(i*2*Math.PI*440/48000);
        im+=s*Math.sin(i*2*Math.PI*440/48000);
      }
      assert(Math.hypot(re,im)/24000>100,'Missing audio tone');
      if(relay) assert.equal(await relay.done,0,relay.log);
      pub.kill();
      await pub.done;
      await sleep(300);
      console.log(process.argv[2],mode,'35 frames and 440 Hz PASS');
    }
  } finally {
    for(const child of children) child.kill();
    await Promise.all([...children].map(proc=>proc.done));
    fs.rmSync(dir,{recursive:true,force:true});
  }
}
run().catch(e=>{console.error(e);process.exitCode=1;});
