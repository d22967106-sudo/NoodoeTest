"""黑板風時速表。輸出：bg.jpg（底圖，不含會動的東西）、數字圖、預覽"""
import math, sys, cv2, numpy as np
from PIL import Image, ImageDraw, ImageFont
S=3; N=480*S; C=N/2; F='/home/claude/chalk/f/patrick-hand/package/files/patrick-hand-latin-400-normal.woff'
def field(rng,cell,h=N,w=N):
    g=rng.random((int(h/cell)+3,int(w/cell)+3)).astype(np.float32); return cv2.resize(g,(w,h),interpolation=cv2.INTER_CUBIC)
def board(seed=3):
    r=np.random.default_rng(seed); y,x=np.mgrid[0:N,0:N].astype(np.float32); d=np.hypot(x-C,y-C)/C
    low=.42*field(r,150*S)+.30*field(r,58*S)+.18*field(r,24*S)+.10*field(r,9*S)
    sm=r.random((N,N)).astype(np.float32); k=np.zeros((61*S,61*S),np.float32); cv2.line(k,(4*S,38*S),(57*S,22*S),1,S); sm=cv2.filter2D(sm,-1,k/k.sum()); sm=(sm-sm.mean())/sm.std()   # 板擦擦過的痕跡
    v=.76+.50*low+.011*sm*(.4+low); v*=1-.42*np.clip((d-.45)/.55,0,1)**2.1; v+=.05*np.clip(field(r,1.2*S)-.62,0,1)
    b=np.stack([66*v,99*v,82*v],-1)
    a=np.zeros((N,N),np.float32)
    for _ in range(26):   # 細刮痕
        p=r.random(2)*N; t=r.random()*math.pi; L=(12+60*r.random())*S; q=p+L*np.array([math.cos(t),math.sin(t)]); cv2.line(a,tuple(int(i) for i in p),tuple(int(i) for i in q),float(.10+.18*r.random()),max(1,S//2),cv2.LINE_AA)
    for _ in range(5):    # 沒擦乾淨的粉筆灰
        p=r.random(2)*N; cv2.ellipse(a,tuple(int(i) for i in p),(int((14+22*r.random())*S),int((5+8*r.random())*S)),float(-20+30*r.random()),0,360,.16,-1,cv2.LINE_AA)
    hz=np.clip(field(r,34*S)-.62,0,1)*.42*field(r,7*S)
    a=cv2.GaussianBlur(a,(0,0),S*1.6)*(.35+.65*field(r,4*S))+hz
    return np.clip(b*(1-a[...,None])+np.array([205,214,206],np.float32)*a[...,None],0,255)
def chalk(m,seed,h=None,w=None):
    """把線條變成粉筆：邊緣粗糙、中間有顆粒、外圍一點粉"""
    h,w=m.shape; r=np.random.default_rng(seed); b=cv2.GaussianBlur(m,(0,0),S*.5)
    a=np.clip((b-.5+(field(r,1.2*S,h,w)-.5)*.66+(field(r,3.4*S,h,w)-.5)*.42)*4.2+.55,0,1)
    a*=np.clip(cv2.GaussianBlur(m,(0,0),S*1.1)*5,0,1); g=.55*field(r,.9*S,h,w)+.45*field(r,2.2*S,h,w); a*=1-np.clip((g-.63)*3.4,0,.55); a*=.88+.12*field(r,12*S,h,w)
    return np.clip(a*.97+cv2.GaussianBlur(m,(0,0),S*2.6)*.09,0,1)
def put(im,m,col,seed): a=chalk(m,seed)[...,None]; return im*(1-a)+np.array(col,np.float32)*a
W=(244,245,238); Y=(250,214,96); P=(247,160,150)
def text(m,s,x,y,size,rot=0,bold=1.0,space=0):
    f=ImageFont.truetype(F,int(size*S)); st=max(0,round(bold*S)); t=Image.new('L',(int(size*S*(len(s)*.8+1)),int(size*S*2)),0); d=ImageDraw.Draw(t); X=size*S*.4
    for c in s: d.text((X,size*S*.3),c,font=f,fill=255,stroke_width=st,stroke_fill=255); X+=f.getlength(c)+space*S
    b=t.getbbox(); t=t.crop(b)
    if rot: t=t.rotate(rot,expand=True,resample=Image.BICUBIC)
    q=Image.fromarray((m*255).astype(np.uint8)); q.paste(255,(int(x*S-t.width/2),int(y*S-t.height/2)),t); m[:]=np.asarray(q,np.float32)/255
def pos(v,r): a=math.radians(-140+v*2); return 240+r*math.sin(a),240-r*math.cos(a)
def line(m,p,q,w): cv2.line(m,(round(p[0]*S*16),round(p[1]*S*16)),(round(q[0]*S*16),round(q[1]*S*16)),1.0,max(1,round(w*S)),cv2.LINE_AA,4)
def arc(m,a,b,r,w,rng):
    n=max(2,int(abs(b-a)/2)); wob=np.interp(np.arange(n+1),np.linspace(0,n,max(3,n//9)),rng.normal(0,.9,max(3,n//9))); q=[pos(a+(b-a)*i/n,r+wob[i]) for i in range(n+1)]
    for p,k in zip(q,q[1:]): line(m,p,k,w)
def face(im):
    """不會動的部分：刻度、數字、km/h、里程框、字樣"""
    r=np.random.default_rng(11); m=np.zeros((N,N),np.float32)
    for v in range(0,141,10):
        big=v%20==0; j=r.normal(0,.5); line(m,pos(v+j,231),pos(v+j*.3,(213 if big else 222)+r.normal(0,1.2)),5.2 if big else 3.2)
    for v in range(0,141,20):   # 數字離刻度留一樣的空
        z=57 if v<100 else 49; hw=z*.215*len(str(v)); hh=z*.36; a=math.radians(-140+v*2); x,y=pos(v,204-hw*abs(math.sin(a))-hh*abs(math.cos(a))); text(m,str(v),x,y,z,rot=float(r.normal(0,2.2)),bold=1.15 if v<100 else 1.0)
    arc(m,0,140,122,2.6,r)
    text(m,'km/h',240,306,31,bold=.35)
    x0,x1,y0,y1=171,309,352,391; q=[(x0,y0+1),(x1,y0-1),(x1+1,y1),(x0-1,y1+1),(x0,y0+1)]
    for p,k in zip(q,q[1:]): line(m,p,k,2.6)
    text(m,'RACINGS',240,168,35,bold=.55,space=1.5); arc_=[(192+i*4,190+1.8*math.sin(i*.9)) for i in range(25)]
    for p,k in zip(arc_,arc_[1:]): line(m,p,k,2.2)
    return put(im,m,W,21)
def live(im,speed,odo):
    r=np.random.default_rng(5)
    if speed>0: m=np.zeros((N,N),np.float32); arc(m,0,speed,122,9,r); im=put(im,m,Y,31)
    m=np.zeros((N,N),np.float32); x=pos(speed,106); y=pos(speed,138); line(m,x,y,6.5); im=put(im,m,Y,32)
    m=np.zeros((N,N),np.float32); text(m,str(speed),240,245,116,bold=2.4); text(m,odo,240,371.5,36,bold=.45,space=5); return put(im,m,W,33)
def small(im,n=480): return cv2.resize(np.clip(im,0,255).astype(np.uint8),(n,n),interpolation=cv2.INTER_AREA)
if __name__=='__main__':
    b=face(board()); Image.fromarray(small(b)).save('bg.jpg',quality=85)
    A=[small(live(b,v,o),760) for v,o in ((0,'016512'),(65,'016512'))]
    c=Image.new('RGB',(1640,840),(18,18,20)); d=ImageDraw.Draw(c)
    for i,a in enumerate(A):
        x=30+i*810; k=Image.new('L',(1520,1520),0); ImageDraw.Draw(k).ellipse((6,6,1513,1513),fill=255); d.ellipse((x-12,28,x+772,812),fill=(74,76,80)); d.ellipse((x-5,35,x+765,805),fill=(30,31,33)); c.paste(Image.fromarray(a),(x,40),k.resize((760,760),Image.LANCZOS))
    c.save('preview.png')
