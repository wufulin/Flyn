// Offline walkthrough. Only committed sessions reach the device list.
let setup=null;
const viewOnly=a=>!!a?.online&&a.control==='view';
const mayControl=a=>!!a?.online&&!viewOnly(a);
const mayType=a=>mayControl(a)&&a.control!=='touch';
const routeName=a=>a.connection==='usb'?'USB':'Wi-Fi';
function linkSummary(a){
 if(!a.link)return routeName(a);
 return a.ios?(viewOnly(a)?'AirPlay · 仅投屏':'AirPlay + USB 触控'):'scrcpy · '+routeName(a)+(viewOnly(a)?' · 仅投屏':'');
}
function statusLine(a){
 const b=$('#connection');
 b.hidden=!a?.online||!a.link;
 if(b.hidden)return;
 b.dataset.act='details:'+a.id;
 b.innerHTML=ico(viewOnly(a)?'view':'shield',15)+'<span>'+linkSummary(a)+'</span><b>'+(viewOnly(a)?'配置控制':'详情')+'</b>'+ico('right',13)
}
function setupDevice(os,id=null,route){
 if(id===null&&devices.length>=32){flash('演示最多 32 台，请先减少数量');return}
 const prev=devices[id],number=(id??devices.length)+1,ios=os==='ios',model=ios?0:1;
 setup={os,id,model,receiver:'Flyn · '+String(number).padStart(2,'0'),name:prev?.name||examples[model][0]+' · '+number};
 if(!ios&&prev?.connection==='wifi'){
  setup.route='wifi';setupStep('address')
 }else startRoute(route||(ios?'hid':'usb'))
}
function startRoute(route){
 setup.route=route;
 setup.paired=false;
 setupStep(route==='air'?'air':'prepare')
}
function openSetupLink(){
 const links={'#iphone':['ios','hid'],'#airplay':['ios','air'],'#android':['android','usb'],'#wifi':['android','wifi']};
 const link=links[location.hash];
 if(!link&&location.hash!=='#add')return;
 dismiss();
 if(link)setupDevice(link[0],null,link[1]);
 else newDevices($('[data-act=add]'))
}
const nextBtn=(act,label,cls='')=>button('join:'+act,label,'',cls);
const moreBtn=(act,label)=>nextBtn(act,label,'setupMore');
const infoLine=s=>'<div class="setupInfo">'+ico('info',15)+'<span>'+s+'</span></div>';
const statusRow=(name,value,state='ok')=>`<div class="setupStatus ${state}"><i></i><span>${name}</span><b>${value}</b></div>`;
const checks=(...lines)=>'<div class="setupChecks">'+lines.join('')+'</div>';
const steps=(...lines)=>'<ol class="setupSteps">'+lines.map(([title,copy])=>`<li><div><b>${title}</b><small>${copy}</small></div></li>`).join('')+'</ol>';
function setupBar(action,label,back,other='',disabled=false){
 const left=back?nextBtn(back,'上一步'):button('close','取消');
 return `<div class="setupBar">${other}<span></span>${left}<button class="primary" data-act="join:${action}" ${disabled?'disabled':''}>${label}</button></div>`
}
function setupDialog(os,title,body){
 const heading=os==='ios'?(setup?.route==='air'?'AirPlay':'AirPlay + CoreDevice HID'):'scrcpy + ADB';
 pop(null,`<div class="setupHead"><i class="sign-${os}">${ico(os,25)}</i><div><h2 id="setupTitle">${html(title)}</h2><small>${heading}</small></div><span>离线演示</span></div>${body}`,true);
 popup.classList.add('setup');popup.scrollTop=0;
 popup.setAttribute('aria-labelledby','setupTitle');
 popup.setAttribute('aria-modal','true');
 popup.querySelector('h2').tabIndex=-1;popup.querySelector('h2').focus({preventScroll:true})
}
function routePicker(){
 const opts=setup.os==='ios'?[['hid','投屏并控制'],['air','仅投屏']]:[['usb','USB 数据线'],['wifi','无线调试']];
 return '<div class="routePicker" role="group" aria-label="连接方式">'+opts.map(([r,t])=>`<button data-act="join:${r}" aria-pressed="${r===setup.route}">${t}</button>`).join('')+'</div>'
}
function setupStep(step){
 const s=setup,ios=s.os==='ios',prev=devices[s.id],noun=ios?'iPhone':'Android';
 s.step=step;s.confirmed=false;
 const title=prev?(prev.online?'配置控制':'重新连接')+' · '+noun:'添加 '+noun;
 const receiver=s.receiver;
 const view=s.route==='air'||step==='view';
 const finish=prev?(prev.online?'保存设置':'重新连接'):'完成添加';
 let body='';
 if(step==='prepare'&&ios){
  body=routePicker()+steps(
   ['连接并信任这台 Mac','用 USB 数据线连接，解锁 iPhone，在手机上点「信任」。'],
   ['开启开发者模式','前往「设置 → 隐私与安全性 → 开发者模式」。首次开启需重启并确认。找不到入口时，先用 Xcode 发起配对。'],
   ['检查触控服务','Flyn 会检查开发者服务和触控支持，再引导你开启 AirPlay。']
  )+infoLine('触控为实验功能，暂不支持键盘输入。只看画面可选「仅投屏」。')+
  setupBar('check','模拟检测',null,moreBtn('blocked','模拟不可用'))
 }else if(step==='air'){
  body=(view?routePicker():checks(statusRow('CoreDevice HID','服务就绪 · 等待投屏')))+
   `<div class="receiver">${ico('airplay',26)}<div><small>本次投屏接收端</small><b>${receiver}</b></div></div>`+
   steps(['连接同一 Wi-Fi','让 iPhone 和 Mac 接入同一个无线网络。'],
    ['在 iPhone 上选择接收端','打开「控制中心 → 屏幕镜像」，选择 <strong>'+receiver+'</strong>。如有提示，在手机上输入 Mac 显示的验证码。'])+
   infoLine(view?'仅投屏无需开启开发者模式。之后可从控制台配置触控。':'保持 USB 连接。若刚刚重启，请重新选择上面的接收端。')+
   setupBar('receive','模拟收到画面',view?null:'prepare')
 }else if(step==='prepare'&&s.route==='usb'){
  body=routePicker()+steps(
   ['启用开发者选项','通常在「关于手机」中连续点按版本号 7 次。已启用可跳过。'],
   ['打开 USB 调试','进入「开发者选项」，打开「USB 调试」。用支持数据传输的 USB 线连接 Mac。'],
   ['解锁手机，确认授权','核对 Mac 的 RSA 密钥指纹后，在手机上允许调试。Flyn 将通过 ADB 启动 scrcpy。']
  )+infoLine('无需 Root。已信任这台 Mac 的设备通常可以直接连接。')+
  setupBar('authorized','模拟授权连接',null,moreBtn('unauthorized','模拟未授权'))
 }else if(step==='address'){
  body=checks(statusRow('ADB 无线配对',s.paired?'已配对':'使用已有配对'))+
   steps(['在同一 Wi-Fi 下自动连接','保持手机的无线调试开启。Flyn 会自动查找这台手机并启动 scrcpy。'])+
   infoLine('如果搜不到设备，可以手动输入「无线调试」主页上的 IP 地址和连接端口。')+
   setupBar('discover','模拟自动连接','prepare',moreBtn('manual','手动连接'))
 }else if(step==='prepare'||step==='manual'){
  const pair=step==='prepare';
  body=(pair?routePicker()+steps(['打开无线调试','Android 11 及以上手机与 Mac 连接同一 Wi-Fi。进入「开发者选项 → 无线调试」，选择「使用配对码配对设备」。']):
     checks(statusRow('ADB 无线配对',s.paired?'已配对':'使用已有配对'))+
     steps(['手动连接设备','在「无线调试」主页查看 IP 地址和连接端口。配对弹窗中的临时端口仅用于配对。']))+
    `<div class="setupFields">
      <label>${pair?'配对地址':'连接地址'}<input id="hostPort" type="text" autocorrect="off" spellcheck="false" autocomplete="off" placeholder="IP 地址:端口" maxlength="21"></label>
      ${pair?'<label>六位配对码<input id="pairCode" type="text" autocomplete="off" inputmode="numeric" maxlength="6" placeholder="000000"></label>':''}
     </div><div class="demoFill">${moreBtn('sample','填入示例')}<small>仅用示例数据，请勿输入真实凭据。</small></div>
     <div role="alert" id="pairError" hidden></div>`+
    setupBar(pair?'pair':'attach',pair?'模拟配对':'模拟连接',pair?null:'address',pair?moreBtn('address','已配对'):'')
 }else if(step==='unauthorized'){
  body=checks(statusRow('USB 设备','已发现'),statusRow('ADB 调试','等待手机授权','hold'))+
   steps(['在手机上点「允许」','只在确认 RSA 指纹属于这台 Mac 后授权。未看到弹窗时，解锁手机并重新插拔数据线。'])+
   setupBar('authorized','模拟已授权','prepare')
 }else if(step==='blocked'){
  body=(ios?checks(statusRow('CoreDevice HID','暂不可用','hold'))+
   steps(['检查配对和开发者模式','确认已信任这台 Mac、重启后已确认开发者模式，并保持 USB 连接。'],
    ['检查系统兼容性','Mac 需建立开发者隧道并挂载开发者磁盘映像。若 HID 服务仍不可用，可先用 AirPlay 投屏。']):
   checks(statusRow('ADB · '+(s.route==='usb'?'USB':'Wi-Fi'),'已连接'),statusRow('scrcpy 投屏','已收到画面'),statusRow('输入控制','权限不足','hold'))+
   steps(['检查调试权限','部分小米机型还需开启「USB 调试（安全设置）」并重启。重连后再检查控制权限。']))+
   setupBar('retry','重新检测','prepare',moreBtn('fallback','改为仅投屏'))
 }else if(ios){
  body=checks(statusRow('AirPlay · '+receiver,'已收到画面'),statusRow('CoreDevice HID',view?'未启用':'等待核对',view?'idle':'hold'))+
   (view?infoLine('可以放大和截图。以后选中这台设备，点「配置控制」即可继续。'):
     `<div class="deviceMatch"><b>核对同一台 iPhone</b><small>请确认正在向 ${receiver} 投屏的是通过 USB 配对的 ${html(s.name)}，以免误控其他设备。</small>
      <button data-act="join:confirm" aria-pressed="false"><i>${ico('check',13,2.6)}</i>我已确认是同一台 iPhone</button></div>`)+
   setupBar('finish',finish,'airStep',view?'':moreBtn('view','仅投屏'),!view)
 }else{
  body=checks(statusRow('ADB · '+(s.route==='usb'?'USB':'Wi-Fi'),s.route==='usb'?'已授权':'已配对并连接'),statusRow('scrcpy 投屏','已收到画面'),statusRow('输入控制',view?'未启用':'已就绪',view?'idle':'ok'))+
   infoLine(html(s.name)+(view?' 将以仅投屏方式加入，可稍后配置控制。':' 可使用鼠标和键盘。'))+
   setupBar('finish',finish,view?'blocked':s.route==='usb'?'prepare':'address',view?'':moreBtn('blocked','模拟权限不足'))
 }
 setupDialog(s.os,title,body)
}
function showConnection(id){
 const a=devices[id];
 if(viewOnly(a))return setupDevice(a.os,id);
 setup={id,os:a.os,route:a.ios?'hid':a.connection};
 const rows=a.ios?
   checks(statusRow('AirPlay',a.link.receiver),statusRow('CoreDevice HID · USB','触控已启用'),statusRow('键盘输入','暂不支持','idle')):
   checks(statusRow('ADB',routeName(a)),statusRow('scrcpy','画面已连接'),statusRow('鼠标与键盘','已启用'));
 setupDialog(a.os,a.name,rows+infoLine('关闭控制后，画面将保留。可随时在控制台重新配置。')+
  '<div class="setupBar">'+nextBtn('disable','关闭控制','setupMore')+'<span></span>'+button('close','完成','','primary')+'</div>')
}
function setupAction(act){
 const s=setup;
 switch(act){
  case 'hid':case 'air':case 'usb':case 'wifi':if(s.route!==act)startRoute(act);return;
  case 'prepare':return startRoute(s.route);
  case 'check':case 'airStep':return setupStep('air');
  case 'fallback':if(s.os==='ios')return startRoute('air');return setupStep('view');
  case 'view':s.route='air';return setupStep('review');
  case 'blocked':case 'unauthorized':case 'manual':case 'address':return setupStep(act);
  case 'retry':return setupStep(s.os==='ios'?'air':'review');
  case 'authorized':case 'receive':case 'discover':return setupStep('review');
  case 'sample':{
   $('#hostPort').value=s.step==='prepare'?'192.0.2.42:37123':'192.0.2.42:40157';
   if($('#pairCode'))$('#pairCode').value='482917';
   $('#pairError').hidden=true;return
  }
  case 'pair':case 'attach':{
   const addr=$('#hostPort').value.trim().split(':'),ip=addr[0].split('.'),port=addr[1];
   const error=$('#pairError');
   const invalid=addr.length!==2||ip.length!==4||ip.some(n=>!/^\d{1,3}$/.test(n)||Number(n)>255)||!/^\d{1,5}$/.test(port)||Number(port)<1||Number(port)>65535;
   if(invalid||(act==='pair'&&!/^\d{6}$/.test($('#pairCode').value))){
    error.textContent=invalid?'请填写 IPv4 地址和 1–65535 之间的端口。':'请输入六位数字配对码。';
    error.hidden=false;$(invalid?'#hostPort':'#pairCode').focus();return
   }
   s.paired=true;return setupStep(act==='pair'?'address':'review')
  }
  case 'confirm':{
   s.confirmed=!s.confirmed;
   popup.querySelector('[data-act="join:confirm"]').setAttribute('aria-pressed',String(s.confirmed));
   popup.querySelector('[data-act="join:finish"]').disabled=!s.confirmed;
   const state=popup.querySelector('.setupStatus:last-child');
   state.classList.toggle('hold',!s.confirmed);state.querySelector('b').textContent=s.confirmed?'已核对':'等待核对';return
  }
  case 'disable':{
   const a=devices[s.id];a.control='view';dismiss();select(a.id);flash('已关闭控制 · 仅投屏');return
  }
  case 'finish':{
   if(s.route==='hid'&&!s.confirmed)return;
   const ios=s.os==='ios',newPhone=s.id===null;
   const a=newPhone?device(devices.length,s.model):devices[s.id];
   if(newPhone){
    a.name=s.name;
    a.display=S.display===1?1:0;devices.push(a)
   }
   a.online=true;a.link={model:examples[s.model][0],receiver:ios?s.receiver:null};
   a.connection=ios?'wifi':s.route;
   a.control=s.route==='air'||s.step==='view'?'view':ios?'touch':'full';
   dismiss();select(a.id);
   flash(a.name+' · '+(viewOnly(a)?'仅投屏':ios?'触控已启用':'已可控制'));return
  }
 }
}
