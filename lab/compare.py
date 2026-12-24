"""抽查用：Overture 台灣店家和 App 現在的離線搜尋比。只印結果，不改 App"""
import sys, gzip, math, re, random, sqlite3, time, shutil
from collections import Counter, defaultdict
sys.path.insert(0, 'map')
from twlib import norm, norm_addr
from search import Search
T0 = time.time(); say = lambda *a: print(f'[{time.time()-T0:.0f}s]', *a, flush=True)
S = Search('search.sqlite'); random.seed(20261224)
km = lambda a, b, c, d: math.hypot((a - c) * 110.57, (b - d) * 111.32 * math.cos(math.radians(a)))
P = []
for l in gzip.open('tw_place.tsv.gz', 'rt', encoding='utf-8'):
    x = l.rstrip('\n').split('\t')
    if len(x) == 10: P.append([x[0], float(x[1]), float(x[2]), x[3], float(x[4]), x[5], x[6], x[7], x[8], norm(x[0])])
say('Overture', f'{len(P):,}'); print('格式範例'); [print('  ', p[0], '|', p[3], '|', p[4], '|', p[6], '|', p[7], '|', p[8]) for p in random.sample(P, 12)]
O = [(n, k.split('|'), kd, d, la / 1e5, lo / 1e5) for n, k, kd, d, la, lo in S.c.execute('SELECT name,key,kind,d,lat,lon FROM place')]
C = .002; G = defaultdict(list)
for i, o in enumerate(O): G[int(o[4] / C), int(o[5] / C)].append(i)
def near(la, lo, r=1):
    a, b = int(la / C), int(lo / C)
    for i in range(a - r, a + r + 1):
        for j in range(b - r, b + r + 1): yield from G.get((i, j), ())
def dist(la, lo):
    for r in (1, 4, 12):
        b = min(near(la, lo, r), key=lambda i: km(la, lo, O[i][4], O[i][5]), default=None)
        if b is not None: return O[b][3]
    return -1
# 1 位置準不準：用地址查門牌位置（OpenStreetMap 的門牌），和 Overture 的點比
def gap(p):
    a = p[6]
    if not re.search(r'[路街道段巷弄村里].*\d', a): return None
    r = [x for x in S.address(a if re.match(r'^\d*.{0,3}[縣市]', a) or not re.search('[一-鿿]', p[7]) else p[7] + a) if x[0] == 100]
    return min((km(p[1], p[2], x[4], x[5]) for x in r), default=None)
smp = random.sample(P, 40000); g = [(p, gap(p)) for p in smp]; ok = [(p, v) for p, v in g if v is not None]
say('抽 40,000 筆，地址對得到門牌', len(ok)); B = [.05, .1, .2, .5, 1, 5, 1e9]
def spread(L): n = max(1, len(L)); return ' '.join(f'≤{int(b*1000) if b<1e8 else "∞"}m {sum(v<=b for v in L)*100//n}%' for b in B)
print('全部', spread([v for _, v in ok]))
for a, b in ((0, .3), (.3, .5), (.5, .7), (.7, .8), (.8, .9), (.9, 1.01)):
    L = [v for p, v in ok if a <= p[4] < b]; print(f'可信度 {a}–{min(b,1)}：{len(L)} 筆', spread(L))
# 2 堆在同一點
co = Counter((round(p[1], 5), round(p[2], 5)) for p in P); big = {k: n for k, n in co.items() if n >= 10}
say('同一座標 ≥10 家的點', len(big), '共', sum(big.values()), '筆；最多的'); ex = defaultdict(list)
for p in P:
    k = (round(p[1], 5), round(p[2], 5))
    if k in big and len(ex[k]) < 3: ex[k].append(p[0] + '／' + (p[6] or p[7]))
for k, n in sorted(big.items(), key=lambda x: -x[1])[:8]: print('  ', k, n, ex[k])
# 3 清理規則：有中文名、名字 2–24 字、不是堆在同一點、不重複
def bad(p): return not re.search('[一-鿿]', p[0]) or not 2 <= len(p[9]) <= 24 or (round(p[1], 5), round(p[2], 5)) in big
H = defaultdict(list); keep = []; why = Counter()
for p in sorted(P, key=lambda p: -p[4]):
    if bad(p): why['名字或堆疊'] += 1; continue
    a, b = int(p[1] / C), int(p[2] / C)
    if any(q[9] == p[9] for i in (-1, 0, 1) for j in (-1, 0, 1) for q in H[a + i, b + j]): why['自己重複'] += 1; continue
    H[a, b].append(p); keep.append(p)
new = []
for p in keep:
    x = p[9]; hit = False
    for i in near(p[1], p[2]):
        for k in O[i][1]:
            if k == x or (len(k) > 2 and k in x) or (len(x) > 2 and x in k): hit = True; break
        if hit: break
    if hit: why['現在就有'] += 1
    else: new.append(p)
say('去掉', dict(why), '→ 現在沒有的', f'{len(new):,}')
# 4 同一個地址好幾家餐飲（多半有已經關掉的）
FOOD = re.compile('restaurant|eatery|cafe|coffee|bar$|beverage|food|bakery|dessert|tea'); ad = defaultdict(set)
for p in new:
    if FOOD.search(p[3]) and re.search(r'\d+號', norm_addr(p[6]) + ''): ad[norm_addr(p[6]), round(p[1], 2)].add(p[9])
