"""從 OpenStreetMap 台灣資料抽出離線搜尋資料庫和道路限制表，並印出機車規則統計
用法：extract.py 資料.osm.pbf 輸出資料夾"""
import collections, gzip, os, pickle, sqlite3, struct, sys, time, zlib
import numpy as np, osmium, shapely
from osmium.osm import NODE, WAY, AREA
from osmium.filter import KeyFilter, EntityFilter
from twlib import norm, norm_addr, norm_num, banned, cc_rule, kind_of, UNNAMED, FAST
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
        if len(idx): shapely.prepare(g); res[od[idx[shapely.contains_xy(g, sx[idx], sy[idx])]]] = i
    return res

# 2. 掃描門牌、地點、道路
addr, roads, ways, n_addr, samples = {}, {}, {}, 0, []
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
        nm, mr, mc, cd = g('name') or '', g('motorroad') or '', g('motorcycle') or '', g('motorcycle:conditional') or ''
        L = osmium.geom.haversine_distance(o.nodes)
        if hw in LINK or mr or mc or cd or g('bridge') or g('tunnel') or any(w in nm for w in FAST):
            ways[o.id] = (hw, nm, g('ref') or '', mr, mc, cd, g('bridge') or '', g('tunnel') or '', g('lanes') or '', g('motorcar') or g('motor_vehicle') or '', L)
        if nm and hw not in LINK and hw not in ('footway', 'steps', 'cycleway', 'path', 'corridor'):
            m = pts[len(pts) // 2]
            for p in nm.split(';'):
                roads.setdefault(norm_addr(p), []).append((L, m[0], m[1], p))
    elif g('name') or g('amenity') or g('shop'):
        s = pts[::max(1, len(pts) // 40)]; add_place(t, sum(p[0] for p in s) / len(s), sum(p[1] for p in s) / len(s))
log('門牌', f'{n_addr:,}', '街道鍵', f'{len(addr):,}', '不重複門牌', f'{sum(map(len, addr.values())):,}', '地點', f'{len(places):,}', '路名', f'{len(roads):,}')
for s in samples[:3]: print('  門牌範例', {k: v for k, v in s.items() if k.startswith('addr:')})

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
W = [(w, banned(w[0], w[1], w[3], w[4], w[5])) for w in ways.values()]
table('擋掉的原因 × 道路等級', [((r, w[0]), w[10]) for w, r in W if r], 30)
table('快速公路（motorroad）卻標機車可走：規則會擋', [((w[0], w[2], w[1], w[4], w[5]), w[10]) for w, r in W if w[3] == 'yes' and w[4] in ('yes', 'designated', 'permissive')], 25)
table('trunk 沒有擋掉的路', [((w[2], w[1], 'mc=' + w[4], w[5]), w[10]) for w, r in W if w[0] == 'trunk' and not r], 45)
table('一般道路因 250cc 條件被擋', [((w[0], w[2], w[1], w[5]), w[10]) for w, r in W if r == '限250cc以上' and w[0] not in LINK], 25)
table('只靠名稱擋掉', [((w[0], w[2], w[1]), w[10]) for w, r in W if r == '名稱是快速道路'], 25)
table('排氣量條件：明確可以走', [((w[0], w[2], w[1], w[4], w[5]), w[10]) for w, r in W if cc_rule(w[5]) == 'yes'], 10)
log('完成')
