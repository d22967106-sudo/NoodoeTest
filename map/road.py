"""把畫圖用的道路換成帶屬性的版本，轉彎圖才畫得細：從路網圖檔拿每一段路的完整路形、等級、橋、車道數、機車能不能走
用法：road.py 圖檔.osm.pbf 輸出資料夾（裡面要有 tiles.tar 和 draw.sqlite）→ draw2.sqlite。沒有 pbf 時寫 -，就沒有路名
road(id, data)：id＝列*100000＋行（0.01 度一格，看這段路的中點在哪格）；data＝raw deflate 的
[u8 等級 0–5｜白路<<3｜機車<<4｜橋<<5｜轉彎專用道<<6｜單線<<7][u16 路名代號，0＝沒有][varint 點數][i16 x, i16 y][其餘每點和前一點的差 zigzag varint x, y]，座標從格子西南角算，一格 8192 單位
cell 的 z0 只留水域、陸地、綠地；其他層不變"""
import collections, math, os, sqlite3, struct, sys, time, zlib
import mapbox_vector_tile as mvt
from valhalla import Actor, get_config
from valhalla.baldr import GraphId
from valhalla.baldr.utils import GraphUtils, get_tile_ids_from_bbox
pbf, out = sys.argv[1:3]; T = time.time(); BOX = tuple(map(float, sys.argv[3].split(','))) if len(sys.argv) > 3 and ',' in sys.argv[3] else (118.1, 21.8, 122.2, 26.5)
cfg = get_config(tile_extract=f'{out}/tiles.tar', tile_dir='', verbose=False); act = Actor(cfg); gu = GraphUtils(cfg)
CLS = {0: 0, 1: 0, 2: 1, 3: 2, 4: 3, 5: 4, 6: 4, 7: 5}; AUTO, BUS, MC = 1, 64, 1024
SKIP = {4, 6, 7, 8, 20, 21, 24, 25, 26, 27, 28, 29, 32, 33, 34, 35, 41, 42, 43}      # 私人車道、停車場通道、步道…；產業道路要畫，山上轉彎才看得到岔路
WANT = ['use', 'road_class', 'access_forward', 'access_backward', 'bridge', 'tunnel', 'way_id', 'lanecount_forward', 'lanecount_backward']
def z14(lon, lat): n = 2 ** 14; return int((lon + 180) / 360 * n), int((1 - math.asinh(math.tan(math.radians(lat))) / math.pi) / 2 * n)
tiles = set()
for t in get_tile_ids_from_bbox(*BOX, [2]):
    try: h = gu.get_graph_tile_header(t)
    except Exception: continue
    if not h.directededgecount: continue
    lo, la = h.base_ll; x0, y1 = z14(max(lo, BOX[0]), max(la, BOX[1])); x1, y0 = z14(min(lo + .25, BOX[2]), min(la + .25, BOX[3])); tiles |= {(x, y) for x in range(x0, x1 + 1) for y in range(y0, y1 + 1)}
print('小格', len(tiles)); E, more, seen = [], [], set()
for k, (x, y) in enumerate(sorted(tiles)):
    try: b = act.tile({'tile': {'z': 14, 'x': x, 'y': y}, 'filters': {'action': 'include', 'attributes': ['edge.' + w for w in WANT]}})
    except Exception as e:
        if k < 3: print('讀不到', x, y, str(e)[:120])
        continue
    if not b: continue
    for f in mvt.decode(b).get('edges', {}).get('features', []):
        i = f.get('id'); p = f['properties']
        if i in seen: continue
        seen.add(i); a = p.get('access:fwd', 0) | p.get('access:bwd', 0)
        if not a & (AUTO | BUS | MC) or p['road_class'] not in CLS: continue
        E_ = more if p['use'] in SKIP or p['tunnel'] else E
        E_.append([i, p['osm_id'], CLS[p['road_class']], p['use'], bool(a & MC), p['bridge'], max(p.get('lanecount:fwd', 0) if p.get('access:fwd', 0) & (AUTO | MC) else 0, p.get('lanecount:bwd', 0) if p.get('access:bwd', 0) & (AUTO | MC) else 0)])
    if k % 1000 == 0: print(k, len(E), round(time.time() - T), '秒', flush=True)
print('路段', len(E), '備用', len(more), round(time.time() - T), '秒')
key = lambda q: (round(q[0] * 819200), round(q[1] * 819200))      # 一格 0.01 度＝8192，全台同一套整數座標
def shape(e):
    p = [key(q) for q in gu.get_edge_shape(GraphId(e[0]))]; return [q for i, q in enumerate(p) if i == 0 or q != p[i - 1]]
met = lambda p: sum(math.hypot((b[0] - a[0]) * .1236, (b[1] - a[1]) * .13497) for a, b in zip(p, p[1:]))      # 大約幾公尺
S = [(e, shape(e)) for e in E]; S = [(e, p) for e, p in S if len(p) > 1]; deg = collections.Counter(q for _, p in S for q in (p[0], p[-1]))
n = 0
for e in more:      # 只差一小段停車場通道、騎樓下的路就斷掉的，補上那一段
    if e[2] < 4: continue
    p = shape(e)
    if len(p) > 1 and min(deg[p[0]], deg[p[-1]]) == 1 and met(p) < 75: e[2] = 5; S.append((e, p)); n += 1
