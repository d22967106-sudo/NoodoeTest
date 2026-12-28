"""B 有沒有走到機車不能走的路：四組設定各自算、全台隨機、近的中的遠的都有，每一段都拿 OSM 的標籤比對規則"""
import sys,json,pickle,random,sqlite3,collections,os,time,valhalla
from multiprocessing import Pool
from twlib import why
from plan import OPT,CAND,ask,best,km
O=sys.argv[1]; W=pickle.load(open(f'{O}/ways.pkl','rb')); D=set(pickle.load(open(f'{O}/deck.pkl','rb')))
A=valhalla.Actor(json.load(open(f'{O}/valhalla.json')))
def edges(t): return A.trace_attributes({'encoded_polyline':t['legs'][0]['shape'],'shape_match':'edge_walk','costing':'motorcycle','costing_options':OPT,'filters':{'attributes':['edge.names','edge.length','edge.way_id','edge.use'],'action':'include'}})['edges']
def one(x):
    a,b=x; o=[]
    for i in range(-2,4):      # -2＝B 選的、-1＝1.0.9 的設定、0–3＝四組各自
        try: t=best(A,a,b)[0] if i==-2 else ask(A,a,b,(),None if i<0 else CAND[i]); e=edges(t)
        except Exception as z: o.append(None); continue
        o.append((t['summary']['length'],[(z['way_id'],z['length'],z['use']) for z in e]))
    return x,o
if __name__=='__main__':
    P=[(a/1e5,b/1e5) for a,b in sqlite3.connect(f'{O}/search.sqlite').execute('select lat,lon from place where w>0')]; R=random.Random(20261228)
    X=[p for p in P if 24.95<p[0]<25.1 and 121.35<p[1]<121.62]
    for nm,Q,n,lo,hi in (('大台北',X,2500,.6,12),('全台',P,2500,1,15),('全台中長',P,900,15,60),('全台長途',P,250,60,350)):
        S=[]; t0=time.time()
        while len(S)<n:
            a,b=R.choice(Q),R.choice(Q)
            if lo<km(*a,*b)<hi: S.append((a,b))
        with Pool(4) as p: Y=p.map(one,S,chunksize=10)
        print(f'== {nm} 直線 {lo}–{hi} 公里 {n} 組，{time.time()-t0:.0f} 秒',flush=True)
        for i,k in enumerate(('B','1.0.9 設定','第 1 組','第 2 組','第 3 組','第 4 組')):
            ban=collections.Counter(); deck=0; tot=0; m=0; hit=0
            for x,o in Y:
                if not o[i]: continue
                m+=1; tot+=o[i][0]; h=0
                for w,l,u in o[i][1]:
                    if w in D: deck+=l; continue
                    q=W.get(w); y=q and why(q)
                    if y: ban[f'{y} {q[1] or "(無名)"}#{w}']+=l; h=1
                hit+=h
            print(f'  {k}：{m} 條平均 {tot/max(1,m):.2f} 公里；主線 {deck:.1f} 公里；走到規則禁止的路 {hit} 條 {len(ban)} 處 {dict((a,round(b,2)) for a,b in ban.most_common(6)) if ban else ""}',flush=True)
