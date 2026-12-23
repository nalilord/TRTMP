const assert = require('node:assert/strict');
const {spawn} = require('node:child_process');
const {once} = require('node:events');
const {createHash,randomBytes} = require('node:crypto');
const net = require('node:net');
const tls = require('node:tls');
const fs = require('node:fs');
const hash = text=>createHash('sha256').update(text).digest('hex');

async function challenge(kind, cert, key) {
  const requests=[];
  const nonce=randomBytes(16).toString('hex');
  const password=randomBytes(16).toString('hex');
  function accept(socket){
    socket.on('error',()=>{});
    let buf='';
    socket.on('data',data=>{
      buf+=data;
      if(!buf.includes('\r\n\r\n')) return;
      const seq=/CSeq: (\d+)/i.exec(buf)[1];
      requests.push(buf);
      buf='';
      socket.write('RTSP/1.0 401 Unauthorized\r\nCSeq: '+seq+'\r\nWWW-Authenticate: '+kind+
        ' realm="loop", nonce="'+nonce+'", algorithm=SHA-256, qop="auth"\r\n\r\n');
    });
  }
  const server=cert ? tls.createServer({cert:fs.readFileSync(cert),key:fs.readFileSync(key)},accept)
    :net.createServer(accept);
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  try {
    const port=String(server.address().port);
    const child=spawn(process.argv[2]||'Bin/linux/RtspRelayConsole',['tcp',port,...(cert?[cert]:[])],
      {timeout:8000,env:{...process.env,TRTMP_RTSP_USER:'camera',TRTMP_RTSP_PASSWORD:password}});
    let log='';
    for(const pipe of [child.stdout,child.stderr]) pipe.on('data',b=>log+=b);
    const [code]=await once(child,'close');
    assert(code!==0 && code!==null && !log.includes(password) && !log.includes(nonce));
    assert.equal(requests.length,kind==='Basic' && !cert?1:2);
    assert(!requests[0].includes('Authorization:'));
    if(requests[1]){
      const auth=/Authorization: (.*)\r/.exec(requests[1])[1];
      assert(!log.includes(auth));
      assert(requests[1].includes('CSeq: 2\r'));
      if(kind==='Digest'){
        const uri='rtsp://127.0.0.1:'+port+'/live/test';
        const cnonce=/cnonce="([a-f0-9]+)"/i.exec(auth)[1];
        const expected=hash([hash('camera:loop:'+password),nonce,'00000001',cnonce,'auth',hash('OPTIONS:'+uri)].join(':'));
        assert(auth.includes('response="'+expected+'"'));
      } else assert(auth==='Basic '+Buffer.from('camera:'+password).toString('base64'));
    }
    console.log(kind,cert?'verified TLS':'plain','challenge policy PASS');
  } finally {server.close();}
}

(async()=>{
  await challenge('Digest');
  await challenge('Basic');
  if(process.argv[3]) await challenge('Basic',process.argv[3],process.argv[4]);
})().catch(err=>{console.error(err);process.exitCode=1;});
