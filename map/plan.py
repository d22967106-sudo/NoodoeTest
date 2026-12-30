"""算路線＋整理轉彎。App 的 Sources/Router.swift 照這份寫，兩邊要一起改。
1. 選路「幾乎最短」（1.0.10 起）：用幾組設定各算一條，挑分數最低的。分數＝公里數，彎、巷子、迴轉、旁邊有機慢車道的主線各加一點
2. 有迴轉（包括在路口連兩個左轉繞回同一條路）時，避開迴轉點重算；多走不遠就用新的（機車在大路迴轉多半不行）
3. 30 公尺內「左轉又右轉」回到同一條路（快慢車道互換）併成直走；15 公尺內連兩個彎併成一個"""
import math
OPT = {'motorcycle': {'top_speed': 80, 'use_ferry': 0.1, 'use_tracks': 0, 'use_trails': 0, 'use_living_streets': 0.1, 'use_tolls': 0}}
CAND = [{'use_distance': .95}, {'use_distance': .95, 'alley_penalty': 120, 'maneuver_penalty': 40}, {'use_distance': .8}, {'use_distance': .9, 'maneuver_penalty': 120}]
ORDER = (1, 0, 3, 2)      # 先算哪幾組；出發前第 1、3 組各多要兩條備選，騎車中不要
EACH = .4                 # 少一個彎，值得多騎幾公里。12/30 拿 13 條公共地點的路線跟 Google 機車模式比，.4 最接近（平均差 1.0 公里，.06 時差 1.4）
MAIN = 1.5                # 旁邊有機慢車道的主線，一公里多算幾公里。12/30 拿 637 條比過：這種主線 42 → 5 公里，總長不變
MORE = (.4, 60)                                                                                    # 避開迴轉最多多走幾公里、幾秒
BEND = (9, 10, 11, 12, 13, 14, 15, 16)
SIDE = {9: 1, 10: 1, 11: 1, 18: 1, 20: 1, 23: 1, 14: -1, 15: -1, 16: -1, 19: -1, 21: -1, 24: -1}   # 右 1、左 -1
FORK = {18, 19, 20, 21, 23, 24}                                                                    # 匝道、出口、靠左靠右：在選哪一條，不能併成直走
def km(a, b, c, d): return math.hypot((a - c) * 110.57, (b - d) * 111.32 * math.cos(math.radians(a)))
def decode(s):
    r = []; i = la = lo = 0
    while i < len(s):
        v = []
        for _ in (0, 1):
            x = k = 0
            while True:
                c = ord(s[i]) - 63; i += 1; x |= (c & 31) << k; k += 5
                if c < 32: break
            v.append(~(x >> 1) if x & 1 else x >> 1)
        la += v[0]; lo += v[1]; r.append((la / 1e6, lo / 1e6))
    return r
def bearing(p, q): return math.degrees(math.atan2((q[1] - p[1]) * math.cos(math.radians(p[0])), q[0] - p[0]))
def diff(a, b): return (a - b + 540) % 360 - 180
def along(L, i, step, far=.018):
    """從第 i 點往前或往後走約 18 公尺的點"""
    s = 0
    while 0 <= i + step < len(L) and s < far: s += km(*L[i], *L[i + step]); i += step
    return L[i]
def ask(act, a, b, avoid=(), opt=None, h=None, reach=40): return asks(act, a, b, avoid, opt, h, reach, 0)[0]
def asks(act, a, b, avoid=(), opt=None, h=None, reach=40, more=2):
    """opt＝CAND 其中一組；h＝騎車中的車頭方向；reach＝終點幾公尺內的路都可以"""
    q = {'locations': [{'lat': a[0], 'lon': a[1], 'radius': 40 if h is None else 20}, {'lat': b[0], 'lon': b[1], 'radius': reach}], 'costing': 'motorcycle', 'costing_options': {'motorcycle': {**OPT['motorcycle'], **(opt or {})}}, 'directions_type': 'maneuvers', 'units': 'kilometers', 'roundabout_exits': False}
    if h is not None: q['locations'][0].update(heading=int(round(h)) % 360, heading_tolerance=60)
    if avoid: q['exclude_locations'] = [{'lat': x[0], 'lon': x[1]} for x in avoid]
    if more: q['alternates'] = more
    r = act.route(q); return [r['trip']] + [x['trip'] for x in r.get('alternates', [])]
