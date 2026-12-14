const pageLive=$('#pageLive'), pageGhost=$('#pageGhost'), pageClip=$('#pageClip'), ghostClip=$('#pageGhostClip');
const pagingArea=$('#workspace');
let motion=[],drag=null,wheelRun=null,wheelEnd,peek=null;
function idsOnPage(n){
 return members().filter(a=>S.mode!=='focus'||!S.pair.includes(a.id))
  .slice(n*S.capacity,(n+1)*S.capacity).map(a=>a.id)
}
function hasPage(n){return n>=0&&n<S.pages}
function canPage(){
 return ready&&popup.hidden&&!S.solo&&S.pages>1&&S.zooms[scaleKey()]<=100&&!S.alt&&!S.lens
}
function shiftPage(axis,px){
 return axis==='x'?'translate3d('+px+'px,0,0)':'translate3d(0,'+px+'px,0)'
}
// Only the small preview strip moves in Focus mode. The two main screens stay interactive at rest.
function pageRegion(axis){
 const w=viewport.clientWidth,h=viewport.clientHeight;
 let left=0,top=0;
 if(S.mode==='focus'){
  const box=pageSpec.rect;
  if(w/h<1.02)top=Math.max(0,box.y-6);
  else left=Math.max(0,box.x-8)
 }
 const clip='inset('+top+'px 0 0 '+left+'px)';
 pageClip.style.clipPath=ghostClip.style.clipPath=clip;
 return axis==='x'?w-left:h-top
}
function endMotion(){
 for(const a of motion){a.onfinish=null;a.cancel()}
 motion=[];peek=null;
 pageLive.style.transform=pageGhost.style.transform='';
 pageClip.style.clipPath=ghostClip.style.clipPath='';
 ghostClip.hidden=true;pageGhost.replaceChildren();
 pagingArea.classList.remove('paging')
}
function cancelPaging(){
 if(motion.length||peek)endMotion();
 drag=null;
 if(!wheelRun?.locked){clearTimeout(wheelEnd);wheelRun=null}
}
function startMotion(){
 clearHint();hideLens();closeTip();clearTap();hold=null;
 pagingArea.classList.add('paging')
}
function moving(){return motion.some(a=>a.playState==='running')}
function settle(axis,liveFrom,ghostFrom,ghostTo,duration){
 const slide=(layer,from,to)=>layer.animate(
   [{transform:shiftPage(axis,from)},{transform:shiftPage(axis,to)}],
   {duration,easing:'cubic-bezier(.22,.76,.24,1)',fill:'both'});
 motion=[slide(pageLive,liveFrom,0)];
 if(!ghostClip.hidden)motion.push(slide(pageGhost,ghostFrom,ghostTo));
 motion[0].onfinish=endMotion
}
function pageTo(n,axis='x',offset=0){
 if(S.solo||!hasPage(n)||n===S.page)return;
 const direction=Math.sign(n-S.page);
 const animate=!reduceMotion&&S.zooms[scaleKey()]<=100;
 const leaving=animate?[...pageLive.children]:[];
 cancelPaging();clearHint();
 S.page=n;$('#list').scrollTop=0;
 refresh(false,false);viewport.scrollTo(0,0);
 if(S.folded)flash((S.page+1)+' / '+S.pages);
 if(!animate)return;
 // Reuse detached canvases as a non-interactive outgoing page. No screen capture or pixel copies.
 startMotion();
 for(const node of leaving)node.classList.remove('current','pointed');
 pageGhost.replaceChildren(...leaving);ghostClip.hidden=false;
 const distance=direction*pageRegion(axis);
 const fraction=Math.min(1,Math.abs(offset/distance));
 settle(axis,distance+offset,offset,-distance,Math.round(350-160*fraction))
}
function pullPage(axis,delta,showNeighbour){
 if(reduceMotion)return;
 if(!peek){
   endMotion();startMotion();
   peek={axis,span:pageRegion(axis),neighbour:null,amount:0}
 }
 const n=S.page+Math.sign(delta),valid=hasPage(n)&&n!==S.page;
 const amount=valid?clamp(-delta,-peek.span,peek.span):-Math.sign(delta)*32*(1-Math.exp(-Math.abs(delta)/92));
 peek.amount=amount;
 pageLive.style.transform=shiftPage(axis,amount);
 if(!showNeighbour)return;
 if(n!==peek.neighbour){
   peek.neighbour=n;pageGhost.replaceChildren();ghostClip.hidden=!valid;
   if(valid){
    const {rect,cols,rows,preview}=pageSpec;
    grid(idsOnPage(n),rect,cols,rows,preview,false,true)
   }
 }
 pageGhost.style.transform=shiftPage(axis,amount+Math.sign(delta)*peek.span)
}
function rebound(){
 if(!peek)return;
 const {amount,axis,span}=peek;
 if(!amount){endMotion();return}
 const edge=-Math.sign(amount)*span;
 settle(axis,amount,amount+edge,edge,215)
}
function turnWheel(e){
 if(!canPage()||e.ctrlKey||e.metaKey||e.altKey||drag||hold||(!e.deltaX&&!e.deltaY))return;
 e.preventDefault();
 clearTimeout(wheelEnd);
 // A trackpad can keep emitting inertia long after the transition finishes.
 // Unlock only after the stream of deltas has stopped.
 wheelEnd=setTimeout(()=>{
   const pending=wheelRun;wheelRun=null;
   if(pending&&!pending.locked)rebound()
 },170);
 if(wheelRun?.locked)return;
 if(moving()){wheelRun={locked:true};return}
 if(motion.length)endMotion();
 let dx=e.deltaX,dy=e.deltaY;
 if(e.shiftKey&&!dx){dx=dy;dy=0}
 if(!wheelRun)wheelRun={axis:Math.abs(dx)>Math.abs(dy)?'x':'y',sum:0,locked:false};
 const w=wheelRun;
 const delta=w.axis==='x'?dx:dy;
 if(!delta)return;
 w.sum+=delta*(e.deltaMode===1?40:e.deltaMode===2?viewport.clientHeight:1);
 if(Math.abs(w.sum)<40){
   pullPage(w.axis,w.sum,false);
   return
 }
 w.locked=true;
 const next=S.page+Math.sign(w.sum);
 if(hasPage(next))pageTo(next,w.axis,peek?.amount||0);
 else {pullPage(w.axis,w.sum,false);rebound()}
}
for(const zone of [viewport,$('#pages')])zone.addEventListener('wheel',turnWheel,{passive:false});

