# Splits the cut-out into body and wings for bird.js, and packs the pictures into assets.js
import base64, io
import numpy as np
from PIL import Image, ImageDraw, ImageFilter
b=Image.open("art/bird.png").convert("RGBA"); k=1638/1500
poly=[(700,100),(735,80),(742,45),(785,8),(850,-4),(915,14),(960,60),(945,100),(914,140),(905,165),(899,232),(884,282),(862,345),(850,388),(815,435),(795,480),(775,530),(750,600),(735,670),(575,670),(590,590),(628,500),(640,440),(646,372),(645,312),(650,250),(670,196),(692,165),(699,130)]
m=Image.new("L",b.size,0); ImageDraw.Draw(m).polygon([(x*k,y*k) for x,y in poly],fill=255); m=m.filter(ImageFilter.GaussianBlur(3))
a=np.asarray(b).copy(); mm=np.asarray(m).astype(float)/255
body=a.copy(); body[...,3]=(a[...,3]*mm).astype(np.uint8)
sheet=Image.new("RGBA",(1200,1056),(0,0,0,0))
for i,x in enumerate((body,a)): sheet.paste(Image.fromarray(x).resize((1200,527),Image.LANCZOS),(0,i*528))
def uri(im,kind,**o):
    f=io.BytesIO(); im.save(f,kind,**o); return f"data:image/{kind.lower()};base64,"+base64.b64encode(f.getvalue()).decode()
out={"bird":uri(sheet,"WEBP",quality=86,alpha_quality=95),"sky":uri(Image.open("art/sky.jpg"),"WEBP",quality=72),"grass":uri(Image.open("art/grass.png"),"WEBP",quality=74)}
f="data:font/woff2;base64,"+base64.b64encode(open("art/serif.woff2","rb").read()).decode()
open("assets.js","w").write("".join(f"export const {n}='{v}'\n" for n,v in out.items())+f"export const serif='{f}'\n")
print({n:len(v)//1024 for n,v in out.items()},len(f)//1024)
