"""套用自己的修正：主線旁有機車道的橋（deck.pkl）和 fixes.tsv。用法：fix.py 資料.osm.pbf 輸出資料夾 新檔.osm.pbf"""
import collections, gzip, os, pickle, shutil, sqlite3, subprocess, sys, osmium
from osmium.osm import NODE, WAY, RELATION
from plan import along, bearing, km
pbf, out, new = sys.argv[1:4]; here = os.path.dirname(os.path.abspath(__file__)); f = {}
for l in open(f'{here}/fixes.tsv', encoding='utf8'):
    if l.strip() and l[0] != '#': c = [x for x in l.rstrip('\n').split('\t') if x and x[0] != '#']; f[int(c[0])] = dict(x.split('=', 1) for x in c[1:])
deck = {i: v for i, v in pickle.load(open(f'{out}/deck.pkl', 'rb')).items() if i not in f}; pickle.dump(list(deck) + [i for i, t in f.items() if t.get('tw_deck')], open(f'{out}/deck.pkl', 'wb'))
for i, v in deck.items(): f[i] = {'tw_deck': v}
osc = f'{out}/fix.osc'; w = osmium.SimpleWriter(osc, overwrite=True); n = 0
if f:
    for o in osmium.FileProcessor(pbf, osmium.osm.WAY).with_filter(osmium.filter.IdFilter(f)):
        t = dict(o.tags); t.update(f[o.id]); w.add_way(o.replace(tags={k: v for k, v in t.items() if v}, version=(o.version or 1) + 1)); n += 1
# 有號誌的「禁止左轉」路口：機車多半是兩段式左轉，路線要能左轉（不然會叫人右轉再迴轉）。拿掉限制，位置存給 App 提醒
rel, use, sig, geo = {}, set(), collections.defaultdict(list), {}
for o in osmium.FileProcessor(pbf, RELATION).with_filter(osmium.filter.KeyFilter('restriction')):
    if o.tags.get('type') != 'restriction' or o.tags['restriction'] != 'no_left_turn': continue
    fr = [m.ref for m in o.members if m.role == 'from' and m.type == 'w']; via = [(m.type, m.ref) for m in o.members if m.role == 'via']
    if fr and via: rel[o.id] = (fr[0], via); use |= {fr[0]} | {r for k, r in via if k == 'w'}
cell = lambda a, b: (int(a * 400), int(b * 400))
for o in osmium.FileProcessor(pbf, NODE | WAY).with_locations().with_filter(osmium.filter.KeyFilter('highway')):
    if o.is_node():
        if o.tags['highway'] == 'traffic_signals': sig[cell(o.location.lat, o.location.lon)].append((o.location.lat, o.location.lon))
    elif o.id in use:
        try: geo[o.id] = ([x.ref for x in o.nodes], [(x.lat, x.lon) for x in o.nodes], o.tags.get('name') or '')
        except osmium.InvalidLocationError: pass
hook, keep = {}, collections.Counter()
for i, (fr, via) in rel.items():
    if fr not in geo: keep['來源路不在圖上'] += 1; continue
    ids, pts, nm = geo[fr]; k = via[0]; v = k[1] if k[0] == 'n' else next((x for x in geo.get(k[1], ((),))[0] if x in (ids[0], ids[-1])), None)
    if v not in ids: keep['找不到路口'] += 1; continue
    j = ids.index(v); p = pts[j]; c = cell(*p)
    if not any(km(*p, *s) < .045 for x in (-1, 0, 1) for y in (-1, 0, 1) for s in sig.get((c[0] + x, c[1] + y), ())): keep['沒有號誌，維持禁止左轉'] += 1; continue
    L = pts[:j + 1] if j else pts[::-1]; h = round(bearing(along(L, len(L) - 1, -1), p)) % 360 if j in (0, len(ids) - 1) else -1
    hook[i] = (round(p[0] * 1e5), round(p[1] * 1e5), h, nm)
if hook:
    for o in osmium.FileProcessor(pbf, RELATION).with_filter(osmium.filter.IdFilter(hook)):
        w.add_relation(o.replace(tags={**dict(o.tags), 'type': 'tw_hook'}, version=(o.version or 1) + 1))
w.close(); print('修正道路', n, '段，其中提高成本的主線', len(deck)); print('禁止左轉', len(rel), '處，有號誌改成兩段式左轉', len(hook), '處；', dict(keep), '最多的路', collections.Counter(x[3] for x in hook.values()).most_common(12))
db = f'{out}/search.sqlite'; c = sqlite3.connect(db); c.executescript('DROP TABLE IF EXISTS hook; CREATE TABLE hook(lat INTEGER, lon INTEGER, b INTEGER);')
c.executemany('INSERT INTO hook VALUES(?,?,?)', sorted({x[:3] for x in hook.values()})); c.commit(); c.close()
with open(db, 'rb') as a, gzip.open(db + '.gz', 'wb', 6) as g: shutil.copyfileobj(a, g)
if os.path.exists(new): os.remove(new)
if shutil.which('osmium'): subprocess.run(['osmium', 'apply-changes', pbf, osc, '-o', new], check=True)
else: r = osmium.MergeInputReader(); r.add_file(pbf); r.add_file(osc); x = osmium.SimpleWriter(new); r.apply(x); x.close()
