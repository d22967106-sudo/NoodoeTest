"""選路試驗（電腦上跑，用 App 同一份圖檔）：比較 1.0.9 以前的選路和 1.0.10 的「幾乎最短」（B）。B 的算法在 plan.py；中繼點、沒照轉、目的地哪一側在這裡，App 的 Sources/Router.swift 都照著寫。
準備：pip install pyvalhalla==3.9.3；資料夾裡放 Release `map` 的 tiles.tar、search.sqlite（畫圖的 show.py 還要 draw.sqlite）：
  for f in tiles.tar search.sqlite draw.sqlite; do curl -L https://github.com/d22967106-sudo/NoodoeTest/releases/download/map/$f.gz | gunzip > 資料夾/$f; done
用法：python3 lab.py 資料夾 short 350 ｜ miss 150 ｜ long ｜ via 400 ｜ side 400 ｜ fixed ｜ one 緯度,經度 緯度,經度"""
import sys,json,random,math,os,sqlite3,time,statistics as st,warnings; warnings.filterwarnings('ignore')
from multiprocessing import Pool
import valhalla,plan
from plan import CAND,ask,best,bends,look,rate,km,decode,bearing,diff,along,uturns,tidy
HERE=os.path.dirname(os.path.abspath(__file__)); DIR=sys.argv[1] if len(sys.argv)>1 else '.'
def engine():
    j=json.load(open(HERE+'/../Resources/valhalla.json')); j['mjolnir']['tile_extract']=os.path.join(DIR,'tiles.tar')
    valhalla.Actor(valhalla.get_config(tile_extract=j['mjolnir']['tile_extract'],tile_dir=DIR,verbose=False))      # 先開一個安靜的，後面的引擎才不會一直印紀錄
    return valhalla.Actor(j)
N=engine()
def pick(a,b,h=None): return best(N,a,b,h)
def old(a,b,h=None):
    """1.0.9 以前：只算一條，避開迴轉最多多走 1.5 公里、180 秒"""
    t=ask(N,a,b,(),None,h); L=decode(t['legs'][0]['shape']); u=uturns(t,L)
    if not u: return t,L
    s0,g0=t['summary'],km(*b,*L[-1]); top=(len(u),0,t,L); av=[]
    for _ in range(4):
        av+=u
        try: x=ask(N,a,b,av,None,h)
        except Exception: break
        M=decode(x['legs'][0]['shape']); u=uturns(x,M); s=x['summary']
        if s['length']<=s0['length']+1.5 and s['time']<=s0['time']+180 and km(*b,*M[-1])<=g0+.03 and (len(u),s['time'])<top[:2]: top=(len(u),s['time'],x,M)
        if not u: break
    return top[2:]
MOST,NEED=40,{0:0,1:100,2:120,3:250}      # 沒照轉時先直走最多多 40 秒；下一個彎至少幾公尺（連續第幾次）
OLD=150,{0:0,1:0,2:120,3:250}             # 1.0.9 以前
STOP=(9,10,11,12,13,14,15,16,18,19,20,21,23,24,26)
def move(p,h,m): r=math.radians(h); return p[0]+m*math.cos(r)/110570,p[1]+m*math.sin(r)/(111320*math.cos(math.radians(p[0])))
def cum(L):
    o=[0]
    for a,b in zip(L,L[1:]): o.append(o[-1]+km(*a,*b))
    return o
def first(t): return next((m for m in t['legs'][0]['maneuvers'] if m['type'] in STOP and m['begin_shape_index']>0),None)
def again(p,b,h,v=8,strays=1,f=pick,most=MOST,need=NEED):
    """Router.again()：來不及轉的彎先直走。回傳（公里, 第一個彎幾公尺後, 最後那段路線, 線）"""
    t,L=f(p,b,h); sec,ln=t['summary']['time'],t['summary']['length']; lim=sec+most; far=max(v*4+10,need[min(strays,3)])/1000; gone=spent=0
    for _ in range(4):
        m=first(t)
        if not m: break
        i=m['begin_shape_index']; d=cum(L)[i]
        if gone+d>=far: break
        hin=bearing(along(L,i,-1),L[i]); q=move(L[i],hin,25)
        try: z,M=f(q,b,hin)
        except Exception: break
        if km(*q,*M[0])>=.015 or abs(diff(bearing(M[0],along(M,0,1)),hin))>=50: break
        used=sec*d/max(.001,ln)+3
        if spent+used+z['summary']['time']>=lim: break
        gone+=d+.025; spent+=used; t,L=z,M; sec,ln=t['summary']['time'],t['summary']['length']
    m=first(t); return ln+gone,1000*(gone+(cum(L)[m['begin_shape_index']] if m else 9)),t,L
