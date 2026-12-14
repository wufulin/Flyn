async function runPagingChecks({test,stable,buttonAct,rect,output}){
 output.reduced=reduceMotion;
 const wait=ms=>new Promise(resolve=>setTimeout(resolve,ms));
 const wheel=(x,y,target=viewport,extra={})=>{
  const e=new WheelEvent('wheel',{deltaX:x,deltaY:y,bubbles:true,cancelable:true,...extra});
  target.dispatchEvent(e);return e.defaultPrevented
 };
 const stop=()=>{stable();if(motion[0])motion[0].onfinish();stable()};
 const pointer=(el,type,x,y)=>el.dispatchEvent(new PointerEvent('pointer'+type,{bubbles:true,isPrimary:true,pointerType:'mouse',pointerId:4,clientX:x,clientY:y}));
 const trans=el=>new DOMMatrix(getComputedStyle(el).transform);
 const rectKey=el=>{const b=rect(el);return [b.x,b.y,b.width,b.height].join(',')};
 S.lens=false;S.alt=false;S.zooms.all=100;S.labels='auto';
 adjustFleet(32);mode('tile');stable();
 const consoleBefore=rectKey($('#console'));
 const before=Array.from(pageLive.children);
 test(wheel(0,105,devices[0].canvas),'wheel accepted on device');
 test(S.page===1&&currentList[0]===S.capacity,'wheel to next page');
 test(rectKey($('#console'))===consoleBefore,'stable panel');
 if(reduceMotion){
  test(!motion.length&&ghostClip.hidden,'instant reduced-motion turn')
 }else{
  test(motion.length===2&&pageGhost.firstElementChild===before[0],'reused outgoing canvases');
  for(const a of motion){a.pause();a.currentTime=125}
  const old=trans(pageGhost),now=trans(pageLive);
  test(old.m42<0&&now.m42>0&&now.m41===0,'vertical motion direction');
  test(Math.abs(now.m42-old.m42-viewport.clientHeight)<1,'continuous page spacing')
 }
 stop();
 for(const y of [79,68,30,13,5,5,1,-1,1])wheel(0,y);
 test(S.page===1,'no cascading turn after gesture inertia');
 await wait(205);
 test(wheel(-78,3)&&S.page===0,'horizontal trackpad reverse');
 if(!reduceMotion){
  for(const a of motion){a.pause();a.currentTime=120}
  test(trans(pageLive).m41<0&&trans(pageGhost).m41>0&&trans(pageLive).m42===0,'horizontal motion direction')
 }
 stop();await wait(195);
 wheel(0,-108);test(S.page===0,'first page resists overscroll');stop();
 await wait(192);
 wheel(0,4);wheel(0,5);await wait(193);stop();
 test(S.page===0&&trans(pageLive).isIdentity,'small noise rebounds');
 for(const y of [8,9,10,14])wheel(1,y);
 test(S.page===1,'accumulate small wheel events');
 stop();await wait(194);
 test(!wheel(0,80,$('#list'))&&S.page===1,'console list unaffected');
 test(!wheel(0,80,viewport,{ctrlKey:true})&&!wheel(0,80,viewport,{metaKey:true})&&S.page===1,'browser zoom unaffected');
 buttonAct('settings');test(!wheel(0,80)&&S.page===1,'popup protects underlying page');dismiss();
 solo(S.sel);stable();test(!wheel(0,80)&&S.solo,'solo protected');solo(S.sel);stable();
 zoom(130);test(!wheel(0,80)&&S.page===1,'zoomed canvas scroll preserved');zoom(100);
 pageTo(S.pages-1);stop();const last=S.page;
 test(rectKey($('#console'))===consoleBefore,'stable panel on last page');
 wheel(0,96);test(S.page===last,'last page does not wrap');stop();await wait(195);
 mode('focus');stable();const pair=S.pair.slice(),pinned=pair.map(i=>rectKey(devices[i].el)),rail=laidOut.slice(2);
 wheel(1,2,$('#pages'),{deltaMode:1});
 test(S.page===1&&S.sel===pair[0]&&pair.every((id,j)=>pinned[j]===rectKey(devices[id].el)),'main pair stays fixed');
 test(laidOut.slice(2).every(id=>!rail.includes(id)),'rail moves independently');
 stop();await wait(195);
 mode('all');S.page=0;refresh(false,false);stable();
 const target=pageLive.querySelector('.screen'),r=rect(target);
 pointer(target,'down',r.x+35,r.y+50);
 pointer(target,'move',r.x-68,r.y+50);
 test(S.page===0&&hold===null,'drag does not send phone tap');
 if(!reduceMotion)test(trans(pageLive).m41<0&&!ghostClip.hidden&&pageGhost.children.length===idsOnPage(1).length,'drag reveals neighbouring devices');
 pointer(target,'up',r.x-85,r.y+50);stop();
 test(S.page===1&&ghostClip.hidden&&!pageGhost.children.length,'drag completion and cleanup');
 pointer(board,'down',80,200);pointer(board,'move',80,217);pointer(board,'up',80,217);stop();
 test(S.page===1,'shallow drag returns');
 pointer(board,'down',80,200);pointer(board,'move',80,310);pointer(board,'up',80,310);stop();
 test(S.page===0,'blank space swipe backwards');
 pointer(board,'down',80,250);pointer(board,'move',80,120);pointer(board,'cancel',80,120);stop();
 test(S.page===0&&!peek&&!drag,'pointer cancel restores page');
 pageTo(1);mode('tile');stable();
 test(ghostClip.hidden&&pageGhost.childElementCount===0&&trans(pageLive).isIdentity,'layout change interrupts slide');
 const selected=active(),screen=selected.el.firstElementChild,pos=rect(screen),cur=S.page;
 pointer(screen,'down',pos.x+18,pos.y+pos.height*.7);pointer(screen,'move',pos.x+18,pos.y+pos.height*.4);pointer(screen,'up',pos.x+18,pos.y+pos.height*.35);
 test(S.page===cur&&!drag,'phone gestures in tile do not turn pages');
 test($('.brand b').textContent==='Flyn'&&document.title.startsWith('Flyn'),'fixed name');
 const mark=$('.brand img');
 test(mark.src===approvedLogo&&mark.naturalWidth===256&&$('link[rel=icon]').href===mark.src,'approved icon in control panel and tab');
 buttonAct('settings');
 test(!popup.hidden&&!popup.querySelector('[data-act="icons"]')&&popup.querySelector('[data-act="help"]'),'final settings without icon trial');
 dismiss();
 const reference=new Image();await preload(reference,approvedLogo);
 const pixels=img=>{
   const sample=document.createElement('canvas').getContext('2d');
   sample.drawImage(img,0,0,16,16);
   return sample.getImageData(0,0,16,16).data;
 };
 const actual=pixels(mark),expected=pixels(reference);
 test(actual[3]===0&&expected[4*(8*16+8)+3]>0&&actual.every((value,j)=>value===expected[j]),'match approved thumbnail RGBA channels');
 adjustFleet(4);S.manual.tile=4;refresh(false);stable();test(!wheel(0,120)&&S.pages===1&&S.page===0,'single page scroll ignored')
}
