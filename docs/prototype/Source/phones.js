// All device drawing coordinates use a common 390-point width. Native pixel coordinates stay per device.
const walls=new Image(), travel=new Image();
function preload(img,src){return new Promise((resolve,reject)=>{img.onload=resolve;img.onerror=reject;img.src=src})}
const examples=[
 ['iPhone 15 Pro','ios',1179,2556,'home',0],['Pixel 9 Pro','android',1280,2856,'home',1],
 ['iPhone Air','ios',1260,2736,'photos',0],['Galaxy S25','android',1080,2340,'home',2],
 ['iPhone 14','ios',1170,2532,'music',1],['Xiaomi 15','android',1200,2670,'maps',1],
 ['Pixel 8','android',1080,2400,'music',2],['iPhone 13','ios',1170,2532,'home',3],
 ['OnePlus 13','android',1440,3168,'photos',3],['iPhone SE','ios',750,1334,'settings',0],
 ['Galaxy S24','android',1080,2340,'home',4],['iPhone 16','ios',1179,2556,'home',0]];
const titles={home:"主屏幕",photos:"照片",music:"音乐",maps:"地图",settings:"设置",clock:"时钟",weather:"天气",calendar:"日历",notes:"备忘录",phone:"电话",camera:"相机",messages:"信息",mail:"邮件",calc:"计算器",apps:"应用",search:"搜索",health:"健康",files:"文件",record:"录音机",gallery:"相册",info:"照片信息"};
function device(i,model=i%12){
 const [n,os,w,h,app,art]=examples[model];
 return {id:i,name:n+(i>=12?' · '+(Math.floor(i/12)+1):''),os,nw:w,nh:h,landscape:false,get w(){return this.landscape?this.nh:this.nw},get h(){return this.landscape?this.nw:this.nh},app,art,ios:os==='ios',online:i!==11,display:0,
  connection:[0,2,4,7,8,10].includes(model)?'wifi':'usb',photo:app==='photos'?art:0,hearts:new Set(),hits:[],history:[],prefs:[false,true,true,true,false],
  note:'',day:14,track:art===2?2:0,playing:false,progress:84,number:'',result:'0',op:'',before:null,resetDigit:false,mapPin:[216,472],mapZoom:1};
}
const devices=examples.map((_,i)=>device(i));
const blue='#0679ff', ink='#141518',white='#fff',black='#000',gray='#85858d',tau=2*Math.PI;
let c,d,H;
function rect(x,y,w,h,r,color,stroke,lineWidth=1){
 c.beginPath();c.roundRect(x,y,w,h,r);if(color){c.fillStyle=color;c.fill()}if(stroke){c.strokeStyle=stroke;c.lineWidth=lineWidth;c.stroke()}
}
function disk(x,y,r,f,s,w=1){c.beginPath();c.arc(x,y,r,0,tau);if(f){c.fillStyle=f;c.fill()}if(s){c.lineWidth=w;c.strokeStyle=s;c.stroke()}}
function path(p,f,s,w=1){const a=new Path2D(p);if(f){c.fillStyle=f;c.fill(a)}if(s){c.strokeStyle=s;c.lineWidth=w;c.stroke(a)}}
function seg(x,y,x1,y1,color,width){path(`M${x} ${y} L${x1} ${y1}`,null,color,width)}
function txt(t,x,y,size=15,color=ink,weight=500,align='center',max=390){
 c.font=`${weight} ${size}px -apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif`;
 c.fillStyle=color;c.textAlign=align;c.textBaseline='middle';c.fillText(t,x,y,max)
}
function glyph(n,x,y,size=24,col=ink,stroke=1.8,fill){
 c.save();c.translate(x-size/2,y-size/2);c.scale(size/24,size/24);path(paths[n],fill,col,stroke);c.restore()
}
function gradient(y,h,...colors){const g=c.createLinearGradient(0,y,0,y+h);colors.forEach((k,i)=>g.addColorStop(i/(colors.length-1),k));return g}
function hit(x,y,w,h,key){d.hits.push({x,y,w,h,key})}
function image(id,x,y,w,h,r=0,wall=false){
 const source=wall?walls:travel,cols=wall?3:2,sw=source.width/cols,sh=source.height/(wall?1:2);
 const ratio=Math.max(w/(sw-4),h/(sh-4)),sx=sw*(id%cols+.5)-w/(2*ratio),sy=sh*(Math.floor(id/cols)+.5)-h/(2*ratio);
 c.save();if(r){c.beginPath();c.roundRect(x,y,w,h,r);c.clip()}
 c.drawImage(source,sx,sy,w/ratio,h/ratio,x,y,w,h);c.restore()
}
function wallpaper(){
 c.save();if(d.art>2)c.filter=`hue-rotate(${d.art===3?92:105}deg)`;
 image(d.art===3?0:d.art===4?2:d.art,0,0,390,H,0,true);c.restore();
 if(d.art===1||d.art===2)rect(0,0,390,H,0,'#fff2')
}
function status(light=false){
 const t=light?white:'#0b0c0f';
 txt('9:41',61,30,17,t,670);
 if(d.ios&&!d.name.startsWith('iPhone SE')){
  const old=/iPhone 1[34]/.test(d.name);
  rect(old?114:136,old?-14:12,old?162:118,old?47:34,18,black);disk(old?251:235,old?15:29,7,'#060710');disk(old?250:234,old?14:28,3,'#12152b')
 }else if(!d.ios){disk(195,25,9,black);disk(195,25,4,'#14141a')}
 for(let i=0;i<4;i++)rect(290+5*i,36-(6+i*3),3.6,6+i*3,1.4,t);
 glyph('wifi',322,29,19,t,2.7);
 rect(337,23,24,12.5,3,null,light?'#ffffff99':'#0b0c0f99',1.1);rect(339,25,18,8.5,1.8,t);rect(362.5,27,2,5,1,t);
}
function bar(light=false){
 const col=light?'#ffffffed':'#111';
 if(d.name.startsWith('Galaxy')){
  for(let i=-1;i<=1;i++)seg(92+5*i,H-34,92+5*i,H-20,col,2.4);
  rect(187,H-35,16,16,5,null,col,2.2);glyph('left',298,H-27,23,col,2.3)
  hit(0,H-53,130,53,'apps');hit(260,H-53,130,53,'back');hit(130,H-53,130,53,'home')
 }else{
  rect(d.ios?128:146,H-15,d.ios?134:98,d.ios?5.3:4,4,col);hit(0,H-34,390,34,'home')
 }
}
function sun(x,y,r=11,rays=false){
 if(rays)for(let i=0;i<8;i++){const a=i*tau/8;seg(x+Math.cos(a)*r*1.34,y+Math.sin(a)*r*1.34,x+Math.cos(a)*r*1.72,y+Math.sin(a)*r*1.72,'#ffca20',2.5)}
 disk(x,y,r,'#ffce16')
}
function cloud(x,y,k=1){
 c.save();c.translate(x,y);c.scale(k,k);disk(0,-3,10,white);disk(-10,1,6.8,white);disk(9,0,7.8,white);rect(-10,-2,20,9.8,4,white);c.restore()
}
function clock(x,y,r,pixel=false){
 c.save();c.translate(x,y);c.scale(r/100,r/100);
 if(pixel){
  c.beginPath();for(let i=0;i<360;i++){let a=i*Math.PI/180,u=97+3*Math.cos(12*a);c.lineTo(u*Math.cos(a),u*Math.sin(a))}c.closePath();c.fillStyle='#ffece2ee';c.fill();
 }else disk(0,0,98,white);
 for(let i=0;i<12;i++){
   const a=i*tau/12;
   if(pixel){seg(Math.sin(a)*75,Math.cos(a)*75,Math.sin(a)*84,Math.cos(a)*84,'#cc8365',2.4)}
   else txt(i||12,Math.sin(a)*75,-Math.cos(a)*75,22,ink,650)
 }
 const col=pixel?'#58372d':ink;
 seg(0,0,-43,-17,col,pixel?7:9);seg(0,0,-61,28,col,pixel?6:7);seg(0,-8,-14,68,'#ee5b24',pixel?1.5:3);disk(0,0,5,col);disk(0,0,2.5,'#ff6d27');c.restore()
}
const iconColors={video:['#59f881','#00bd29'],podcast:['#ed74fa','#932cd7'],photos:['#fff','#fafafa'],maps:['#fff','#f6f6f7'],phone:['#57f27b','#00bd2a'],camera:['#eceef0','#9b9c9f'],clock:['#18191c','#050508'],mail:['#0070fc','#4bcfff'],settings:['#d8d9de','#9899a0'],notes:['#fff','#f1f1ef'],music:['#ff6675','#fa153f'],weather:['#0078fc','#5bcaff'],messages:['#66f77f','#00c523'],calendar:['#fff','#f5f5f5'],calc:['#555558','#141416'],health:['#fff','#fff'],files:['#fff','#eef4ff'],search:['#fff','#fff']};
function icon(name,x,y,size=60,label=true,color=white){
 c.save();c.translate(x,y);c.scale(size/60,size/60);
 const and=!d.ios,flat=and&&!d.name.startsWith('Galaxy'),r=flat?30:14,bg=iconColors[name]||['#55bafa','#186af9'];
 c.shadowColor='#0002';c.shadowBlur=6;c.shadowOffsetY=2;
 rect(-30,-30,60,60,r,flat?white:gradient(-30,60,...bg));c.shadowColor='transparent';
 c.clip();rect(-30,-30,60,60,r,null,'#fff4',1.6);
 switch(name){
 case 'photos':
  if(and){
   if(flat){['#fbbc04','#ea4335','#4285f4','#34a853'].forEach((k,i)=>{c.rotate(i?Math.PI/2:0);c.beginPath();c.arc(-10,0,10,Math.PI,2*Math.PI);c.fillStyle=k;c.fill()})}
   else{rect(-30,-30,60,60,0,gradient(-30,60,'#fc6376','#e00053'));for(let j=0;j<6;j++){c.rotate(tau/6);rect(-5,-22,10,18,6,white)}disk(0,0,3,white)}
  }else{
   ['#ff9618','#ffc405','#8ec932','#19be89','#328cf7','#6f58d0','#ee488a','#fa4b3a'].forEach(k=>{rect(-6.5,-25,13,23,7,k+'df');c.rotate(tau/8)})
  }break;
 case 'phone':glyph('phone',0,0,39,flat?'#2876f8':white,1,flat?'#2876f8':white);break;
 case 'messages':{let col=flat?'#3080ff':white;path('M-14 16L-19 21L-8 18C21 22 30 -11 8 -17C-14 -24 -33 1 -14 16Z',col);if(and)for(let j=-1;j<=1;j++)disk(j*8,0,2.3,flat?white:blue);break}
 case 'camera':rect(-22,-14,44,31,7,'#222328');rect(-11,-19,22,10,3,'#222328');disk(0,1,13,black,'#575960',2);disk(0,1,9,'#111423');disk(1,0,6,'#233151');disk(-2,-3,2,'#849cc9');disk(16,-8,2,'#f4d497');break;
 case 'video':rect(-21,-14,31,28,7,white);path('M12 -7L21 -13Q23 -14 23 -10V11Q23 15 20 13L12 7Z',white);break;
 case 'podcast':disk(0,0,22,null,white,3);disk(0,0,15,null,white,2.8);disk(0,-4,6,white);rect(-8,3,16,23,7,'#b338de');rect(-5.3,4,10.6,19,6,white);break;
 case 'clock':clock(0,0,flat?21:27);break;
 case 'settings':
  if(and){glyph('gear',0,0,44,'#555c75',2,'#69728f');disk(0,0,7,white)}
  else{
   disk(0,0,26,'#2b2c31','#717277',1);
   for(let i=0;i<36;i++){seg(0,-24,0,-19,'#d5d5d9',1.4);c.rotate(tau/36)}
   disk(0,0,16,null,'#aaaab2',4);for(let i=0;i<3;i++){seg(0,0,0,-15,'#aaaab2',4);c.rotate(tau/3)}
   disk(0,0,8,'#292a2d','#c0c0c5',3)
  }break;
 case 'mail':if(and){path('M-19 14V-13L0 2 19 -13V14',null,'#ed4d43',6);seg(-19,-6,-19,14,'#357def',6);seg(19,-6,19,14,'#20b068',6);seg(19,-12,19,-5,'#ffba16',6)}
  else{rect(-23,-16,46,32,4,white);path('M-23 -13L-3 2Q0 5 3 2L23 -13M-23 14L-8 -1M23 14L8 -1',null,'#268fff',1.2)}break;
 case 'maps':if(and){path('M0 21Q-16 1-16 -6A16 16 0 1 1 16 -6Q16 1 0 21Z','#1eb470');path('M-15 -1Q-20 -18 -4 -21L8 -20Z','#367af2');path('M-12 5L8 -20Q13 -18 15 -12L-6 12Z','#ffc433');path('M-13 -16Q-6 -24 7 -20L0 -11Z','#ef4438');disk(0,-6,6,white)}
  else{rect(-30,-30,32,29,0,'#81df60');rect(6,-30,24,30,0,'#4dbbff');rect(-30,4,60,26,0,'#ececef');seg(-30,-2,30,-2,'#ffce50',7);seg(2,-30,2,30,'#3489fb',8);disk(1,6,16,'#0b7afd',white,2);path('M1 -6L10 16 1 11 -8 16Z',white)}break;
 case 'weather':sun(-7,-6,12);cloud(4,4,1.1);break;
 case 'music':glyph('music',0,1,44,flat?'#ee3456':white,2.3,flat?'#ee3456':white);break;
 case 'health':glyph('heart',8,-8,32,'#fa2756',1,'#fa2756');break;
 case 'calendar':txt('周一',0,-17,11,'#fa403c',600);txt('14',0,5,34,ink,390);break;
 case 'notes':rect(-30,-30,60,18,1,'#ffce26');for(let i=0;i<4;i++)seg(-30,-5+i*9,30,-5+i*9,'#cdced0',.85);break;
 case 'calc':for(let j=0;j<4;j++){let a=j%2*24-12,b=Math.floor(j/2)*24-12;disk(a,b,10,j===3?'#ff9500':'#666');txt(['+','−','×','='][j],a,b,17,white)}break;
 case 'search':
 if(!and){
   disk(0,0,26,gradient(-26,52,'#38d4fb','#065bed'));
   for(let i=0;i<60;i++){seg(0,-24,0,i%5?-22:-20,'#ffffffea',.9);c.rotate(tau/60)}
   path('M18 -18L3 3 -3 -3Z','#ff3544');path('M-18 18L3 3 -3 -3Z',white);break
 }
 disk(0,0,23,'#e94a40');path('M0 0L-20 -11Q-29 6 -10 20L9 21Z','#20a866');path('M0 0L-8 21Q13 29 23 -2L20 -11 0 -10Z','#fcca19');disk(0,0,10,'#2184fc',white,2);break;
 case 'files':rect(-21,-13,42,30,5,'#43aafd');rect(-21,-17,19,10,4,'#43aafd');rect(-21,-9,42,26,4,gradient(-9,27,'#83d1ff','#1e87f2'));break;
 }
 c.restore();
 if(label){
 c.save();c.shadowColor='#0006';c.shadowBlur=5;c.shadowOffsetY=1;
 txt(name==='photos'&&and?'相册':name==='video'?'视频':name==='podcast'?'播客':titles[name],x,y+size/2+14,13.4,color,510);c.restore()
 }
 hit(x-40,y-39,80,label?85:77,name==='video'?'camera':name==='podcast'?'music':name)
}
function searchBar(x,y,w){
 rect(x,y,w,52,27,'#fffffff5');glyph('search',x+28,y+26,25,'#417ffd',2.9);
 rect(x+w-72,y+14,8,15,4,blue);path(`M${x+w-76} ${y+24}a8 8 0 0 0 16 0`,null,'#ea4538',2.8);seg(x+w-68,y+33,x+w-68,y+37,'#21b160',2.7);
 glyph('capture',x+w-29,y+26,23,'#3c82f9',2.4);disk(x+w-21,y+32,3.4,'#3cb369');hit(x,y,w,52,'search')
}
function home(){
 wallpaper();
 if(d.ios){
  const k=H/844;
  rect(24,83*k,160,160*k,29,gradient(83*k,160*k,'#4580c1e6','#5382bded'), '#ffffff50');
  txt('北京市',42,110*k,16,white,600,'left');glyph('location',103,110*k,12,white,1,white);
  txt('6°',40,147*k,43,white,450,'left');sun(53,192*k,8,true);
  txt('最高 9°   最低 -1°',42,220*k,13.5,white,550,'left');
  rect(206,83*k,160,160*k,29,'#fcfcfffa');
  txt('周一',225,111*k,16,'#ed3c44',550,'left');txt('14',223,149*k,46,ink,400,'left');txt('2026 年 12 月',225,211*k,16,'#696970',450,'left');
  txt('天气',104,260*k,13.5,white);txt('日历',286,260*k,13.5,white);
  hit(24,83*k,160,185*k,'weather');hit(206,83*k,160,185*k,'calendar');
  ['video','photos','camera','mail','clock','maps','weather','notes','files','podcast','calc','health','calendar','settings'].forEach((name,i)=>icon(name,57+i%4*92,320*k+Math.floor(i/4)*97*k,k<.9?52:60));
  rect(157,682*k,76,30,16,'#ffffff38');glyph('search',177,697*k,14,white,2.4);txt('搜索',204,697*k,13,white,540);hit(146,674*k,98,45,'search');
  rect(14,H-114,362,98,34,'#f4f8ff52','#ffffff2a');
  ['phone','search','messages','music'].forEach((name,i)=>icon(name,59+91*i,H-65,61,false));
 }else{
  const galaxy=d.art===2||d.art===4;
  if(galaxy){
   rect(26,94,189,153,25,gradient(94,153,'#2272bded','#378cc4e8'));
   sun(63,133,14);cloud(68,144,.99);txt('8°',114,134,37,white,490);
   txt('北京市',47,177,16,white,630,'left');txt('晴间多云',47,200,14,white,530,'left');txt('最高 9°   最低 -1°',47,224,14,white,500,'left');
   hit(26,94,189,153,'weather');searchBar(21,H-380,348);
   ['music','photos','maps','settings'].forEach((a,i)=>icon(a,57+i*92,H-259,59,true,ink));
   disk(185,H-174,4,ink);disk(205,H-174,4,'#ffffffa6');
   ['phone','messages','search','camera'].forEach((a,i)=>icon(a,57+i*92,H-107,60,false));bar()
  }else{
   txt('12月14日周一',30,111,21,ink,560,'left');sun(41,145,10);cloud(45,152,.65);txt('8°C',79,149,18,ink);hit(15,80,160,100,'weather');
   clock(195,305,108,true);hit(76,188,238,235,'clock');
   ['maps','mail','photos','music'].forEach((a,i)=>icon(a,57+i*92,H-273,59));
   ['phone','messages','search','camera'].forEach((a,i)=>icon(a,57+i*92,H-159,59,false));
   searchBar(27,H-99,336);bar(true)
  }
 }
 status(d.ios);
}
