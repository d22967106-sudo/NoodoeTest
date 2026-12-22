"""檢查路線有沒有走到機車不能走的路、大橋走哪一條、離線搜尋找不找得到。用法：check.py 輸出資料夾 [routes.tsv] [search.tsv]"""
import collections, json, os, pickle, re, sys, time, valhalla
from twlib import banned
from search import Search, km
out = sys.argv[1]; here = os.path.dirname(os.path.abspath(__file__)); rt = sys.argv[2] if len(sys.argv) > 2 else f'{here}/routes.tsv'; st = sys.argv[3] if len(sys.argv) > 3 else f'{here}/search.tsv'
ways = pickle.load(open(f'{out}/ways.pkl', 'rb')); deck = set(pickle.load(open(f'{out}/deck.pkl', 'rb'))); cfg = json.load(open(f'{out}/valhalla.json')); cfg['mjolnir'].pop('tile_dir', None); act = valhalla.Actor(cfg)
OPT = {'motorcycle': {'top_speed': 80, 'use_ferry': 0.1, 'use_tracks': 0, 'use_trails': 0, 'use_living_streets': 0.1}}
SUS = re.compile('快速|高架|國道|交流道|匝道|車行地下道|環東|堤頂|麥帥|淡江大橋|外環')
rows = lambda f: [l.rstrip('\n').split('\t') for l in open(f, encoding='utf8') if l.strip() and l[0] != '#']
def run(a, b):
    t = time.time(); r = act.route({'locations': [{'lat': a[0], 'lon': a[1], 'radius': 40}, {'lat': b[0], 'lon': b[1], 'radius': 40}], 'costing': 'motorcycle', 'costing_options': OPT, 'directions_type': 'maneuvers'}); dt = time.time() - t
    leg = r['trip']['legs'][0]
    e = act.trace_attributes({'encoded_polyline': leg['shape'], 'shape_match': 'edge_walk', 'costing': 'motorcycle', 'costing_options': OPT, 'filters': {'attributes': ['edge.way_id', 'edge.names', 'edge.length', 'edge.road_class', 'edge.use'], 'action': 'include'}})['edges']
    return r['trip']['summary'], leg['maneuvers'], e, dt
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
            why = w and banned(w[0], w[1], w[3], w[4], w[5])
            if why: no[f'{why}:{n}#{e["way_id"]}'] += L
            for x in e.get('names', []):
                if SUS.search(x): sus[x] += L
            if e.get('use') == 'ferry': sus['渡輪'] += L
            if w and tag == '橋' and w[6] and L > .1 and (e['way_id'] in deck or w[4]): br.append(('主線！' if e['way_id'] in deck else '') + f'{w[1] or w[2]}[{w[0]} mc={w[4]} car={w[9]} 車道{w[8]} {w[5]} #{e["way_id"]}] {L:.2f}km')
        bad += bool(no); f = lambda c, k=4: '、'.join(f'{n} {v:.1f}' for n, v in c.most_common(k))
        ut = sum(m['type'] in (12, 13) for m in mv)
        print(f"{'✗' if no else '？' if sus else '✓'} {title} {s['length']:.1f}km {s['time']/60:.0f}分 彎{len(mv)-2} 算{dt*1000:.0f}ms" + (f' 迴轉{ut}' if ut else '') + f"｜{f(nm)}" + (f'｜✗{f(no)}' if no else '') + (f'｜？{f(sus, 6)}' if sus else ''))
        for x in br: print('     橋：', x)
print(f'路線 {tot} 條，走到禁行路或算不出來 {bad} 條')
print('== 離線搜尋（◯＝第 1 筆就對、△＝前 5 筆有、✗＝沒找到）'); S = Search(f'{out}/search.sqlite'); cnt = collections.Counter(); ts = []
for r in rows(st):
    q, la, lo, tol = r[0], float(r[1]), float(r[2]), float(r[3]); near = r[4] == '附近' if len(r) > 4 else False
    t = time.time(); res = S.find(q, *((la, lo) if near else (23.9, 120.7))); ts.append(time.time() - t)
    ok = [i for i, x in enumerate(res) if km(la, lo, x[4], x[5]) <= tol]; m = '◯' if ok and ok[0] == 0 else '△' if ok else '✗'; cnt[m] += 1
    print(m, q, '｜', '；'.join(f'{x[1]}〔{x[3]}{x[2]} {km(la, lo, x[4], x[5]):.1f}km〕' for x in res[:1 if m == '◯' else 3]))
print('搜尋', dict(cnt), f'平均 {1000*sum(ts)/max(1,len(ts)):.0f}ms 最慢 {1000*max(ts or [0]):.0f}ms')
