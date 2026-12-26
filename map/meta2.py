"""產生 map2.json（1.0.7 起的 App 用）：路線、搜尋沿用 map.json 記的，道路換成 draw2.sqlite。用法：meta2.py 資料夾（裡面有 map.json、draw2.sqlite、draw2.sqlite.gz）"""
import hashlib, json, os, sys
out = sys.argv[1]; m = json.load(open(f'{out}/map.json')); n = 'draw2.sqlite'
f = {'name': n, 'gz': n + '.gz', 'gz_size': os.path.getsize(f'{out}/{n}.gz'), 'size': os.path.getsize(f'{out}/{n}'), 'sha256': hashlib.sha256(open(f'{out}/{n}', 'rb').read()).hexdigest()}
m['files'] = [x for x in m['files'] if x['name'] in ('tiles.tar', 'search.sqlite')] + [f]
assert len(m['files']) == 3, m
json.dump(m, open(f'{out}/map2.json', 'w'), indent=1); print(open(f'{out}/map2.json').read())
