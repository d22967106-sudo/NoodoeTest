"""從 OpenStreetMap 台灣資料抽出離線搜尋資料庫和道路限制表，並印出機車規則統計
用法：extract.py 資料.osm.pbf 輸出資料夾"""
import collections, gzip, math, os, pickle, re, sqlite3, struct, sys, time, zlib
import numpy as np, osmium, shapely
from osmium.osm import NODE, WAY, AREA
from osmium.filter import KeyFilter, EntityFilter
from twlib import norm, norm_addr, norm_num, banned, why, cc_rule, kind_of, station, UNNAMED, FAST, BUS
pbf, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True); T0 = time.time()
def log(*a): print(f'[{time.time()-T0:5.0f}s]', *a, flush=True)
intern = sys.intern

# 1. 行政區界線、有名稱的大範圍地點
wkb = osmium.geom.WKBFactory(); city, dist, places = [], [], []
def names(t):
    n = t.get('name') or t.get('name:zh') or t.get('name:zh-Hant') or t.get('brand') or t.get('operator') or ''
    alt = [n] + [t.get(k) for k in ('name:zh', 'name:zh-Hant', 'alt_name', 'short_name', 'old_name', 'official_name', 'loc_name', 'brand', 'name:en', 'branch')]
    ks = []
    for a in alt:
        for p in (a or '').split(';'):
            p = norm(p)
            if p and p not in ks: ks.append(p)
    b = t.get('branch')
    if b and norm(b) not in norm(n):
        ks.append(norm(n) + norm(b)); n = f'{n} {b}'
    return n, '|'.join(ks)
def add_place(t, lat, lon):
    k = kind_of(t)
    if not k: return
    n, key = names(t)
    if k[0] == '車站' and t.get('name'):
        n, ks = station(t); key = '|'.join(dict.fromkeys([norm(x) for x in ks] + key.split('|')))
    if not n:
        if k[0] not in UNNAMED: return
        n, key = k[0], norm(k[0])
    places.append((n, key, k[0], k[1], lat, lon))
for o in osmium.FileProcessor(pbf).with_areas(KeyFilter('name')).with_filter(EntityFilter(AREA)).with_filter(KeyFilter('name')):
    if o.from_way(): continue
    t = o.tags; lv = t.get('admin_level') if t.get('boundary') == 'administrative' else None
    if t.get('boundary') == 'administrative' and lv not in ('4', '7', '8'): continue
    try: g = shapely.from_wkb(bytes.fromhex(wkb.create_multipolygon(o)))
    except Exception: continue
    p = shapely.point_on_surface(g)
    if lv == '4': city.append((t['name'], g))
    elif lv: 
        if t['name'][-1] in '區鄉鎮市': dist.append([t['name'], g, p.x, p.y, ''])
    else: add_place(t, p.y, p.x)
for d in dist:
    d[4] = next((c for c, g in city if shapely.contains_xy(g, d[2], d[3])), '')
seen = {}; dist = [seen.setdefault((d[4], d[0]), d) for d in dist if (d[4], d[0]) not in seen]
D = {(norm(d[4]), norm(d[0])): i for i, d in enumerate(dist)}
log('縣市', len(city), '鄉鎮市區', len(dist), '關係型地點', len(places))
def locate(xs, ys):
    xs, ys = np.asarray(xs, float), np.asarray(ys, float); res = np.full(len(xs), -1, np.int32); od = np.argsort(xs); sx, sy = xs[od], ys[od]
    for i, d in enumerate(dist):
        g = d[1]; x0, y0, x1, y1 = g.bounds; a, b = np.searchsorted(sx, [x0, x1])
        idx = np.nonzero((sy[a:b] >= y0) & (sy[a:b] <= y1))[0] + a
        if len(idx): shapely.prepare(g); hit = od[idx[shapely.contains_xy(g, sx[idx], sy[idx])]]; res[hit[res[hit] < 0]] = i
    return res

