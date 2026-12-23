"""畫路線圖用的道路、水域、綠地、海岸線，切成小格存進 draw.sqlite（App 的 Sources/Painter.swift 會讀）
用法：draw.py 圖檔.osm.pbf 輸出資料夾
cell(id, data)：id＝z*10^10＋列*100000＋行；data＝raw deflate 的 [類別 u8｜點數 u16｜(x i16, y i16)…]，座標從格子西南角算，一格 8192 單位
z0＝每格 0.01 度、全部道路；z1＝0.1 度、主要道路；z2＝1 度、最大的路；z3＝0.1 度的陸地；z4＝1 度的陸地（簡化）。z3、z4 沒有的格子＝海
類別：0 國道快速道路 1 省道 2 縣道 3 區內幹道 4 一般道路 5 巷道 6 河道（線）7 陸地 8 水域 9 綠地（7–9 是多邊形外框）"""
import collections, math, os, sqlite3, struct, sys, time, zlib, osmium, shapely
from osmium.osm import NODE, WAY, AREA
pbf, out = sys.argv[1:3]; T = time.time(); os.makedirs(out, exist_ok=True)
SIZE = {0: .01, 1: .1, 2: 1.0, 3: .1, 4: 1.0}; TOL = {0: .000012, 1: .0003, 2: .002, 3: .00005, 4: .002}
CLS = {'motorway': 0, 'trunk': 0, 'primary': 1, 'secondary': 2, 'tertiary': 3, 'unclassified': 4, 'residential': 4, 'living_street': 4, 'road': 4, 'service': 5}
cells = {z: collections.defaultdict(list) for z in SIZE}; n = collections.Counter()
def put(z, c, xy, X, Y):
    s = SIZE[z]; v = []
    for a, b in xy:
        p = (max(-32000, min(32000, round((a / s - X) * 8192))), max(-32000, min(32000, round((b / s - Y) * 8192))))
        if not v or v[-1] != p: v.append(p)
    for i in range(0, max(1, len(v) - 1), 60000):
        w = v[i:i + 60001]
        if len(w) >= (3 if c > 6 else 2): cells[z][Y * 100000 + X].append((c, w)); n[z, c] += len(w)
def add(z, c, g):
    """照格子切開；多留一點邊，接起來才不會有縫"""
    s = SIZE[z]; g = g.simplify(TOL[z], preserve_topology=False)
    if g.is_empty: return
    if g.geom_type == 'MultiPolygon':
        for q in g.geoms: add(z, c, q)
        return
    x0, y0, x1, y1 = g.bounds; m = s * .02; A, B, C, D = (math.floor(v / s) for v in (x0, x1, y0, y1))
    def cut(g, A, B, C, D):
        """先對半切再細切，大片多邊形才不會慢"""
        if g.is_empty: return
        if A == B and C == D:
            for q in getattr(g, 'geoms', [g]):
                if c > 6 and q.geom_type == 'Polygon': put(z, c, q.exterior.coords, A, C)
                elif c < 7 and q.geom_type == 'LineString': put(z, c, q.coords, A, C)
            return
        if B - A >= D - C: M = (A + B) // 2; parts = ((A, M, C, D), (M + 1, B, C, D))
        else: M = (C + D) // 2; parts = ((A, B, C, M), (A, B, M + 1, D))
        for p in parts: cut(shapely.clip_by_rect(g, p[0] * s - m, p[2] * s - m, (p[1] + 1) * s + m, (p[3] + 1) * s + m), *p)
    cut(g, A, B, C, D)
coast = []; road = collections.defaultdict(list)
for o in osmium.FileProcessor(pbf, NODE | WAY).with_locations().with_filter(osmium.filter.EntityFilter(WAY)).with_filter(osmium.filter.KeyFilter('highway', 'natural', 'waterway')):
    t = o.tags; h = t.get('highway', ''); lk = h.endswith('_link'); c = CLS.get(h[:-5] if lk else h); sea = t.get('natural') == 'coastline'
    if c is None and t.get('waterway') in ('river', 'canal'): c = 6
    if c is None and not sea or t.get('tunnel') in ('yes', 'building_passage', 'culvert') or t.get('area') == 'yes' or (c == 5 and t.get('service') in ('parking_aisle', 'driveway', 'drive-through', 'emergency_access')): continue
    try: p = [(x.lon, x.lat) for x in o.nodes]
    except osmium.InvalidLocationError: n['缺點的線'] += 1; continue
    if len(p) < 2: continue
    g = shapely.LineString(p)
    if sea: coast.append(g); continue
    road[c, lk].append(g)