def names(m): return set((m.get('begin_street_names') or []) + (m.get('street_names') or []))
def back(p, m, z, L):
    """m、z 兩個彎同方向、隔不到 60 公尺，又回到同一條路＝其實是迴轉"""
    return m['type'] in SIDE and z['type'] in SIDE and SIDE[m['type']] == SIDE[z['type']] and m['length'] <= .06 and bool(names(p) & names(z)) and abs(diff(bearing(L[z['begin_shape_index']], along(L, z['begin_shape_index'], 1)), bearing(along(L, m['begin_shape_index'], -1), L[m['begin_shape_index']]))) > 150
def uturns(t, L):
    """每個迴轉「橫越分隔島」那一小段的中點"""
    o = []; ms = t['legs'][0]['maneuvers']; mid = lambda j: ((L[j][0] + L[j + 1][0]) / 2, (L[j][1] + L[j + 1][1]) / 2) if j + 1 < len(L) else L[j]
    for i, m in enumerate(ms):
        k = j = m['begin_shape_index']
        if 0 < i < len(ms) - 2 and back(ms[i - 1], m, ms[i + 1], L): o.append(mid(k)); continue
        if m['type'] not in (12, 13): continue
        h = bearing(along(L, k, -1), L[k]); s = 0; hit = False
        while j + 1 < len(L) and s < .06:
            if 50 < abs(diff(bearing(L[j], L[j + 1]), h)) < 130: hit = True; break
            s += km(*L[j], *L[j + 1]); j += 1
        o.append(mid(j if hit else k))
    return o
def bends(t): return sum(m['type'] in BEND for m in t['legs'][0]['maneuvers'])
def look(act, t):
    """巷子、車道、停車場共幾公里；旁邊有機慢車道的主線（圖上借用收費標記）共幾公里、每段的中點。讀不到（約千分之三）當成沒有"""
    s = t['legs'][0]['shape']
    try: e = act.trace_attributes({'encoded_polyline': s, 'shape_match': 'edge_walk', 'costing': 'motorcycle', 'costing_options': OPT, 'filters': {'attributes': ['edge.length', 'edge.use', 'edge.toll', 'edge.begin_shape_index', 'edge.end_shape_index'], 'action': 'include'}})['edges']
    except Exception: return 0, 0, []
    m = [x for x in e if x.get('toll')]; L = decode(s) if m else []; mid = []
    for x in m:
        i, j = x['begin_shape_index'], x['end_shape_index']
        mid.append(along(L, i, 1, x['length'] / 2) if j - i > 1 else ((L[i][0] + L[j][0]) / 2, (L[i][1] + L[j][1]) / 2))
    return sum(x['length'] for x in e if x['use'] in ('alley', 'driveway', 'parking_aisle')), sum(x['length'] for x in m), mid
def rate(act, t, u):
    """一個彎算 400 公尺、巷子算一倍半、旁邊有機慢車道的主線算兩倍半、迴轉算 150 公尺"""
    a, m, _ = look(act, t)
    return t['summary']['length'] + EACH * bends(t) + .5 * a + MAIN * m + .15 * len(u)
def dodge(act, a, b, opt, h, t, L, u, more=MORE):
    """避開迴轉點重算，多走不遠就用新的；已經超過就不用再試"""
    s0, g0 = t['summary'], km(*b, *L[-1]); top = (len(u), 0, t, L, u); avoid = []
    for _ in range(4):
        avoid += u
        try: x = ask(act, a, b, avoid, opt, h)
        except Exception: break
        M = decode(x['legs'][0]['shape']); s = x['summary']
        if s['length'] > s0['length'] + more[0] or s['time'] > s0['time'] + more[1]: break
        u = uturns(x, M)
        if km(*b, *M[-1]) <= g0 + .03 and (len(u), s['time']) < top[:2]: top = (len(u), s['time'], x, M, u)
        if not u: break
    return top[2:]
def sets(a, b, h=None, via=False):
    """要算 CAND 的前幾組。出發前規劃算四組；長途、有中繼點只算兩組（平均差不到 0.1 公里）；騎車中要快：兩組，直線 12 公里以上一組"""
    d = km(*a, *b)
    return (2 if d < 12 else 1) if h is not None else 2 if via or d >= 40 else 4