# 2. 掃描門牌、地點、道路
addr, roads, ways, geo, tagged, areas, n_addr, samples = {}, {}, {}, {}, {}, [], 0, []
AREAS = [l.split('\t') for l in open(os.path.join(os.path.dirname(os.path.abspath(__file__)), 'areas.tsv'), encoding='utf8').read().splitlines() if l and l[0] != '#']
SKIP_WAY = {'platform', 'proposed', 'construction', 'bus_stop', 'services', 'rest_area'}
LINK = ('motorway', 'motorway_link', 'trunk', 'trunk_link')
for o in osmium.FileProcessor(pbf, NODE | WAY).with_locations().with_filter(KeyFilter('name', 'addr:housenumber', 'highway', 'amenity', 'shop')):
    t = o.tags; g = t.get
    if o.is_node():
        num = g('addr:housenumber')
        if num:
            n_addr += 1
            if n_addr % 2000003 == 1: samples.append(dict(t))
            st = g('addr:street') or g('addr:place') or g('addr:hamlet')
            if st:
                k = (intern(norm(g('addr:city') or '')), intern(norm(g('addr:district') or '')), intern(norm_addr(st)))
                addr.setdefault(k, {}).setdefault(intern(norm_num(num)), (round(o.location.lat * 1e5), round(o.location.lon * 1e5)))
        if g('name') or g('amenity') or g('shop'): add_place(t, o.location.lat, o.location.lon)
        continue
    try: pts = [(n.lat, n.lon) for n in o.nodes]
    except osmium.InvalidLocationError: continue
    hw = g('highway')
    if hw and hw not in SKIP_WAY:
        nm, mr, mc, cd, mp = g('name') or '', g('motorroad') or '', g('motorcycle') or '', g('motorcycle:conditional') or '', g('moped') or g('mofa') or ''
        car = g('motorcar') or g('motor_vehicle') or g('vehicle') or g('access') or ''
        L = osmium.geom.haversine_distance(o.nodes)
        if hw in LINK or mr or mc or cd or mp or g('bridge') or g('tunnel') or any(w in nm for w in FAST + BUS) or '專用' in nm:
            ways[o.id] = (hw, nm, g('ref') or '', mr, mc, cd, g('bridge') or '', g('tunnel') or '', g('lanes') or '', car, L, mp)
        lane = ((mc in ('yes', 'designated') or mp in ('yes', 'designated')) and car == 'no') or any(x in nm for x in ('機車道', '機慢車', '機車專用', '機踏車'))
        if mc or cd or mp: tagged[o.id] = (g('oneway') == 'yes', pts)
        if lane or (g('bridge') and L > 60 and hw in ('primary', 'secondary', 'tertiary', 'trunk', 'primary_link', 'secondary_link')): geo[o.id] = (lane, g('oneway') or '', pts)
        for a in AREAS:
            m = pts[len(pts) // 2]
            if float(a[1]) <= m[0] <= float(a[3]) and float(a[2]) <= m[1] <= float(a[4]) and re.search(a[5], nm + '|' + (g('ref') or '') + ('|機' if lane else '')):
                areas.append((a[0], nm or '(無名)', hw, L, o.id, ' '.join(f'{k}={g(k)}' for k in ('ref', 'lanes', 'oneway', 'motorcycle', 'motorcycle:conditional', 'moped', 'motorroad', 'motorcar', 'motor_vehicle', 'access', 'vehicle', 'bicycle', 'service', 'bridge', 'layer') if g(k))))
        if nm and hw not in LINK and hw not in ('footway', 'steps', 'cycleway', 'path', 'corridor'):
            m = pts[len(pts) // 2]
            for p in nm.split(';'):
                roads.setdefault(norm_addr(p), []).append((L, m[0], m[1], p))
    elif g('name') or g('amenity') or g('shop'):
        s = pts[::max(1, len(pts) // 40)]; add_place(t, sum(p[0] for p in s) / len(s), sum(p[1] for p in s) / len(s))
log('門牌', f'{n_addr:,}', '街道鍵', f'{len(addr):,}', '不重複門牌', f'{sum(map(len, addr.values())):,}', '地點', f'{len(places):,}', '路名', f'{len(roads):,}')
for s in samples[:3]: print('  門牌範例', {k: v for k, v in s.items() if k.startswith('addr:')})

lost = collections.defaultdict(list)   # 圖上沒有界線的區（例如旗津、蘭嶼）：用門牌位置圍出範圍
allname = {norm(d[0]) for d in dist}
for (ct, di, _), m in addr.items():
    if ct and di and (ct, di) not in D and di not in allname: lost[ct, di] += m.values()
for (ct, di), v in lost.items():
    if len(v) > 300:
        h = shapely.MultiPoint([(b / 1e5, a / 1e5) for a, b in v]).convex_hull.buffer(.003); D[ct, di] = len(dist); dist.append([di, h, h.centroid.x, h.centroid.y, ct.replace('台', '臺', 1)])
log('補界線的區', [(k, len(v)) for k, v in lost.items() if len(v) > 300])
blank = {norm(d[0]): i for i, d in enumerate(dist) if not d[4]}; full = {}
for ct, di, _ in addr:
    if ct and (ct, di) not in D and di in blank: full[di] = ct
for di, ct in full.items(): dist[blank[di]][4] = ct.replace('台', '臺', 1); D[(ct, di)] = blank[di]
log('補上縣市的區', len(full), '還沒有縣市的區', [d[0] for d in dist if not d[4]][:8])

# 3. 寫入資料庫
db = f'{out}/search.sqlite'
if os.path.exists(db): os.remove(db)
c = sqlite3.connect(db)
c.executescript('''PRAGMA page_size=4096; PRAGMA journal_mode=OFF;
CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT);
CREATE TABLE district(id INTEGER PRIMARY KEY, city TEXT, name TEXT, lat INTEGER, lon INTEGER);
CREATE TABLE place(id INTEGER PRIMARY KEY, name TEXT, key TEXT, kind TEXT, w INTEGER, d INTEGER, lat INTEGER, lon INTEGER);
CREATE TABLE street(id INTEGER PRIMARY KEY, key TEXT, d INTEGER, lat INTEGER, lon INTEGER, n INTEGER, data BLOB);''')
E5 = lambda v: round(v * 1e5)
c.execute("INSERT INTO meta VALUES('license','© OpenStreetMap contributors, ODbL 1.0')"); c.execute("INSERT INTO meta VALUES('built',?)", (time.strftime('%Y-%m-%d'),))
c.executemany('INSERT INTO district VALUES(?,?,?,?,?)', [(i, d[4], d[0], E5(d[3]), E5(d[2])) for i, d in enumerate(dist)])
best = {}
for p in places:
    k = (p[1].split('|')[0], round(p[4], 3), round(p[5], 3))
    if k not in best or p[3] > best[k][3]: best[k] = p
pl = list(best.values()); ds = locate([p[5] for p in pl], [p[4] for p in pl])
c.executemany('INSERT INTO place(name,key,kind,w,d,lat,lon) VALUES(?,?,?,?,?,?,?)', [(p[0], p[1], p[2], p[3], int(d), E5(p[4]), E5(p[5])) for p, d in zip(pl, ds)])
natural = lambda s: ([int(x) if x.isdigit() else 0 for x in s.split('-')], s)
miss = collections.Counter(); have = set(); rows = []
for (ct, di, st), m in addr.items():
    i = D.get((ct, di), -1)
    if i < 0: miss[ct + di] += len(m)
    ns = sorted(m, key=natural); la = sorted(v[0] for v in m.values())[len(m) // 2]; lo = sorted(v[1] for v in m.values())[len(m) // 2]
    cl = lambda v: max(-32768, min(32767, v))
    raw = '\n'.join(ns).encode() + b'\0' + struct.pack(f'<{2*len(ns)}h', *[x for n in ns for x in (cl(m[n][0] - la), cl(m[n][1] - lo))])
    z = zlib.compressobj(9, zlib.DEFLATED, -15); have.add((st, i)); rows.append((st, i, la, lo, len(ns), z.compress(raw) + z.flush()))
flat = [(k, *r) for k, v in roads.items() for r in v]; ds = locate([r[3] for r in flat], [r[2] for r in flat]); extra = {}
for r, d in zip(flat, ds):
    k = (r[0], int(d))
    if k not in have and (k not in extra or r[1] > extra[k][1]): extra[k] = r
rows += [(k[0], k[1], E5(r[2]), E5(r[3]), 0, None) for k, r in extra.items()]
rows.sort(key=lambda r: r[0])
c.executemany('INSERT INTO street(key,d,lat,lon,n,data) VALUES(?,?,?,?,?,?)', rows)
c.executescript('CREATE INDEX street_key ON street(key);'); c.commit(); c.execute('VACUUM'); c.close()
pickle.dump(ways, open(f'{out}/ways.pkl', 'wb'))
size = os.path.getsize(db)
with open(db, 'rb') as f, gzip.open(f'{out}/search.sqlite.gz', 'wb', 6) as g: g.write(f.read())
log(f'搜尋資料庫 {size/1e6:.0f} MB（壓縮後 {os.path.getsize(out + "/search.sqlite.gz")/1e6:.0f} MB）：地點 {len(pl):,}、街道 {len(rows):,}（沒有門牌的路 {len(extra):,}）')
print('  對不到行政區的門牌', sum(miss.values()), miss.most_common(5)); print('  地點分類', collections.Counter(p[2] for p in pl).most_common(30))
cc = collections.Counter()
for (ct, di, st), m in addr.items(): cc[ct] += len(m)
print('  各縣市不重複門牌', cc.most_common(24))

# 4. 機車規則統計
def table(title, rows, top=40):
    g = collections.defaultdict(float)
    for k, L in rows: g[k] += L
    print(f'== {title}：{len(g)} 組、{sum(g.values())/1000:.0f} km')
    for k, L in sorted(g.items(), key=lambda x: -x[1])[:top]: print(f'  {L/1000:6.1f}km', ' | '.join(k))
W = [(w, why(w)) for w in ways.values()]
table('擋掉的原因 × 道路等級', [((r, w[0]), w[10]) for w, r in W if r], 16)
table('trunk 放行的路', [((w[0], w[2], w[1], 'mc=' + w[4], w[5]), w[10]) for w, r in W if w[0] in ('trunk', 'trunk_link') and not r], 20)
table('moped 標示', [((w[11], 'mc=' + w[4], '汽車=' + w[9], w[0], w[1] if w[11] == 'no' else ''), w[10]) for w, r in W if w[11]], 34)
table('名稱有「專用」但沒擋的路', [((w[1], w[0], '汽車=' + w[9]), w[10]) for w, r in W if '專用' in w[1] and not r and '機' not in w[1]], 24)
table('分時段禁行', [((w[0], w[1], w[5]), w[10]) for w, r in W if r == '分時段禁行'], 12)
# 旁邊就有同方向機車道（或同名慢車道）的主線：不擋死，只提高成本。快速公路不適用
XY = lambda p: [(b * 101700, a * 110574) for a, b in p]
EXP = re.compile(r'^(6[1-8]|7[2-8]|8[2-8])[甲乙]?$')
def beside(pts, lines, dist, both):
    """pts 這條路有多少比例，旁邊 dist 公尺內有同方向的 lines"""
    g = shapely.LineString(XY(pts)); n = max(3, int(g.length / 20)); hit = 0; who = collections.Counter()
    for k in range(n):
        d = g.length * (k + .5) / n; p, q = g.interpolate(d), g.interpolate(min(g.length, d + 5)); h = math.atan2(q.y - p.y, q.x - p.x)
        for i, l in lines(p, dist):
            e = l.project(p); a, b = l.interpolate(max(0, e - 3)), l.interpolate(e + 3); c = math.cos(h - math.atan2(b.y - a.y, b.x - a.x))
            if c > .8 or (c < -.8 and both(i)): hit += 1; who[i] += 1; break
    return hit / n, (who.most_common(1)[0][0] if who else None)
ln = [(i, v) for i, v in geo.items() if v[0]]; gl = [shapely.LineString(XY(v[2])) for _, v in ln] or [shapely.LineString([(0, 0), (1, 1)])]; tree = shapely.STRtree(gl); soft = {}
near = lambda p, d: ((j, gl[j]) for j in tree.query(p, 'dwithin', d))
for i, (lane, ow, pts) in geo.items():
    w = ways.get(i)
    if lane or not w or w[6] in ('', 'no') or (w[3] == 'yes' and '橋' not in w[1]) or w[0] in ('motorway', 'motorway_link') or w[4] == 'designated' or w[11] in ('yes', 'designated'): continue
    r = why(w)
    if r == '大客車等專用道' or (r and any(x in w[1] for x in FAST)) or (w[0] in ('trunk', 'trunk_link') and '橋' not in w[1]) or (EXP.match(w[2]) and '橋' not in w[1]): continue
    f, j = beside(pts, near, 18, lambda j: ln[j][1][1] != 'yes')
    if f > .6: soft[i] = '旁邊機車道 ' + (ways.get(ln[j][0], ('', ''))[1] or '(無名)')
todo = {i: tagged[i] for i, w in ways.items() if i not in soft and i in tagged and w[0] not in LINK and w[3] != 'yes' and why(w) in ('禁行機車', '限250cc以上', '分時段禁行') and not any(x in w[1] for x in FAST) and not EXP.match(w[2]) and w[2] != '63'
        and (w[6] in ('', 'no') or '陸橋' in w[1]) and w[7] in ('', 'no')}   # 橋和隧道不算：旁邊那條可能是另一座橋（例如華翠大橋旁的萬板大橋）
cell = lambda p: (int(p[0] * 200), int(p[1] * 200)); cells = {(a + x, b + y) for _, pts in todo.values() for a, b in map(cell, pts) for x in (-1, 0, 1) for y in (-1, 0, 1)}; al = []
ROAD = {'primary', 'secondary', 'tertiary', 'unclassified', 'residential', 'service', 'living_street', 'primary_link', 'secondary_link', 'tertiary_link'}
for o in osmium.FileProcessor(pbf, NODE | WAY).with_locations().with_filter(EntityFilter(WAY)).with_filter(KeyFilter('highway')):
    g = o.tags.get
    if g('highway') not in ROAD or len(o.nodes) < 2 or o.id in soft: continue
    try: pts = [(n.lat, n.lon) for n in o.nodes]
    except osmium.InvalidLocationError: continue
    if (cell(pts[0]) in cells or cell(pts[-1]) in cells or cell(pts[len(pts) // 2]) in cells) and g('access') not in ('no', 'private') and not banned(g('highway'), g('name') or '', g('motorroad') or '', g('motorcycle') or '', g('motorcycle:conditional') or '', g('moped') or ''):
        al.append((g('oneway') == 'yes', shapely.LineString(XY(pts)), g('name') or ''))
al = al or [(False, shapely.LineString([(0, 0), (1, 1)]), '')]; t2 = shapely.STRtree([l for _, l, _ in al]); near2 = lambda p, d: ((j, al[j][1]) for j in t2.query(p, 'dwithin', d))
for i, (one, pts) in todo.items():
    if len(pts) > 1:
        big, nm = why(ways[i]) == '限250cc以上', ways[i][1]   # 限 250cc 以上的路，只認同名的慢車道
        f, j = beside(pts, (lambda p, d: ((j, l) for j, l in near2(p, d) if al[j][2] == nm)) if big else near2, 35, (lambda j: not al[j][0]) if one else (lambda j: True))
        if f > .6: soft[i] = '旁邊一般道路'
log('明文禁行的路', len(todo), '附近道路', len(al))
table('主線改成提高成本（不擋死）', [((x.split(' ')[0], ways[i][0], ways[i][2], ways[i][1], why(ways[i]) or '沒標'), ways[i][10]) for i, x in soft.items()], 12)
pickle.dump({i: 'soft' if x.startswith('旁邊機車道') else 'side' for i, x in soft.items()}, open(f'{out}/deck.pkl', 'wb'))
last = None
for a in sorted(areas, key=lambda x: (x[0], x[1], -x[3])):
    if a[0] != last: print(f'== 區域 {a[0]}'); last = a[0]; seen_a = collections.Counter()
    seen_a[a[1:3] + (a[5],)] += 1
    if seen_a[a[1:3] + (a[5],)] <= 2: print(f'  {a[1]} [{a[2]}] {a[3]:.0f}m #{a[4]} {a[5]}')
log('完成')
