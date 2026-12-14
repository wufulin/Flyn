function hideLens(){loupe.hidden=true;prevPointer=null}
function hoverLens(e,screen){
 const dev=active();if(!dev||dev.el?.firstElementChild!==screen||!popup.hidden)return hideLens();
 prevPointer={clientX:e.clientX,clientY:e.clientY};
 if(!S.lens&&!S.alt){loupe.hidden=true;return}
 const b=screen.getBoundingClientRect(),x=e.clientX,y=e.clientY,u=(x-b.left)/b.width,v=(y-b.top)/b.height;
 if(u<0||u>1||v<0||v>1)return hideLens();
 loupe.hidden=false;const r=loupe.offsetWidth/2;
 let left=x+r+22+r<innerWidth-8?x+22:x-2*r-22;
 let top=clamp(y-r-30,9,innerHeight-2*r-9);
 if(left<6){left=clamp(x-r,8,innerWidth-2*r-8);top=y>2*r+24?y-2*r-14:y+14}
 Object.assign(loupe.style,{left:left+'px',top:top+'px'});
 const ctx=loupe.firstElementChild.getContext('2d'),k=440/(2*r-8)*S.factor;
 ctx.fillStyle='#dadbe0';ctx.fillRect(0,0,440,440);
 ctx.drawImage(dev.canvas,220-b.width*u*k,220-b.height*v*k,b.width*k,b.height*k);
 for(const [color,width] of [['#fff9',5],['#0d1839d4',2]]){
 ctx.lineWidth=width;ctx.strokeStyle=color;ctx.beginPath();
 for(let i=0;i<4;i++){ctx.moveTo(220+Math.cos(i*tau/4)*10,220+Math.sin(i*tau/4)*10);ctx.lineTo(220+Math.cos(i*tau/4)*222,220+Math.sin(i*tau/4)*222)}
 ctx.stroke()}
 ctx.fillStyle=blue;ctx.beginPath();ctx.arc(220,220,4.5,0,tau);ctx.fill();
 const p=Math.min(dev.w-1,Math.floor(u*dev.w)),q=Math.min(dev.h-1,Math.floor(v*dev.h));
 loupe.querySelector('span').textContent=p+' , '+q+' px';if($('#coord'))$('#coord').textContent='X '+p+'　Y '+q+' px'
}
function tap(a,u,v){
 if(!mayControl(a)||a.id!==S.sel||!a.el)return;
 const x=390*u,y=390*a.h/a.w*v;

 const h=a.hits.findLast(o=>x>=o.x&&x<o.x+o.w&&y>=o.y&&y<o.y+o.h);
 if(h)interact(a,h.key,x,y);
 if(prevPointer&&!loupe.hidden)hoverLens(prevPointer,a.el.firstElementChild)
}
function ripple(a,u,v){
 const pulse=document.createElement('i');pulse.className='touch';pulse.style.left=u*100+'%';pulse.style.top=v*100+'%';a.el.firstElementChild.append(pulse);setTimeout(()=>pulse.remove(),470);
}
board.addEventListener('pointerdown',e=>{
 const sc=e.target.closest('.screen');if(!sc||e.button!==0||e.isPrimary===false)return;
 if(performance.now()<transitionUntil||moving()||peek)return;
 const a=devices[+sc.parentNode.dataset.id];hold={x:e.clientX,y:e.clientY,id:a.id,screen:sc,selected:S.sel===a.id,pointer:e.pointerId};
 if(mayControl(a)&&hold.selected&&(S.solo||S.mode!=='all')){const box=sc.getBoundingClientRect();ripple(a,(e.clientX-box.left)/box.width,(e.clientY-box.top)/box.height)}
 if(e.isTrusted)sc.setPointerCapture(e.pointerId);
});
board.addEventListener('pointerup',e=>{
 if(!hold||hold.pointer!==e.pointerId)return;
 let {x,y,id,selected,screen}=hold;hold=null;const a=devices[id];if(!a.el)return;
 if(!a.online){connect(id);return}
 const box=screen.getBoundingClientRect(),dx=e.clientX-x,dy=e.clientY-y,t=performance.now();
 if(Math.hypot(dx,dy)>10){
  clearTap();
  if(!selected||!mayControl(a)||(!S.solo&&S.mode==='all'))return;
  if(Math.abs(dx)>Math.abs(dy)&&Math.abs(dx)>box.width*.1&&['photos','camera'].includes(a.app))interact(a,dx<0?'nextPhoto':'prevPhoto');
  else if(dy<-box.height*.085)openApp(a,a.app==='home'?'apps':'home');
  else if(dy>box.height*.08||dx>box.width*.18)back(a);
  hideLens();return
 }
 const u=(x-box.left)/box.width,v=(y-box.top)/box.height;
 if(u<0||u>=1||v<0||v>=1)return;
 if(lastTap&&lastTap.id===id&&t-lastTap.t<315&&Math.hypot(lastTap.x-x,lastTap.y-y)<12){
   clearTap();solo(id);return
 }
 if(pendingID!==null&&lastTap&&pendingID===id){tap(a,lastTap.u,lastTap.v)}
 clearTap();
 if(!selected&&a.el.classList.contains('preview')){
   lastTap={id,x,y,t,u,v};
   nextTap=setTimeout(()=>select(id,'screen'),300);return
 }
 if(!selected)select(id,'screen');
 lastTap={id,x,y,t,u,v};
 if(selected&&(S.solo||S.mode!=='all')){
  if(viewOnly(a)){nextTap=setTimeout(()=>{flash('仅投屏 · 在控制台点「配置控制」');lastTap=null},315);return}
  pendingID=id
 }
 nextTap=setTimeout(()=>{if(pendingID===id)tap(a,u,v);lastTap=null;pendingID=null},315)
});
board.addEventListener('pointercancel',()=>{hold=null;clearTap()});
board.addEventListener('pointermove',e=>{
 const sc=e.target.closest('.screen');if(sc&&e.pointerType!=='touch')hoverLens(e,sc);else hideLens()
});
board.addEventListener('pointerleave',hideLens);
viewport.addEventListener('scroll',hideLens);
board.addEventListener('contextmenu',e=>{
 const el=e.target.closest('.device');if(el){e.preventDefault();deviceMenu({top:e.clientY,left:e.clientX,bottom:e.clientY},+el.dataset.id)}
});
$('#list').addEventListener('contextmenu',e=>{
 const el=e.target.closest('.entry');
 if(el){e.preventDefault();deviceMenu({top:e.clientY,left:e.clientX,bottom:e.clientY},+el.dataset.id)}
});
document.addEventListener('pointerdown',e=>{
 if(!popup.hidden&&!popup.contains(e.target)&&shade.hidden){
  dismiss();if(e.target.closest('.screen')){e.stopPropagation();return}
 }
},true);
document.addEventListener('click',e=>{
 if(e.target===shade){dismiss();return}
 const b=e.target.closest('button');
 if(b?.dataset.act)command(b.dataset.act,b);
 if(b?.classList.contains('screen')&&!e.detail&&e.isTrusted){
  const id=Number(b.parentElement.dataset.id);if(id!==S.sel)select(id);else solo(id)
 }
});
document.addEventListener('pointerover',e=>{
 closeTip();const b=e.target.closest('button');if(!b||b.matches('.screen,.entry,.caption button')||!popup.hidden||e.pointerType==='touch')return;
 const s=b.dataset.tip||b.getAttribute('aria-label');if(!s)return;
 tipTimer=setTimeout(()=>{const r=b.getBoundingClientRect(),t=$('#tip');t.textContent=s;t.hidden=false;t.style.left=clamp(r.left+r.width/2-t.offsetWidth/2,8,innerWidth-t.offsetWidth-8)+'px';t.style.top=(r.top>innerHeight/2?r.top-33:r.bottom+6)+'px'},600)
});
document.addEventListener('pointerout',closeTip);
function alt(on){
 if(S.alt===on)return;S.alt=on;updateTarget();
 if(prevPointer&&active()?.el)hoverLens(prevPointer,active().el.firstElementChild);
 if(!S.lens&&!on)loupe.hidden=true
}
document.addEventListener('keydown',e=>{
 if(e.key==='Escape'){
  clearTap();e.preventDefault();if(!popup.hidden)dismiss();
  else if(S.solo)solo(S.sel);
  else if(S.lens){S.lens=false;updateTarget();hideLens()}
  else if(S.zooms[scaleKey()]!==100)zoom(100);
  else if(S.folded){S.folded=false;refresh()}
  else if(S.mode==='focus')mode('tile');
  return
 }
 if(!popup.hidden){
  if(setup&&e.key==='Enter'&&e.target.matches('input[type=text],input[type=password]')){e.preventDefault();popup.querySelector('button.primary:not(:disabled)')?.click();return}
  if(e.key==='Enter'&&$('textarea')&&(e.metaKey||e.ctrlKey)){e.preventDefault();command('write:'+S.sel)}
  if(e.key==='Tab'&&!shade.hidden){const choices=[...popup.querySelectorAll('button:not(:disabled),textarea,input:not(:disabled)')],n=choices.indexOf(document.activeElement);e.preventDefault();choices[(n+(e.shiftKey?-1:1)+choices.length)%choices.length].focus()}
  return
 }
 if(e.key==='Alt'){e.preventDefault();alt(true);return}
 if(e.metaKey||e.ctrlKey||e.altKey||e.repeat)return;
 if(e.key==='Shift'){document.body.classList.add('reveal');return}
 if(e.key==='['||e.key===']'||e.key==='PageUp'||e.key==='PageDown'){
   e.preventDefault();pageTo(S.page+(['[','PageUp'].includes(e.key)?-1:1));return
 }
 if(e.key===' '&&document.activeElement?.matches('button:focus-visible:not(.screen)'))return;
 const key=e.key.toLowerCase();
 if(['1','2','3'].includes(key)){mode(modes[Number(key)-1]);return}
 if(key==='arrowright'||key==='arrowleft'){
  const ids=laidOut.filter(i=>devices[i].online);if(!ids.length)return;
  const idx=ids.indexOf(S.sel);select(ids[(idx+(key==='arrowright'?1:-1)+ids.length)%ids.length]);e.preventDefault();return
 }
 if(key===' '&&active()){e.preventDefault();solo(S.sel);return}
 const cmd=({c:'fold',h:'home','?':'help','0':'fit','+':'more','=':'more','-':'less',m:'lens',backspace:'back'})[key];
 if(cmd){e.preventDefault();command(cmd)}
});
document.addEventListener('keyup',e=>{if(e.key==='Alt')alt(false);if(e.key==='Shift')document.body.classList.remove('reveal')});
window.addEventListener('blur',()=>{alt(false);hideLens();hold=null;clearTap();closeTip();document.body.classList.remove('reveal');clearHint()});
setInterval(()=>{for(const a of devices)if(a.online&&a.playing){a.progress=(a.progress+1)%243;if(a.app==='music'&&a.el)draw(a)}},1000);
Promise.all([preload(walls,artwork.walls),preload(travel,artwork.travel)]).then(()=>{
 recall();ready=true;
 if(location.hash==='#focus')S.mode='focus';
 if(location.hash==='#overview')S.mode='all';
 const hash=location.hash.slice(1);
 if(['8','10','12','16','32'].includes(hash)){
   S.mode='all';
   const n=Number(hash);
   if(n<=16)S.manual.all=n;
   if(n>devices.length)adjustFleet(n)
 }
 refresh(false);
 openSetupLink();
 window.addEventListener('hashchange',openSetupLink);
 new ResizeObserver(()=>{if(ready)arrange(false,new Map(),null,true)}).observe(viewport)
}).catch(err=>{console.error(err);flash('无法加载模拟画面')});
