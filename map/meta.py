"""產生 map.json：App 用它知道圖檔日期、大小和檢查碼。用法：meta.py 輸出資料夾"""
import hashlib, json, os, sys, time
out = sys.argv[1]; files = []
for n in ('tiles.tar', 'search.sqlite'):
    h = hashlib.sha256(open(f'{out}/{n}', 'rb').read()).hexdigest()
    files.append({'name': n, 'gz': n + '.gz', 'gz_size': os.path.getsize(f'{out}/{n}.gz'), 'size': os.path.getsize(f'{out}/{n}'), 'sha256': h})
json.dump({'built': time.strftime('%Y-%m-%d', time.gmtime(time.time() + 8 * 3600)), 'files': files}, open(f'{out}/map.json', 'w'), indent=1); print(open(f'{out}/map.json').read())
