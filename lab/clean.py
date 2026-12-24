"""抽查第 2 輪：照真的要加進 App 的規則整理，再測一次。只印結果，不改 App"""
import sys, gzip, math, re, random, sqlite3, time, shutil, os
from collections import Counter, defaultdict
sys.path.insert(0, 'map')
from twlib import norm, norm_addr
from search import Search
from pypinyin import lazy_pinyin
T0 = time.time(); say = lambda *a: print(f'[{time.time()-T0:.0f}s]', *a, flush=True)
S = Search('search.sqlite'); random.seed(7); C = .002
km = lambda a, b, c, d: math.hypot((a - c) * 110.57, (b - d) * 111.32 * math.cos(math.radians(a)))
FOOD = re.compile('restaurant|eatery|cafe|coffee|bar$|beverage|food|bakery|dessert|tea_|juice|breakfast_|noodle|pizza|brew|pub$|lounge')
CAR = re.compile('automotive|vehicle|motorcycle|tire|auto_|car_|bicycle'); BED = re.compile('hotel|lodging|bed_and|camp|hostel|resort|inn$|accommodation')
SEE = re.compile('park|museum|historic|monument|landmark|attraction|temple|worship|religious|beach|mountain|lake|waterfall|hot_spring|garden|zoo|aquarium|viewpoint|theater|cinema|arts|sport|stadium|recreation|entertainment|gaming|farm$|spa$')
SHOP = re.compile('store|shop|market|mall'); MED = re.compile('hospital|clinic|dent|pharmacy|medic|doctor|health|animal|pet_|veterin'); BODY = re.compile('beauty|wellness|hair|salon|barber|massage'); PUB = re.compile('bank|atm|post_office|school|education|library|government|gas_station|fuel|parking|station')
NO = re.compile('有限公司|股份|企業|實業|工程行|工程|代書|律師|會計|記帳|地政|房屋|房仲|不動產|保險|蝦皮|網拍|線上|代購|直播|團購|批發|工廠|事務所|設計|行銷|貸款|當舖|汽車借款|搬家|清潔|水電|裝潢|粉絲|社團|協會|基金會|工作室|到府|外送')
def kd(p):
    k, n = p[3], p[0]
    if re.search('機車|車業|輪業|摩托', n) and not FOOD.search(k): return '機車行'
    return '餐飲' if FOOD.search(k) else '修車' if CAR.search(k) else '旅宿' if BED.search(k) else '景點活動' if SEE.search(k) else '店家' if SHOP.search(k) else '醫療' if MED.search(k) else '美容美髮' if BODY.search(k) else '其他設施' if PUB.search(k) else None
P = []
for l in gzip.open('tw_place.tsv.gz', 'rt', encoding='utf-8'):
    x = l.rstrip('\n').split('\t')
    if len(x) == 10: P.append([x[0], float(x[1]), float(x[2]), x[3], float(x[4]), x[5], x[6], x[7], x[8], norm(x[0])])
O = [(n, k.split('|'), k2, d, la / 1e5, lo / 1e5) for n, k, k2, d, la, lo in S.c.execute('SELECT name,key,kind,d,lat,lon FROM place')]; G = defaultdict(list)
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
co = Counter((round(p[1], 5), round(p[2], 5)) for p in P)
def gap(p):
    a = p[6]
    if not re.search(r'[路街道段巷弄村里].*\d', a): return None
    return min((km(p[1], p[2], x[4], x[5]) for x in S.address(a) if x[0] == 100), default=None)
why = Counter(); H = defaultdict(list); new = []; tot = 0
for p in sorted(P, key=lambda p: -p[4]):
    if not re.search('[一-鿿]', p[0]) or not 2 <= len(p[9]) <= 24: why['沒有中文名或名字太長'] += 1; continue
    if co[round(p[1], 5), round(p[2], 5)] >= 10: why['很多家擠在同一點'] += 1; continue
    k = kd(p)
    if k is None or NO.search(p[0]) or p[5] in ('permanently_closed',): why['公司、服務業、網拍等'] += 1; continue
    a, b = int(p[1] / C), int(p[2] / C); x = p[9]
    if any(q == x for i in (-1, 0, 1) for j in (-1, 0, 1) for q in H[a + i, b + j]): why['自己重複'] += 1; continue
    H[a, b].append(x)
    if any(k2 == x or (len(k2) > 2 and k2 in x) or (len(x) > 2 and x in k2) for i in near(p[1], p[2]) for k2 in O[i][1]): why['App 現在就有'] += 1; continue
    g = gap(p); tot += g is not None
    if g is not None and g > .3: why['位置和地址差 300 公尺以上'] += 1; continue
    new.append(p + [k, g])
