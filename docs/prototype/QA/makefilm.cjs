const fs=require('node:fs'),path=require('node:path'),{spawn,spawnSync}=require('node:child_process'),{pathToFileURL}=require('node:url');
process.chdir(__dirname);
const html=fs.readFileSync('../Flyn.html','utf8'),framecode=fs.readFileSync('film.js','utf8');
fs.writeFileSync('movie.html',html.replace('</body>',()=>'<script>'+framecode+'</script></body>'));
if(process.argv[2]==='prepare')process.exit(0);
const folder=fs.mkdtempSync(path.join(process.cwd(),'frames-'));
const frames=[],jobs=[];
for(const [name,end] of [['tile',21],['focus',21],['wall',37]]){
 for(let j=-1;j<=end;j++){
  const key=name+'_'+j;
  const file=path.join(folder,key+'.png');
  jobs.push({key,file});
  const count=j===-1?66:j===end?74:1;
  for(let r=0;r<count;r++)frames.push(file)
 }
}
async function worker(){
 while(jobs.length){
  const {file,key}=jobs.shift();
  const args=['--headless','--no-first-run','--disable-background-networking','--hide-scrollbars','--disable-sync','--disable-extensions','--disable-gpu','--run-all-compositor-stages-before-draw','--virtual-time-budget=1300','--window-size=1440,900','--screenshot='+file,pathToFileURL(path.resolve('movie.html')).href+'#'+key];
  await new Promise((resolve,reject)=>{
    const child=spawn(process.argv[2],args,{stdio:'ignore',timeout:11000});
    child.once('error',reject);child.once('exit',code=>code===0?resolve():reject(Error(key+' failed, '+code)))
  })
 }
}
Promise.all([worker(),worker()]).then(()=>{
  frames.forEach((file,i)=>fs.linkSync(file,path.join(folder,String(i).padStart(4,'0')+'.png')));
  const out=spawnSync('ffmpeg',['-hide_banner','-loglevel','error','-y','-framerate','60','-i',path.join(folder,'%04d.png'),'-c:v','libx264','-threads','4','-crf','16','-pix_fmt','yuv420p','-movflags','+faststart','../Previews/08-Swipe.mp4'],{stdio:'inherit',timeout:90000});
  if(out.status)throw Error('Encoding failed');
  console.log(folder,frames.length,'frames')
});
