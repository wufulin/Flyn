const fs=require('node:fs'),{spawnSync}=require('node:child_process'),{pathToFileURL}=require('node:url'),path=require('node:path');
process.chdir(__dirname);
const html=fs.readFileSync('../Flyn.html','utf8'),script=['checks.js','gestures.js','onboarding.js'].map(f=>fs.readFileSync(f,'utf8')).join('\n');
const expected='data:image/png;base64,'+fs.readFileSync('../Source/assets/icon.png').toString('base64');
const tag='<script>const approvedLogo='+JSON.stringify(expected)+';'+script+'</script></body>';
// A previous preview could have saved a different icon. Exercise that path on an isolated fixture.
const legacy='<script>localStorage.setItem("flyn.preview.v1", JSON.stringify({icon:"C",factor:4}));</script>';
fs.writeFileSync('test.html',html.replace('<head>',()=>'<head>'+legacy).replace('</body>',()=>tag));
const reports=[];
for(const dims of process.argv.slice(3)){
 const r=spawnSync(process.argv[2],['--headless',...(process.env.REDUCED?['--force-prefers-reduced-motion']:[]),'--disable-background-networking','--hide-scrollbars','--no-first-run','--disable-sync','--disable-gpu','--disable-extensions','--window-size='+dims,'--virtual-time-budget=8500','--dump-dom',pathToFileURL(path.resolve('test.html')).href+'#icons'],{maxBuffer:8*1024*1024,timeout:22000,encoding:'utf8'});
 const result=r.stdout?.match(/<pre id="results">([^<]+)<\/pre>/);
 if(!result){console.log('No results',dims,r.status,r.stderr?.slice(-300));process.exitCode=1;continue}
 const out=JSON.parse(result[1]);console.log(JSON.stringify(out));reports.push(out);
 if(out.errors.length)process.exitCode=1;
}
fs.writeFileSync(process.env.REDUCED?'reduced.json':'report.json',JSON.stringify(reports,null,2));
