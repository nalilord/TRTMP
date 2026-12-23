const assert = require('node:assert/strict');
const dgram = require('node:dgram');
const fs = require('node:fs');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const sleep = n=>new Promise(resolve=>setTimeout(resolve,n));

function report(type,ssrc,media,count) {
  const size=type===200?28:32;
  const b=Buffer.alloc(size+16);
  b[0]=type===200?128:129;
  b[1]=type;
  b.writeUInt16BE(size/4-1,2);
  b.writeUInt32BE(ssrc,4);
  if (type===200) {
    const ms=Date.now();
    b.writeUInt32BE(Math.floor(ms/1000)+2208988800,8);
    b.writeUInt32BE(Math.floor(ms%1000*4294967296/1000),12);
    b.writeUInt32BE(count*960,16);
    b.writeUInt32BE(count,20);
    b.writeUInt32BE(count*3,24);
  } else {
    b.writeUInt32BE(media,8);
    b.writeUInt32BE(count,16);
  }
  b.set([129,202,0,3],size);
  b.writeUInt32BE(ssrc,size+4);
  b.set([1,4,109,117,120,49],size+8);
  return b;
}

async function run() {
  const port=Number(process.env.RTP_PORT||19868);
  const host='127.0.0.1';
  const sender=dgram.createSocket('udp4');
  const receiver=dgram.createSocket('udp4');
  fs.mkdirSync('Temp',{recursive:true});
  const dir=fs.mkdtempSync('Temp/rtp-mux-');
  let child;
  try {
    let count=0, sr=0, rr=0, lastTS, lastSeq;
    sender.bind(port+2,host);
    await once(sender,'listening');
    receiver.bind(port+6,host);
    await once(receiver,'listening');
    sender.on('message',(b,r)=>{
      assert.equal(r.port,port);
      assert.equal(b[1],201);
      assert.equal(b.readUInt32BE(8),1234);
      assert.equal(b[33],202);
      ++rr;
    });
    receiver.on('message',(b,r)=>{
      assert.equal(r.port,port+4);
      if (b[1]===200) {
        assert.equal(b[29],202);
        assert(b.readUInt32BE(20)>0);
        ++sr;
        return;
      }
      assert.equal(b[1]&127,110);
      assert.deepEqual([...b.subarray(12)],[248,255,254]);
      const ts=b.readUInt32BE(4);
      const seq=b.readUInt16BE(2);
      if (count) {
        assert.equal((ts-lastTS)>>>0,960);
        assert.equal((seq-lastSeq)&65535,1);
      }
      lastTS=ts;
      lastSeq=seq;
      if (++count%25===0) receiver.send(report(201,9000,b.readUInt32BE(8),seq),port+4,host);
    });
    fs.writeFileSync(dir+'/in.sdp',['v=0','o=- 0 0 IN IP4 '+host,'s=probe','c=IN IP4 '+host,
      't=0 0','m=audio '+port+' RTP/AVP 97','a=rtpmap:97 opus/48000/2','a=rtcp-mux',''].join('\r\n'));
    child=spawn(process.argv[2]||'Bin/linux/RtpLoopbackConsole',[dir+'/in.sdp',dir+'/out.sdp'],
      {timeout:14000,stdio:['ignore','pipe','inherit']});
    const done=once(child,'exit');
    let log='';
    child.stdout.on('data',b=>log+=b);
    for(let i=0;i<100 && !log.includes('Ready');i++) await sleep(20);
    assert(log.includes('Ready'));
    assert(fs.readFileSync(dir+'/out.sdp','utf8').includes('a=rtcp-mux'));
    for(let i=0;i<200;i++) {
      if (!i) sender.send(report(200,1234,0,i),port,host);
      const b=Buffer.from([128,97,0,0,0,0,0,0,0,0,4,210,248,255,254]);
      b.writeUInt16BE(i,2);
      b.writeUInt32BE(i*960,4);
      sender.send(b,port,host);
      await sleep(20);
    }
    assert.equal((await done)[0],0);
    assert.match(log,/RR=[1-9]/);
    assert.equal(count,200);
    assert(sr>=2 && rr>=1);
    console.log(log.trim(), 'mux PASS', {count,sr,rr});
  } finally {
    if (child && child.exitCode===null) child.kill();
    sender.close();
    receiver.close();
    fs.rmSync(dir,{recursive:true,force:true});
  }
}
run().catch(e=>{console.error(e);process.exitCode=1;});
