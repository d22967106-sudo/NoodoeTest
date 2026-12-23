"""產生 map.json：App 用它知道圖檔日期、大小和檢查碼。用法：meta.py 輸出資料夾（只重做一部分時，先把舊的 map.json 放進資料夾）"""
import hashlib, json, os, sys, time
out = sys.argv[1]; p = f'{out}/map.json'; old = json.load(open(p)) if os.path.exists(p) else {'files': []}; files = []
for n in ('tiles.tar', 'search.sqlite', 'draw.sqlite'):
    if os.path.exists(f'{out}/{n}'):
        h = hashlib.sha256(open(f'{out}/{n}', 'rb').read()).hexdigest()
        files.append({'name': n, 'gz': n + '.gz', 'gz_size': os.path.getsize(f'{out}/{n}.gz'), 'size': os.path.getsize(f'{out}/{n}'), 'sha256': h})
    else: files += [f for f in old['files'] if f['name'] == n]
built = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 8 * 3600)) if os.path.exists(f'{out}/tiles.tar') else old['built']
json.dump({'built': built, 'files': files}, open(p, 'w'), indent=1); print(open(p).read())
