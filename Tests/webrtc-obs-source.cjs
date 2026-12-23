// Create a disposable OBS profile and scene. Never open the user's collection.
const fs=require('node:fs');
const path=require('node:path');
const {spawn}=require('node:child_process');

module.exports=function(executable,dir,port,token){
  const home=path.resolve(dir,'obs-home');
  const root=path.join(home,'.config','obs-studio');
  const profile=path.join(root,'basic','profiles','Fixture');
  const scenes=path.join(root,'basic','scenes');
  fs.mkdirSync(profile,{recursive:true});
  fs.mkdirSync(scenes);
  const write=(file,data)=>fs.writeFileSync(file,typeof data==='string'?data:JSON.stringify(data),{mode:0o600});
  write(path.join(root,'global.ini'),`[General]
FirstRun=false
LastVersion=503448323
[Basic]
Profile=Fixture
ProfileDir=Fixture
SceneCollection=Fixture
SceneCollectionFile=Fixture
`);
  write(path.join(profile,'basic.ini'),`[General]
Name=Fixture
[Output]
Mode=Advanced
[AdvOut]
Encoder=obs_x264
AudioEncoder=ffmpeg_aac
TrackIndex=1
Track1Bitrate=128
[Video]
BaseCX=480
BaseCY=270
OutputCX=480
OutputCY=270
FPSType=1
FPSInt=20
[Audio]
SampleRate=44100
ChannelSetup=Stereo
`);
  write(path.join(profile,'streamEncoder.json'),{rate_control:'CBR',bitrate:800,keyint_sec:1,
    preset:'ultrafast',profile:'baseline',tune:'zerolatency',x264opts:'bframes=0 level=3.1'});
  write(path.join(profile,'service.json'),{type:'rtmp_custom',
    settings:{server:'rtmp://127.0.0.1:'+port+'/live',key:'camera?token='+token}});
  const file=process.env.TRTMP_OBS_PATTERN;
  if(!file || !path.isAbsolute(file)) throw Error('Set TRTMP_OBS_PATTERN to a synthetic video file');
  write(path.join(scenes,'Fixture.json'),{name:'Fixture',current_scene:'Fixture',current_program_scene:'Fixture',
    sources:[
      {name:'Pattern',id:'ffmpeg_source',settings:{local_file:file,is_local_file:true,looping:true}},
      {name:'Fixture',id:'scene',settings:{items:[{name:'Pattern',id:1,visible:true}]}}
    ]});
  return spawn(executable,['--profile','Fixture','--collection','Fixture','--startstreaming',
    '--disable-shutdown-check','--disable-missing-files-check'],{stdio:'ignore',timeout:45000,
    env:{...process.env,HOME:home,XDG_CONFIG_HOME:path.join(home,'.config')}});
};
