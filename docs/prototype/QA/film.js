// Deterministic UI preview frames. No input is sent to the desktop.
window.addEventListener('load',()=>setTimeout(function preview(){
 if(!ready){setTimeout(preview,25);return}
 const [scene,frameText]=location.hash.slice(1).split('_'),frame=Number(frameText);
 if(scene==='wall')adjustFleet(32);
 if(scene==='focus')mode('focus');
 const finish=()=>{document.getAnimations().forEach(a=>a.finish());void board.offsetWidth;transitionUntil=0};
 finish();
 const pointer=(kind,x)=>board.dispatchEvent(new PointerEvent('pointer'+kind,{bubbles:true,pointerId:23,isPrimary:true,pointerType:'mouse',clientX:x,clientY:453}));
 if(frame<0)return;
 if(scene==='wall'){
   const offset=j=>Math.round(318*(1-Math.cos(j/18*Math.PI/2)));
   pointer('down',902);
   if(frame<18){pointer('move',902-offset(frame));return}
   pointer('move',902-318);pointer('up',902-318);
 }else{
   viewport.dispatchEvent(new WheelEvent('wheel',{bubbles:true,cancelable:true,deltaX:scene==='focus'?76:0,deltaY:scene==='tile'?90:0}))
 }
 if(!motion.length)throw Error('no slide in '+scene);
 for(const a of motion){
   a.pause();
   const time=(scene==='wall'?frame-18:frame)*1000/60;
   a.currentTime=Math.min(a.effect.getTiming().duration,time)
 }
 document.getAnimations().filter(a=>!motion.includes(a)).forEach(a=>a.finish())
},230));
