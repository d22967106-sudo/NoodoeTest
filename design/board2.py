"""黑板風時速表第 2 版：草寫字體、粉筆感加重、加上時間。用法：board2.py → 選字體.png"""
import math, sys, cv2, numpy as np
from PIL import Image, ImageDraw, ImageFont
from board import board, field, pos, S, N, C
D='/home/claude/chalk/f/'; g=lambda p,w=400: f'{D}{p}/package/files/{p}-latin-{w}-normal.woff'
FONT={'A':(g('kaushan-script'),.92,.8,0),'B':(g('damion'),1.0,1.3,.70),'C':(g('caveat-brush'),1.12,.5,0),'D':(g('marck-script'),1.2,1.25,0)}   # 檔案、大小倍數、加粗、數字拉成一樣高
W=(246,247,240); Y=(252,213,84)
_r=np.random.default_rng(77)
def streak(a,L,seed):
    n=np.random.default_rng(seed).random((N,N)).astype(np.float32); k=np.zeros((L*S|1,L*S|1),np.float32); c=(L*S|1)//2; dx,dy=math.cos(math.radians(a))*c,math.sin(math.radians(a))*c; cv2.line(k,(int(c-dx),int(c-dy)),(int(c+dx),int(c+dy)),1,1); n=cv2.filter2D(n,-1,k/k.sum()); return np.clip((n-n.mean())/n.std()*.2+.5,0,1)
