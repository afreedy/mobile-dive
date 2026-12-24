// The Kestrel bird: one real photo, bent like a wing bends. No other poses.
// Points are read off the photo, 1500 wide. Each wing station is [front edge, back edge].
const L = [[742,128,690,330],[705,104,648,316],[655,86,575,298],[604,46,500,290],[540,58,430,290],[440,106,358,302],[340,168,286,328],[240,230,214,350],[150,284,112,394],[70,316,44,430],[-6,340,-2,436]]
const R = [[868,150,820,340],[905,136,856,354],[975,138,930,358],[1075,128,1030,378],[1140,158,1080,398],[1230,226,1136,436],[1312,316,1196,466],[1384,398,1280,520],[1446,470,1356,566],[1494,528,1424,612],[1516,574,1474,620]]
const NECK = [820,128], HIP = [735,440], MID = [790,250]
const lerp = (a,b,t) => a+(b-a)*t, clamp = (x,a=0,b=1) => Math.min(b,Math.max(a,x)), smooth = (a,b,x) => { x=clamp((x-a)/(b-a)); return x*x*(3-2*x) }
const spline = (a,b,c,d,t) => .5*(2*b+(c-a)*t+(2*a-5*b+4*c-d)*t*t+(3*b-a-3*c+d)*t*t*t)
const at = (rail,u,k) => { const f=u*(rail.length-1), i=Math.min(rail.length-2,f|0), g=n=>rail[clamp(n,0,rail.length-1)][k]; return spline(g(i-1),g(i),g(i+1),g(i+2),f-i) }
const S = 44, C = 8, BX = 26, BY = 40

export const rest = { flap:0, lift:0, fold:0, tail:0, head:0, look:0, twist:0 }

