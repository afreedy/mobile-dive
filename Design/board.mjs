// Draws the three Kestrel looks as one page per look: node board.mjs <outdir> [--inline]
import {readFileSync,writeFileSync} from 'node:fs'
const [out,inline]=process.argv.slice(2)
const src=f=>inline?`data:image/${f.endsWith('jpg')?'jpeg':'png'};base64,${readFileSync('art/'+f).toString('base64')}`:'art/'+f
const box=(x,y,w,h,s='',c='',n='')=>`<div ${n?`data-name="${n}" `:''}style="position:absolute;left:${x}px;top:${y}px;width:${w}px;height:${h}px;${s}">${c}</div>`
const img=(f,x,y,w,h,s='')=>`<img src="${src(f)}" style="position:absolute;left:${x}px;top:${y}px;width:${w}px;height:${h}px;${s}">`
const F={i:"font-family:Inter;",s:"font-family:'Roboto Serif';",d:"font-family:Doto;"}
const t=(x,y,w,size,lh,words,s='',f='i')=>`<div style="position:absolute;left:${x}px;top:${y}px;width:${w}px;${F[f]}font-size:${size}px;line-height:${lh}px;${s}">${words}</div>`
const svg=(x,y,w,h,vb,c)=>`<svg style="position:absolute;left:${x}px;top:${y}px" width="${w}" height="${h}" viewBox="${vb}" fill="none">${c}</svg>`
const btn=(x,y,w,h,r,bg,fg,words,s='')=>box(x,y,w,h,`border-radius:${r}px;background:${bg};color:${fg};display:flex;align-items:center;justify-content:center;${F.i}font-size:18px;font-weight:600;letter-spacing:-.2px;${s}`,words)
const gear=(x,y,c)=>svg(x,y,24,24,'0 0 24 24',`<path d="M4 8h9M19 8h1M4 16h1M11 16h9" stroke="${c}" stroke-width="2" stroke-linecap="round"/><circle cx="16" cy="8" r="2.6" stroke="${c}" stroke-width="2"/><circle cx="8" cy="16" r="2.6" stroke="${c}" stroke-width="2"/>`)
const status=c=>t(30,19,44,17,22,'9:41',`font-weight:600;color:${c};`)+svg(325,24,50,13,'0 0 50 13',`<rect x="0" y="8" width="3" height="5" rx="1" fill="${c}"/><rect x="5" y="5" width="3" height="8" rx="1" fill="${c}"/><rect x="10" y="2" width="3" height="11" rx="1" fill="${c}"/><rect x="22.5" y=".5" width="23" height="12" rx="3.5" stroke="${c}" opacity=".5"/><rect x="24.5" y="2.5" width="17" height="8" rx="2" fill="${c}"/><rect x="47" y="4.5" width="2" height="4" rx="1" fill="${c}" opacity=".5"/>`)
const home=c=>box(127,839,139,5,`border-radius:3px;background:${c};`)
const phone=(n,bg,c)=>`<div data-name="${n}" style="position:relative;width:393px;height:852px;border-radius:55px;overflow:hidden;flex:none;background:${bg}">${c}</div>`
const camera=box(134,11,125,37,'border-radius:19px;background:#000;')

// ---- island. lead and trail are drawn in a 30px tall slot
const compact=(lead,trail,w=228)=>box((393-w)/2,11,w,37,'border-radius:19px;background:#000;overflow:hidden;',box(9,4,30,29,'',lead)+box(w-76,0,64,37,`display:flex;align-items:center;justify-content:flex-end;color:#fff;${F.i}font-size:15px;font-weight:600;`,trail),'Island')
const expanded=(L,q,said,no,yes)=>box(11,11,371,176,'border-radius:44px;background:#000;overflow:hidden;',
  box(22,18,30,29,'',L.mark.ask)+t(62,20,240,17,24,q,'color:#fff;font-weight:600;letter-spacing:-.2px;')+t(24,60,323,L.f==='s'?20:19,26,said,`color:#fff;${L.f==='s'?'':'font-weight:400;'}`,L.f==='s'?'s':'i')
  +btn(20,112,160,46,L.r,'#2a2a2c','#fff',no,'font-size:16px;')+btn(191,112,160,46,L.r,L.act,L.actInk,yes,'font-size:16px;'),'Island open')