# 黑板的凹凸：同一塊板子，所有筆畫共用
GRAIN=np.clip(.44*field(_r,1.15*S)+.30*field(_r,2.5*S)+.26*streak(-38,9,5),0,1); GRAIN=(GRAIN-GRAIN.mean())/GRAIN.std()
def chalk(m,seed,press=1.0):
    """用力的地方蓋滿，輕的地方只沾到黑板凸起處；旁邊有掉下來的粉"""
    r=np.random.default_rng(seed); u=(m>.5).astype(np.uint8); d=cv2.distanceTransform(u,cv2.DIST_L2,5); q=cv2.dilate(d,cv2.getStructuringElement(cv2.MORPH_ELLIPSE,(9*S|1,9*S|1))); q=cv2.GaussianBlur(q,(0,0),S*2)
    t=np.clip(d/np.maximum(q,S*.8),0,1)**.55; p=(-.95+2.35*t)*press+.55*(press-1)+(field(r,20*S)-.5)*1.5
    b=cv2.GaussianBlur(m,(0,0),S*.45); e=np.clip((b-.42+(field(r,1.7*S)-.5)*.75)*4+.5,0,1)
    a=np.clip((p-GRAIN*.92)*1.15+.62,0,1)*e*np.clip(b*4,0,1)
    n=cv2.GaussianBlur(m,(0,0),S*4.2); sp=np.clip((field(r,1.0*S)-.80)*9,0,1)*np.clip(n*1.5,0,1)*.62
    k=np.zeros((25*S|1,1),np.float32); k[(25*S|1)//2:]=1; du=cv2.GaussianBlur(cv2.filter2D(m,-1,k/k.sum()),(0,0),S*2.2)*.12*np.clip(1-.35*GRAIN,0,2)
    return np.clip(np.maximum(a,sp)+du*(1-a),0,1)
def put(im,m,col,seed,press=1.0): a=chalk(m,seed,press)[...,None]; return im*(1-a)+np.array(col,np.float32)*a
def glyph(fn,s,size,rot=0,extra=0):
    """畫一串字；數字高矮不一的字體，把每個數字拉成一樣高"""
    f0,k,bold,tall=FONT[fn]; st=max(0,round((bold+extra)*S*size/60)); base=int(size*k*S); f=ImageFont.truetype(f0,base)
    if tall and s.isdigit():
        o=[]
        for c in s:
            b=f.getbbox(c); q=ImageFont.truetype(f0,int(base*size*S*tall/(b[3]-b[1]))); b=q.getbbox(c,stroke_width=st); g=Image.new('L',(b[2]-b[0],b[3]-b[1]),0); ImageDraw.Draw(g).text((-b[0],-b[1]),c,font=q,fill=255,stroke_width=st,stroke_fill=255); o.append(g)
        P=[0]
        for a,b in zip(o,o[1:]):
            A,B=np.asarray(a)>128,np.asarray(b)>128; n=min(len(A),len(B)); near=9e9
            for y in range(0,n,2):
                p=np.nonzero(A[max(0,y-6*S):y+6*S].any(0))[0]; q_=np.nonzero(B[y])[0]
                if len(p) and len(q_): near=min(near,a.width-1-p[-1]+q_[0])
            P.append(P[-1]+a.width-int(near)+int(.075*size*S))
        t=Image.new('L',(P[-1]+o[-1].width,max(x.height for x in o)),0)
        for X,x in zip(P,o): t.paste(255,(X,0),x)
    else: t=Image.new('L',(int(size*S*(len(s)*1.1+2)),int(size*S*3)),0); ImageDraw.Draw(t).text((size*S*.9,size*S*.7),s,font=f,fill=255,stroke_width=st,stroke_fill=255); t=t.crop(t.getbbox())
    return t.rotate(rot,expand=True,resample=Image.BICUBIC) if rot else t
def text(m,fn,s,x,y,size,rot=0,extra=0,cells=0):
    """cells>0：每個字放在固定間隔（里程）"""
    q=Image.fromarray((m*255).astype(np.uint8))
    for c,cx in ([(c,x+(i-(len(s)-1)/2)*cells) for i,c in enumerate(s)] if cells else [(s,x)]): t=glyph(fn,c,size,rot,extra); q.paste(255,(int(cx*S-t.width/2),int(y*S-t.height/2)),t)
    m[:]=np.asarray(q,np.float32)/255
def clock_(m,fn,s,x,y,size):
    """時間：數字一個一個放，冒號自己點，才不會黏在一起（儀表也是一張一張數字圖拼的）"""
    G=[None if c==':' else glyph(fn,c,size,0,.25) for c in s]; gap=.05*size*S; w=[.30*size*S if a is None else a.width for a in G]; X=x*S-(sum(w)+gap*(len(w)-1))/2; q=Image.fromarray((m*255).astype(np.uint8)); d=ImageDraw.Draw(q); e=.062*size*S
    for a,k in zip(G,w):
        if a is None:
            for dy in (-.15,.17): cx,cy=X+k/2-dy*size*S*.18,(y+dy*size)*S; d.ellipse((cx-e,cy-e,cx+e,cy+e),fill=255)
        else: q.paste(255,(int(X),int(y*S-a.height/2)),a)
        X+=k+gap
    m[:]=np.asarray(q,np.float32)/255
def rough(m,pts,w,rng,passes=3):
    """同一筆來回描幾次，粗細、位置都有點不一樣"""
    for _ in range(passes):
        o=rng.normal(0,w*.16,2); n=len(pts); z=np.interp(np.arange(n),np.linspace(0,n-1,max(3,n//6)),rng.normal(0,w*.13,max(3,n//6))); h=np.interp(np.arange(n),np.linspace(0,n-1,max(3,n//5)),np.clip(rng.normal(.74,.16,max(3,n//5)),.45,1.05))
        for i in range(n-1):
            (x0,y0),(x1,y1)=pts[i],pts[i+1]; cv2.line(m,(round((x0+o[0]+z[i])*S*16),round((y0+o[1]+z[i])*S*16)),(round((x1+o[0]+z[i+1])*S*16),round((y1+o[1]+z[i+1])*S*16)),1.0,max(1,round(w*h[i]*S)),cv2.LINE_AA,4)
seg=lambda p,q,n=7:[(p[0]+(q[0]-p[0])*i/n,p[1]+(q[1]-p[1])*i/n) for i in range(n+1)]
ring=lambda a,b,r:[pos(a+(b-a)*i/max(6,int(abs(b-a)*.8)),r) for i in range(max(6,int(abs(b-a)*.8))+1)]
def face(im,fn,seed=11):
    r=np.random.default_rng(seed); m=np.zeros((N,N),np.float32)
    for v in range(0,141,10): big=v%20==0; j=r.normal(0,.5); rough(m,seg(pos(v+j,232),pos(v+j*.2,(210 if big else 221)+r.normal(0,1.5))),7.2 if big else 4.4,r)
    rough(m,ring(-1,141,121),3.6,r,2); rough(m,ring(18,96,122.5),2.6,r,1); im=put(im,m,W,21,1.12); m=np.zeros((N,N),np.float32)
    for v in range(0,141,20):
        z=54.0; a=math.radians(-140+v*2); ro=float(r.normal(0,2.5))
        while True:   # 夾在刻度和內圈中間，放不下就縮小
            q=glyph(fn,str(v),z,ro,.35); e=(q.width*abs(math.sin(a))+q.height*abs(math.cos(a)))/2/S
            if 204-2*e>=127 or z<34: break
            z-=1.5
        x,y=pos(v,204-e); text(m,fn,str(v),x,y,z,rot=ro,extra=.35)
    text(m,fn,'km/h',240,304,31); im=put(im,m,W,22,1.14); m=np.zeros((N,N),np.float32)
    x0,x1,y0,y1=177,303,348,388
    for p,q in (((x0-3,y0+1),(x1+2,y0-2)),((x1,y0-4),(x1+1,y1+3)),((x1+3,y1),(x0-2,y1+1)),((x0,y1+3),(x0+1,y0-2))): rough(m,seg(p,q,16),3.4,r,2)
    text(m,fn,'Racing S',240,425,38,rot=2,extra=.1); return put(im,m,W,23,1.12)
def live(im,fn,speed,odo,clock):
    r=np.random.default_rng(5)
    if speed>0: m=np.zeros((N,N),np.float32); rough(m,ring(0,speed,121),14,r,4); im=put(im,m,Y,31,.97)
    m=np.zeros((N,N),np.float32); rough(m,seg(pos(speed,103),pos(speed+.4,141)),8.5,r,3); im=put(im,m,Y,32,1.1)
    m=np.zeros((N,N),np.float32); text(m,fn,str(speed),240,238,112 if fn!='B' else 118,extra=.8); im=put(im,m,W,33,1.08)
    m=np.zeros((N,N),np.float32); clock_(m,fn,clock,240,161,45); text(m,fn,odo,240,368,32,extra=.1,cells=18.8); return put(im,m,W,34,1.22)
small=lambda im,n: cv2.resize(np.clip(im,0,255).astype(np.uint8),(n,n),interpolation=cv2.INTER_AREA)
def disc(c,d,a,x,y,n):
    k=Image.new('L',(n*2,n*2),0); ImageDraw.Draw(k).ellipse((6,6,n*2-7,n*2-7),fill=255); d.ellipse((x-12,y-12,x+n+12,y+n+12),fill=(74,76,80)); d.ellipse((x-5,y-5,x+n+5,y+n+5),fill=(30,31,33)); c.paste(Image.fromarray(a),(x,y),k.resize((n,n),Image.LANCZOS))
def final(fn='B'):
    n=1000; c=Image.new('RGB',(1080,2160),(18,18,20)); d=ImageDraw.Draw(c); B=face(board(),fn)
    for i,(v,k) in enumerate(((65,'19:26'),(0,'07:48'))): disc(c,d,small(live(B.copy(),fn,v,'016512',k),n),40,40+i*1080,n)
    c.save('黑板風時速表_定稿B.png')
if __name__=='__main__':
    if 'B' in sys.argv: final(); sys.exit()
    n=760; c=Image.new('RGB',(1640,1690),(18,18,20)); d=ImageDraw.Draw(c); B=board(); t=ImageFont.truetype('/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc',64,index=3)
    for i,fn in enumerate('ABCD'):
        x,y=30+(i%2)*820,30+(i//2)*835; disc(c,d,small(live(face(B.copy(),fn),fn,65,'016512','19:26'),n),x,y,n); d.text((x+4,y-8),fn,font=t,fill=(255,214,96))
    c.save('選字體.png')
