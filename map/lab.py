"""選路試驗（電腦上跑，用 App 同一份圖檔）。1.0.10 的選路 B 先在這裡定案，再照寫進 plan.py 和 Sources/Router.swift。
準備：pip install pyvalhalla==3.9.3；資料夾裡放 Release `map` 的 tiles.tar、search.sqlite（畫圖的 show.py 還要 draw.sqlite）：
  for f in tiles.tar search.sqlite draw.sqlite; do curl -L https://github.com/d22967106-sudo/NoodoeTest/releases/download/map/$f.gz | gunzip > 資料夾/$f; done
用法：python3 lab.py 資料夾 short 350 ｜ miss 150 ｜ long ｜ fixed ｜ one 緯度,經度 緯度,經度"""
import sys,json,random,math,os,sqlite3,statistics as st,warnings; warnings.filterwarnings('ignore')
from multiprocessing import Pool
import valhalla
from plan import OPT,km,decode,bearing,diff,along,uturns,tidy
HERE=os.path.dirname(os.path.abspath(__file__)); DIR=sys.argv[1] if len(sys.argv)>1 else '.'; BASE=OPT['motorcycle']
def engine():
    j=json.load(open(HERE+'/../Resources/valhalla.json')); j['mjolnir']['tile_extract']=os.path.join(DIR,'tiles.tar')
    valhalla.Actor(valhalla.get_config(tile_extract=j['mjolnir']['tile_extract'],tile_dir=DIR,verbose=False))      # 先開一個安靜的，後面的引擎才不會一直印紀錄
    return valhalla.Actor(j)
N=engine()
# ── 選路 B（定案）：算四條，挑分數最低的
CAND=[{'use_distance':.95},{'use_distance':.95,'alley_penalty':120,'maneuver_penalty':40},{'use_distance':.8},{'use_distance':.9,'maneuver_penalty':40}]
def score(t,L): return t['summary']['length']+.06*bends(t)+.5*alley(t)+.15*len(uturns(t,L))      # 一個彎算 60 公尺、巷子算一倍半、迴轉算 150 公尺
AVOID,MOST,NEED=(.4,60),40,{1:100,2:120,3:250}      # 避開迴轉最多多 0.4 公里、60 秒；沒照轉時先直走最多多 40 秒；下一個彎至少幾公尺
OLD=(1.5,180),150,{1:0,2:120,3:250}                 # 1.0.9 以前
TURN=(9,10,11,12,13,14,15,16); STOP=TURN+(18,19,20,21,23,24,26)
def bends(t): return sum(m['type'] in TURN for m in t['legs'][0]['maneuvers'])
def go(a,b,opt=None,h=None,avoid=()):
    q={'locations':[{'lat':a[0],'lon':a[1],'radius':40 if h is None else 20},{'lat':b[0],'lon':b[1],'radius':40}],'costing':'motorcycle','costing_options':{'motorcycle':dict(BASE,**(opt or {}))},'directions_type':'maneuvers','units':'kilometers','roundabout_exits':False}
    if h is not None: q['locations'][0].update(heading=int(round(h))%360,heading_tolerance=60)
    if avoid: q['exclude_locations']=[{'lat':x[0],'lon':x[1]} for x in avoid]
    return N.route(q)['trip']
def plain(a,b,opt=None,h=None,lim=OLD[0]):
    """Router.best()：有迴轉就避開，最多多走 lim（公里、秒）"""
    t=go(a,b,opt,h); L=decode(t['legs'][0]['shape']); u=uturns(t,L)
    if not u: return t,L
    s0,g0=t['summary'],km(*b,*L[-1]); top=(len(u),0,t,L); av=[]
    for _ in range(4):
        av+=u
        try: x=go(a,b,opt,h,av)
        except Exception: break
        M=decode(x['legs'][0]['shape']); u=uturns(x,M); s=x['summary']
        if s['length']<=s0['length']+lim[0] and s['time']<=s0['time']+lim[1] and km(*b,*M[-1])<=g0+.03 and (len(u),s['time'])<top[:2]: top=(len(u),s['time'],x,M)
        if not u: break
    return top[2:]