// ---- plain iOS behind the island, the same in every look
const settings=()=>phone('Working, in another app','#000',status('#fff')
  +t(0,62,393,17,24,'Display &amp; Brightness','color:#fff;font-weight:600;text-align:center;')
  +svg(20,64,12,20,'0 0 12 20','<path d="M10 2 2 10l8 8" stroke="#0a84ff" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>')
  +t(32,118,300,13,18,'Appearance','color:#8e8e93;')
  +box(16,142,361,226,'border-radius:24px;background:#1c1c1e;',
    box(76,20,66,132,'border-radius:12px;background:#c3dcef;')+box(219,20,66,132,'border-radius:12px;background:#131e2b;border:1px solid #3a3a3c;box-sizing:border-box;')
    +t(59,160,100,16,22,'Light','color:#fff;text-align:center;')+t(202,160,100,16,22,'Dark','color:#fff;text-align:center;')
    +box(98,190,22,22,'border-radius:11px;border:1.5px solid #636366;box-sizing:border-box;')+box(241,190,22,22,'border-radius:11px;background:#0a84ff;',svg(5,6,12,10,'0 0 12 10','<path d="m1 5 3.5 3.5L11 1" stroke="#fff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/>')))
  +box(16,392,361,52,'border-radius:24px;background:#1c1c1e;',t(18,14,200,17,24,'Automatic','color:#fff;')+box(294,12,50,28,'border-radius:14px;background:#39393d;',box(2,2,24,24,'border-radius:12px;background:#fff;')))
  +box(16,468,361,104,'border-radius:24px;background:#1c1c1e;',t(18,14,200,17,24,'Text Size','color:#fff;')+box(18,52,343,1,'background:#38383a;')+t(18,66,200,17,24,'Bold Text','color:#fff;')+box(294,64,50,28,'border-radius:14px;background:#39393d;',box(2,2,24,24,'border-radius:12px;background:#fff;')))
  +home('#fff'))
const messages=isl=>phone('Needs you','#fff',t(0,212,393,13,18,'Sam','color:#3c3c43;text-align:center;')
  +box(16,250,214,40,'border-radius:20px;background:#e9e9eb;',t(14,9,196,17,22,'Table’s at 7:30, right?','color:#000;'))
  +box(309,302,68,40,'border-radius:20px;background:#0a84ff;',t(0,9,68,17,22,'Yep','color:#fff;text-align:center;'))
  +box(16,354,150,40,'border-radius:20px;background:#e9e9eb;',t(14,9,130,17,22,'Leaving now','color:#000;'))
  +box(16,770,361,42,'border-radius:21px;border:1px solid #d1d1d6;box-sizing:border-box;',t(16,8,280,17,24,'Running ten minutes late','color:#000;')+box(319,4,32,32,'border-radius:16px;background:#0a84ff;',svg(9,8,14,16,'0 0 14 16','<path d="M7 15V2M1.5 7 7 1.5 12.5 7" stroke="#fff" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/>')))
  +isl+home('#000'))

const steps=['Opened Settings','Opened Display &amp; Brightness','Choosing Dark']

