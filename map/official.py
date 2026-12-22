"""印出政府開放資料裡的禁行機車、兩段式左轉清單，拿來和 OpenStreetMap 對照"""
import csv, io, json, urllib.request
def get(u): return urllib.request.urlopen(urllib.request.Request(u, headers={'User-Agent': 'Mozilla/5.0'}), timeout=60).read()
def text(b):
    for e in ('utf-8-sig', 'cp950', 'big5hkscs'):
        try: return b.decode(e)
        except UnicodeDecodeError: pass
    return b.decode('utf-8', 'replace')
def urls(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if isinstance(v, str) and v.startswith('http') and 'ownload' in k: yield v, o.get('resourceDescription') or o.get('resourceName') or ''
            else: yield from urls(v)
    elif isinstance(o, list):
        for v in o: yield from urls(v)
for ds, show in (('158072', 200), ('158073', 4)):
    for u, n in urls(json.loads(get(f'https://data.gov.tw/api/v2/rest/dataset/{ds}'))):
        try: r = list(csv.reader(io.StringIO(text(get(u)))))
        except Exception as x: print('讀不到', n, x); continue
        print(f'== 官方 {ds} {n}：{len(r)-1} 筆｜' + '|'.join(r[0]))
        for x in r[1:show + 1]: print('  ' + '|'.join(c.strip().replace('\n', ' ')[:28] for c in x))
try:
    t = [r for r in csv.DictReader(io.StringIO(text(get('https://data.gov.tw/datasets/export/csv')))) if '機車' in (r.get('資料集名稱') or '') and any(w in r['資料集名稱'] for w in ('禁行', '左轉', '車道', '待轉'))]
    print('== 其他縣市的機車資料集', len(t)); [print('  ', r.get('資料集識別碼'), r['資料集名稱'], r.get('提供機關')) for r in t[:40]]
except Exception as x: print('資料集目錄讀不到', x)