def score(t,L): return rate(N,t,uturns(t,L))
def near(t,L): return score(t,L)-(plan.EACH-.06)*bends(t)      # 中繼點要不要往回走，彎只算 60 公尺：用 400 會變成四成都要迴轉
def leg(a,b,h):
    """Router.leg()：中繼點之後照原方向走；要多 0.4 公里以上，就從中繼點往回走"""
    p=best(N,a,b,h,2); x=best(N,a,b,None,2); return x if near(*p)>near(*x)+.4 else p
def side(a,b,h):
    """Router.side()：目的地周圍挑「騎的＋走的」最少的一側。走 1 公尺算騎 5.3 公尺，差不到 100 公尺就不換"""
    def cost(q,reach):
        try: t=ask(N,a,q,(),CAND[1],h,reach)
        except Exception: return None
        L=decode(t['legs'][0]['shape']); g=km(*b,*L[-1]); return (t['summary']['length']+.06*bends(t)+.15*len(uturns(t,L))+5.3*g,L[-1]) if reach==40 or g<.13 else None
    n=cost(b,40); top=(n[0]-.1,b) if n else (-1,b)
    for m in (60,110):
        for i in range(8): c=n and cost(move(b,i*45,m),5); top=c if c and c[0]<top[0] else top
    return top[1]
def words(t,L): return ' → '.join('%s%s %.0f'%({9:'微右',10:'右轉',11:'大右',12:'迴轉',13:'迴轉',14:'大左',15:'左轉',16:'微左'}.get(m['type'],''),(m['all'] or ['小路'])[0],1000*m['length']) for m in tidy(t['legs'][0]['maneuvers'],L)[:-1])
def pairs(n,seed=7):      # 新莊、板橋一帶有名稱的地點隨機配對，直線 0.6–6 公里
    P=[(a/1e5,b/1e5) for a,b in sqlite3.connect(os.path.join(DIR,'search.sqlite')).execute('select lat,lon from place where lat between 2501500 and 2507500 and lon between 12141500 and 12150000 and w>0')]; R=random.Random(seed); o=[]
    while len(o)<n:
        a,b=R.choice(P),R.choice(P)
        if .6<km(*a,*b)<6: o.append((a,b))
    return o
def _short(x):
    o=[]
    for f in (old,pick): q=time.perf_counter(); t,L=f(*x); ms=time.perf_counter()-q; o.append((t['summary']['length'],bends(t),look(N,t)[0],len(uturns(t,L)),ms))
    return o
