const places=['托斯卡纳','埃特勒塔','北岸','伯尔尼高地'];
function landscapePhoto(){
 const n=d.photo;
 rect(0,0,390,H,0,'#15161a');
 image(n,0,0,390,H);hit(0,0,390,H,'immersive');
 if(d.full)return;
 rect(0,0,390,46,0,gradient(0,46,'#000a','#0000'));
 rect(0,H-49,390,49,0,gradient(H-49,49,'#0000','#000b'));
 txt(places[n],195,18,10,white,630);
 for(const [x,y,g,a] of [[26,20,'left','back'],[360,20,'rotate','rotate'],[56,H-23,'share','capture'],[143,H-23,'heart','like'],[237,H-23,'info','info'],[335,H-23,'grid','gallery']]){
   glyph(g,x,y,15,white,1.9,a==='like'&&d.hearts.has(n)?white:null);
   hit(x-20,y-18,40,36,a)
 }
 rect(158,H-6,74,2.7,2,white);hit(144,H-12,102,12,'home');
 if(d.ios)rect(5,H/2-26,12,52,8,black);else disk(11,H/2,4,black)
}
function photos(){
 if(d.landscape)return landscapePhoto();
 const n=d.photo,light=!d.ios,t=light?white:blue,y=H-151;
 rect(0,0,390,H,0,light?'#161618':'#fafafc');
 if(d.full){image(n,0,0,390,H);hit(0,0,390,H,'immersive');return}
 glyph('left',25,85,28,t,2.3);hit(0,50,62,65,'back');
 txt(places[n],195,76,17,light?white:ink,650);txt(['6月22日  16:28','7月8日  11:32','9月9日  14:20','10月5日  17:16'][n],195,98,13,light?white:ink,470);
 disk(357,85,16,light?'#fff2':'#e9ecf4');glyph('rotate',357,85,21,t);hit(330,59,60,56,'rotate');
 image(n,0,121,390,y-121);hit(0,121,390,y-121,'immersive');
 for(let j=0;j<7;j++){const k=(n+4+j-3)%4;let x=4+j*55;
  image(k,x,y+(j===3?5:10),51,j===3?60:50,5);
  if(j===3)rect(x-2,y+3,55,64,7,null,t,2);
  hit(x,y+1,54,66,'photo:'+k)
 }
 [['share','capture'],['heart','like'],['info','info'],['grid','gallery']].forEach(([g,a],i)=>{
  const x=43+i*101;glyph(g,x,H-54,26,t,1.6,i===1&&d.hearts.has(n)?t:null);hit(x-34,H-79,68,51,a)
 });
 status(light);bar(light)
}
function maps(){
 const [px,py]=d.mapPin,z=d.mapZoom;
 rect(0,0,390,H,0,'#a0dafe');
 c.save();c.translate(192,405);c.scale(z,z);c.translate(-192,-405);
 c.save();c.translate(178,424);c.rotate(-.605);
 rect(-800,-850,803,1750,0,'#f0ede7');
 for(let j=-13;j<14;j++){
  const y=j*67;rect(-3,y+3,32+(j%3+1)*17,24,2,'#edebe4',white,2.4);
  for(let i=-14;i<0;i++){
   const x=i*74;
   rect(x+1,y+4,65,53,2,(j*7+i*3)%11===0?'#c6eaae':'#e6e3dd');
   for(let k=0;k<3;k++)rect(x+5+20*k,y+7,17,k===2?27:42,2,'#d9d5d063')
  }
  seg(-790,y,2,y,white,8)
 }
 for(let i=-10;i<1;i++)seg(i*74-3,-800,i*74-3,900,white,9);
 rect(-66,-59,57,116,2,'#b3e68d');rect(-65,144,54,48,2,'#aadd8c');
 path('M-400 650L-10 85L-12 -350',null,white,16);path('M-400 650L-10 85L-12 -350',null,'#fbe6a8',7);
 for(let j=-4;j<7;j++){
   const y=67*j;
   seg(-480,y+36,-74,y+36,'#fff9',3.8);
   if(j!==0&&j!==1)rect(-52,y+11,34,16,2,'#d4d0c7')
 }
 for(const [x,y,s] of [[-110,0,'Market St'],[-189,67,'Mission St'],[-104,134,'Howard St'],[-193,201,'Folsom St'],[-126,-66,'Sacramento St']]){
  txt(s,x,y,10,'#86837f',530)
 }
 for(let i=-3;i<=2;i++)rect(4,67*i+7,24,16,2,'#d9d6d0');
 c.setLineDash([10,7]);path('M30 -300Q222 -201 108 -13T505 512',null,'#51aafa',1.5);c.restore();
 c.save();c.translate(121,459);c.rotate(1);txt('The Embarcadero',0,0,12,'#6e6e71',500);c.restore();
 for(const [x,y,n] of [[75,232,'Exploratorium'],[135,315,'Pier 15'],[171,373,'Ferry Building'],[226,530,'Embarcadero'],[302,624,'Rincon Park'],[285,270,'San Francisco Bay']]){
  c.save();c.shadowColor=white;c.shadowBlur=5;txt(n,x,y,13,y===270?'#1a76bb':y>=530?'#33843b':'#595d69',650);c.restore()
 }
 for(const [x,y,col] of [[48,217,'#985ceb'],[135,296,'#879199'],[169,353,'#3e91c0'],[247,611,'#5eae58']]){
 disk(x,y,9,col,white,1.6);glyph('pin',x,y,10,white,2.8)
 }
 disk(104,285,8,'#fff');disk(104,285,5,'#2288ff');
 c.restore();
 hit(0,0,390,H,'mark');
 path(`M${px} ${py}q-5 -14 -11 -21a16 16 0 1 1 22 0q-6 7 -11 21Z`,'#fa3b30',white,1.5);disk(px,py-32,5,white);
 const bottom=H-111;
 rect(0,bottom,390,130,23,white);rect(171,bottom+8,48,5,4,'#d7d7dc');
 rect(17,bottom+24,356,49,14,'#f0f1f5');glyph('search',42,bottom+49,23,'#777982');txt('搜索地点或地址',63,bottom+49,17,'#74747b',480,'left');hit(0,bottom,390,111,'search');
 if(!d.ios){rect(18,63,354,51,26,white);glyph('pin',48,88,23,blue);txt('在此处搜索',73,89,17,'#52545b',510,'left');disk(344,88,15,'#e9f0ff');txt('R',344,89,18,blue,650);hit(15,58,360,62,'search')}
 rect(324,139,51,102,17,white);glyph('plus',349,165,23,blue);glyph('minus',349,216,23,blue);seg(330,190,369,190,'#0001',1);hit(323,139,54,51,'mapIn');hit(323,190,54,51,'mapOut');
 disk(346,bottom-46,27,white);glyph('location',346,bottom-46,24,blue);hit(314,bottom-78,66,66,'center');
 status();bar()
}
function music(){
 const n=d.track,compact=H<760,art=compact?245:322;
 rect(0,0,390,H,0,gradient(0,H,...[['#81422e','#351a21'],['#0e717d','#192838'],['#184e6a','#0c2436'],['#383751','#121327']][n]));
 rect(173,68,44,5,3,'#ffffff75');image(n,(390-art)/2,compact?80:104,art,art,15);
 txt(['Warm Fields','Calanque','Waves','Highlands'][n],34,compact?359:468,24,white,670,'left');txt(['Luna','Marée','Ashore','Eden'][n],34,compact?386:497,17,'#ffffffa8',450,'left');
 glyph('heart',337,compact?364:476,26,white,1.8,d.hearts.has(n)?white:null);hit(305,compact?333:446,60,62,'like');
 const y=H-267;
 rect(34,y,322,5,4,'#ffffff42');rect(34,y,322*d.progress/242,5,4,white);disk(34+322*d.progress/242,y+2,6,white);
 const time=s=>Math.floor(s/60)+':'+String(s%60).padStart(2,'0');
 txt(time(d.progress),34,y+25,13,white,500,'left');txt('−'+time(242-d.progress),356,y+25,13,white,500,'right');hit(20,y-24,350,54,'seek');
 for(let i=0;i<3;i++){
  const x=95+i*100; c.save();c.translate(x,y+99);
  if(i===1)glyph(d.playing?'pause':'play',0,0,50,white,d.playing?5:2,white);
  else{if(!i)c.scale(-1,1);glyph('play',-8,0,26,white,2,white);glyph('play',8,0,26,white,2,white)}
  c.restore();hit(x-44,y+57,88,84,['prev','play','next'][i])
 }
 rect(58,H-87,274,5,3,'#ffffff40');rect(58,H-87,179,5,3,white);disk(236,H-84,6,white);status(true);bar(true);

}
function title(label){
 rect(0,0,390,H,0,'#f5f5f9');glyph('left',27,83,28,blue,2.3);hit(0,55,60,56,'back');txt(label,195,84,18,ink,670);status();bar()
}
function settings(){
 const y=H>800?141:116;rect(0,0,390,H,0,'#f2f2f7');txt('设置',23,96,37,ink,740,'left');
 rect(20,y,350,40,13,'#e5e5ea');glyph('search',42,y+20,19,gray,2.3);txt('搜索',61,y+20,16,gray,480,'left');hit(20,y,350,40,'search');
 rect(20,y+62,350,88,21,white);disk(68,y+106,31,'#a9acb3');disk(68,y+97,11,white);rect(50,y+112,36,14,[10,10,5,5],white);
 txt('登录 iPhone',115,y+93,19,blue,520,'left');txt('设置 iCloud 和 App Store',115,y+119,13,ink,420,'left');hit(20,y+62,350,88,'account');
 const labels=['飞行模式','无线局域网','蓝牙','蜂窝网络','个人热点','通知','声音与触感'];
 labels.forEach((s,i)=>{let top=y+176+i*55+(i>4?22:0);if(top>H-87)return;
  rect(20,top,350,55,[i===0||i===5?19:0,i===0||i===5?19:0,i===4||i===6?19:0,i===4||i===6?19:0],white);
  rect(37,top+12,31,31,8,['#ff9800',blue,blue,'#31bf62','#31bf62','#f54845','#f54845'][i]);
  glyph(['location','wifi','usb','layers','stack','info','music'][i],52,top+27,22,white,2.3);
  txt(s,80,top+28,17,ink,510,'left');
  if(i===0||i>4){rect(303,top+12,49,30,17,d.prefs[i]?'#31ca62':'#e5e5ea');disk(d.prefs[i]?337:318,top+27,13,white)}
  else{txt(d.prefs[i]?(i===1?'Home 5G':'打开'):'关闭',329,top+28,15,gray,460,'right');glyph('right',345,top+27,16,'#babac1',2.6)}
  if(i!==4&&i!==6)seg(80,top+54,367,top+54,'#e2e2e7',1);
  hit(20,top,350,55,'toggle:'+i)
 });status();bar()
}
function keypad(){
 const calc=d.app==='calc',col=calc?white:ink,y=H-478;
 rect(0,0,390,H,0,calc?black:white);status(calc);bar(calc);
 const keys=calc?'C±%÷789×456−123+0.=⌫':'123456789*0#';
 txt(calc?d.result:d.number,calc?348:195,y-55,calc?61:35,col,380,calc?'right':'center',313);
 [...keys].forEach((s,i)=>{
  const columns=calc?4:3,x=calc?65+87*(i%4):88+107*(i%3),cy=y+Math.floor(i/columns)*(calc?86:92);
  disk(x,cy,37,calc?i%4===3?'#ff9e0d':i<3?'#959598':'#333336':'#e5e5ea');txt(s,x,cy,30,col,460);
  hit(x-40,cy-40,80,80,'digit:'+s)
 });
 if(!calc){disk(195,H-101,36,'#39ca55');glyph('phone',195,H-101,32,white,1.7,white);hit(150,H-146,90,90,'call');txt('⌫',303,H-101,25,ink);hit(263,H-141,80,80,'digit:⌫')}
}
function other(){
 const a=d.app;title(titles[a]);
 if(a==='gallery'||a==='files'||a==='info'){
  if(a==='info'){image(d.photo,32,139,326,335,16);txt(places[d.photo],30,517,26,ink,660,'left');txt('旅行相册',30,559,17,gray,500,'left');hit(20,119,350,360,'back')}
  else for(let i=0;i<4;i++){let x=17+i%2*181,y=134+Math.floor(i/2)*244;image(i,x,y,174,211,12);txt(places[i],x+87,y+228,15);hit(x,y,174,236,'photo:'+i)}
 }else if(a==='apps'||a==='search'){
  for(const [i,name] of ['photos','maps','music','settings','clock','calendar','weather','notes','camera','calc','phone','files'].entries())icon(name,57+i%4*92,177+Math.floor(i/4)*108,59,true,ink)
  rect(81,H-126,228,51,27,white);txt('返回主屏幕',195,H-100,17,blue);hit(81,H-126,228,51,'home')
 }else if(a==='notes'){
  rect(0,121,390,H-162,0,white);txt('我的备忘录',25,170,27,ink,720,'left');
  let rows=[''];for(const ch of d.note){if(ch==='\n'||[...rows.at(-1)].length>=17)rows.push('');if(ch!=='\n')rows[rows.length-1]+=ch}
  if(!d.note)txt('轻点开始输入',25,221,18,gray,450,'left');
  rows.slice(-Math.floor((H-315)/30)).forEach((line,i)=>txt(line,25,221+30*i,18,ink,420,'left',340));
  glyph('key',345,H-83,29,'#d7a520');hit(0,121,390,H-162,'type')
 }else if(a==='weather'){
  rect(0,0,390,H,0,gradient(0,H,'#1d78cd','#88c6f8'));status(true);bar(true);
  glyph('left',27,83,28,white);txt('北京市',195,154,32,white);txt(d.ios?'6°':'8°',200,240,92,white,310);
  txt('晴间多云',195,322,20,white);txt('最高 9°   最低 -1°',195,354,17,white);
  rect(18,418,354,151,24,'#235eaa64');for(let j=0;j<5;j++){let x=57+j*69;txt((j+10)+'时',x,450,15,white);sun(x,490,12,true);txt([6,7,9,9,8][j]+'°',x,535,18,white)}hit(18,418,354,151,'calendar')
 }else if(a==='clock'){clock(195,293,138,!d.ios);txt('北京',195,496,24);txt('09:41',195,549,41,ink,330);hit(42,120,306,465,'calendar')
 }else if(a==='calendar'){
  txt('2026 年 12 月',29,163,27,ink,660,'left');for(let i=0;i<7;i++)txt('一二三四五六日'[i],47+i*49,232,16,gray);
  for(let j=1;j<=31;j++){let x=47+j%7*49,y=287+Math.floor(j/7)*62;if(j===d.day)disk(x,y,21,'#ff463c');txt(j,x,y,19,j===d.day?white:ink);hit(x-24,y-26,48,52,'day:'+j)}
 }else if(a==='camera'){
  rect(0,0,390,H,0,black);image(d.photo,0,115,390,H-277);status(true);bar(true);
  txt('照片',195,H-137,15,'#ffd200');disk(195,H-78,35,white,'#999',4);disk(195,H-78,31,null,black,2);
  image(d.photo,28,H-104,54,54,8);glyph('redo',333,H-78,30,white);hit(0,115,390,H-277,'nextPhoto');hit(145,H-129,100,96,'capture');hit(20,H-117,76,76,'photos');hit(282,H-121,90,93,'nextPhoto')
 }else if(a==='health'){
  rect(20,165,350,285,22,white);glyph('heart',54,200,25,'#ef2358',1,'#ef2358');txt('步数',76,201,18,'#ef2358',660,'left');txt('6,428 步',44,253,28,ink,650,'left');for(let i=0;i<26;i++){let h=14+90*Math.abs(Math.sin(i*.7+i*i));rect(44+i*11.7,407-h,7,h,4,'#ff6244')}hit(20,165,350,285,'calendar')
 }else{
  const msgs=['周末去看海','分享了一张照片','添加一条备忘录'];msgs.forEach((s,i)=>{let y=150+i*88;rect(16,y,358,78,15,white);disk(57,y+39,23,['#50b5ee','#a27cee','#ffc255'][i]);glyph(['pin','heart','note'][i],57,y+39,22,white);
  txt(s,98,y+39,17,ink,530,'left');glyph('right',349,y+39,17,gray);hit(16,y,358,78,['maps','photos','type'][i])})
 }
}
function draw(dev){
 if(!dev.canvas)return;
 d=dev;c=d.canvas.getContext('2d');H=390*d.h/d.w;d.hits=[];
 c.setTransform(d.canvas.width/390,0,0,d.canvas.height/H,0,0);c.lineJoin='round';c.lineCap='round';
 if(!d.online){
  rect(0,0,390,H,0,gradient(0,H,'#32343d','#22242d'));glyph('wifi',195,H/2-50,72,'#a2a3ac',2);seg(167,H/2-20,226,H/2-81,'#2a2c34',13);seg(167,H/2-20,226,H/2-81,'#a2a3ac',7);
  txt('已断开',195,H/2+25,29,'#bdbec7',520);txt('点按重连',195,H/2+71,20,'#a8aab1');return
 }
 ;({home,settings,photos,maps,music,phone:keypad,calc:keypad}[d.app]||other)()
}
