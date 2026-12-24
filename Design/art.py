# Makes the photo pieces used by board.mjs from the approved Kestrel photos.
import sys, math
import numpy as np
from PIL import Image, ImageDraw
root,out=sys.argv[1:3]
K=root+"/design/kestrel/reference/";P=root+"/tools/mobile-speed-poc/site/public/";O=root+"/tools/mobile-speed-poc/outputs/"
sky=Image.open(K+"kestrel-sky-poster.jpg").convert("RGB"); sky.save(out+"/sky-bird.jpg",quality=88)
full=Image.open(P+"kestrel-sky.jpg").convert("RGB"); w,h=full.size
full.crop((int(w*.77),0,w,h)).resize((590,1278)).save(out+"/sky.jpg",quality=85)
g=Image.open(O+"grass.png").convert("RGBA"); g.crop((500,0,1900,800)).resize((1180,674)).save(out+"/grass.png")
for n in ("tuck","dive","bank","turn"):
    i=Image.open(P+f"sky-{n}.png").convert("RGBA"); i.thumbnail((800,800)); i.save(f"{out}/{n}.png")
perch=Image.open(K+"kestrel-cutout-colour.png").convert("RGBA"); perch.save(out+"/perch.png")
# the wire alone: the clear stretch right of the bird, repeated along its slope
a=np.array(perch); al=a[...,3]>128
def mid(x):
    y=np.where(al[:,x])[0]; return y.mean(), len(y)
xs=range(760,1100,10); m=[mid(x) for x in xs]; k,b=np.polyfit(list(xs),[q[0] for q in m],1); t=int(max(q[1] for q in m)); print("slope",k,b,"thick",t)
H=t+16; strip=np.zeros((H,340,4),np.uint8)
for i in range(340):
    c=int(round(k*(760+i)+b)); strip[:,i]=a[c-H//2:c-H//2+H,760+i]
lum=strip[...,:3].mean(2); best=min(range(60,240),key=lambda s:np.abs(lum[:,:100]-lum[:,s:s+100]).mean()); print("repeat",best)
W=1400; wire=np.zeros((int(abs(k)*W)+H+4,W,4),np.uint8)
for x in range(W):
    y=int(round(k*x)); wire[y:y+H,x]=strip[:,x%best]
Image.fromarray(wire).save(out+"/wire.png")
# halftone portrait
def tone(src,box,wpt,pitch,name,scale=3):
    im=Image.open(src).convert("RGBA").crop(box); hpt=wpt*im.height/im.width
    n,mr=int(wpt/pitch),int(hpt/pitch); s=np.array(im.resize((n,mr),Image.LANCZOS)).astype(float)/255
    q=scale*2; o=Image.new("L",(int(wpt*q),int(hpt*q)),0); d=ImageDraw.Draw(o)
    for y in range(mr):
        for x in range(n):
            r,gg,bb,al=s[y,x]
            if al<.5: continue
            v=1-(.3*r+.59*gg+.11*bb); rad=pitch*.56*math.sqrt(min(1,max(.07,(v-.12)*1.25)))
            cx,cy=(x+.5)*pitch*q,(y+.5)*pitch*q; d.ellipse((cx-rad*q,cy-rad*q,cx+rad*q,cy+rad*q),fill=255)
    o=o.resize((int(wpt*scale),int(hpt*scale)),Image.LANCZOS)
    r=Image.new("RGBA",o.size,(4,4,4,0)); r.putalpha(o); r.save(f"{out}/{name}.png"); print(name,wpt,hpt)
G=K+"kestrel-cutout.png"
tone(G,(230,0,830,900),420,3.6,"dots-bust")
tone(G,(430,0,730,330),440,4.6,"dots-eye")

from PIL import ImageEnhance
for n in ("tuck","bank","turn","perch"):
    i=Image.open(f"{out}/{n}.png").convert("RGBA"); al=i.getchannel("A"); i.thumbnail((240,240)); al=i.getchannel("A")
    r=ImageEnhance.Color(ImageEnhance.Brightness(i.convert("RGB")).enhance(1.75)).enhance(1.25); r.putalpha(al); r.save(f"{out}/{n}-lit.png")
