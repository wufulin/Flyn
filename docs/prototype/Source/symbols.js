const $=s=>document.querySelector(s), $$=s=>[...document.querySelectorAll(s)];
const clamp=(n,a,b)=>Math.min(b,Math.max(a,n));
const paths={
airplay:'M6 17H3.8Q2 17 2 15.2V5.8Q2 4 3.8 4H20.2Q22 4 22 5.8V15.2Q22 17 20.2 17H18M6 21L12 13L18 21Z',
shield:'M12 2l8 3v6c0 5-3 8-8 11-5-3-8-6-8-11V5ZM8 11l3 3 5-6',
view:'M2 12Q12 -2 22 12Q12 26 2 12ZM15.4 12a3.4 3.4 0 1 1-6.8 0a3.4 3.4 0 1 1 6.8 0',
rotate:'M5 6A8.4 8.4 0 0 1 20 10M20 5v5h-5M19 18A8.4 8.4 0 0 1 4 14M4 19v-5h5M9 9h6v6H9Z',
panel:'M4 3.8H20Q22 3.8 22 6V18Q22 20.2 20 20.2H4Q2 20.2 2 18V6Q2 3.8 4 3.8ZM9 4V20M5 8H6M5 11H6',
grid:'M4 3h5q1 0 1 1v5q0 1-1 1H4q-1 0-1-1V4q0-1 1-1Zm11 0h5q1 0 1 1v5q0 1-1 1h-5q-1 0-1-1V4q0-1 1-1ZM4 14h5q1 0 1 1v5q0 1-1 1H4q-1 0-1-1v-5q0-1 1-1Zm11 0h5q1 0 1 1v5q0 1-1 1h-5q-1 0-1-1v-5q0-1 1-1Z',
focus:'M2.5 9V5a2.5 2.5 0 0 1 2.5-2.5h4M15 2.5H19A2.5 2.5 0 0 1 21.5 5V9M21.5 15V19a2.5 2.5 0 0 1-2.5 2.5H15M9 21.5H5A2.5 2.5 0 0 1 2.5 19V15M7.2 12a4.8 4.8 0 1 1 9.6 0a4.8 4.8 0 1 1-9.6 0',
all:'M3 4h2v2H3zM11 4h2v2h-2zM19 4h2v2h-2zM3 11h2v2H3zM11 11h2v2h-2zM19 11h2v2h-2zM3 18h2v2H3zM11 18h2v2h-2zM19 18h2v2h-2z',
monitor:'M4 3.5H20Q22 3.5 22 5.5V15Q22 17 20 17H4Q2 17 2 15V5.5Q2 3.5 4 3.5ZM12 17V20.5M8 20.5H16',
laptop:'M4 17V6q0-2 2-2h12q2 0 2 2v11M2 17h20l-1 2H3Z',
down:'M6 9l6 6 6-6',plus:'M4 12H20M12 4V20',minus:'M5 12H19',close:'M6 6L18 18M6 18L18 6',
sliders:'M2 5h11m4 0h5M2 12h4m4 0h12M2 19h10m4 0h6M13 5a2 2 0 1 0 4 0a2 2 0 1 0-4 0M6 12a2 2 0 1 0 4 0a2 2 0 1 0-4 0M12 19a2 2 0 1 0 4 0a2 2 0 1 0-4 0',
home:'M1.8 11.2 11 3.4Q12 2.5 13 3.4L22.2 11.2M4.4 9.4V19.5Q4.4 21 6 21H10V14H14V21H18Q19.6 21 19.6 19.5V9.4',
stack:'M9 3h6q2 0 2 2v14q0 2-2 2H9q-2 0-2-2V5q0-2 2-2ZM4.3 5H4Q2 5 2 7V17Q2 19 4 19H4.3M19.7 5H20Q22 5 22 7V17Q22 19 20 19H19.7',
key:'M3 4.5H21Q23 4.5 23 6.5V17.5Q23 19.5 21 19.5H3Q1 19.5 1 17.5V6.5Q1 4.5 3 4.5ZM5 8.5h.2m3.3 0h.2m3.3 0h.2m3.3 0h.2m3.3 0h.2M5 12h.2m3.3 0h.2m3.3 0h.2m3.3 0h.2m3.3 0h.2M8 15.5h8',
capture:'M2 9V5Q2 3 4 3H8M16 3H20Q22 3 22 5V9M2 15V19Q2 21 4 21H8M16 21H20Q22 21 22 19V15M7.5 12a4.5 4.5 0 1 0 9 0a4.5 4.5 0 1 0-9 0M18 7H18.2',
fit:'M3 9V4H8M16 4H21V9M21 15V20H16M8 20H3V15M8 8.5H16V15.5H8Z',
lens:'M3 10.5a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0-15 0M16 16l5.5 5.5M7 10.5H14M10.5 7V14',
target:'M4 12a8 8 0 1 1 16 0a8 8 0 1 1-16 0M1 12H7M17 12H23M12 1V7M12 17V23M12 12h.1',
arrow:'M5 2.5L19.3 13L12.8 13.4L16.5 20.2L13.5 21.8L9.7 15.1L5.8 20Z',back:'M10 5L3 12L10 19M3 12H21',
wifi:'M2 8C7 3.4 17 3.4 22 8M5.5 11.7C9 8.5 15 8.5 18.5 11.7M9 15.4Q12 12.6 15 15.4M11.8 19H12.2',
usb:'M12 21V3M9.5 5.8 12 2.8l2.5 3M12 16 6 12V10M12 13 18 9V7M5 8a1 1 0 1 0 2 0a1 1 0 1 0-2 0M17 5h2v2h-2zM10.5 20a1.5 1.5 0 1 0 3 0a1.5 1.5 0 1 0-3 0',
more:'M4.5 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2M12 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2M19.5 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2',
check:'M4 12l5 5L20 6',layers:'M2 7 12 2l10 5-10 5L2 7ZM2 12l10 5 10-5M2 17l10 5 10-5',
ios:'M8 2h8q2.5 0 2.5 2.5v15Q18.5 22 16 22H8Q5.5 22 5.5 19.5V4.5Q5.5 2 8 2ZM10.6 4h2.8M11 19.6h2',
android:'M3 15a9 9 0 0 1 18 0ZM7 7 5 4M17 7l2-3M8.5 11h.3M15.5 11h.3M4 18H20',
open:'M4 10V4h6M14 4h6v6M20 14v6h-6M10 20H4v-6M4 4 10 10M14 14L20 20',
left:'M15 5l-7 7 7 7',right:'M9 5l7 7-7 7',redo:'M4 10a8.3 8.3 0 1 1 2 8M3 4v7h7',
gear:'M10 2H14L14.8 5 17 6 20 5 22 9 19.5 11V13L22 15 20 19 17 18 15 19 14 22H10L9 19 7 18 4 19 2 15 4.5 13V11L2 9 4 5 7 6 9 5ZM8 12a4 4 0 1 0 8 0a4 4 0 1 0-8 0',
info:'M2 12a10 10 0 1 0 20 0a10 10 0 1 0-20 0M11 11H12V17M10 17H14M12 7h.1',
heart:'M12 21C8 18 2 14 2 8.7C2 3 9 1.5 12 6.2C15 1.5 22 3 22 8.7C22 14 16 18 12 21Z',
share:'M8 10H5V22H19V10H16M12 15V2M7.5 6.5 12 2l4.5 4.5',
search:'M3 10.5a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0-15 0M16 16l5.5 5.5',
pin:'M12 22Q4 13 4 9a8 8 0 1 1 16 0Q20 13 12 22ZM9 9a3 3 0 1 0 6 0a3 3 0 1 0-6 0',
note:'M5 3H19M5 8H19M5 13H19M5 18H13',play:'M6 3 21 12 6 21Z',
camera:'M2 7H6L8 4H16L18 7H22V20H2ZM8 13a4 4 0 1 0 8 0a4 4 0 1 0-8 0',
phone:'M8 3 10 8 7.5 10Q9 14 14 16.5L16 14 21 16Q22 17 21 20.5Q20 22 17 21Q6 18 3 7Q2 4 3.5 3Q7 2 8 3Z',
music:'M10 17V5L20 3V15M10 9 20 7M10 17a3.5 3 0 1 1-7 0a3.5 3 0 1 1 7 0M20 15a3.5 3 0 1 1-7 0a3.5 3 0 1 1 7 0',
location:'M2 11 22 2 13 22 11 13Z',pause:'M7.5 5v14M16.5 5v14'
};
function ico(name,size=19,stroke=1.75){
 return `<svg viewBox="0 0 24 24" width="${size}" height="${size}" fill="none" stroke="currentColor" stroke-width="${stroke}" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${paths[name]}"/></svg>`;
}
function button(action,label,icon='',cls='',tip=''){
 return `<button data-act="${action}" class="${cls}" ${tip?'aria-label="'+tip+'"':''}>${icon?ico(icon,17):''}${label}</button>`
}
function html(s){return String(s).replaceAll('&','&amp;').replaceAll('<','&lt;').replaceAll('>','&gt;').replaceAll('"','&quot;')}
$$('[data-icon]').forEach(b=>b.insertAdjacentHTML('afterbegin',ico(b.dataset.icon,b.closest('nav')?16:b.closest('footer')?21:20)));