export function makeBird(canvas, image) {
  const gl = canvas.getContext('webgl', { alpha:true, premultipliedAlpha:true, antialias:true, preserveDrawingBuffer:true })
  const sh = (t,s) => { const o=gl.createShader(t); gl.shaderSource(o,s); gl.compileShader(o); if(!gl.getShaderParameter(o,gl.COMPILE_STATUS)) throw Error(gl.getShaderInfoLog(o)); return o }
  const pr = gl.createProgram()
  gl.attachShader(pr, sh(gl.VERTEX_SHADER,'attribute vec2 p,t;attribute float s;varying vec2 v;varying float l;uniform vec2 z;void main(){v=t;l=s;gl_Position=vec4(p.x/z.x*2.-1.,1.-p.y/z.y*2.,0,1);}'))
  gl.attachShader(pr, sh(gl.FRAGMENT_SHADER,'precision mediump float;varying vec2 v;varying float l;uniform sampler2D i;void main(){vec4 c=texture2D(i,v);gl_FragColor=vec4(min(c.rgb*l,c.aaa),c.a);}'))
  gl.linkProgram(pr); gl.useProgram(pr)
  gl.bindTexture(gl.TEXTURE_2D, gl.createTexture()); gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, true)
  gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,gl.RGBA,gl.UNSIGNED_BYTE,image)
  for (const [k,v] of [[gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE],[gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE],[gl.TEXTURE_MIN_FILTER,gl.LINEAR],[gl.TEXTURE_MAG_FILTER,gl.LINEAR]]) gl.texParameteri(gl.TEXTURE_2D,k,v)
  gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
  const idx = [], quad = (o,rows,cols) => { for(let i=0;i<rows;i++) for(let j=0;j<cols;j++){ const a=o+i*(cols+1)+j,b=a+cols+1; idx.push(a,a+1,b,a+1,b+1,b) } }
  // Wings go tip first, so nearer feathers lie over farther ones when folded.
  const wingN=(S+1)*(C+1); quad(0,S,C); quad(wingN,S,C); quad(wingN*2,BY,BX)
  const data = new Float32Array((wingN*2+(BY+1)*(BX+1))*5)
  gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ELEMENT_ARRAY_BUFFER,new Uint16Array(idx),gl.STATIC_DRAW)
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer())
  for (const [n,size,off] of [['p',2,0],['t',2,8],['s',1,16]]) { const a=gl.getAttribLocation(pr,n); gl.enableVertexAttribArray(a); gl.vertexAttribPointer(a,size,gl.FLOAT,false,20,off) }
  const uz = gl.getUniformLocation(pr,'z')

  // Along the body, tail to head, as one unit direction.
  const ax = [NECK[0]-HIP[0], NECK[1]-HIP[1]], al = Math.hypot(...ax); ax[0]/=al; ax[1]/=al
  function wing(rail, side, o, q, place) {
    let px=0, py=0, mx=0, my=0
    for (let i=0;i<=S;i++) {
      const u=i/S, w=clamp((u-.09)/.91)
      const lx=at(rail,u,0), ly=at(rail,u,1), tx=at(rail,u,2), ty=at(rail,u,3), cx=(lx+tx)/2, cy=(ly+ty)/2
      // The tip follows the shoulder a little late, which is what makes it a wing.
      const beat = Math.sin(q.phase - w*1.15), th = (q.flap*beat + q.lift) * smooth(0,.75,w)
      const arm = smooth(0,.12,w)*(1-smooth(.32,.5,w)), hand = smooth(.3,.62,w)
      const turn = side*(q.fold*(arm*.62 - hand*(side>0?.98:.72)) - Math.max(0,th)*.16*hand)
      if (i===0) { px=cx; py=cy } else {
        let dx=cx-mx, dy=cy-my
        const c=Math.cos(turn), s=Math.sin(turn); [dx,dy]=[dx*c-dy*s, dx*s+dy*c]
        // Seen from below: a raised or lowered wing gets shorter and shifts up or down.
        const along=dx*ax[0]+dy*ax[1], ox=dx-along*ax[0], oy=dy-along*ax[1], out=Math.hypot(ox,oy)
        const short=Math.cos(th*1.05)*(1-q.fold*.2*arm)
        const hang=along*(1-.55*Math.max(0,Math.sin(th))), rise=out*Math.sin(th)*.8
        px+=ox*short+ax[0]*(hang+rise); py+=oy*short+ax[1]*(hang+rise)
      }
      mx=cx; my=cy
      const ct=turn*.8, cc=Math.cos(ct), cs=Math.sin(ct), hx=(tx-lx)/2, hy=(ty-ly)/2, k=1-q.fold*.3*hand+Math.sin(th)*.1*w
      const light=1+clamp(-th,-1,1)*.24*w-q.fold*.1*hand
      for (let j=0;j<=C;j++) { const v=j/C*2-1; let n=(o+(S-i)*(C+1)+j)*5
        const x=hx*v*k, y=hy*v*k; place(n, px+x*cc-y*cs, py+x*cs+y*cc, cx+hx*v, cy+hy*v+0, light, 1) }
    }
  }
  return function draw({ x, y, width, angle=0, bob=0, w, h, dpr=1, ...pose }) {
    const q={...rest,phase:0,...pose}, k=width/1500, ca=Math.cos(angle), sa=Math.sin(angle)
    canvas.width!==Math.round(w*dpr)&&(canvas.width=Math.round(w*dpr)); canvas.height!==Math.round(h*dpr)&&(canvas.height=Math.round(h*dpr))
    const place=(n,X,Y,U,V,l,layer)=>{ const a=(X-MID[0])*k,b=(Y-MID[1])*k
      data[n]=x+a*ca-b*sa; data[n+1]=y+a*sa+b*ca; data[n+2]=U/1500; data[n+3]=clamp(V/659.3,.001,.998)*(527/1056)+layer*.5; data[n+4]=l }
    // The body bobs with each beat. The head doesn't: that is how a kestrel hovers.
    const by=bob
    const body=(n,X,Y,U,V,l,layer)=>place(n,X,Y+by,U,V,l,layer)
    wing(L,1,0,q,body); wing(R,-1,wingN,q,body)
    for (let i=0;i<=BY;i++) for (let j=0;j<=BX;j++) {
      const U=565+j/BX*410, V=-4+i/BY*663; let X=U, Y=V
      const d=(U-HIP[0])*ax[0]+(V-HIP[1])*ax[1], side=-(U-HIP[0])*ax[1]+(V-HIP[1])*ax[0]
      const t=smooth(0,190,-d)
      if (t>0) { const f=side*q.tail*t, r=q.twist*t; X+=-ax[1]*f; Y+=ax[0]*f; const rx=X-HIP[0], ry=Y-HIP[1]; X=HIP[0]+rx*Math.cos(r)-ry*Math.sin(r); Y=HIP[1]+rx*Math.sin(r)+ry*Math.cos(r) }
      const hd=smooth(265,345,d)
      if (hd>0) { const r=q.head*hd, rx=X-NECK[0], ry=Y-NECK[1]; X=NECK[0]+rx*Math.cos(r)-ry*Math.sin(r)+q.look*hd; Y=NECK[1]+rx*Math.sin(r)+ry*Math.cos(r) }
      place((wingN*2+i*(BX+1)+j)*5, X, Y+by*(1-hd), U, V, 1, 0)
    }
    gl.viewport(0,0,canvas.width,canvas.height); gl.clearColor(0,0,0,0); gl.clear(gl.COLOR_BUFFER_BIT)
    gl.uniform2f(uz,w,h); gl.bufferData(gl.ARRAY_BUFFER,data,gl.DYNAMIC_DRAW); gl.drawElements(gl.TRIANGLES,idx.length,gl.UNSIGNED_SHORT,0)
  }
}