say('整理後可以加', f'{len(new):,}', dict(why)); print('種類', Counter(p[10] for p in new).most_common(), '有門牌可核對', tot)
# 同品牌：Overture 的店，旁邊有沒有 OpenStreetMap 的同一家（看位置準不準、是不是已經搬走）
for w in ('全聯', '家樂福', '麥當勞', '星巴克', '7eleven|711|統一超商', '全家便利', '路易莎', '寶雅', '屈臣氏', '康是美'):
    r = re.compile(w); a = [o for o in O if any(r.search(k) for k in o[1])]; b = [p for p in P if r.search(p[9]) and re.search('[一-鿿]', p[0]) and not re.search('停車|atm|對面|旁', p[0].lower())]
    d = [min((km(p[1], p[2], o[4], o[5]) for o in a), default=9) for p in b]; n = max(1, len(d))
    print('  ', w.split('|')[0], 'OpenStreetMap', len(a), 'Overture', len(b), '：150 公尺內對得到', sum(v < .15 for v in d) * 100 // n, '%，500 公尺內', sum(v < .5 for v in d) * 100 // n, '%')
def build(path, w):
    shutil.copy('search.sqlite', path); c = sqlite3.connect(path)
    c.executemany('INSERT INTO place(name,key,kind,w,d,lat,lon) VALUES(?,?,?,?,?,?,?)', [(p[0], p[9], p[10], w, dist(p[1], p[2]), round(p[1] * 1e5), round(p[2] * 1e5)) for p in new]); c.commit(); c.execute('VACUUM'); c.close()
def test(path):
    s = Search(path); good = 0; t = []; miss = []
    for l in open('map/search.tsv', encoding='utf-8'):
        if l[0] == '#' or not l.strip(): continue
        r = l.rstrip('\n').split('\t'); la, lo, tol = map(float, r[1:4]); nr = len(r) > 4 and r[4] == '附近'; t1 = time.time()
        x = s.find(r[0], la if nr else 23.9, lo if nr else 120.7); t.append(time.time() - t1)
        if x and km(la, lo, x[0][4], x[0][5]) <= tol: good += 1
        else: miss.append((r[0], x[0][1:4] if x else None))
    return f'{good}/{len(t)} 題，平均 {sum(t)/len(t)*1000:.0f}、最慢 {max(t)*1000:.0f} 毫秒', miss
build('m.sqlite', 0)
for p in ('search.sqlite', 'm.sqlite'): os.system(f'gzip -6 -kf {p}'); say(p, os.path.getsize(p) >> 20, 'MB，下載', os.path.getsize(p + '.gz') >> 20, 'MB，舊測試', *test(p))
# 在新莊搜尋日常會找的東西：前後各出現什麼
A, B = Search('search.sqlite'), Search('m.sqlite')
for q in ('機車行', '光陽機車', '輪胎', '安全帽', '早餐', '牛肉麵', '老順香', '雞排', '火鍋', '民宿', '洗車', '藥局'):
    f = lambda s: [f'{x[1]}（{km(25.036, 121.45, x[4], x[5]):.1f}km）' for x in s.find(q, 25.036, 121.45, 4)]; print('  搜', q, '｜現在', f(A), '｜加了', f(B))
# 新莊抽 20 家（整理後的）
D = {i: a + b for i, (a, b) in S.d.items()}; xz = {i for i, v in D.items() if '新莊' in v}; ST = [(k, la / 1e5, lo / 1e5) for k, d, la, lo in S.c.execute('SELECT key,d,lat,lon FROM street') if d in xz]
PY_ = {}; 
for k, la, lo in ST: PY_.setdefault(''.join(lazy_pinyin(re.sub(r'[一二三四五六七八九十]段.*|\d.*|[路街].*', '', k))), k)
def zh(a):
    m = re.search(r"([A-Za-z' ]+?) (?:[EWNS] )?(Rd|St|Blvd|Ave)\b", a); 
    if not m: return a
    k = PY_.get(re.sub('[^a-z]', '', m.group(1).lower())); s = re.search(r'Section (\d)', a); l = re.search(r'Lane (\d+)', a); al = re.search(r'Alley (\d+)', a); n = re.search(r'(\d+(?:之\d+|-\d+)?)號', a)
    return (re.sub(r'(?<=[路街]).*', '', k) if k else m.group(0)) + (f'{s.group(1)}段' if s else '') + (f'{l.group(1)}巷' if l else '') + (f'{al.group(1)}弄' if al else '') + (f'{n.group(1)}號' if n else '')
box = [p for p in new if 25.005 < p[1] < 25.075 and 121.40 < p[2] < 121.475 and dist(p[1], p[2]) in xz]; say('新莊會多', len(box), Counter(p[10] for p in box).most_common())
L = [p for p in box if re.search(r'\d+號', p[6])]
for k, n in (('餐飲', 9), ('店家', 4), ('機車行', 3), ('美容美髮', 2), ('景點活動', 1), ('醫療', 1)):
    for p in random.sample([p for p in L if p[10] == k], n): print('抽', '|'.join([p[0], k, zh(p[6]), p[6], f'{p[1]:.5f},{p[2]:.5f}', str(p[4]), '-' if p[11] is None else f'{p[11]*1000:.0f}m']))
