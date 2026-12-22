"""套用自己的修正：主線旁有機車道的橋（deck.pkl）和 fixes.tsv。用法：fix.py 資料.osm.pbf 輸出資料夾 新檔.osm.pbf"""
import os, pickle, shutil, subprocess, sys, osmium
pbf, out, new = sys.argv[1:4]; here = os.path.dirname(os.path.abspath(__file__)); f = {}
for l in open(f'{here}/fixes.tsv', encoding='utf8'):
    if l.strip() and l[0] != '#': c = [x for x in l.rstrip('\n').split('\t') if x and x[0] != '#']; f[int(c[0])] = dict(x.split('=', 1) for x in c[1:])
deck = {i: v for i, v in pickle.load(open(f'{out}/deck.pkl', 'rb')).items() if i not in f}; pickle.dump(list(deck) + [i for i, t in f.items() if t.get('tw_deck')], open(f'{out}/deck.pkl', 'wb'))
for i, v in deck.items(): f[i] = {'tw_deck': v}
osc = f'{out}/fix.osc'; w = osmium.SimpleWriter(osc, overwrite=True); n = 0
if f:
    for o in osmium.FileProcessor(pbf, osmium.osm.WAY).with_filter(osmium.filter.IdFilter(f)):
        t = dict(o.tags); t.update(f[o.id]); w.add_way(o.replace(tags={k: v for k, v in t.items() if v}, version=(o.version or 1) + 1)); n += 1
w.close(); print('修正道路', n, '段，其中提高成本的主線', len(deck))
if os.path.exists(new): os.remove(new)
if shutil.which('osmium'): subprocess.run(['osmium', 'apply-changes', pbf, osc, '-o', new], check=True)
else: r = osmium.MergeInputReader(); r.add_file(pbf); r.add_file(osc); x = osmium.SimpleWriter(new); r.apply(x); x.close()
