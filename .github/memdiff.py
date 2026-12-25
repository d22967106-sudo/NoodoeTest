# 比較兩次 malloc_history -allBySize：哪些呼叫路徑多了最多記憶體
import re, sys
def load(f):
    d = {}
    for l in open(f, errors='replace'):
        m = re.match(r'\s*(\d+) calls? for (\d+) bytes:\s*(.*)$', l)
        if not m: continue
        s = re.sub(r'\[0x[0-9a-f]+\]|0x[0-9a-f]+|thread_[0-9a-f]+|\+ \d+', '', m[3])
        k = tuple(re.sub(r'\s+', ' ', x).strip() for x in s.split('|') if x.strip())
        a = d.get(k, (0, 0)); d[k] = (a[0] + int(m[1]), a[1] + int(m[2]))
    return d
a, b = load(sys.argv[1]), load(sys.argv[2])
def tot(d): return sum(v[1] for v in d.values()) / 1e6
print(f'配置中的記憶體：{tot(a):.1f} → {tot(b):.1f} MB，路徑 {len(a)} → {len(b)} 條')
def short(k):
    k = [re.sub(r' \(in ([^)]*)\)', r' ‹\1›', x)[:110] for x in k if not re.match(r'(start|main|_dispatch|_pthread|thread_start|start_wqthread|__CFRunLoop|CFRunLoop|GSEvent|UIApplicationMain|0$)', x)]
    own = [x for x in k if 'NoodoeTest' in x][-6:]
    return ('　App：' + ' > '.join(own) if own else '　App：（沒有我們的程式）') + '\n　最後：' + ' > '.join(k[-8:])
r = sorted(((b[k][1] - a.get(k, (0, 0))[1], b[k][0] - a.get(k, (0, 0))[0], k) for k in b), key=lambda x: -x[0])
for d, n, k in r[:22]: print(f'{d/1e6:+.2f} MB　{n:+d} 個\n{short(k)}'[:1100])
# 只看最後 3 層合併，小的路徑加起來也看得到
g = {}
for d, n, k in r:
    q = ' > '.join(x[:90] for x in k[-5:]); x = g.get(q, (0, 0)); g[q] = (x[0] + d, x[1] + n)
print('== 合併最後 5 層')
for q, (d, n) in sorted(g.items(), key=lambda x: -x[1][0])[:14]: print(f'{d/1e6:+.2f} MB　{n:+d} 個　{q}'[:520])
