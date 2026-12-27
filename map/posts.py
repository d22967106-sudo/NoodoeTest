"""省道里程牌 → Resources/posts.txt：知道省道上一個點大約是幾公里，才對得準警廣說的「98.86 公里」在哪裡。
來源：公路局「省道里程坐標」https://data.gov.tw/dataset/7040（政府資料開放授權條款第 1 版），CSV、Big5，每月更新。
用法：python3 map/posts.py 下載的.csv
格式：一條省道一行，「3 公里,緯度,經度 …」都是整數（0.01 公里、0.00001 度），第二點起寫和前一點差多少。
抽查：員林一橋 98.86、炎峰橋 26.7 差 0.05 公里內，和社二號明隧道差 0.25，東石南橋差 0.45；警廣自己給的座標常差 0.2 到 1.2"""
import csv, re, sys, collections
FAST = {61, 62, 63, 64, 65, 66, 68, 72, 74, 76, 78, 82, 84, 86, 88}      # 快速公路，機車不能走
def read(path):
    T = collections.defaultdict(list)
    f = open(path, encoding='utf-8' if path.endswith('.tsv') else 'cp950', errors='replace')
    for r in (l.rstrip('\n').split('\t') for l in f) if path.endswith('.tsv') else csv.reader(f):
        m = len(r) > 10 and re.match(r'^(\d+)K\+?(\d+)$', r[10].strip()); n = re.match(r'^台(\d{1,2})([甲乙丙丁戊己]?)$', r[0].strip()) if r else None
        if not m or not n or int(n[1]) in FAST: continue
        try: la, lo = float(r[9]), float(r[8])
        except ValueError: continue
        if 21 < la < 26.5 and 118 < lo < 123: T[n[1] + n[2]].append((int(m[1]) + int(m[2]) / 1000, la, lo))
    return T
def thin(l, gap=.25):
    o = []; l.sort()
    for a, la, lo in l:      # 同一公里左右兩面取平均
        if o and a - o[-1][0] < .045: k, x, y, n = o[-1]; o[-1] = (k, (x * n + la) / (n + 1), (y * n + lo) / (n + 1), n + 1)
        else: o.append((a, la, lo, 1))
    z = []
    for p in o:
        if not z or p[0] - z[-1][0] >= gap - .02: z.append(p)
    return z
if __name__ == '__main__':
    T = read(sys.argv[1]); out = []; n = 0
    for road in sorted(T, key=lambda r: (int(re.match(r'\d+', r)[0]), r)):
        q = [(round(a * 100), round(la * 1e5), round(lo * 1e5)) for a, la, lo, _ in thin(T[road])]
        if len(q) < 2: continue
        n += len(q); out.append(road + ' ' + ' '.join(','.join(map(str, q[0] if i == 0 else (p[0] - q[i - 1][0], p[1] - q[i - 1][1], p[2] - q[i - 1][2]))) for i, p in enumerate(q)))
    t = '\n'.join(out); open('Resources/posts.txt', 'w', encoding='utf-8').write(t); print(len(out), '條', n, '點', len(t.encode()) // 1024, 'KB')
