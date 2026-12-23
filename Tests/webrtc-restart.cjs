// Inject into Chromium for either side of a bundled ICE restart.
module.exports = () => {
  window.restartFragment = async pc => {
    for(let i=0;i<100 && pc.iceGatheringState!=='complete';i++)
      await new Promise(resolve=>setTimeout(resolve,30));
    const lines=pc.localDescription.sdp.split('\r\n');
    const first=prefix=>lines.find(line=>line.startsWith(prefix));
    return [...['a=group:BUNDLE ','a=ice-options:','a=ice-pacing:','a=ice-lite','a=ice-ufrag:',
      'a=ice-pwd:','m=','a=mid:'].map(first).filter(Boolean),
      ...lines.filter(line=>line.startsWith('a=candidate:')),'a=end-of-candidates',''].join('\r\n');
  };
  window.applyRestart = async (pc,body,type) => {
    const lines=body.split('\r\n');
    const sdp=pc.remoteDescription.sdp.split('\r\n').filter(line=>
      !/^a=(candidate:|end-of-candidates)/.test(line));
    for (const prefix of ['a=ice-ufrag:','a=ice-pwd:']) {
      const current=lines.find(line=>line.startsWith(prefix));
      if(!current || sdp.includes(current)) throw Error('Expected fresh ICE credentials');
      sdp.forEach((line,i)=>{if(line.startsWith(prefix)) sdp[i]=current;});
    }
    const mid=lines.find(line=>line.startsWith('a=mid:'));
    if(!mid || !sdp.includes(mid)) throw Error('Missing restart MID');
    sdp.splice(sdp.indexOf(mid)+1,0,...lines.filter(line=>/^a=(candidate:|end-of-candidates)/.test(line)));
    await pc.setRemoteDescription({type,sdp:sdp.join('\r\n')});
  };
};