def _miss(x):
    o=[]
    for f,m,n in ((old,*OLD),(pick,MOST,NEED)):
        t,L=f(*x); C=cum(L); ms=[m for m in t['legs'][0]['maneuvers'][1:-1] if m['type'] in (9,10,11,14,15,16) and C[-1]-C[m['begin_shape_index']]>.4]
        if not ms: return None
        i=ms[len(ms)//2]['begin_shape_index']; h=bearing(along(L,i,-1),L[i]); q=move(L[i],h,30); M=f(q,x[1],h)[1]
        if km(*q,*M[0])>.03 or abs(diff(bearing(M[0],along(M,0,1)),h))>50: return None      # 前面沒有路
        r=[]
        for s in (1,2,3): k=time.perf_counter(); z=again(q,x[1],h,8,s,f,m,n); r.append((z[0]+.03-C[-1]+C[i],z[1],time.perf_counter()-k))
        o.append(r)
    return o
BIG={'新莊':(25.036,121.45),'虎尾':(23.708,120.432),'台中':(24.137,120.6868),'台南':(22.9971,120.2126),'高雄':(22.6394,120.3022),'墾丁':(21.946,120.798),'台東':(22.793,121.123),'花蓮':(23.993,121.601),'宜蘭':(24.7543,121.7583),'基隆':(25.1319,121.7391),'新竹':(24.8018,120.9716),'嘉義':(23.4791,120.4409),'埔里':(23.966,120.966)}
def _long(x): return x,[(t['summary']['length'],t['summary']['time']/60,bends(t)) for t,_ in (f(BIG[x[0]],BIG[x[1]]) for f in (old,pick))]
def _via(x):
    L=best(N,x[0],x[1],None,2)[1]; s=L[-1]; h=bearing(along(L,len(L)-1,-1),s); t,M=leg(s,x[2],h); p=best(N,s,x[2],h,2)[0]; return t['summary']['length'],p['summary']['length'],abs(diff(bearing(M[0],along(M,0,1)),h))>90
def _side(x):
    a,b,h=x; tot=lambda q: (lambda t,L: (t['summary']['length'],1000*km(*b,*L[-1]),score(t,L)+5.3*km(*b,*L[-1])))(*pick(a,q,h)); q=side(a,b,h); z=tot(b); return z,tot(q) if q!=b else z
def safe(a):
    try: return globals()[a[0]](a[1])
    except Exception: return None      # 算不出來的跳過
def run(f,S,c):
    with Pool() as p: return [y for y in p.map(safe,[(f,x) for x in S],chunksize=c) if y]
if __name__=='__main__':
    k=sys.argv[2]; n=int(sys.argv[3]) if len(sys.argv)>3 and sys.argv[3].isdigit() else 350; av=lambda l: st.mean(l)
    if k=='one':
        a,b=[tuple(map(float,s.split(','))) for s in sys.argv[3:5]]
        for nm,f in (('1.0.9',old),('B',pick)): t,L=f(a,b); print('%s　%.2f 公里、%d 彎：%s'%(nm,t['summary']['length'],bends(t),words(t,L)))
    elif k=='short':
        Y=run('_short',pairs(n),6)
        for i,nm in enumerate(('1.0.9','B')): print('%-6s %d 條：平均 %.2f 公里、%.1f 彎、巷子 %.0f 公尺、有迴轉 %.0f%%、算 %.0f 毫秒'%(nm,len(Y),av([y[i][0] for y in Y]),av([y[i][1] for y in Y]),1000*av([y[i][2] for y in Y]),100*av([y[i][3]>0 for y in Y]),1000*av([y[i][4] for y in Y])))
    elif k=='miss':
        Y=run('_miss',pairs(n,11),4)
        for i,nm in enumerate(('1.0.9','B')): print('%-6s %d 次沒照轉：'%(nm,len(Y))+'｜'.join('連續第 %d 次多 %.2f 公里、下一個彎不到 100 公尺 %.0f%%、算 %.0f 毫秒'%(s+1,av([y[i][s][0] for y in Y]),100*av([y[i][s][1]<100 for y in Y]),1000*av([y[i][s][2] for y in Y])) for s in range(3)))
    elif k=='long':
        c=list(BIG); Y=run('_long',[(a,b) for i,a in enumerate(c) for b in c[i+1:]],2)
        for i,nm in enumerate(('1.0.9','B')): print('%-6s %d 條：平均 %.1f 公里、%.0f 分、%.0f 彎'%(nm,len(Y),*(av([y[1][i][j] for y in Y]) for j in range(3))))
        w=sorted(Y,key=lambda y:y[1][0][1]-y[1][1][1])[:5]; print('B 慢最多的：'+'；'.join('%s→%s %.0f 公里 %.0f 分 → %.0f 公里 %.0f 分'%(*y[0],*y[1][0][:2],*y[1][1][:2]) for y in w))
    elif k=='via':
        Q=pairs(n+1,17); Y=run('_via',[(Q[i][0],Q[i][1],Q[i+1][i%2]) for i in range(n) if km(*Q[i][1],*Q[i+1][i%2])>.5],8); print('中繼點之後那段 %d 條：平均 %.2f 公里（都照原方向走 %.2f），從中繼點往回走 %.0f%%'%(len(Y),av([y[0] for y in Y]),av([y[1] for y in Y]),100*av([y[2] for y in Y])))
    elif k=='side':
        R=random.Random(12); Q=[p for q in pairs(n,5) for p in q]; S=[(lambda b: (move(b,R.random()*360,R.uniform(250,1500)),b,R.random()*360))(R.choice(Q)) for _ in range(n)]; Y=run('_side',S,8); w=[y for y in Y if y[0]!=y[1]]
        print('離目的地 0.25–1.5 公里 %d 次：不換側 騎 %.2f 公里＋走 %.0f 公尺；挑一側 %.2f＋%.0f，換了 %.0f%%，其中變好 %.0f%%、最差 %.2f'%(len(Y),*(av([y[i][j] for y in Y]) for i in (0,1) for j in (0,1)),100*len(w)/len(Y),100*av([y[1][2]<y[0][2] for y in w]),max(y[1][2]-y[0][2] for y in w)))
    elif k=='fixed':
        for l in open(HERE+'/routes.tsv',encoding='utf-8'):
            x=l.rstrip('\n').split('\t')
            if l.startswith('#') or len(x)<7: continue
            a,b=(float(x[2]),float(x[3])),(float(x[5]),float(x[6])); r=[f(a,b)[0] for f in (old,pick)]; print('%s→%s　%.1f 公里 %d 彎 → %.1f 公里 %d 彎'%(x[1],x[4],*(v for t in r for v in (t['summary']['length'],bends(t)))))
