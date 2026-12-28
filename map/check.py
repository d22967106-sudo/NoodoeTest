"""檢查路線有沒有走到機車不能走的路、大橋走哪一條、離線搜尋找不找得到。用法：check.py 輸出資料夾 [routes.tsv] [search.tsv]"""
import collections, json, os, pickle, re, sys, time, valhalla
from twlib import why
from search import Search, km
from plan import OPT, best, plan, hooks
import sqlite3
out = sys.argv[1]; here = os.path.dirname(os.path.abspath(__file__)); rt = sys.argv[2] if len(sys.argv) > 2 else f'{here}/routes.tsv'; st = sys.argv[3] if len(sys.argv) > 3 else f'{here}/search.tsv'
ways = pickle.load(open(f'{out}/ways.pkl', 'rb')); deck = set(pickle.load(open(f'{out}/deck.pkl', 'rb'))); cfg = json.load(open(f'{out}/valhalla.json')); cfg['mjolnir'].pop('tile_dir', None); act = valhalla.Actor(cfg); HK = hooks(sqlite3.connect(f'{out}/search.sqlite'))
SUS = re.compile('快速|高架|國道|交流道|匝道|車行地下道|環東大道|堤頂|麥帥|淡江大橋|北外環')
rows = lambda f: [l.rstrip('\n').split('\t') for l in open(f, encoding='utf8') if l.strip() and l[0] != '#']
def run(a, b):
    t = time.time(); r, L, ms = plan(act, a, b, HK); dt = time.time() - t; leg = r['legs'][0]
    e = act.trace_attributes({'encoded_polyline': leg['shape'], 'shape_match': 'edge_walk', 'costing': 'motorcycle', 'costing_options': OPT, 'filters': {'attributes': ['edge.way_id', 'edge.names', 'edge.length', 'edge.road_class', 'edge.use'], 'action': 'include'}})['edges']
    return r['summary'], ms, e, dt
def explain(a, b):
    """汽車（不走高速）會怎麼走、其中哪些路段機車不能走"""
    r = act.route({'locations': [{'lat': a[0], 'lon': a[1], 'radius': 40}, {'lat': b[0], 'lon': b[1], 'radius': 40}], 'costing': 'auto', 'costing_options': {'auto': {'use_highways': 0}}, 'directions_type': 'none'})['trip']
    e = act.trace_attributes({'encoded_polyline': r['legs'][0]['shape'], 'shape_match': 'edge_walk', 'costing': 'auto', 'costing_options': {'auto': {'use_highways': 0}}, 'filters': {'attributes': ['edge.way_id', 'edge.length'], 'action': 'include'}})['edges']; c = collections.Counter()
    for x in e:
        w = ways.get(x['way_id']); y = w and x['way_id'] not in deck and why(w)
        if y: c[y, w[1] or '(無名)', x['way_id']] += x['length']
    return r['summary']['length'], c
bad = tot = 0; print('== 路線檢查（✗＝走到規則禁止的路；？＝名稱要人工看）')
for r in rows(rt):
    tag, na, la, lo, nb, lb, lc = r[:7]; ends = [((float(la), float(lo)), (float(lb), float(lc)), f'{na}→{nb}')]
    if tag == '橋': ends.append((ends[0][1], ends[0][0], f'{nb}→{na}'))
    for a, b, title in ends:
        tot += 1
        try: s, mv, es, dt = run(a, b)
        except Exception as x: bad += 1; print(f'✗ {title}：算不出來 {str(x)[:90]}'); continue
        nm, sus, no, br = collections.Counter(), collections.Counter(), collections.Counter(), []
        for e in es:
            w = ways.get(e['way_id']); L = e['length']; n = '/'.join(e.get('names', [])[:2]) or '(無名)'; nm[n] += L
            r_ = w and e['way_id'] not in deck and why(w)
            if r_: no[f'{r_}:{n}#{e["way_id"]}'] += L
            if e['way_id'] in deck: sus['主線:' + n] += L
            for x in e.get('names', []):
                if SUS.search(x): sus[x] += L
            if e.get('use') == 'ferry': sus['渡輪'] += L
            if w and tag == '橋' and w[6] and L > .1 and (e['way_id'] in deck or w[4] or w[11]): br.append(('主線！' if e['way_id'] in deck else '') + f'{w[1] or w[2]}[{w[0]} mc={w[4]} mp={w[11]} car={w[9]} 車道{w[8]} {w[5]} #{e["way_id"]}] {L:.2f}km')
        bad += bool(no); f = lambda c, k=4: '、'.join(f'{n} {v:.1f}' for n, v in c.most_common(k))
        ut = sum(m['type'] in (12, 13) for m in mv); hk = sum(m['hook'] for m in mv)
        print(f"{'✗' if no else '？' if sus else '✓'} {title} {s['length']:.1f}km {s['time']/60:.0f}分 彎{len(mv)-2} 算{dt*1000:.0f}ms" + (f' 迴轉{ut}' if ut else '') + (f' 兩段{hk}' if hk else '') + f"｜{f(nm)}" + (f'｜✗{f(no)}' if no else '') + (f'｜？{f(sus, 6)}' if sus else ''))
        for x in br: print('     橋：', x)
        if tag == '橋' or s['length'] > 1.0:
            try: cl, cc = explain(a, b)
            except Exception: continue
            if s['length'] > cl * 1.15 + .5: print(f'     汽車 {cl:.1f}km，機車不能走的段：', '；'.join(f'{k[0]} {k[1]}#{k[2]} {v:.2f}' for k, v in cc.most_common(5)))
