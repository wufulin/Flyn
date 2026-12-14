const fs=require('node:fs'),http=require('node:http'),{execFile}=require('node:child_process');
process.chdir(__dirname);
const html=fs.readFileSync('../Flyn.html','utf8');
const check=`<img hidden src="/hold"><script>
const result=[];
function sample(k){
 const b=active().el.getBoundingClientRect();
 const top=document.elementFromPoint(b.x+b.width/2,b.y+b.height/2);
 result.push({k,t:Math.round(performance.now()),page:S.page,playing:motion.length,progress:motion[0]?.currentTime,cleared:ghostClip.hidden&&pageGhost.children.length===0,hit:top?.matches('.screen')||false});
}
function step(){
 if(!ready){setTimeout(step,20);return}
 sample('start');
 viewport.dispatchEvent(new WheelEvent('wheel',{deltaY:74,cancelable:true}));
 setTimeout(()=>sample('in motion'),130);
 setTimeout(()=>{sample('settled');viewport.dispatchEvent(new WheelEvent('wheel',{deltaX:-72,cancelable:true}))},630);
 setTimeout(()=>{sample('returned');const report=document.createElement('pre');report.id='live';report.textContent=JSON.stringify(result);document.body.appendChild(report)},1300)
}
setTimeout(step,160)
</script></body>`;
const server=http.createServer((req,res)=>{
 if(req.url==='/hold'){setTimeout(()=>{res.writeHead(204);res.end()},2250);return}
 if(req.url!=='/'){res.writeHead(404);res.end();return}
 res.writeHead(200,{'content-type':'text/html; charset=utf-8'});res.end(html.replace('</body>',()=>check))
});
server.listen(0,'127.0.0.1',()=>{
 const args=['--headless','--disable-background-networking','--disable-extensions','--disable-sync','--no-first-run','--disable-gpu','--window-size=1440,900','--dump-dom','http://127.0.0.1:'+server.address().port+'/'];
 execFile(process.argv[2],args,{timeout:9600,maxBuffer:8500000},(err,out)=>{
  server.close();
  if(err)throw err;
  const results=JSON.parse(out.match(/<pre id="live">([^<]+)<\/pre>/)[1]);console.log(results);
  fs.writeFileSync('live.json',JSON.stringify(results,null,2));
  const [start,moving,next,back]=results;
  if(start.page!==0||!start.hit||moving.page!==1||!moving.playing||moving.progress<=0||!next.cleared||next.playing||!next.hit||next.page!==1||back.page!==0||!back.cleared||!back.hit)process.exitCode=1
 })
});
