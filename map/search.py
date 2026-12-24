"""離線搜尋參考實作（之後照這個寫成 Swift）"""
import math, re, sqlite3, struct, zlib
from twlib import norm, norm_addr
ALIAS = {'小七': '7eleven', '711': '7eleven', '7-11': '7eleven', '7-eleven': '7eleven', '統一超商': '7eleven', '中油': '台灣中油'}
KIND = {'加油站': '加油站', '超商': '便利商店', '便利商店': '便利商店', '廁所': '廁所', '停車場': '停車場', '機車行': '機車行', '醫院': '醫院', '警察局': '警察局', '藥局': '藥局'}
LAND = {'地名', '自然景點', '景點', '湖潭', '古蹟', '車站', '學校', '市場夜市'}
COMMON = set('溫泉 夜市 市場 公園 老街 步道 瀑布 沙灘 燈塔 圖書館 國小 國中 民宿 露營區 觀景台'.split())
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
        q = norm(text); q = norm(ALIAS.get(text.strip().lower(), ALIAS.get(q, q)))
        far = lambda la, lo: km(lat, lon, la / 1e5, lo / 1e5); out = lambda sc, n, kd, d, la, lo: (sc, n, kd, s.label(d), la / 1e5, lo / 1e5)
        if q in KIND:  # 分類：只看遠近
            return [out(200 - far(la, lo), n, kd, d, la, lo) for n, kd, d, la, lo in s.c.execute('SELECT name,kind,d,lat,lon FROM place WHERE kind=?', (KIND[q],))]
        def match(k, x):
            b = 0
            for j, a in enumerate(k.split('|')):
                if x in a: b = max(b, (100 if a == x else (64 if a.startswith(x) else 62 if a.endswith(x) else 46) - min(20, len(a) - len(x))) - (12 if j else 0) * (a != x))
            return b
        c = {}
        def add(x, ids=None):
            for i, n, k, kd, w, d, la, lo in s.c.execute('SELECT id,name,key,kind,w,d,lat,lon FROM place WHERE key LIKE ?', (f'%{x}%',)):
                if ids is None or d in ids:
                    m = match(k, x)
                    if i not in c or m > c[i][0]: c[i] = (m, n, kd, w, d, la, lo)
        add(q); same = [v for v in c.values() if v[0] == 100]; spot = any(v[2] in LAND for v in same)  # 名字完全一樣的；spot＝是地標
        chain = not spot and sum(v[0] >= 50 and v[2] in ('便利商店', '加油站', '超市', '商店', '餐廳', '咖啡飲料', '銀行', '郵局', '藥局') for v in c.values()) > 15  # 連鎖店：近的優先
        near = q in COMMON or (not chain and not spot and not any(v[3] >= 45 for v in same) and sum(v[0] >= 40 for v in c.values()) > 25)  # 一般名詞也是近的優先
        rest, ids = s.region(q)
        if ids and rest != q: add(rest, ids)
        return [out(150 - far(la, lo) if (chain and m >= 50) or (near and m >= 40) else m + .6 * w - 9 * math.log10(1 + far(la, lo)), n, kd, d, la, lo) for m, n, kd, w, d, la, lo in c.values()]
    def find(s, text, lat=23.9, lon=120.7, n=5): return sorted(s.address(text) + s.places(text, lat, lon), key=lambda x: -x[0])[:n]
