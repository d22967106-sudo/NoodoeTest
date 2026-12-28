"""畫一張簡單的路線圖給使用者看（只有線、起終點、路名，不標轉彎）。資料夾要有 tiles.tar、search.sqlite、draw.sqlite
用法：python3 show.py 資料夾 緯度,經度 緯度,經度 出發名稱 到達名稱 out.png [old]      old＝畫 1.0.9 的走法"""
import sys,os,math
ARG=sys.argv[:]; HERE=os.path.dirname(os.path.abspath(__file__)); sys.path[:0]=[HERE,HERE+'/../design/nav']
import lab
sys.argv=['x',ARG[1],ARG[6]]
import nav; from nav import *
from plan import tidy
k=DAY; GRN,RED=(.30,.50,.24),(.76,.36,.22)
def show(a,b,na,nb,out,old=False,W=1080,H=1000,pad=170):
    t,L=(lab.old if old else lab.pick)(a,b); col=RED if old else GRN; la=[p[0] for p in L]; lo=[p[1] for p in L]; HD=170; n=max(W,H)
    mpp=max((max(lo)-min(lo))*100900/(W-2*pad),(max(la)-min(la))*110570/(H-2*pad),.7); z=min(2.2,max(.38,1.6/mpp)); v=Lens(((min(la)+max(la))/2,(min(lo)+max(lo))/2),0,mpp,(n/2,n/2),n)
    M=C.ImageSurface(C.FORMAT_ARGB32,n,n); m=C.Context(M); ground(m,v,k,0 if mpp<6 else 1,{i:max(1.2,w*z) for i,w in {5:12,4:11,3:9,2:6.5,1:3.8,0:8}.items()},3); m.set_line_join(C.LINE_JOIN_ROUND)
    q=[v.px(*p) for p in L]; stroke(m,q,30,(1,1,1)); stroke(m,q,18,col); used=[]
    def tag(s,X,Y,size,dark=False):
        w=sum(size if ord(x)>255 else size*.58 for x in s)+26; X=min(max(X,w/2+8+(n-W)/2),n-w/2-8-(n-W)/2); r=(X-w/2,Y-size*.8,X+w/2,Y+size*.8)
        if not dark and any(r[0]<u[2] and u[0]<r[2] and r[1]<u[3] and u[1]<r[3] for u in used): return
        used.append(r); rr(m,r[0],r[1],w,size*1.6,12); m.set_source_rgba(*((*k['ink'],.94) if dark else (1,1,1,.94))); m.fill(); text(m,s,X,Y,size,(1,1,1) if dark else k['ink'])
    for p,s,up in ((q[0],'出發 '+na,q[0][1]<=q[-1][1]),(q[-1],'到 '+nb,q[0][1]>q[-1][1])):
        m.new_path(); m.arc(*p,22,0,7); m.set_source_rgb(*k['ink']); m.fill(); m.new_path(); m.arc(*p,13,0,7); m.set_source_rgb(1,.85,.3); m.fill(); tag(s,p[0],p[1]+(-54 if up else 54),30,True)
    ms=[z for z in tidy(t['legs'][0]['maneuvers'],L) if z['all'] and any('\u4e00'<=c<='\u9fff' for c in z['all'][0])]
    for z in sorted(ms,key=lambda z:-z['length'])[:8]:
        i,j=z['begin_shape_index'],z['end_shape_index']; d=[math.dist(q[y],q[y+1]) for y in range(i,j)]; T=sum(d)/2
        if T<45: continue
        for y,x in enumerate(d):
            if T<=x: break
            T-=x
        p,e=q[i+y],q[i+y+1]; g=T/max(1e-6,d[y]); X,Y=p[0]+(e[0]-p[0])*g,p[1]+(e[1]-p[1])*g; flat=abs(e[0]-p[0])>abs(e[1]-p[1]); s=z['all'][0]; tag(s,X if flat else X+len(s)*14+30,Y-46 if flat else Y,28)
    S=C.ImageSurface(C.FORMAT_ARGB32,W,HD+H); c=C.Context(S); c.set_source_rgb(*k['page']); c.paint(); c.rectangle(0,HD,W,H); c.save(); c.clip(); c.set_source_surface(M,-(n-W)/2,HD-(n-H)/2); c.paint(); c.restore()
    text(c,'%s → %s'%(na,nb),36,54,44,k['ink'],align=0,most=W-72); rr(c,36,112,70,20,10); c.set_source_rgb(*col); c.fill(); text(c,'%s　%.1f 公里，%d 個彎'%('1.0.9 的走法' if old else 'B 的走法',t['summary']['length'],lab.bends(t)),126,122,36,k['ink'],align=0); S.write_to_png(out); print(lab.words(t,L))
if __name__=='__main__': show(*[tuple(map(float,s.split(','))) for s in ARG[2:4]],ARG[4],ARG[5],ARG[6],'old' in ARG[7:])