def alley(t):
    """巷子幾公里（手機上要找便宜的算法）"""
    E=N.trace_attributes({'encoded_polyline':t['legs'][0]['shape'],'shape_match':'edge_walk','costing':'motorcycle','costing_options':{'motorcycle':BASE},'filters':{'attributes':['edge.length','edge.use'],'action':'include'}})['edges']; return sum(e['length'] for e in E if e['use'] in ('alley','driveway','parking_aisle'))
def pick(a,b,h=None):
    r=[plain(a,b,o,h,AVOID) for o in CAND]; return min(r,key=lambda x:score(*x))
def move(p,h,m): r=math.radians(h); return p[0]+m*math.cos(r)/110570,p[1]+m*math.sin(r)/(111320*math.cos(math.radians(p[0])))
def cum(L):
    o=[0]
    for a,b in zip(L,L[1:]): o.append(o[-1]+km(*a,*b))
    return o
def first(t): return next((m for m in t['legs'][0]['maneuvers'] if m['type'] in STOP and m['begin_shape_index']>0),None)
def again(p,b,h,v=8,strays=1,f=pick,most=MOST,need=NEED):
    """Router.again()：來不及轉的彎先直走。回傳（公里, 第一個彎幾公尺後, 最後那段路線, 線）"""
    t,L=f(p,b,h=h); sec,ln=t['summary']['time'],t['summary']['length']; lim=sec+most; far=max(v*4+10,need[min(strays,3)])/1000; gone=spent=0
    for _ in range(4):
        m=first(t)
        if not m: break
        i=m['begin_shape_index']; d=cum(L)[i]
        if gone+d>=far: break
        hin=bearing(along(L,i,-1),L[i]); q=move(L[i],hin,25)
        try: z,M=f(q,b,h=hin)
        except Exception: break
        if km(*q,*M[0])>=.015 or abs(diff(bearing(M[0],along(M,0,1)),hin))>=50: break
        used=sec*d/max(.001,ln)+3
        if spent+used+z['summary']['time']>=lim: break
        gone+=d+.025; spent+=used; t,L=z,M; sec,ln=t['summary']['time'],t['summary']['length']
    m=first(t); return ln+gone,1000*(gone+(cum(L)[m['begin_shape_index']] if m else 9)),t,L
def old(a,b,h=None): return plain(a,b,None,h)
def words(t,L): return ' → '.join('%s%s %.0f'%({9:'微右',10:'右轉',11:'大右',12:'迴轉',13:'迴轉',14:'大左',15:'左轉',16:'微左'}.get(m['type'],''),(m['all'] or ['小路'])[0],1000*m['length']) for m in tidy(t['legs'][0]['maneuvers'],L)[:-1])
def pairs(n,seed=7):      # 新莊、板橋一帶有名稱的地點隨機配對，直線 0.6–6 公里
    P=[(a/1e5,b/1e5) for a,b in sqlite3.connect(os.path.join(DIR,'search.sqlite')).execute('select lat,lon from place where lat between 2501500 and 2507500 and lon between 12141500 and 12150000 and w>0')]; R=random.Random(seed); o=[]
    while len(o)<n:
        a,b=R.choice(P),R.choice(P)
        if .6<km(*a,*b)<6: o.append((a,b))
    return o
def one_short(x):
    try: r=[old(*x),pick(*x)]; return [(t['summary']['length'],bends(t),alley(t),len(uturns(t,L))) for t,L in r]
    except Exception: return None