// ---- 1. Sky
const sky={name:'Sky',idea:'The poster, alive. The bird glides when it’s ready and dives while it works.',f:'s',r:23,act:'#f7f4ea',actInk:'#142636',ink:'#142636',bg:'#e9edf2'}
const bird=(f,w,h,rot=0)=>`<img src="${src(f)}" style="position:absolute;left:${(30-w)/2}px;top:${(29-h)/2}px;width:${w}px;height:${h}px;">`
const bars=(c,hs=[8,16,23,13,19,9])=>svg(0,0,30,29,'0 0 30 29',hs.map((h,i)=>`<rect x="${2+i*4.6}" y="${14.5-h/2}" width="2.8" height="${h}" rx="1.4" fill="${c}"/>`).join(''))
sky.mark={listen:bird('bank-lit.png',40,20),work:bird('tuck-lit.png',36,34),ask:bird('turn-lit.png',42,12),done:svg(0,0,30,29,'0 0 30 29','<path d="m7 15 6 6L24 8.500" stroke="#f7f4ea" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>')}
const trail=(x0,y0,dx,dy,cols,rows,c,gap=7)=>{let s='';for(let i=0;i<cols;i++)for(let j=0;j<rows;j++){const o=(1-i/cols)*.85;s+=`<circle cx="${(x0+i*dx+j*(dy?gap*.8:0)).toFixed(1)}" cy="${(y0+i*dy+j*gap*(dy?-.55:1)).toFixed(1)}" r="${(1.7*(1-i/cols*.5)).toFixed(2)}" fill="${c}" opacity="${o.toFixed(2)}"/>`}return svg(0,0,393,852,'0 0 393 852',s)}
const brand=(c,s=24)=>t(24,68,200,s,30,'Kestrel',`font-weight:700;letter-spacing:-1.2px;color:${c};`)
const meadow=img('grass.png',-20,640,440,251)
sky.screens=[
 phone('Home','#4a74b4',img('sky-bird.jpg',-104,-26,601,850)+img('grass.png',-20,628,440,251)+status('#fff')+camera+brand('#fff')+gear(345,71,'#fff')
  +btn(24,744,345,60,30,'#f7f4ea','#142636','Talk')+home('#fff')),
 phone('Listening','#4a74b4',img('sky.jpg',0,0,393,852)+trail(92,372,-6.4,-1.4,14,6,'#ffffff')+img('bank.png',86,300,250,125)+meadow+status('#fff')+compact(sky.mark.listen,'0:04')
  +t(24,112,345,40,46,'Turn on dark mode','color:#fff;letter-spacing:-1px;','s')
  +btn(24,744,345,60,30,'#f7f4ea','#142636','Stop')+home('#fff')),
 settings().replace(camera,'').replace('</div>','</div>')+'',
 messages(expanded(sky,'Send this to Sam?','“Running ten minutes late”','Don’t send','Send')),
 phone('Back in Kestrel, mid-task','#4a74b4',img('sky.jpg',0,0,393,852)+trail(176,206,-6,-6.6,22,6,'#ffffff')+img('dive.png',118,176,268,268)+meadow+status('#fff')+compact(sky.mark.work,'Step 3')
  +t(24,474,345,32,38,'Choosing Dark','color:#fff;letter-spacing:-.8px;','s')+t(24,528,345,17,28,'Opened Display &amp; Brightness<br>Opened Settings','color:#dfe9f7;')
  +btn(24,744,345,60,30,'#f7f4ea','#142636','Stop')+home('#fff')),
]
// ---- 2. Dots
const dots={name:'Dots',idea:'The first poster. A ring around the eye fills as each step lands, and the island is a tiny dot display.',f:'i',r:6,act:'#c8102e',actInk:'#fff',ink:'#040404',bg:'#dededc'}
const mat=(rows,c)=>svg(0,0,30,29,'0 0 30 29',rows.flatMap((r,y)=>[...r].map((v,x)=>`<circle cx="${3+x*4}" cy="${2.500+y*4}" r="1.6" fill="${v==='#'?c:'#fff'}" opacity="${v==='#'?1:.16}"/>`)).join(''))
dots.mark={listen:mat(['.......','...#...','.#.#...','.#.#.#.','.#.#.#.','.#.#...','...#...'],'#ff2a48'),work:mat(['#......','.#.....','..#...#','...#..#','....#.#','.....##','..#####'],'#ff2a48'),ask:mat(['..###..','.#...#.','.....#.','...##..','...#...','.......','...#...'],'#ff2a48'),done:mat(['.......','......#','.....#.','#...#..','.#.#...','..#....','.......'],'#fff')}
const ring=(cx,cy,r,n,full,size=2.6)=>svg(0,0,393,852,'0 0 393 852',[...Array(n)].map((_,i)=>{const a=-Math.PI/2+i/n*2*Math.PI,on=i<n*full;return`<circle cx="${(cx+r*Math.cos(a)).toFixed(1)}" cy="${(cy+r*Math.sin(a)).toFixed(1)}" r="${on?size:size*.55}" fill="${on?'#c8102e':'#040404'}" opacity="${on?1:.4}"/>`}).join(''))
const voice=(cx,cy,r,n)=>svg(0,0,393,852,'0 0 393 852',[...Array(n)].flatMap((_,i)=>{const a=i/n*2*Math.PI,k=1+Math.round(2.4*Math.abs(Math.sin(a*3.1)*Math.cos(a*1.7+.6))+.3);return[...Array(k)].map((_,j)=>`<circle cx="${(cx+(r+j*8)*Math.cos(a)).toFixed(1)}" cy="${(cy+(r+j*8)*Math.sin(a)).toFixed(1)}" r="${2.6-j*.35}" fill="#c8102e"/>`)}).join(''))
const dt=(x,y,w,size,words,c='#040404')=>t(x,y,w,size,size*1.02,words,`font-weight:800;color:${c};`,'d')
dots.screens=[
 phone('Home','#f4f4f4',img('dots-bust.png',-14,142,420,630)+status('#040404')+camera+dt(24,66,240,30,'KESTREL')+gear(345,71,'#040404')
  +ring(224,206,62,40,0)+btn(24,744,345,60,6,'#040404','#fff','Talk')+home('#040404')),
 phone('Listening','#f4f4f4',img('dots-eye.png',-10,56,440,484)+box(0,520,393,332,'background:#f4f4f4;')+status('#040404')+compact(dots.mark.listen,'0:04')+voice(195,191,84,64)
  +dt(24,560,345,46,'TURN ON<br>DARK MODE')+btn(24,744,345,60,6,'#040404','#fff','Stop')+home('#040404')),
 '',
 messages(expanded(dots,'Send this to Sam?','“Running ten minutes late”','Don’t send','Send')),
 phone('Back in Kestrel, mid-task','#f4f4f4',img('dots-eye.png',-10,56,440,484)+box(0,520,393,332,'background:#f4f4f4;')+status('#040404')+compact(dots.mark.work,'Step 3')+ring(195,191,96,48,.66,3.2)
  +dt(24,548,345,38,'CHOOSING DARK','#c8102e')+t(24,602,345,17,28,'Opened Display &amp; Brightness<br>Opened Settings','color:#595a5a;')+btn(24,744,345,60,6,'#040404','#fff','Stop')+home('#040404')),
]
// ---- 3. Wire
const wire={name:'Wire',idea:'Almost nothing on screen. The bird on the wire means ready. An empty wire means it’s out working.',f:'i',r:23,act:'#0b58cf',actInk:'#fff',ink:'#040404',bg:'#e6e6e6'}
const dot=c=>svg(0,0,30,29,'0 0 30 29',`<circle cx="15" cy="14.500" r="7" fill="${c}"/>`)
wire.mark={listen:bars('#5aa2ff'),work:bird('tuck-lit.png',36,34),ask:svg(0,0,30,29,'0 0 30 29','<circle cx="15" cy="14.500" r="12" fill="#5aa2ff"/><path d="M11.500 11.500c0-4.600 7.200-4.400 7.200-.2 0 2.800-3.600 2.700-3.600 5.400" stroke="#000" stroke-width="2.300" stroke-linecap="round"/><circle cx="15.100" cy="20.600" r="1.500" fill="#000"/>'),done:bird('perch-lit.png',32,33)}
const big=(y,words,s=60,c='#040404')=>t(22,y,350,s,s*.96,words,`font-weight:600;letter-spacing:${-s*.055}px;color:${c};`)
const perch=(y,w=470)=>img('perch.png',-44,y,w,w*1149/1107), rope=(y,w=470)=>{const k=w/1107;return img('wire.png',-44,y,1400*k,390*k)}
wire.screens=[
 phone('Home','#fff',perch(226)+status('#040404')+camera+big(66,'Kestrel')+gear(345,82,'#040404')+btn(24,744,345,60,30,'#0b58cf','#fff','Talk')+home('#040404')),
 phone('Listening','#fff',perch(270)+status('#040404')+compact(wire.mark.listen,'0:04')+big(76,'Turn on<br>dark mode',52)+btn(24,744,345,60,30,'#0b58cf','#fff','Stop')+home('#040404')),
 '',
 messages(expanded(wire,'Send this to Sam?','“Running ten minutes late”','Don’t send','Send')),
 phone('Back in Kestrel, mid-task','#fff',rope(454)+status('#040404')+compact(wire.mark.work,'Step 3')+big(76,'Choosing<br>Dark',52)+t(24,196,345,17,28,'Opened Display &amp; Brightness<br>Opened Settings','color:#595a5a;')+btn(24,744,345,60,30,'#0b58cf','#fff','Stop')+home('#040404')),
]
const looks=[sky,dots,wire]
for(const L of looks) L.screens[2]=settings().replace(/<\/div>$/,compact(L.mark.work,'Step 3')+'</div>')
const caps=['Ready','Listening','Working, inside Settings','Needs a yes','Kestrel opened mid-task']
const pill=(L,m,words,cap)=>`<div style="width:393px;flex:none;position:relative;height:120px">${box(0,0,354,56,'border-radius:28px;background:#000;overflow:hidden;',`<div style="position:absolute;left:18px;top:13px;width:30px;height:29px">${L.mark[m]}</div>`+box(238,0,96,56,`display:flex;align-items:center;justify-content:flex-end;color:#fff;${F.i}font-size:19px;font-weight:600;`,words))}${box(0,0,0,0)}${t(0,70,354,16,22,cap,`color:${L.ink};`)}</div>`
const page=L=>`<!doctype html><meta charset="utf-8"><style>@font-face{font-family:Inter;src:url(art/inter.woff2);font-weight:100 900}@font-face{font-family:'Roboto Serif';src:url(art/serif.woff2);font-weight:100 900}@import url('https://fonts.googleapis.com/css2?family=Doto:wght@800&display=swap');body{margin:0}</style><link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Doto:wght@800&display=block"><body style="margin:0"><div data-name="${L.name}" style="width:2381px;padding:72px 80px;box-sizing:border-box;background:${L.bg};">
<div style="${F.i}font-size:56px;line-height:64px;font-weight:600;letter-spacing:-2.4px;color:${L.ink}">${L.name}</div><div style="${F.i}font-size:22px;line-height:32px;color:${L.ink};margin:8px 0 44px">${L.idea}</div>
<div style="display:flex;gap:64px">${L.screens.map((s,i)=>`<div style="width:393px;flex:none">${s}<div style="${F.i}font-size:18px;line-height:26px;color:${L.ink};margin-top:18px">${caps[i]}</div></div>`).join('')}</div>
<div style="display:flex;gap:64px;margin-top:56px">${pill(L,'listen','0:04','Island: hears you')}${pill(L,'work','Step 3','Island: working')}${pill(L,'ask','Yes?','Island: needs you')}${pill(L,'done','Done','Island: finished')}</div></div></body>`
for(const L of looks) writeFileSync(`${out}/${L.name}.html`,page(L).replaceAll('width:2381px','width:2409px'))

