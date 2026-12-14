function dismiss(){
 setup=null;popup.removeAttribute('aria-labelledby');popup.removeAttribute('aria-modal');popup.hidden=true;popup.innerHTML='';shade.hidden=true;closeTip()
}
function pop(anchor,content,modal=false){
 cancelPaging();clearTap();hideLens();closeTip();$('#bubble').hidden=true;popup.hidden=false;shade.hidden=!modal;
 popup.className=modal?'dialog':'menu';popup.setAttribute('role',modal?'dialog':'region');popup.removeAttribute('style');
 popup.innerHTML=(modal?button('close','','close','close','关闭'):'')+content;
 if(!modal){
  const b=anchor.getBoundingClientRect?anchor.getBoundingClientRect():anchor;
  const {offsetWidth:w,offsetHeight:h}=popup;
  const left=clamp(b.left+(b.width||0)/2-w/2,10,innerWidth-w-10);
  const top=clamp(b.bottom+h+16>innerHeight?b.top-h-6:b.bottom+7,10,innerHeight-h-10);
  Object.assign(popup.style,{top:top+'px',left:left+'px'})
 }
}
const dialog=(title,body)=>pop(null,'<h2>'+html(title)+'</h2>'+body,true);
const hint=s=>'<div class="hint">'+s+'</div>';
const item=(cmd,t,ic='',after='')=>button(cmd,'<span>'+t+'</span>'+after,ic,'item');
const checked=v=>v?ico('check',17,2.3):'';
const group=(options,sel,cmd)=>'<div class="row group">'+options.map(([id,t])=>button(cmd+':'+id,t,'',id===sel?'chosen':'')).join('')+'</div>';
function deviceMenu(anchor,i){
 const a=devices[i];
 pop(anchor,hint(html(a.name)+'　'+a.w+' × '+a.h)+
 (a.online?
 item('enlarge:'+i,S.solo?'还原布局':'放大此设备','open','<small>双击</small>')+
 (a.link?item('details:'+i,viewOnly(a)?'配置控制':'连接详情','sliders'):'')+
 (mayControl(a)?item('rotate:'+i,a.landscape?'恢复竖屏':'横屏查看照片','rotate')+item('launch:'+i+':maps','打开地图','pin')+item('launch:'+i+':photos','查看照片','heart')+
 item('launch:'+i+':notes','打开备忘录','note'):'')+
 '<hr>'+item('move:'+i,'分配显示器','monitor','<small>'+screens[a.display]+'</small>')+
 item('disconnect:'+i,'断开连接','wifi'):item('connect:'+i,'重新连接','redo')))
}
function devicePicker(anchor){
 const types=[['all','全部'],['ios','iOS'],['android','安卓'],['off','离线']];
 pop(anchor,hint('模拟设备 · '+devices.length+' 台')+group(types,S.filter,'filter')+
 scope().map(a=>item('select:'+a.id,html(a.name),a.os,!a.online?'<small>重连</small>':checked(S.sel===a.id))).join(''))
}
function settingsMenu(anchor){
 pop(anchor,hint('设备名称')+group([['auto','悬停'],['on','常显'],['off','隐藏']],S.labels,'labels')+
 hint('控制台外观')+group([['auto','跟随系统'],['light','浅色'],['dark','深色']],S.theme,'theme')+
 hint('放大镜')+group([[2,'2×'],[3,'3×'],[4,'4×']],S.factor,'factor')+
 item('lens','精准模式','target',S.lens?checked(true):'<small>M</small>')+
 item('compare','双机地图对照','pin')+'<hr>'+
 item('help','操作指南','info','<small>?</small>')+item('reset','重置演示','redo'))
}
function densityMenu(anchor){
 if(S.mode==='focus'){
   const ids=members().filter(a=>a.online&&!S.pair.includes(a.id));
   pop(anchor,hint('替换当前主屏')+ids.map(a=>item('select:'+a.id,html(a.name),a.os)).join('')+item('compare','双机地图对照','pin'));
   return
 }
 const overview=S.mode==='all',cap=S.manual[S.mode],options=overview?[8,10,12,16]:[2,3,4,5,6];
 pop(anchor,hint('每页显示数量')+item('densitySet:0','自动适应','fit',checked(!cap))+
 options.map(x=>item('densitySet:'+x,x+' 台','',checked(cap===x)||'<small>'+ (overview?(x/2)+' × 2': x+' × 1')+'</small>')).join('')+
 '<hr><div class="mini">'+(overview?'总览只选中设备，双击后独立操作。':'多余设备自动分页，切页保留手机状态。')+'</div>')
}
function pagesMenu(anchor){
 pop(anchor,hint(S.mode==='focus'?'预览页':'设备页')+Array.from({length:S.pages},(_,j)=>{
 const ids=idsOnPage(j).map(i=>devices[i]);
 return item('page:'+j,(j+1)+'　'+html(ids[0]?.name||'')+' 等 '+ids.length+' 台','',checked(j===S.page))
 }).join(''))
}
function monitors(anchor,i=null){
 if(i!=null)pop(anchor,hint('将 '+html(devices[i].name)+' 分配给')+screens.map((s,j)=>item('assign:'+i+':'+j,s,j?'laptop':'monitor',checked(devices[i].display===j))).join('')+'<hr>'+hint('仅模拟显示器分配'));
 else pop(anchor,hint('显示器预览')+item('view:-1','全部显示器','layers',checked(S.display===-1))+screens.map((s,j)=>item('view:'+j,s,j?'laptop':'monitor',checked(S.display===j))).join('')+
 (active()?'<hr>'+item('move:'+S.sel,'分配当前设备','monitor','<small>'+screens[active().display]+'</small>'):''))
}
function assign(i,j){
 devices[i].display=j;S.solo=false;soloOrigin=null;remember();refresh();flash(devices[i].name+' 已分配到 '+screens[j])
}
function connect(i){
 const a=devices[i];if(a.link)return setupDevice(a.ios?'ios':'android',i);
 dialog(a.name,'<p>这台模拟设备已断开。重新连接后将恢复上次的画面。</p><div class="row">'+button('close','取消')+button('rejoin:'+i,'重新连接','','primary')+'</div>')
}
function newDevices(anchor){
 const full=devices.length>=32;
 const entry=(id,os,name,via)=>'<button class="add-model" data-act="addOne:'+id+'" '+(full?'disabled':'')+'><i class="sign-'+os+'">'+ico(os,22)+'</i><span><b>'+name+'</b><small>'+via+'</small></span>'+ico('right',15)+'</button>';
 pop(anchor,hint('添加设备')+entry(0,'ios','添加 iPhone','AirPlay + CoreDevice HID')+entry(1,'android','添加 Android','scrcpy + ADB')+
 '<hr>'+hint(full?'已达 32 台演示上限，请先减少数量':'演示规模')+'<div class="sizes">'+[4,8,12,16,24,32].map(n=>'<button data-act="fleet:'+n+'" aria-pressed="'+(devices.length===n)+'">'+n+' 台</button>').join('')+'</div><div class="mini">离线演示，不连接真实设备。</div>');
}
function adjustFleet(n){
 const start=devices.length;
 if(n<start)devices.splice(n).forEach(a=>a.el?.remove());
 for(let i=start;i<n;i++){
   const a=device(i);
   if(i>=12)a.name=examples[i%12][0]+' · '+(i+1);
   a.display=S.display===1?1:0;
   devices.push(a);
 }
 S.sel=0;S.display=-1;S.filter='all';S.pair=[0,1];
 mode(n<=4?'tile':'all')
}
function help(){
 dialog('Flyn · 翎幕','<p>这是离线交互演示。首次点按选中手机，再次点按操作。总览中的小屏只用于选中和放大。右键打开单台设备的选项。</p>'+
 [['切换平铺、聚焦、总览','1 / 2 / 3'],['放大或还原','双击 / 空格'],['返回上一层','Esc'],['临时显示名称','按住 Shift'],['查看精确落点','按住 Option'],['切换当前设备','← / →'],['上、下翻页','滚轮 / 双指滑动'],['切换设备页','[ / ]'],['收起或展开控制台','C'],['返回主屏幕','H'],['缩放或适应','− / + / 0']].map(([l,r])=>`<div class="row" style="justify-content:space-between"><span>${l}</span><kbd>${r}</kbd></div>`).join('')+
 '<p>在投屏区滚动，或拖动空白处翻页。聚焦时只切换预览。点右上角的加号配置 Android 或 iPhone，也可切换至 32 台模拟设备。</p>')
}
function typing(){
 const a=active();if(!mayType(a)){flash(viewOnly(a)?'仅投屏 · 请先配置控制':'当前触控通道不支持键盘输入');return}
 dialog('输入到 '+a.name,'<p>编辑此设备的模拟备忘录。</p><textarea aria-label="备忘录" maxlength="200" placeholder="输入文字…" rows="5"></textarea><div class="row">'+button('close','取消')+button('write:'+a.id,'完成','','primary')+'</div>');
 const box=$('textarea');box.value=a.note;box.focus()
}
function capture(){
 const a=active();if(!a)return;
 dialog(a.name+' 截图','<img class="shot" alt="模拟设备画面"><div class="row">'+button('close','关闭')+button('save:'+a.id,'保存 PNG','','primary')+'</div>');$('.shot').src=a.canvas.toDataURL('image/png')
}
function rotatePhoto(a,landscape=!a.landscape){
 if(a.app!=='photos'){a.history.push(a.app);a.app='photos'}
 a.landscape=landscape;a.full=false;redraw(a);arrange(true);
}
function openApp(a,app){
 if(!mayControl(a))return;
 if(a.app!==app){
  if(a.canvas&&!reduceMotion)a.canvas.animate([{transform:'scale(1.035)',opacity:.82},{transform:'none',opacity:1}],{duration:180,easing:'ease-out'});
  if(app==='home')a.history=[];else a.history.push(a.app);a.app=app}
 a.full=false;
 if(a.landscape&&app!=='photos'){a.landscape=false;arrange(true)}
 redraw(a)
}
function redraw(a){
 draw(a);if(a.el)a.el.querySelector('.screen').setAttribute('aria-label',a.name+'，'+titles[a.app])
}
function back(a){
 if(a.full){a.full=false;draw(a);return}
 if(a.landscape){rotatePhoto(a,false);return}
 a.app=a.history.pop()||'home';redraw(a)
}
function digit(a,k){
 if(a.app==='phone'){a.number=k==='⌫'?a.number.slice(0,-1):(a.number+k).slice(0,18);return}
 let r=Number(a.result);
 if(k==='C'||!Number.isFinite(r)){Object.assign(a,{result:'0',op:'',before:null,resetDigit:false});return}
 if(k==='⌫'){a.result=a.result.slice(0,-1).replace(/^-$|^$/,'0');return}
 if(k==='±'||k==='%'){a.result=String(k==='±'?-r:r/100);return}
 if(/^[0-9.]$/.test(k)){
  if(a.resetDigit)a.result='0';a.resetDigit=false;
  if(k==='.'&&a.result.includes('.'))return;
  if(a.result.length<10)a.result=a.result==='0'&&k!=='.'?k:a.result+k;return
 }
 if(a.op&&a.before!=null&&!a.resetDigit){
  const b=a.before;r=({'+':b+r,'−':b-r,'×':b*r,'÷':b/r})[a.op];
  a.result=Number.isFinite(r)?String(+r.toPrecision(10)):'错误'
 }
 a.before=k==='='?null:r;a.op=k==='='?'':k;a.resetDigit=true
}
function interact(a,key,x,y){
 if(!mayControl(a))return;
 const [action,val]=key.split(':'),i=Number(val);
 if(titles[action]){openApp(a,action);return}
 switch(action){
 case 'rotate':rotatePhoto(a);return;
 case 'type':typing();return;
 case 'capture':capture();return;
 case 'back':back(a);return;
 case 'immersive':a.full=!a.full;break;
 case 'like':{const n=a.app==='music'?a.track:a.photo;a.hearts.has(n)?a.hearts.delete(n):a.hearts.add(n);break}
 case 'photo':a.photo=i;if(a.app!=='photos')openApp(a,'photos');break;
 case 'nextPhoto':case 'prevPhoto':a.photo=(a.photo+(action==='nextPhoto'?1:3))%4;break;
 case 'prev':case 'next':a.track=(a.track+(action==='prev'?3:1))%4;a.progress=0;break;
 case 'play':a.playing=!a.playing;break;
 case 'seek':a.progress=clamp(Math.round((x-34)*242/322),0,242);break;
 case 'day':a.day=i;break;
 case 'toggle':a.prefs[i]=!a.prefs[i];break;
 case 'mark':a.mapPin=[x,y];break;
 case 'mapIn':case 'mapOut':{const prev=a.mapZoom;a.mapZoom=clamp(prev*(action==='mapIn'?1.25:.8),.64,2.5);
 a.mapPin=[192+(a.mapPin[0]-192)*a.mapZoom/prev,405+(a.mapPin[1]-405)*a.mapZoom/prev];break}
 case 'center':a.mapZoom=1;a.mapPin=[216,472];break;
 case 'digit':digit(a,val);break;
 case 'account':flash('模拟设备不支持账号登录');return;
 case 'call':flash('演示模式不会拨出电话');return;
 }
 redraw(a)
}
function command(cmd,anchor){
 const [act,opt,opt2]=cmd.split(':'),n=Number(opt),a=active();
 if(act==='join'){setupAction(opt);return}
 if(['launch','rotate'].includes(act)&&!mayControl(devices[n]))return;
 if(act==='write'&&!mayType(devices[n]))return;
 if(act==='save'){
  let link=document.createElement('a');link.download=devices[n].name+' - Flyn.png';link.href=$('.shot').src;link.click()
 }
 if(act==='write'){devices[n].note=$('textarea').value;openApp(devices[n],'notes')}
 const pos=anchor?.getBoundingClientRect?.();
 if(!popup.hidden)dismiss();
 clearTap();closeTip();
 switch(act){
  case 'fold':S.folded=!S.folded;refresh();break;
  case 'density':densityMenu(anchor);break;
  case 'densitySet':S.manual[S.mode]=n;refresh();break;
  case 'pages':pagesMenu(anchor);break;
  case 'page':pageTo(n);break;
  case 'mode':mode(opt);break;
  case 'menu':deviceMenu(anchor,n);break;
  case 'display':monitors(anchor);break;
  case 'move':monitors(pos,n);break;
  case 'assign':assign(n,Number(opt2));break;
  case 'devices':case 'targets':devicePicker(anchor);break;
  case 'select':select(n);break;
  case 'filter':case 'view':case 'clearFilter':
   if(act==='view'){S.display=n===S.display?-1:n;S.filter='all'}
   if(act==='filter')S.filter=opt;
   if(act==='clearFilter'){S.display=-1;S.filter='all'}
   S.sel=-1;soloOrigin=null;S.pair=[];S.page=0;S.solo=false;
   if(S.mode!=='all'&&act==='filter')mode('all');else refresh();break;
  case 'disconnect':devices[n].online=false;S.solo=false;soloOrigin=null;refresh();flash(devices[n].name+' 已断开');break;
  case 'connect':connect(n);break;
  case 'rejoin':devices[n].online=true;if(S.filter==='off')S.filter='all';select(n);flash(devices[n].name+' 已重新连接');break;
  case 'rotate':select(n);rotatePhoto(devices[n]);break;
  case 'launch':select(n);openApp(devices[n],opt2);break;
  case 'enlarge':if(devices[n].online)solo(n);else connect(n);break;
  case 'unzoom':solo(S.sel);break;
  case 'settings':settingsMenu(anchor);break;
  case 'help':help();break;
  case 'theme':case 'labels':case 'factor':
    S[act]=act==='factor'?n:opt;
    refresh(false);remember();settingsMenu($('[data-act=settings]'));break;
  case 'compare':{
   const eligible=members().filter(mayControl).map(a=>a.id);
   const group=[...new Set([S.sel,...S.pair,...eligible])].filter(id=>eligible.includes(id));
   if(group.length<2){flash('当前分组至少需要两台可控设备');break}
   S.pair=group.slice(0,2);
   S.pair.forEach(i=>openApp(devices[i],'maps'));
   // Returning a landscape phone to portrait can reselect the current page.
   S.sel=S.pair[0];
   S.lens=true;mode('focus');break
  }
  case 'reset':dialog('重置演示？','<p>恢复初始 12 台模拟设备、画面和布局，清空演示中输入的文字。</p><div class="row">'+button('close','取消')+button('confirmReset','重置','','primary')+'</div>');break;
  case 'confirmReset':try{localStorage.removeItem(prefKey)}catch{}history.replaceState(null,'',location.pathname);location.reload();break;
  case 'add':newDevices(anchor);break;
  case 'fleet':adjustFleet(n);break;
  case 'addOne':setupDevice(n===0?'ios':'android');break;
  case 'details':showConnection(n);break;
  case 'prevPage':case 'nextPage':pageTo(S.page+(act==='prevPage'?-1:1));break;
  case 'home':case 'apps':case 'back':if(a)interact(a,act);break;
  case 'type':typing();break;
  case 'capture':capture();break;
  case 'lens':S.lens=!S.lens;updateTarget();hideLens();if(S.lens)flash('精准模式　'+S.factor+'×　·　Esc 关闭');break;
  case 'less':case 'more':case 'fit':zoom(act==='fit'?100:S.zooms[scaleKey()]+(act==='less'?-10:10));break
 }
}
