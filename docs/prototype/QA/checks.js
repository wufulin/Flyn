window.addEventListener('load',()=>setTimeout(runChecks,125));
async function runChecks(){
 if(!ready){setTimeout(runChecks,50);return}
 const output={size:[innerWidth,innerHeight],tests:0,checks:[],errors:[]};
 const test=(ok,label)=>{output.tests++;if(!ok)output.errors.push(label)};
 const finish=()=>{const pre=document.createElement('pre');pre.id='results';pre.textContent=JSON.stringify(output);document.body.appendChild(pre)};
 const buttonAct=c=>{const b=document.querySelector('[data-act="'+c+'"]');if(!b)throw Error('missing button '+c);b.click()};
 const vis=el=>getComputedStyle(el).visibility==='visible'&&getComputedStyle(el).display!=='none'&&+getComputedStyle(el).opacity>.5;
 const shown=()=>Array.from(document.querySelectorAll('.caption')).filter(vis).map(el=>+el.closest('.device').dataset.id);
 const rect=el=>el.getBoundingClientRect();
 const on=el=>el.dispatchEvent(new PointerEvent('pointerenter',{pointerType:'mouse'}));
 const off=el=>el.dispatchEvent(new PointerEvent('pointerleave',{pointerType:'mouse'}));
 const stable=()=>{document.getAnimations().forEach(a=>a.finish());transitionUntil=0;void board.offsetWidth};
 const overlap=(a,b)=>Math.min(a.right,b.right)-Math.max(a.left,b.left)>.1&&Math.min(a.bottom,b.bottom)-Math.max(a.top,b.top)>.1;
 function inspect(tag,log=true){
  stable();
  const boxes=Array.from(board.querySelectorAll('.screen'),rect), bounds=rect(viewport),consoleBox=rect($('#console'));
  test(boxes.length===currentList.length,tag+' count');
  test(!S.solo||boxes.length===1,tag+' solo');
  test(document.querySelectorAll('.device.current').length===(active()?1:0),tag+' one current');
  if(active())test(+$('#list .entry[aria-pressed=true]').dataset.id===S.sel,tag+' panel selection');
  shift('keydown');stable();
  const labels=Array.from(board.querySelectorAll('.caption'),rect);
  test(shown().length===boxes.length,tag+' captions revealed');
  boxes.forEach((a,i)=>{
   test(a.width>0&&a.height>0&&a.left>=bounds.left-.1&&a.top>=bounds.top-.1&&a.right<=bounds.right+.1&&a.bottom<=bounds.bottom+.1,tag+' out '+i);
   test(!overlap(consoleBox,a),tag+' console '+i);
   test(!boxes.some((b,j)=>j>i&&overlap(a,b)),tag+' overlap '+i);
   test(!boxes.some(b=>overlap(labels[i],b)),tag+' caption-collision '+i);
   test(labels[i].bottom<=bounds.bottom+.1,tag+' label-cut '+i);
   test(!labels.some((b,j)=>j>i&&overlap(labels[i],b)),tag+' labels '+i);
  });
  shift('keyup');stable();
  const widths=boxes.map(r=>Math.round(r.width));
  if(log)output.checks.push([tag,boxes.length,S.capacity,S.pages,Math.min(...widths),Math.max(...widths)])
 }
 function screenTap(i){
  const el=devices[i].el.querySelector('.screen'),b=rect(el);
  for(const type of ['pointerdown','pointerup'])el.dispatchEvent(new PointerEvent(type,{bubbles:true,isPrimary:true,pointerType:'mouse',pointerId:1,clientX:b.left+b.width*.5,clientY:b.top+b.height*.55}))
 }
 function shift(type){document.dispatchEvent(new KeyboardEvent(type,{key:'Shift'}))}
 try{
  test(popup.hidden&&S.factor===4,'retired icon link opens the workspace and keeps preferences');
  test($('.brand img').src===approvedLogo&&$('link[rel=icon]').href===approvedLogo,'saved preview cannot override the approved mark');
  S.labels='auto';refresh(false);stable();inspect('tile');test(shown().length===0,'initial hide');
  const el=devices[1].el;
  const oldpos=rect(el);
  on(el);stable();test(shown().join(',')==='1','single hover');
  test($('#list [data-id="1"]').classList.contains('lit'),'row hover');off(el);stable();
  test(!shown().length,'mouseleave');
  test(oldpos.top===rect(el).top&&oldpos.width===rect(el).width,'hover reflow');
  on($('#list [data-id="1"]'));stable();test(shown().join(',')==='1','console hover');
  buttonAct('select:1');stable();test(!shown().length,'panel replacement');
  shift('keydown');stable();test(shown().length===laidOut.length,'reveal');shift('keyup');stable();test(!shown().length,'unreveal');
  buttonAct('settings');buttonAct('labels:on');stable();test(shown().length===laidOut.length,'persistent names');
  buttonAct('labels:off');stable();test(!shown().length,'all hidden');buttonAct('labels:auto');dismiss();
  buttonAct('mode:focus');inspect('focus');
  buttonAct('mode:all');inspect('overview');
  const app=devices[0].app;screenTap(0);test(S.sel===0&&pendingID===null&&devices[0].app===app,'overview select');
  screenTap(0);test(S.solo,'double click');inspect('solo');
  buttonAct('unzoom');stable();test(!S.solo&&S.mode==='all'&&S.sel===0,'restore');
  buttonAct('add');buttonAct('fleet:32');inspect('32 devices');
  const pageCount=S.pages,all=[];
  for(let p=0;p<pageCount;p++){
    if(p)buttonAct('nextPage');
    inspect('page'+p,false);all.push(...laidOut);
  }
  test(all.length===32&&all.every((i,j)=>i===j),'page coverage');
  for(let p=pageCount-1;p>0;p--)buttonAct('prevPage');
  test(S.page===0,'back to page 1');
  if(innerWidth>=1280){
    for(const n of [8,10,12,16]){
      buttonAct('density');buttonAct('densitySet:'+n);inspect('manual '+n,false);test(currentList.length===n,'manual '+n);
    }
    buttonAct('density');buttonAct('densitySet:0');
  }
  buttonAct('devices');buttonAct('filter:ios');test(laidOut.every(i=>devices[i].ios),'ios filter');
  buttonAct('devices');buttonAct('filter:android');test(laidOut.every(i=>!devices[i].ios),'android filter');
  buttonAct('devices');buttonAct('filter:off');test(!active()&&laidOut.length===1,'offline filter');
  buttonAct('select:11');buttonAct('rejoin:11');test(S.sel===11&&devices[11].online,'rejoin');
  buttonAct('display');buttonAct('move:11');buttonAct('assign:11:1');buttonAct('display');buttonAct('view:1');
  test(currentList.length===1&&S.sel===11,'display assignment');
  buttonAct('display');buttonAct('view:-1');buttonAct('mode:tile');buttonAct('select:0');stable();
  buttonAct('fold');inspect('folded',false);buttonAct('fold');stable();
  buttonAct('settings');buttonAct('compare');inspect('compare',false);
  test(S.mode==='focus'&&active().app==='maps','compare');
  const box=rect(active().el.firstElementChild);
  hoverLens({clientX:box.x+box.width*.51,clientY:box.y+box.height*.55},active().el.firstElementChild);
  test(!loupe.hidden&&loupe.textContent.trim().startsWith(Math.floor(active().w*.51)+' , '+Math.floor(active().h*.55)),'native coordinates');
  buttonAct('home');test(active().app==='home','Home');
  buttonAct('type');$('textarea').value='翎幕试用';buttonAct('write:'+S.sel);
  test(active().note==='翎幕试用'&&active().app==='notes','notes');
  buttonAct('capture');test($('.shot').src.startsWith('data:image/png;'),'snapshot');buttonAct('close');
  select(0);command('rotate:0');inspect('rotate',false);
  test(devices[0].landscape&&rect(devices[0].el).width>rect(devices[0].el).height,'rotate');
  await runPagingChecks({test,stable,buttonAct,rect,output});
  runSetupChecks({test,stable,buttonAct,rect,output,screenTap});
 }catch(e){output.errors.push(String(e)+e.stack.slice(0,280))}
 finish();
}