def one_miss(x):
    o=[]
    try:
        for f,m,n in ((old,OLD[1],OLD[2]),(pick,MOST,NEED)):
            t,L=f(*x); C=cum(L); ms=[m for m in t['legs'][0]['maneuvers'][1:-1] if m['type'] in (9,10,11,14,15,16) and C[-1]-C[m['begin_shape_index']]>.4]
            if not ms: return None
            i=ms[len(ms)//2]['begin_shape_index']; h=bearing(along(L,i,-1),L[i]); q=move(L[i],h,30); M=f(q,x[1],h=h)[1]
            if km(*q,*M[0])>.03 or abs(diff(bearing(M[0],along(M,0,1)),h))>50: return None      # 前面沒有路
            o.append([(z[0]+.03-C[-1]+C[i],z[1]) for z in (again(q,x[1],h,8,s,f,m,n) for s in (1,2,3))])
    except Exception: return None
    return o
BIG={'新莊':(25.036,121.45),'虎尾':(23.708,120.432),'台中':(24.137,120.6868),'台南':(22.9971,120.2126),'高雄':(22.6394,120.3022),'墾丁':(21.946,120.798),'台東':(22.793,121.123),'花蓮':(23.993,121.601),'宜蘭':(24.7543,121.7583),'基隆':(25.1319,121.7391),'新竹':(24.8018,120.9716),'嘉義':(23.4791,120.4409),'埔里':(23.966,120.966)}
def one_long(x):
    try: r=[old(BIG[x[0]],BIG[x[1]]),pick(BIG[x[0]],BIG[x[1]])]; return x,[(t['summary']['length'],t['summary']['time']/60,bends(t)) for t,_ in r]
    except Exception as e: return x,None
if __name__=='__main__':
    k=sys.argv[2]; n=int(sys.argv[3]) if len(sys.argv)>3 and sys.argv[3].isdigit() else 350; av=lambda l: st.mean(l)
    if k=='one':
        a,b=[tuple(map(float,s.split(','))) for s in sys.argv[3:5]]
        for nm,f in (('1.0.9',old),('B',pick)): t,L=f(a,b); print('%s　%.2f 公里、%d 彎：%s'%(nm,t['summary']['length'],bends(t),words(t,L)))
    elif k=='short':
        with Pool() as p: Y=[y for y in p.map(one_short,pairs(n),chunksize=6) if y]
        for i,nm in enumerate(('1.0.9','B')): print('%-6s %d 條：平均 %.2f 公里、%.1f 彎、巷子 %.0f 公尺、有迴轉 %.0f%%'%(nm,len(Y),av([y[i][0] for y in Y]),av([y[i][1] for y in Y]),1000*av([y[i][2] for y in Y]),100*av([y[i][3]>0 for y in Y])))
    elif k=='miss':
        with Pool() as p: Y=[y for y in p.map(one_miss,pairs(n,11),chunksize=4) if y]
        for i,nm in enumerate(('1.0.9','B')): print('%-6s %d 次沒照轉：'%(nm,len(Y))+'｜'.join('連續第 %d 次多 %.2f 公里、下一個彎不到 100 公尺 %.0f%%'%(s+1,av([y[i][s][0] for y in Y]),100*av([y[i][s][1]<100 for y in Y])) for s in range(3)))
    elif k=='long':
        c=list(BIG); 
        with Pool() as p: Y=[y for y in p.map(one_long,[(a,b) for i,a in enumerate(c) for b in c[i+1:]],chunksize=2) if y[1]]
        for i,nm in enumerate(('1.0.9','B')): print('%-6s %d 條：平均 %.1f 公里、%.0f 分、%.0f 彎'%(nm,len(Y),*(av([y[1][i][j] for y in Y]) for j in range(3))))
        w=sorted(Y,key=lambda y:y[1][0][1]-y[1][1][1])[:5]; print('B 慢最多的：'+'；'.join('%s→%s %.0f 公里 %.0f 分 → %.0f 公里 %.0f 分'%(*y[0],*y[1][0][:2],*y[1][1][:2]) for y in w))
    elif k=='fixed':
        for l in open(HERE+'/routes.tsv',encoding='utf-8'):
            x=l.rstrip('\n').split('\t')
            if l.startswith('#') or len(x)<7: continue
            a,b=(float(x[2]),float(x[3])),(float(x[5]),float(x[6])); r=[f(a,b)[0] for f in (old,pick)]; print('%s→%s　%.1f 公里 %d 彎 → %.1f 公里 %d 彎'%(x[1],x[4],*(v for t in r for v in (t['summary']['length'],bends(t)))))
