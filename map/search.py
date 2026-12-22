"""離線搜尋參考實作（之後照這個寫成 Swift）"""
import math, re, sqlite3, struct, zlib
from twlib import norm, norm_addr
ALIAS = {'小七': '7eleven', '711': '7eleven', '7-11': '7eleven', '7-eleven': '7eleven', '統一超商': '7eleven', '中油': '台灣中油'}
KIND = {'加油站': '加油站', '超商': '便利商店', '便利商店': '便利商店', '廁所': '廁所', '停車場': '停車場', '機車行': '機車行', '醫院': '醫院', '警察局': '警察局', '藥局': '藥局'}
def km(a, b, c, d): return math.hypot((a - c) * 110.57, (b - d) * 111.32 * math.cos(math.radians(a)))
class Search:
    def __init__(s, path):
        s.c = sqlite3.connect(path); s.d = {i: (c, n) for i, c, n in s.c.execute('SELECT id,city,name FROM district')}
        s.pre = {}
        for i, (c, n) in s.d.items():
            c, n = norm(c), norm(n)
            for p in {c + n, c[:-1] + n, n, c, c[:-1]}:
                if len(p) > 1: s.pre.setdefault(p, set()).add(i)
    def region(s, q):
        for n in range(min(len(q) - 1, 8), 1, -1):
            if q[:n] in s.pre: return q[n:], s.pre[q[:n]]
        return q, None
    def label(s, d): return ''.join(s.d.get(d, ('', '')))
    def address(s, text):
        q = re.sub(r'^\d{3,6}(?=\D)', '', norm_addr(text)); m = re.match(r'^(.*?[^\d-])(\d+(?:-\d+)*)(?:號.*)?$', q)
        st, num = (m.group(1), m.group(2)) if m else (q, None)
        st, ids = s.region(st); st = re.sub(r'^[^路街道段巷弄]{1,4}[里村](?=.)', '', st); st = re.sub(r'^\d+鄰', '', st); r = []
        for d, la, lo, n, z in s.c.execute('SELECT d,lat,lon,n,data FROM street WHERE key=?', (st,)):
            if ids is not None and d not in ids: continue
            hit, exact = (la, lo), num is None
            if num and z:
                raw = zlib.decompress(z, -15); k = raw.index(b'\0'); ns = raw[:k].decode().split('\n'); xy = struct.unpack(f'<{2*len(ns)}h', raw[k+1:])
                v = int(re.match(r'\d+', num).group()); lead = lambda x: int((re.match(r'\d+', x) or [0])[0])
                j = ns.index(num) if num in ns else min(range(len(ns)), key=lambda i: abs(lead(ns[i]) - v)); exact = ns[j] == num
                hit = (la + xy[2*j], lo + xy[2*j+1]); num2 = ns[j]
            else: num2 = ''
            r.append((100 if exact and num else 80 if num is None else 40, f'{st}{num2}{"號" if num2 else ""}' + ('' if exact else '（最近的門牌）'), '地址', s.label(d), hit[0] / 1e5, hit[1] / 1e5))
        return r
    def places(s, text, lat, lon):
        q = norm(text); q = ALIAS.get(text.strip().lower(), ALIAS.get(q, q)); r = {}
        def add(sql, arg, key, ids=None):
            for i, n, k, kd, w, d, la, lo in s.c.execute('SELECT id,name,key,kind,w,d,lat,lon FROM place WHERE ' + sql, arg):
                if ids is not None and d not in ids: continue
                la, lo = la / 1e5, lo / 1e5; far = 9 * math.log10(1 + km(lat, lon, la, lo))
                if key:
                    ks = k.split('|'); m = 100 if key in ks else max((62 - min(20, len(x) - len(key)) if x.startswith(key) else 46 - min(20, len(x) - len(key))) for x in ks if key in x)
                else: m, far = 60, 4 * far
                sc = m + .6 * w - far
                if i not in r or r[i][0] < sc: r[i] = (sc, n, kd, s.label(d), la, lo)
        qs = [q] + [q.replace('火車站', '車站'), q.replace('火車站', '')] * ('火車站' in q) + [q[:-2]] * (q.endswith('車站') and len(q) > 3)
        for x in dict.fromkeys(qs): add('key LIKE ?', (f'%{x}%',), x)
        rest, ids = s.region(q)
        if ids and rest != q: add('key LIKE ?', (f'%{rest}%',), rest, ids)
        if q in KIND: add('kind=?', (KIND[q],), None)
        return list(r.values())
    def find(s, text, lat=23.9, lon=120.7, n=5): return sorted(s.address(text) + s.places(text, lat, lon), key=lambda x: -x[0])[:n]
