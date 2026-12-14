const board=$('#board'), viewport=$('#viewport'), popup=$('#popup'),shade=$('#shade'),loupe=$('#magnifier');
const modes=['tile','focus','all'], screens=['Studio Display','内建显示器'];
const prefKey='flyn.preview.v1';
const S={mode:'tile',theme:'light',sel:0,display:-1,filter:'all',pair:[0,1],folded:false,solo:false,
 page:0,capacity:4,pages:1,cols:4,manual:{all:0,tile:0},labels:'auto',factor:3,lens:false,alt:false,zooms:{tile:100,focus:100,all:100,solo:100}};
const active=()=>devices[S.sel],scope=()=>devices.filter(a=>S.display<0||a.display===S.display),members=()=>scope().filter(a=>S.filter==='all'||(S.filter==='off'?!a.online:a.os===S.filter));
const scaleKey=()=>S.solo?'solo':S.mode;
const reduceMotion=matchMedia('(prefers-reduced-motion: reduce)').matches;
const phoneLayout=matchMedia('(max-aspect-ratio:1/1),(max-width:650px)');
let ready=false,prevPointer=null,hold=null,toastTimer,tipTimer,nextTap,pendingID,lastTap,soloOrigin=null;
let currentList=[],laidOut=[],resizeFrame,transitionUntil=0,hintSource=null;
function recall(){
 try{
  const saved=JSON.parse(localStorage.getItem(prefKey)); if(!saved)return;
  if(['light','dark','auto'].includes(saved.theme))S.theme=saved.theme;
  if(['auto','on','off'].includes(saved.labels))S.labels=saved.labels;
  if([2,3,4].includes(saved.factor))S.factor=saved.factor;
  if(Array.isArray(saved.displays))devices.forEach(a=>a.display=saved.displays[a.id]===1?1:0);
 }catch{}
}
function remember(){
 try{localStorage.setItem(prefKey,JSON.stringify({theme:S.theme,labels:S.labels,factor:S.factor,displays:devices.map(a=>a.display)}))}catch{}
}
function flash(s){
 const b=$('#bubble');clearTimeout(toastTimer);b.hidden=false;b.textContent=s;toastTimer=setTimeout(()=>b.hidden=true,1560)
}
function closeTip(){clearTimeout(tipTimer);$('#tip').hidden=true}
function clearTap(){clearTimeout(nextTap);lastTap=null;pendingID=null}
function geometry(animate){
 const old=new Map();
 if(animate&&!reduceMotion)for(const id of laidOut){const el=devices[id]?.el;if(el)old.set(id,el.getBoundingClientRect())}
 return old
}
function updateTarget(){
 const a=active(),fine=!!a&&(S.lens||S.alt);
 document.body.classList.toggle('precise',fine);
 const coord=$('#coord');coord.hidden=!fine;
 if(fine)coord.textContent=S.factor+'×　移动到当前画面';
 for(const b of $$('.tools button:not([data-act=settings])')){
  b.disabled=b.dataset.act==='capture'?!a:b.dataset.act==='type'?!mayType(a):!mayControl(a)
 }
 statusLine(a);
}
function selectHighlight(id,value){
 devices[id]?.el?.classList.toggle('pointed',value);
 $('#list [data-id="'+id+'"]')?.classList.toggle('lit',value)
}
function clearHint(){
 if(!hintSource)return;
 selectHighlight(Number(hintSource.dataset.id),false);
 hintSource=null
}
function bindHint(el,id){
 el.addEventListener('pointerenter',e=>{
   if(e.pointerType==='touch')return;
   clearHint();hintSource=el;selectHighlight(id,true)
 });
 const leave=()=>{if(hintSource===el)clearHint()};
 el.addEventListener('pointerleave',leave);
 el.addEventListener('pointercancel',leave)
}
function consolePanel(){
 const n=members().length, live=members().filter(a=>a.online).length;
 const focused=active(),small=phoneLayout.matches||innerHeight<380;
 const secondary=S.mode==='focus'&&!S.solo;

 const mon=$('#mon');
 mon.classList.toggle('on',S.display>=0);
 mon.dataset.tip=S.display>=0?screens[S.display]:'分配显示器';
 $('.brand').setAttribute('aria-expanded',String(!S.folded));
 $('.brand').setAttribute('aria-label',S.folded?'展开控制台　C':'收起控制台　C');
 $$('nav button').forEach(b=>b.setAttribute('aria-pressed',!S.solo&&b.dataset.act==='mode:'+S.mode?'true':'false'));
 $('#count').innerHTML=html(small?focused?.name||'设备列表':S.display>=0?screens[S.display]:S.filter!=='all'?({ios:'iPhone',android:'Android',off:'离线设备'})[S.filter]+' · '+n:live===n?n+' 台在线':live+' 在线 · '+(n-live)+' 离线')+ico('down',12);
 const den=$('#density');
 den.disabled=S.solo;den.innerHTML=S.solo?'单机':secondary?'主屏组合'+ico('down',12):S.capacity+' 台 / 页'+ico('down',12);
 den.dataset.tip=secondary?'选择两台主屏':S.solo?'单机预览':(S.manual[S.mode]?'手动':'自动')+' · 调整每页数量';
 const list=$('#list'),top=list.scrollTop;
 if(hintSource&&(list.contains(hintSource)||!hintSource.isConnected))clearHint();
 list.innerHTML=currentList.map(i=>{
  const a=devices[i];
  return `<button class="entry${a.online?'':' offline'}${viewOnly(a)?' passive':''}" aria-pressed="${S.sel===i}" data-id="${i}" data-act="select:${i}" data-tip="${html(a.name)} · ${a.online?linkSummary(a):'点按重连'}">
  ${ico(a.os,17)}<span class="name">${a.link?'<span>'+html(a.link.model)+'</span><span class="sessionNo">· '+(a.id+1)+'</span>':html(a.name)}</span>
  ${a.online?(viewOnly(a)?'<span class="viewFlag">仅投屏</span>':'<span class="link">'+ico(a.connection,16)+'</span>'):'<span class="offText">已断开</span>'}<i class="dot"></i></button>`
 }).join('');
 // The panel and page arrows stay put even on a short last page.
 const row=list.firstElementChild;
 list.style.height=S.pages>1&&row&&!small&&!S.solo ? (row.offsetHeight+1)*Math.min(6,secondary?6:S.capacity)+'px':'';
 list.scrollTop=top;
 for(const el of $$('#list .entry')){
  const i=+el.dataset.id;
  bindHint(el,i);
  if(hintSource===devices[i].el)el.classList.add('lit');
  if(i===S.sel&&list.clientHeight){
    const r=el.getBoundingClientRect(),b=list.getBoundingClientRect();
    if(r.top<b.top)list.scrollTop+=r.top-b.top;
    if(r.bottom>b.bottom)list.scrollTop+=r.bottom-b.bottom
  }
 }
 const pages=$('#pages');pages.hidden=S.pages<2||S.solo;
 const pageName=secondary?'预览 ':'';
 pages.innerHTML=`<div class="pagebar"><button data-act="prevPage" aria-label="上一页" ${S.page===0?'disabled':''}>${ico('left',15,2)}</button>
 <button class="pageText" data-act="pages" data-tip="滚动或双指滑动翻页 · 点按跳转" aria-label="第 ${S.page+1} 页，共 ${S.pages} 页，跳到指定页">${pageName}<b>${S.page+1}</b> / ${S.pages}</button>
 <button data-act="nextPage" aria-label="下一页" ${S.page===S.pages-1?'disabled':''}>${ico('right',15,2)}</button></div>`;
 updateTarget()
}
function newTile(a,ghost){
 const el=document.createElement('div');el.className='device';el.dataset.id=a.id;
 el.innerHTML=`<button class="screen" aria-label="${html(a.name)}"><canvas></canvas></button><div class="caption"><button class="label" data-act="menu:${a.id}" aria-label="${html(a.name)}，设备选项">${ico('arrow',13,2)}<span>${html(a.name)}</span></button></div>`;
 a.el=el;a.canvas=el.querySelector('canvas');if(!ghost)bindHint(el,a.id)
}
function place(i,x,y,w,h,preview,ghost){
 const a=ghost?{...devices[i],el:null,canvas:null}:devices[i];
 if(!a.el)newTile(a,ghost);
 const parent=ghost?pageGhost:(!S.solo&&S.mode==='focus'&&!preview?board:pageLive);
 if(a.el.parentNode!==parent)parent.append(a.el);
 const el=a.el,on=a.id===S.sel,sc=el.firstElementChild;
 sc.style.setProperty('--ratio',a.w/a.h);
 sc.style.setProperty('--radius',a.landscape?'5.5%':a.name.startsWith('Galaxy')?'8%':a.ios?'12.8%':'10.6%');
 for(const [k,v] of [['current',on],['offline',!a.online],['tiny',w<115],['preview',preview]])el.classList.toggle(k,!!v);
 sc.setAttribute('aria-pressed',String(on));
 sc.setAttribute('aria-label',a.name+'，'+(viewOnly(a)?'仅投屏，':'')+(a.online?titles[a.app]:'已断开，点按重连'));
 Object.assign(el.style,{left:x+'px',top:y+'px',width:w+'px',height:h+'px'});
 const pixels=on?a.w:Math.round(Math.min(a.w,Math.max(390,w*2.4)));
 if(a.canvas.width!==pixels||a.canvas.height!==Math.round(pixels*a.h/a.w)||a.wasOnline!==a.online){
  a.canvas.width=pixels;a.canvas.height=Math.round(pixels*a.h/a.w);a.wasOnline=a.online;draw(a)
 }
 if(!ghost)laidOut.push(i)
}
// A grid cell reserves its own space for the caption. A rotation or a short SE never shifts its neighbours.
let pageSpec=null;
function grid(ids,rect,cols,rows,preview=false,soloMode=false,ghost=false){
 const {x,y,w,h}=rect;
 if(!ghost&&!soloMode&&(S.mode!=='focus'||preview))pageSpec={rect,cols,rows,preview};
 if(!ids.length)return;
 const dense=rows>1||preview, inset=clamp(w*.012,3,17);
 const gap=clamp(w*(dense?.016:.018),8,dense?24:30);
 const slotW=(w-2*inset-gap*(cols-1))/cols,spacing=rows>1?clamp(h*.05,30,46):0;
 const label=Math.max(30,74-2*inset);
 const slotH=(h-2*inset-label-spacing*(rows-1))/rows;
 const ref=soloMode?devices[ids[0]].w/devices[ids[0]].h:.457;
 const fitW=Math.max(1,Math.min(slotW,slotH*ref)),fitH=fitW/ref;
 const pitchX=fitW+Math.max(gap,Math.min(gap*1.65,slotW-fitW+gap)),pitchY=fitH+Math.max(spacing,Math.min(spacing+10,slotH-fitH+spacing));
 // Incomplete pages keep the same phone size. Centre the remaining cells together.
 const usedRows=Math.ceil(ids.length/cols);
 const y0=y+h/2-(usedRows-1)*pitchY/2-4;
 ids.forEach((id,j)=>{
   const row=Math.floor(j/cols);
   const rowColumns=Math.min(cols,ids.length-row*cols);
   const x0=x+w/2-(rowColumns-1)*pitchX/2;
   const a=devices[id],r=a.w/a.h;
   const ph=Math.min(fitH,Math.max(1,Math.min(slotW,fitW*1.018))/r);
   const pw=ph*r;
   place(id,x0+(j%cols)*pitchX-pw/2,y0+row*pitchY-ph/2,pw,ph,preview,ghost)
 })
}
function profile(w,h){
 const small=phoneLayout.matches;
 if(S.mode==='tile'){
  const n=S.manual.tile||(small?(w>=620?3:2):clamp(Math.floor((w+6)/242),1,4));
  return {cols:small&&n>2?2:n,cap:n}
 }
 if(S.mode==='focus')return {cols:2,cap:4};
 const room=Math.floor((w+14)/197);
 const ideal=[8,6,5,4,3,2].find(x=>x<=room)||Math.max(1,Math.floor(w/143));
 const cols=S.manual.all?S.manual.all/2:Math.min(ideal,small?3:8);
 // A short Mac window leaves too little height for two readable rows.
 const rows=!S.manual.all&&h<(small?510:692)?1:2;
 return {cols:small?Math.min(3,cols):cols,cap:cols*rows}
}
function setPage(ids,cap){
 S.pages=Math.max(1,Math.ceil(ids.length/cap));
 S.page=clamp(S.page,0,S.pages-1);
 return ids.slice(S.page*cap,S.page*cap+cap)
}
function arrange(animate=false,old=geometry(animate),scroll=null,keep=false){
 if(!ready)return;
 cancelPaging();
 const ids=members().map(a=>a.id), W=viewport.clientWidth,T=viewport.clientHeight;
 const k=S.zooms[scaleKey()]/100,w=W*k,h=T*k;
 const box={x:Math.max(0,(W-w)/2),y:Math.max(0,(T-h)/2),w,h};
 board.style.width=Math.max(w,W)+'px';board.style.height=Math.max(h,T)+'px';
 const {cols,cap}=profile(W,T);
 S.capacity=cap;S.cols=cols;laidOut=[];
 if(!ids.includes(S.sel)||!active()?.online)S.sel=-1;
 if(S.sel<0)S.solo=false;
 $('#soloTools').hidden=!S.solo;
 const empty=$('#empty');empty.hidden=ids.length>0;
 if(!ids.length)empty.innerHTML=ico('stack',32)+'暂无匹配的设备'+button('clearFilter','显示全部设备','','primary');
 if(S.solo){
  currentList=[S.sel];grid(currentList,box,1,1,false,true)
 }else if(S.mode==='focus'){
  S.pair=[...new Set([...S.pair,...ids])].filter(i=>ids.includes(i)).slice(0,2);
  if(S.sel>=0&&!S.pair.includes(S.sel))S.pair[0]=S.sel;
  const rest=ids.filter(i=>!S.pair.includes(i)),rail=setPage(rest,4);
  currentList=[...S.pair,...rail];
  if(S.sel<0)S.sel=S.pair.find(i=>devices[i].online)??-1;
  const vertical=w/h<1.02;
  if(!rail.length)grid(S.pair,box,Math.max(1,S.pair.length),1);
  else if(vertical){
    grid(S.pair,{...box,h:h*.66},2,1);
    grid(rail,{...box,y:box.y+h*.68,h:h*.32},4,1,true)
  }else{
    grid(S.pair,{...box,w:w*.642},2,1);
    grid(rail,{...box,x:box.x+w*.66,w:w*.34},2,2,true)
  }
 }else{
  if(keep&&S.sel>=0)S.page=Math.floor(ids.indexOf(S.sel)/cap);
  currentList=setPage(ids,cap);
  if(!currentList.includes(S.sel))S.sel=currentList.find(i=>devices[i].online)??-1;
  const cells=Math.min(ids.length,cap);
  const rows=Math.max(1,Math.ceil(cells/cols));
  const nCols=Math.max(1,Math.ceil(cells/rows));
  grid(currentList,box,nCols,rows)
 }
 if(scroll)viewport.scrollTo(...scroll);
 for(const a of devices){
  if(!a.el)continue;
  if(!laidOut.includes(a.id)){a.el.remove();a.el=null;a.canvas=null;continue}
  a.el.getAnimations().forEach(anim=>anim.cancel());
  const to=a.el.getBoundingClientRect(),prev=old.get(a.id);
  const from=prev&&Math.abs(prev.width/prev.height-to.width/to.height)<.01?prev:null;
  if(animate&&!reduceMotion&&from&&to.width>0){
   const dx=from.left-to.left,dy=from.top-to.top,s=from.width/to.width;
   if(Math.abs(dx)+Math.abs(dy)+Math.abs(1-s)>.02){
    a.el.animate([{transformOrigin:'0 0',transform:`translate(${dx}px,${dy}px) scale(${s})`},{transformOrigin:'0 0',transform:'none'}],{duration:260,easing:'cubic-bezier(.2,.75,.24,1)'});
    transitionUntil=performance.now()+260
   }
  }else if(animate&&!reduceMotion&&!from)a.el.animate([{opacity:0},{opacity:1}],{duration:170})
 }
 hideLens();consolePanel()
}
function refresh(animate=true,keep=true){
 cancelPaging();clearTap();hold=null;closeTip();const old=geometry(animate);
 document.body.classList.toggle('solo',S.solo);
 document.body.classList.toggle('folded',S.folded);
 document.body.classList.toggle('dark',S.theme==='dark'||(S.theme==='auto'&&matchMedia('(prefers-color-scheme: dark)').matches));
 document.body.dataset.labels=S.labels;
 arrange(animate,old,null,keep)
}
function select(i,source='menu'){
 const a=devices[i];if(!a)return;
 if(!a.online){connect(i);return}
 if(!members().includes(a)){S.filter='all';S.display=-1}
 if(S.mode==='focus'&&!S.pair.includes(i)){
   S.pair[Math.max(0,S.pair.indexOf(S.sel))]=i
 }
 S.sel=i;refresh(source!=='screen'||S.mode==='focus')
}
function solo(i){
 if(S.solo){
  S.solo=false;
  if(soloOrigin){Object.assign(S,soloOrigin);soloOrigin=null}
  refresh(true);return
 }
 if(!devices[i]?.online)return;
 soloOrigin={pair:S.pair.slice(),sel:S.mode==='focus'&&!S.pair.includes(i)?S.sel:i,page:S.page};
 S.sel=i;S.solo=true;S.zooms.solo=100;refresh(true)
}
function mode(m){
 soloOrigin=null;S.mode=m;S.solo=false;S.page=0;
 refresh();viewport.scrollTo(0,0)
}
function zoom(v){
 const el=active()?.el,box=el?.getBoundingClientRect(),region=viewport.getBoundingClientRect();
 const k=S.zooms[scaleKey()]=clamp(+v,60,150);
 arrange();if(box&&k>100){
 const next=el.getBoundingClientRect();viewport.scrollBy(next.left+next.width/2-clamp(box.left+box.width/2,region.left,region.right),next.top+next.height/2-clamp(box.top+box.height/2,region.top,region.bottom))
 }
 flash(k===100?'适应窗口':k+'%')
}
window.addEventListener('resize',()=>{cancelAnimationFrame(resizeFrame);resizeFrame=requestAnimationFrame(()=>{if(!ready)return;if(!setup)dismiss();refresh(false)})})
