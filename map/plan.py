"""算路線＋整理轉彎。App 的 Sources/Router.swift 照這份寫，兩邊要一起改。
1. 有迴轉（包括在路口連兩個左轉繞回同一條路）時，避開迴轉點重算；多走不遠就用新的（機車在大路迴轉多半不行）
2. 30 公尺內「左轉又右轉」回到同一條路（快慢車道互換）併成直走；15 公尺內連兩個彎併成一個"""
import math
OPT = {'motorcycle': {'top_speed': 80, 'use_ferry': 0.1, 'use_tracks': 0, 'use_trails': 0, 'use_living_streets': 0.1, 'use_tolls': 0}}
FIND = {'motorcycle': {**OPT['motorcycle'], 'disable_hierarchy_pruning': True}}      # 直線 60 公里內每條小路都找（上限在 valhalla.json）。只能給 route：給 trace_attributes 引擎會當掉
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
def ask(act, a, b, avoid=()):
    q = {'locations': [{'lat': a[0], 'lon': a[1], 'radius': 40}, {'lat': b[0], 'lon': b[1], 'radius': 40}], 'costing': 'motorcycle', 'costing_options': FIND, 'directions_type': 'maneuvers', 'roundabout_exits': False}
    if avoid: q['exclude_locations'] = [{'lat': x[0], 'lon': x[1]} for x in avoid]
    return act.route(q)['trip']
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
def best(act, a, b):
    t = ask(act, a, b); L = decode(t['legs'][0]['shape']); u = uturns(t, L)
    if not u: return t, L
    s0, g0 = t['summary'], km(*b, *L[-1]); top = (len(u), 0, t, L); avoid = []
    for _ in range(4):
        avoid += u
        try: x = ask(act, a, b, avoid)
        except Exception: break
        M = decode(x['legs'][0]['shape']); u = uturns(x, M); s = x['summary']
        ok = s['length'] <= s0['length'] + 1.5 and s['time'] <= s0['time'] + 180 and km(*b, *M[-1]) <= g0 + .03
        if ok and (len(u), s['time']) < top[:2]: top = (len(u), s['time'], x, M)
        if not u: break
    return top[2], top[3]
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