print(f'路線 {tot} 條，走到禁行路或算不出來 {bad} 條')
import random, sqlite3
random.seed(7); P = sqlite3.connect(f'{out}/search.sqlite').execute("SELECT lat/1e5, lon/1e5, d FROM place WHERE kind IN ('便利商店','加油站')").fetchall(); lab = Search(f'{out}/search.sqlite').label
LOOK = re.compile('快速|高架|國道|交流道|環東大道|堤頂|麥帥|正氣橋|聯絡道|外環|車行地下道|隧道|華翠|中山橋|新北大橋|淡江大橋|環快')
def survey(title, P, N):
    global bad
    t0 = time.time(); n = far = main = 0; look = collections.Counter(); names, ex = collections.Counter(), {}; worst = []; no = collections.Counter(); dead = 0
    while len(P) > 50 and n < N and time.time() - t0 < 420:
        a, b = random.sample(P, 2)
        if not 2 < km(a[0], a[1], b[0], b[1]) < 12: continue
        n += 1
        try:
            m = best(act, a[:2], b[:2])[0]
            for e in act.trace_attributes({'encoded_polyline': m['legs'][0]['shape'], 'shape_match': 'edge_walk', 'costing': 'motorcycle', 'costing_options': OPT, 'filters': {'attributes': ['edge.names', 'edge.length', 'edge.road_class', 'edge.way_id'], 'action': 'include'}})['edges']:
                w = e['way_id'] not in deck and ways.get(e['way_id']); y = w and why(w)
                if y: no[f'{y} {w[1] or "(無名)"}#{e["way_id"]}'] += e['length']
                if e['way_id'] in deck: look['（主線合計）'] += e['length']
                for x in e.get('names', []):
                    if LOOK.search(x) or (e['road_class'] in ('trunk', 'motorway') and e['way_id'] not in deck): look[x + ('*' if e['way_id'] in deck else '')] += e['length']
            m = m['summary']; main += m['has_toll']; m = m['length']; cl, cc = explain(a, b)
        except Exception: dead += 1; continue
        if m > cl * 1.3 and m - cl > 2:
            far += 1; worst.append((m - cl, m, cl, lab(a[2]), lab(b[2]), [f'{k[0]} {k[1]}#{k[2]}' for k, v in cc.most_common(4)]))
            for k in {(k[0], k[1]) for k in cc}: names[k] += 1; ex.setdefault(k, set()).update(x[2] for x in cc if x[:2] == k)
    print(f'== {title}抽查 {n} 組（2–12 公里，算不出來 {dead}）：機車比汽車多繞 30% 且 2km 以上 {far} 組；走到主線（機車道沒接上）{main} 組；走到規則禁止的路 {len(no)} 處{"：" + "、".join(f"{k} {v:.2f}" for k, v in no.most_common(8)) if no else ""}'); bad += len(no) + (dead > n * .05)
    print('  經過的可疑路名（*＝主線）：' + '、'.join(f'{k} {v:.1f}' for k, v in look.most_common(60)))
    for k, v in names.most_common(10): print(f'  {v:3d} {k[0]} {k[1]} 例#{sorted(ex[k])[:3]}')
    for x in sorted(worst, reverse=True)[:8]: print(f'  多{x[0]:.1f}km（{x[1]:.1f}／{x[2]:.1f}）{x[3]}→{x[4]}：' + '；'.join(x[5]))
survey('全台', P, 3000); survey('大台北', [p for p in P if 24.95 < p[0] < 25.1 and 121.38 < p[1] < 121.62], 2000)
print('== 離線搜尋（◯＝第 1 筆就對、△＝前 5 筆有、✗＝沒找到）'); S = Search(f'{out}/search.sqlite'); cnt = collections.Counter(); ts = []
for r in rows(st):
    q, la, lo, tol = r[0], float(r[1]), float(r[2]), float(r[3]); near = r[4] == '附近' if len(r) > 4 else False
    t = time.time(); res = S.find(q, *((la, lo) if near else (23.9, 120.7))); ts.append(time.time() - t)
    ok = [i for i, x in enumerate(res) if km(la, lo, x[4], x[5]) <= tol]; m = '◯' if ok and ok[0] == 0 else '△' if ok else '✗'; cnt[m] += 1
    print(m, q, '｜', '；'.join(f'{x[1]}〔{x[3]}{x[2]} {km(la, lo, x[4], x[5]):.1f}km〕' for x in res[:1 if m == '◯' else 3]))
print('搜尋', dict(cnt), f'平均 {1000*sum(ts)/max(1,len(ts)):.0f}ms 最慢 {1000*max(ts or [0]):.0f}ms')
if bad or cnt['✗'] > 2: sys.exit('檢查沒過，不上架')
