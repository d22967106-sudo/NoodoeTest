"""把 .ips 閃退紀錄縮成重點：原因、當掉的執行緒前 30 層"""
import json, sys
t = open(sys.argv[1], encoding='utf-8', errors='replace').read()
try:
    j = json.loads(t.split('\n', 1)[1])
    print(json.dumps({k: j.get(k) for k in ('captureTime', 'exception', 'termination', 'asi', 'lastExceptionBacktrace')}, ensure_ascii=False)[:3000])
    im = j.get('usedImages', [])
    for th in j.get('threads', []):
        if not th.get('triggered'): continue
        for f in th.get('frames', [])[:30]:
            i = im[f['imageIndex']] if f.get('imageIndex', -1) < len(im) else {}
            print(i.get('name', '?'), f.get('symbol', hex(f.get('imageOffset', 0))), f.get('sourceFile', ''), f.get('sourceLine', ''))
except Exception as e:
    print('讀不懂', e); print(t[:4000])