def best(act, a, b, h=None, n=None):
    """算前 n 組，挑分數最低的"""
    pool = []; seen = set(); err = None
    for k, i in enumerate(ORDER[:n or sets(a, b, h)]):
        if k == 2 and not pool: break
        try: T = asks(act, a, b, (), CAND[i], h, more=2 if h is None and i in (1, 3) else 0)
        except Exception as e: err = e; continue
        for t in T:
            s = t['legs'][0]['shape']
            if s in seen: continue
            seen.add(s); L = decode(s); u = uturns(t, L); pool.append((rate(act, t, u) - .15 * len(u), k, t, L, u, i))
    if not pool: raise err
    top = None
    for low, _, t, L, u, i in sorted(pool, key=lambda x: x[:2]):      # 從最有希望的開始避開迴轉；後面的不可能更好就不用算
        if top and top[0] <= low: break
        c = low
        if u: t, L, u = dodge(act, a, b, CAND[i], h, t, L, u); c = rate(act, t, u)
        if top is None or c < top[0]: top = (c, t, L)
    if h is None:      # 出發前：還有走到那種主線，就避開那幾段再找，一樣比分數（騎車中要快，不找）
        _, m, mid = look(act, top[1])
        for i in (1, 3) if m > .05 else ():
            shut = list(mid)
            for _ in range(3):
                try: x = ask(act, a, b, shut[:50], CAND[i], h)
                except Exception: break
                M = decode(x['legs'][0]['shape']); c = rate(act, x, uturns(x, M))
                if c < top[0]: top = (c, x, M)
                n = look(act, x)[2]
                if not n or len(shut) >= 50: break
                shut += n
    return top[1:]
def near(act, a, b, avoid, wide=None):
    """避開封閉或施工：只比公里數，一定挑最短的；差 30 公尺以內才看分數。直線 12 公里以上用找得更細的引擎（Router.make 的 wide）"""
    e = wide if wide and km(*a, *b) > 12 else act; P = []
    for o in ({'use_distance': 1.0}, CAND[0], {'use_distance': .98}):
        try: t = ask(e, a, b, avoid, o)
        except Exception: continue
        P.append((t['summary']['length'], t))
    m = min(x[0] for x in P); return min((t for l, t in P if l <= m + .03), key=lambda t: rate(act, t, ()))
def kind(d):
    a = abs(d); r = d > 0
    return 8 if a < 25 else (9 if r else 16) if a < 55 else (10 if r else 15) if a <= 130 else (11 if r else 14)
def tidy(ms, L):
    ms = [dict(m, b=m['begin_shape_index'], names=names(m), all=(m.get('begin_street_names') or []) + (m.get('street_names') or []), main=bool(m.get('toll')), exit=m.get('roundabout_exit_count')) for m in ms]
    out = [ms[0]]; i = 1; last = len(ms) - 1
    while i <= last:
        m = ms[i]; z = ms[i + 1] if i + 1 < last else None
        if z and back(out[-1], m, z, L):
            ms[i + 1] = dict(z, type=12 if SIDE[m['type']] > 0 else 13, b=m['b'], begin_shape_index=m['b'], length=m['length'] + z['length'], main=m['main'] | z['main']); i += 1; continue
        if z and m['type'] in SIDE and z['type'] in SIDE and m['length'] <= .0305:
            p = out[-1]; same = bool(p['names'] & z['names']); d = diff(bearing(L[z['b']], along(L, z['b'], 1)), bearing(along(L, m['b'], -1), L[m['b']])); fork = m['type'] in FORK or z['type'] in FORK
            if same and not fork and SIDE[m['type']] != SIDE[z['type']] and abs(d) < 40:
                p['length'] += m['length'] + z['length']; p['main'] |= m['main'] | z['main']; i += 2; continue
            k = kind(d)
            if m['length'] <= .0155 and abs(d) <= 165 and not (k == 8 and fork):
                ms[i + 1] = dict(z, type=k, b=m['b'], begin_shape_index=m['b'], length=m['length'] + z['length'], main=m['main'] | z['main']); i += 1; continue
        out.append(m); i += 1
    return out
def hooks(db):
    """有號誌、禁止直接左轉的路口（fix.py 找的）：[(緯度, 經度, 進路口的方向)]"""
    return [(a / 1e5, b / 1e5, h) for a, b, h in db.execute('SELECT lat,lon,b FROM hook')]
def plan(act, a, b, hook=()):
    t, L = best(act, a, b); ms = tidy(t['legs'][0]['maneuvers'], L)
    for m in ms:   # 要兩段式左轉的彎
        p = L[m['b']]; h = bearing(along(L, m['b'], -1), p)
        m['hook'] = m['type'] in (14, 15, 16) and any(km(*p, x[0], x[1]) < .045 and (x[2] < 0 or abs(diff(h, x[2])) < 40) for x in hook)
    return t, L, ms
