# 比較兩次 heap 的結果：哪一種東西變多了
import re, sys
def read(p):
    d = {}
    for l in open(p, errors='replace'):
        m = re.match(r'\s*(\d+)\s+(\d+)\s+[\d.]+\s+(.+)', l)
        if m: k = re.sub(r'\s{2,}', ' ', m[3].strip())[:90]; a = d.get(k, (0, 0)); d[k] = (a[0] + int(m[1]), a[1] + int(m[2]))
    return d
a, b = read(sys.argv[1]), read(sys.argv[2])
r = sorted(((b[k][0] - a.get(k, (0, 0))[0], b[k][1] - a.get(k, (0, 0))[1], k) for k in b), reverse=True)
print(f"T| 東西的數量：{sum(x[0] for x in a.values())} → {sum(x[0] for x in b.values())}")
for n, s, k in r[:12]:
    if n > 200: print(f"T| 　多 {n} 個、{s // 1024} KB：{k}")