// ---- The chosen direction: Sky, with one bird throughout and nothing to approve
const pose=(n,x,y,w)=>{const k=w/600;return img(`pose-${n}.png`,x-330*k,y-270*k,660*k,540*k)}
const mini={listen:img('pose-fold-lit.png',-3,1,36,28,'object-fit:contain;'),work:img('pose-dive-lit.png',-2,-2,34,34,'object-fit:contain;'),done:sky.mark.done}
const base=c=>'#4a74b4'
const air=img('sky.jpg',0,0,393,852), stop=btn(24,744,345,60,30,'#f7f4ea','#142636','Stop'), talk=btn(24,744,345,60,30,'#f7f4ea','#142636','Talk')
const final=[
 ['Ready',phone('Ready','#4a74b4',air+pose('glide',197,372,610)+meadow+status('#fff')+camera+brand('#fff')+gear(345,71,'#fff')+talk+home('#fff'))],
 ['Listening',phone('Listening','#4a74b4',air+pose('up',197,440,500)+meadow+status('#fff')+compact(mini.listen,'0:02')+t(24,112,345,40,46,'Turn on dark mode','color:#fff;letter-spacing:-1px;','s')+stop+home('#fff'))],
 ['Working, inside Settings',settings().replace(/<\/div>$/,compact(mini.work,'Step 3')+'</div>')],
 ['Kestrel opened mid-task',phone('Working','#4a74b4',air+trail(150,196,-5.6,-6.4,26,8,'#ffffff')+pose('dive',214,340,470)+meadow+status('#fff')+compact(mini.work,'Step 3')+t(24,560,345,32,38,'Choosing Dark','color:#fff;letter-spacing:-.8px;','s')+stop+home('#fff'))],
 ['Done',phone('Done','#4a74b4',air+pose('brake',197,410,590)+meadow+status('#fff')+camera+t(24,112,345,40,46,'Dark mode is on','color:#fff;letter-spacing:-1px;','s')+talk+home('#fff'))],
]
const frames=[['glide','Glide'],['up','Hover, wings up'],['down','Hover, wings down'],['fold','Fold'],['dive','Dive'],['flick','Step lands'],['brake','Brake']]
const cell=(n,c)=>`<div style="width:300px;flex:none;position:relative;height:262px">${pose(n,150,112,270)}${t(0,232,300,18,26,c,'color:#fff;text-align:center;')}</div>`
writeFileSync(`${out}/Kestrel.html`,`<!doctype html><meta charset="utf-8"><style>@font-face{font-family:Inter;src:url(art/inter.woff2);font-weight:100 900}@font-face{font-family:'Roboto Serif';src:url(art/serif.woff2);font-weight:100 900}</style><body style="margin:0"><div data-name="Kestrel for iPhone" style="width:2381px;padding:72px 80px;box-sizing:border-box;background:#e9edf2">
<div style="${F.i}font-size:56px;line-height:64px;font-weight:700;letter-spacing:-2.8px;color:#142636;margin-bottom:44px">Kestrel</div>
<div style="display:flex;gap:64px">${final.map(([c,s])=>`<div style="width:393px;flex:none">${s}<div style="${F.i}font-size:18px;line-height:26px;color:#142636;margin-top:18px">${c}</div></div>`).join('')}</div>
<div data-name="Bird, one photo" style="display:flex;justify-content:space-between;margin-top:64px;padding:36px 40px;border-radius:32px;background:#4a74b4;">${frames.map(f=>cell(...f)).join('')}</div></div></body>`)