// Drag on empty space, overview screens or Focus previews. Never steal drags from an operable phone.
viewport.addEventListener('pointerdown',e=>{
 if(!canPage()||e.button!==0||!e.isPrimary||moving()||e.target.closest('.caption'))return;
 const tile=e.target.closest('.device');
 if(tile&&S.mode!=='all'&&!tile.classList.contains('preview'))return;
 cancelPaging();
 drag={id:e.pointerId,x:e.clientX,y:e.clientY,axis:null,delta:0,at:performance.now()}
},true);
function dragUpdate(e){
 if(!drag||drag.id!==e.pointerId)return;
 const dx=drag.x-e.clientX,dy=drag.y-e.clientY;
 if(!drag.axis){
   if(Math.max(Math.abs(dx),Math.abs(dy))<9)return;
   drag.axis=Math.abs(dx)>Math.abs(dy)?'x':'y';
   clearTap();hold=null;hideLens();
   if(e.isTrusted&&e.buttons)viewport.setPointerCapture(e.pointerId)
 }
 e.stopPropagation();
 drag.delta=drag.axis==='x'?dx:dy;
 pullPage(drag.axis,drag.delta,true)
}
viewport.addEventListener('pointermove',dragUpdate,true);
viewport.addEventListener('pointerup',e=>{
 if(!drag||drag.id!==e.pointerId)return;
 dragUpdate(e);
 const {axis,delta,at}=drag;drag=null;
 if(!axis)return;
 const next=S.page+Math.sign(delta),distance=Math.abs(delta);
 const threshold=Math.min(88,(peek?.span||viewport.clientWidth)*.16);
 const flick=distance>=26&&distance/Math.max(1,performance.now()-at)>.48;
 if(hasPage(next)&&(distance>=threshold||flick))pageTo(next,axis,peek?.amount||0);
 else rebound()
},true);
viewport.addEventListener('pointercancel',()=>{drag=null;if(!moving())rebound()},true);
window.addEventListener('blur',()=>{wheelRun=null;cancelPaging()});
