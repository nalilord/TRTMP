const {spawn}=require('node:child_process');
const {randomBytes}=require('node:crypto');
const {once}=require('node:events');
const assert=require('node:assert/strict');

async function run(){
  const [fixture,command,provider]=process.argv.slice(2);
  if(!provider) throw Error('Pass loopback TURN fixture, WebRtcClientProbe and provider library');
  const password=randomBytes(18).toString('hex');
  const env={...process.env,TRTMP_TEST_TURN_PASSWORD:password,RELAY_ONLY:'1'};
  const server=spawn(fixture,[],{env,stdio:['ignore','pipe','inherit'],timeout:60000});
  try {
    const [line]=await Promise.race([once(server.stdout,'data'),once(server,'exit')]);
    const address=String(line).trim();
    assert.match(address,/^127\.0\.0\.1:[0-9]+$/);
    env.TRTMP_TEST_LOOPBACK_PORT=address.split(':')[1];
    env.ICE_SERVER='turn:probe:'+password+'@'+address;
    const probe=spawn(process.execPath,[require.resolve('./webrtc-client-probe.cjs'),'--video',command,provider],
      {env,stdio:'inherit',timeout:35000});
    const [code]=await once(probe,'exit');
    assert.equal(code,0);
  } finally {
    server.kill();
  }
}
run().catch(error=>{console.error(error);process.exitCode=1;});
