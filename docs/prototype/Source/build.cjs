const fs=require('node:fs');
process.chdir(__dirname);
const read=f=>fs.readFileSync(f,'utf-8');
const scripts=['symbols','phones','apps','layout','controls','onboarding','paging','events'].map(f=>read(f+'.js')).join('\n');
const assets={};
for(const [name,ext] of [['walls','webp'],['travel','webp'],['lake','jpg'],['icon','png']]) {
 assets[name]='data:image/'+(ext==='jpg'?'jpeg':ext)+';base64,'+fs.readFileSync('assets/'+name+'.'+ext).toString('base64');
}
const head='const artwork={walls:'+JSON.stringify(assets.walls)+',travel:'+JSON.stringify(assets.travel)+'};';
new Function(head+scripts);
const result=read('shell.html').replace('/*STYLE*/',()=>read('studio.css')).replace('/*SCRIPTS*/',()=>head+'\n'+scripts).replaceAll('@MARK@',()=>assets.icon).replace('@LAKE@',()=>assets.lake);
fs.writeFileSync('../Flyn.html',result);
