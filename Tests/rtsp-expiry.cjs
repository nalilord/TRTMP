const assert = require('node:assert/strict');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const net = require('node:net');
const dgram = require('node:dgram');

async function run(){
  const host='127.0.0.1', port=18556;
  const root='rtsp://'+host+':'+port+'/live/';
  const server=spawn(process.argv[2]||'Bin/linux/RtspServerConsole',[String(port),'10'],
    {timeout:12000,env:{...process.env,TRTMP_RTSP_SHORT_TIMEOUT:'1'}});
  let sock;
  try {
    assert(String((await once(server.stdout,'data'))[0]).includes('Ready'));
    const body=['v=0','c=IN IP4 127.0.0.1','m=audio 0 RTP/AVP 111',
      'a=rtpmap:111 opus/48000/2','a=control:trackID=0',''].join('\r\n');
    let seq=0, buf='';
    async function call(method,path,status,headers='',payload=''){
      sock.write(method+' '+root+path+' RTSP/1.0\r\nCSeq: '+ ++seq+'\r\n'+headers+
        'Content-Length: '+payload.length+'\r\n\r\n'+payload);
      while(!buf.includes('\r\n\r\n')) buf+=String((await once(sock,'data'))[0]);
      const head=buf;
      buf='';
      assert(head.startsWith('RTSP/1.0 '+status+' '),head);
      return head;
    }
    const announce=path=>call('ANNOUNCE',path,path==='test'?200:403,'Content-Type: application/sdp\r\n',body);
    for(let i=0;i<2;i++){
      sock=net.connect(port,host);
      sock.setTimeout(3500,()=>sock.destroy(Error('Timeout')));
      await once(sock,'connect');
      await call('DESCRIBE','private',404);
      await announce('private');
      await announce('test');
      const setup=await call('SETUP','test/trackID=0',200,
        'Transport: RTP/AVP;unicast;client_port=18800-18801;mode=record\r\n');
      const ports=/server_port=(\d+)-(\d+)/.exec(setup);
      const session=/Session: ([^;]+);timeout=1/.exec(setup)[1];
      await call('RECORD','test',200,'Session: '+session+'\r\n');
      const start=Date.now();
      await once(sock,'end');
      assert(Date.now()-start>=850);
      for(const port of ports.slice(1)){
        const udp=dgram.createSocket('udp4');
        try {
          udp.bind(Number(port),host);
          await once(udp,'listening');
        } finally {udp.close();}
      }
    }
    console.log('RTSP authorization, session expiry, route and UDP reuse PASS');
  } finally { sock?.destroy(); server.kill(); }
}
run().catch(e=>{console.error(e);process.exitCode=1;});