m = Counter(min(len(v), 10) for v in ad.values()); say('有門牌的餐飲地址', len(ad), '同址家數', dict(sorted(m.items())))
# 5 連鎖店和機車相關，各有幾家
for w in ('7eleven|7-11|統一超商|711', '全家便利|familymart', '全聯', '家樂福', '麥當勞', '星巴克', '路易莎', '台灣中油|中油', '光陽|kymco', '三陽|sym', '機車|車業', '輪胎', '民宿', '露營', '牛肉麵', '早餐', '五金'):
    r = re.compile(w); print('  ', w.split('|')[0], '現在', sum(any(r.search(k) for k in o[1]) for o in O), '／Overture 去重後', sum(bool(r.search(p[9])) for p in keep))
# 6 我確定有名、存在的店，看找不找得到
Q = '''阿宗麵線 台北|阜杭豆漿 台北|林東芳牛肉麵 台北|永康牛肉麵 台北|金峰魯肉飯 台北|藍家割包 台北|鼎泰豐 台北|老順香 新莊|尤協豐 新莊|阿瑞官 新莊|周家蔥油餅 基隆|三兄弟豆花 基隆|北門蒜味肉羹 宜蘭|吳記花生捲冰淇淋 宜蘭|公正包子 花蓮|炸彈蔥油餅 花蓮|玉里橋頭臭豆腐 花蓮|藍蜻蜓 台東|榕樹下米苔目 台東|卑南豬血湯 台東|鄉村冬粉鴨 恆春|迪迪小吃 墾丁|鴨肉珍 高雄|丹丹漢堡 高雄|阿松割包 台南|度小月 台南|文章牛肉湯 台南|噴水雞肉飯 嘉義|林聰明沙鍋魚頭 嘉義|阿璋肉圓 彰化|貓鼠麵 彰化|宮原眼科 台中|春水堂 台中|江技舊記 苗栗|阿富魯肉飯 新竹|李記 桃園|龍門客棧 台北|小潘鳳凰酥 板橋|三味食堂 台北|阿忠豆花 虎尾'''.replace('\n', '').split('|')
f = [0, 0]
for q in Q:
    n, c = q.split(' '); x = norm(n); a = [o for o in O if any(x in k for k in o[1])]; b = [p for p in keep if x in p[9]]; f[0] += bool(a); f[1] += bool(b)
    print('  ', q, '現在', len(a), '／Overture', len(b), [(p[0], p[7], p[6][:22], p[4]) for p in b[:2]])
print('有名的店', len(Q), '家：現在找得到', f[0], '，加上 Overture', f[1])
# 7 併進去會怎樣：41 題舊測試、速度、大小
KD = [(FOOD, '餐廳'), (re.compile('convenience'), '便利商店'), (re.compile('auto|vehicle|motorcycle|tire'), '修車'), (re.compile('hotel|lodging|breakfast|camp'), '住宿'), (re.compile('store|shop|market'), '商店')]
def kd(k): return next((v for r, v in KD if r.search(k)), '其他')
shutil.copy('search.sqlite', 'm.sqlite'); c = sqlite3.connect('m.sqlite')
c.executemany('INSERT INTO place(name,key,kind,w,d,lat,lon) VALUES(?,?,?,?,?,?,?)', [(p[0], p[9], kd(p[3]), 10, dist(p[1], p[2]), round(p[1] * 1e5), round(p[2] * 1e5)) for p in new]); c.commit(); c.execute('VACUUM'); c.close()
def test(path):
    s = Search(path); good = 0; t = []; miss = []
    for l in open('map/search.tsv', encoding='utf-8'):
        if l[0] == '#' or not l.strip(): continue
        r = l.rstrip('\n').split('\t'); la, lo, tol = map(float, r[1:4]); nr = len(r) > 4 and r[4] == '附近'; t1 = time.time()
        x = s.find(r[0], la if nr else 23.9, lo if nr else 120.7); t.append(time.time() - t1)
        if x and km(la, lo, x[0][4], x[0][5]) <= tol: good += 1
        else: miss.append((r[0], x[0][1:4] if x else None))
    return good, len(t), round(sum(t) / len(t) * 1000), miss
import os
for p in ('search.sqlite', 'm.sqlite'): os.system(f'gzip -6 -kf {p}'); say(p, os.path.getsize(p) >> 20, 'MB，壓縮', os.path.getsize(p + '.gz') >> 20, 'MB，舊測試', test(p))
# 8 新莊抽 20 家給車主看
D = {i: a + b for i, (a, b) in S.d.items()}; xz = [i for i, v in D.items() if '新莊' in v]; box = [p for p in new if 25.005 < p[1] < 25.075 and 121.40 < p[2] < 121.475 and dist(p[1], p[2]) in xz]
say('新莊現在沒有的', len(box), Counter(kd(p[3]) for p in box).most_common()); L = [p for p in box if re.search(r'\d+號', p[6])]
for k, n in (('餐廳', 9), ('商店', 5), ('修車', 3), ('其他', 3)):
    for p in random.sample([p for p in L if kd(p[3]) == k], n): v = gap(p); print('抽', '|'.join([p[0], k, p[3], p[6], p[7], f'{p[1]:.5f},{p[2]:.5f}', str(p[4]), '-' if v is None else f'{v*1000:.0f}m']))
