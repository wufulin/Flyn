const fs=require('node:fs');process.chdir(__dirname);
const html=fs.readFileSync('../Flyn.html','utf8');
const fixtures={
  'hover':"const el=devices[1].el;el.dispatchEvent(new PointerEvent('pointerenter',{pointerType:'mouse'}));const r=el.getBoundingClientRect();const svg=document.createElement('div'); svg.style.cssText='position:absolute;pointer-events:none;z-index:10;filter:drop-shadow(0 1.2px 1.8px #04182380);top:'+(r.y+.565*r.height)+'px;left:'+(r.x+.55*r.width)+'px';svg.innerHTML='<svg width=\"18\" height=\"26\" viewBox=\"0 0 18 26\"><path d=\"M1.5 1.6L16.5 16.6L10 16.6L13.5 23.2L9.7 24.8L6.5 17.8L1.5 22.4Z\" fill=\"#111\" stroke=\"white\" stroke-width=\"1.5\" stroke-linejoin=\"round\"/></svg>';document.body.appendChild(svg)",
  'compare':"command('compare'); const el=devices[0].el;el.dispatchEvent(new PointerEvent('pointerenter',{pointerType:'mouse'}));const r=el.getBoundingClientRect();hoverLens({clientX:r.x+.493*r.width,clientY:r.y+.534*r.height},el.firstElementChild)",
  'labelwall':"document.body.classList.add('reveal')",
};
for(const [k,v] of Object.entries(fixtures)){
 const code="<script>addEventListener('load',()=>setTimeout(()=>{"+v+";void board.offsetWidth;document.getAnimations().forEach(a=>a.finish())},300))</script></body>";
 fs.writeFileSync(k+'.html',html.replace('</body>',()=>code));
}
