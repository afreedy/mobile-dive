# Cuts the kestrel, both wings whole, out of the approved sky photo: bird-cut.py kestrel-sky.jpg bird.png
import sys
import numpy as np
from PIL import Image, ImageFilter
from scipy import ndimage as nd
im=Image.open(sys.argv[1]).convert("RGB"); a=np.asarray(im).astype(float)
H,W=a.shape[:2]; yy,xx=np.mgrid[0:H,0:W]
# smooth sky, fitted from everything clearly far from the bird
far=np.ones((H,W),bool); far[int(.27*H):int(.74*H),int(.08*W):int(.79*W)]=False
X=np.stack([np.ones(H*W),xx.ravel()/W,yy.ravel()/H,(xx.ravel()/W)**2,(yy.ravel()/H)**2,(xx*yy).ravel()/W/H],1)
idx=np.where(far.ravel())[0][::97]
sky=np.stack([(X@np.linalg.lstsq(X[idx],a[...,c].ravel()[idx],rcond=None)[0]).reshape(H,W) for c in range(3)],2)
d=np.linalg.norm(nd.gaussian_filter(a,(1,1,0))-sky,axis=2)
print("sky error",np.percentile(d[far],[50,99]))
core=nd.binary_fill_holes(nd.binary_closing(d>34,iterations=3)); lab,n=nd.label(core); big=np.argmax(nd.sum(core,lab,range(1,n+1)))+1; core=lab==big
al=np.clip((d-14)/34,0,1); al[nd.binary_erosion(core,iterations=4)]=1; al[~nd.binary_dilation(core,iterations=4)]=0
al=nd.gaussian_filter(al,.6)
# take the blue back out of the soft edge
e=np.maximum(al,.15)[...,None]; rgb=np.where(al[...,None]<.98,np.clip((a-sky*(1-e))/e,0,255),a)
ys,xs=np.where(al>.05); p=12; b=(xs.min()-p,ys.min()-p,xs.max()+p,ys.max()+p); print("box",b)
Image.fromarray(np.dstack([rgb,al*255]).astype(np.uint8)).crop(b).save(sys.argv[2])