print('補上的小段', n, round(time.time() - T), '秒')
up = {}      # 機車不能走的橋，連在一起超過 60 公尺才算高架
def root(q):
    while up.setdefault(q, q) != q: up[q] = up[up[q]]; q = up[q]
    return q
B = [(e, p) for e, p in S if e[5] and not e[4]]
for e, p in B: up[root(p[0])] = root(p[-1])
L = collections.Counter()
for e, p in B: L[root(p[0])] += met(p)
name = {}
if pbf != '-':
    import osmium
    need = {e[1] for e, _ in S}
    for o in osmium.FileProcessor(pbf, osmium.osm.WAY).with_filter(osmium.filter.KeyFilter('highway')):
        if o.id in need:
            s = o.tags.get('name') or o.tags.get('ref') or ''
            if s: name[o.id] = zlib.crc32(s.encode()) % 65535 + 1
    print('有路名的', len(name), '／', len(need), round(time.time() - T), '秒')
cell = collections.defaultdict(list); n = collections.Counter()
def vi(v):
    v = v << 1 if v >= 0 else (-v << 1) - 1; o = b''
    while v > 127: o += bytes([v & 127 | 128]); v >>= 7
    return o + bytes([v])
def put(e, p):
    m = p[len(p) // 2] if len(p) > 2 else ((p[0][0] + p[1][0]) // 2, (p[0][1] + p[1][1]) // 2); X, Y = m[0] // 8192, m[1] // 8192; c, use, mc, br = e[2], e[3], e[4], e[5]
    ride = mc or not (c == 0 or use in (1, 2) or e[7])
    a = c | ride << 3 | mc << 4 | br << 5 | (use == 2) << 6 | (e[6] < 2) << 7; q = [(x - X * 8192, y - Y * 8192) for x, y in p]
    if any(abs(v) > 32000 for z in q for v in z): n['太長'] += 1; return
    o = struct.pack('<BH', a, name.get(e[1], 0)); k = len(q); o += (bytes([k]) if k < 128 else bytes([k & 127 | 128, k >> 7])) + struct.pack('<hh', *q[0])
    for u, v in zip(q, q[1:]): o += vi(v[0] - u[0]) + vi(v[1] - u[1])
    cell[Y * 100000 + X].append((c, q[0], o)); n['段'] += 1; n['點'] += k; n['白路' if ride else '細線'] += 1
for e, p in S:
    e.append(e[5] and not e[4] and L[root(p[0])] > 60)      # 高架
    q, d = [p[0]], 0
    for a, b in zip(p, p[1:]):      # 太長的切開，在原來的點上切，畫的時候接得回去；一直線太長的補點
        m = met((a, b)); k = max(1, math.ceil(m / 260))
        for j in range(1, k + 1):
            z = b if j == k else (round(a[0] + (b[0] - a[0]) * j / k), round(a[1] + (b[1] - a[1]) * j / k))
            if d + m / k > 300 and len(q) > 1: put(e, q); q, d = [q[-1]], 0
            q.append(z); d += m / k
    put(e, q)
src, dst = f'{out}/draw.sqlite', f'{out}/draw2.sqlite'
if os.path.exists(dst): os.remove(dst)
db = sqlite3.connect(dst); db.executescript('CREATE TABLE cell(id INTEGER PRIMARY KEY, data BLOB); CREATE TABLE road(id INTEGER PRIMARY KEY, data BLOB); CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT);')
def pack(b): w = zlib.compressobj(9, zlib.DEFLATED, -15); return w.compress(b) + w.flush()
size = collections.Counter()
for i, d in sqlite3.connect(src).execute('SELECT id, data FROM cell ORDER BY id'):
    if i < 10 ** 10:      # z0：道路拿掉
        r = zlib.decompress(d, -15); o = b''; j = 0
        while j + 3 <= len(r):
            k = 3 + 4 * (r[j + 1] | r[j + 2] << 8)
            if r[j] > 5: o += r[j:j + k]
            j += k
        if not o: continue
        d = pack(o)
    db.execute('INSERT INTO cell VALUES(?,?)', (i, d)); size['其他'] += len(d)
for i in sorted(cell): d = pack(b''.join(o for *_, o in sorted(cell[i], key=lambda v: v[:2]))); db.execute('INSERT INTO road VALUES(?,?)', (i, d)); size['道路'] += len(d)
db.execute("INSERT INTO meta VALUES('draw','2')"); db.commit(); db.execute('VACUUM'); db.close(); print(dict(n), '格', len(cell), '大小 MB', {k: round(v / 1e6, 2) for k, v in size.items()}, round(time.time() - T), '秒')
if '--全台' in sys.argv and not (len(cell) > 15000 and n['段'] > 700000 and len(name) > 100000): sys.exit('道路不完整，不上架')