for (c, lk), l in road.items():   # 圖上一條路常切成很多小段，同一類的先接起來，畫起來才快
    n['道路段數'] += len(l); m = shapely.get_parts(shapely.line_merge(shapely.multilinestrings(l))); n['接起來後'] += len(m)
    for g in m:
        add(0, c, g)
        if c < 3 and not lk: add(1, c, g)
        if c < 2 and not lk: add(2, c, g)
print('道路', round(time.time() - T), '秒', {k: n[k] for k in ('道路段數', '接起來後')}); land = sorted(shapely.get_parts(shapely.polygonize(coast)), key=lambda g: -g.area) if coast else []
print('陸地', len(land), '塊（平方公里）', [(round(g.area * 11300), round(g.centroid.x, 2), round(g.centroid.y, 2)) for g in land[:12]], '海岸線', len(coast), '段')
for g in land:
    k = g.area * 11300
    if k > .002: add(3, 7, g)
    if k > 2: add(4, 7, g)
print('陸地切好', round(time.time() - T), '秒'); wkb = osmium.geom.WKBFactory()
def green(t): return t.get('leisure') in ('park', 'garden', 'golf_course', 'nature_reserve') or t.get('landuse') in ('forest', 'grass', 'recreation_ground', 'village_green') or t.get('natural') in ('wood', 'grassland')
def water(t): return t.get('natural') == 'water' or t.get('waterway') in ('riverbank', 'dock') or t.get('landuse') in ('reservoir', 'basin')
for o in osmium.FileProcessor(pbf).with_areas(osmium.filter.KeyFilter('natural', 'waterway', 'leisure', 'landuse')).with_filter(osmium.filter.EntityFilter(AREA)):
    c = 8 if water(o.tags) else 9 if green(o.tags) else None
    if c is None: continue
    try: g = shapely.from_wkb(wkb.create_multipolygon(o))
    except Exception: n['壞掉的區塊'] += 1; continue
    for q in g.geoms:
        k = q.area * 11300
        if k < .0006: continue
        add(0, c, shapely.Polygon(q.exterior))
        if k > .12: add(1, c, shapely.Polygon(q.exterior))
        if k > 6: add(2, c, shapely.Polygon(q.exterior))
        if c == 8:   # 水域裡的島
            for r in q.interiors:
                r = shapely.Polygon(r)
                if r.area * 11300 > .01: add(0, 7, r)
                if r.area * 11300 > .3: add(1, 7, r)
print('水域、綠地', round(time.time() - T), '秒')
if os.path.exists(f'{out}/draw.sqlite'): os.remove(f'{out}/draw.sqlite')
db = sqlite3.connect(f'{out}/draw.sqlite'); db.executescript('CREATE TABLE cell(id INTEGER PRIMARY KEY, data BLOB); CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT);'); size = collections.Counter(); top = []
RANK = {9: 0, 8: 1, 7: 2, 6: 3, 0: 4, 5: 5, 4: 6, 3: 7, 2: 8, 1: 9}   # 先畫的在前面；國道、快速道路機車不能走，壓在最下面
for z, d in cells.items():
    for k in sorted(d):
        b = b''.join(struct.pack('<BH', c, len(v)) + b''.join(struct.pack('<hh', *p) for p in v) for c, v in sorted(d[k], key=lambda f: RANK[f[0]]))
        w = zlib.compressobj(9, zlib.DEFLATED, -15); r = w.compress(b) + w.flush(); size[z] += len(r); top.append((len(b), z, k)); db.execute('INSERT INTO cell VALUES(?,?)', (z * 10 ** 10 + k, r))
db.execute("INSERT INTO meta VALUES('draw','1')"); db.commit(); db.execute('VACUUM'); db.close()
print('格數', {z: len(d) for z, d in cells.items()}, '大小 MB', {z: round(v / 1e6, 1) for z, v in size.items()}, '最大的格子（解開後 bytes）', sorted(top, reverse=True)[:4]); print('點數', {str(k): v for k, v in n.items()}, round(time.time() - T), '秒')
if '--全台' in sys.argv and not (land and land[0].area * 11300 > 30000 and len(cells[0]) > 15000): sys.exit('台灣本島或道路不完整，不上架')
