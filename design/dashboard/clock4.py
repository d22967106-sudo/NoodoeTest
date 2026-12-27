"""沙灘時鐘頁定稿（使用者 12/26 選的：焦糖奶茶色、時間和日期用 30 號 Ruge Boogie、里程用 C（Gaegu 粗）寫在沙上、RACINGS 大寫同字體、雲隨機）
用法：python3 clock4.py → ../../Resources/clock.pack（App 用的圖，全部包成一個檔；分開放的話 Xcode 會改 PNG，儀表看不懂）＋ out/時鐘頁_定稿.png（照儀表和 App 的拼法拼出來的預覽）
時間、日期、星期由儀表自己拼；里程由 App 畫進底圖。字型都是 OFL 授權，在 ../fonts"""
import json, re, io, plistlib
from clock3 import *
from fontTools.ttLib import TTFont
import clock3 as K3
FD = os.path.join(DESIGN, 'fonts'); OUT = os.path.join(HERE, 'out', 'clock'); PACK = os.path.join(DESIGN, '..', 'Resources', 'clock.pack'); COL, EDGE = INK['焦糖奶茶']
def ttf(n):
    q = f'/tmp/{n}.ttf'
    if not os.path.exists(q): f = TTFont(f'{FD}/{n}.woff2'); f.flavor = None; f.save(q)
    return q
TIME, WEEK, HAND = ttf('ruge-boogie-latin-400-normal'), ttf('norican-latin-400-normal'), ttf('gaegu-latin-700-normal')
_Y, _X = np.mgrid[:N, :N].astype(np.float32)
# ───── 版面（480 單位）─────
SKYLINE, SHORE = 300, 350                                 # 海平線、水邊：沙灘拉高，下面兩行字才不擠
DATE_Y, DATE_X, WEEK_X, DATE_H, TIME_H = 140, 193, 320, 29, 90                       # 日期那行的中心、日期和星期的左右位置、字高；時間的字高（中心固定在 240）
ODO_Y, ODO_H, ODO_W = 389, 28, 250                         # 里程的中心、字高、最寬（5 位數剛好不用縮；縮小的話凹痕會變淺）
ODO_HALF, ODO_DEEP, ODO_CAST = 2.6, 1.7, .95                # 里程的筆畫粗細（一半）、凹痕多深、溝底的影子（使用者 12/26 22:19：里程凹痕也加深）
CELL, FOUR_W = 84, 74                                       # 時間每個數字的寬度、4 收窄到多寬（本來比別的寬 8 點）。圖寬一律雙數：1.0.7 在車上用過的都是雙數
RACE_Y, RACE_H = 441, 22                                   # RACINGS
K3.HZ = SKYLINE; K3.shore = lambda x: SHORE - .05 * (x - 60) - 4 * np.sin((x - 30) / 66.) - 1.8 * np.sin(x / 21.)

def size_of(fp, h, ref='0'):
    f = ImageFont.truetype(fp, 400); b = f.getbbox(ref); return int(h * S / (b[3] - b[1]) * 400)
def mask(fp, s, h, bold, ref='0'):
    """一個字（或一個詞）置中在畫布正中央、基線對齊的遮罩；回傳 (遮罩, 左, 右) 480 單位"""
    f = ImageFont.truetype(fp, size_of(fp, h, ref)); st = max(0, round(bold * S * h / 90)); r = f.getbbox(ref); b = f.getbbox(s, stroke_width=st); im = Image.new('L', (N, N), 0)
    x = N // 2 - (b[0] + b[2]) // 2; y = N // 2 - (r[1] + r[3]) // 2; ImageDraw.Draw(im).text((x, y), s, font=f, fill=255, stroke_width=st, stroke_fill=255); return np.asarray(im, np.float32) / 255, 240 - (b[2] - b[0]) / 2 / S, 240 + (b[2] - b[0]) / 2 / S
def over(dst, a, c):      # 透明底的疊圖（先乘好透明度）
    a = a[..., None]; dst[..., :3] = dst[..., :3] * (1 - a) + np.array(c, np.float32) * a; dst[..., 3:] = dst[..., 3:] * (1 - a) + a
def sticker(m, seed, wide, press=1.75):
    """焦糖色粉筆字＋深棕邊＋淡淡的影子，透明底"""
    d = np.zeros((N, N, 4), np.float32); k = int(wide * S) | 1; o = cv2.GaussianBlur(cv2.dilate(m, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k))), (0, 0), S * .8)
    over(d, np.clip(cv2.GaussianBlur(np.roll(o, int(2.0 * S), 0), (0, 0), S * 1.6), 0, 1) * .26, (10, 34, 74)); over(d, np.clip(o * 1.15, 0, 1) * .97, EDGE); over(d, chalk(m, seed, press), COL); return d
def shrink(d, x0, x1, y0, y1):
    """縮回 480 單位，裁成 [x0,x1)×[y0,y1)；顏色減到 16 階（官方也是 4 位元），檔案小很多"""
    d = cv2.resize(d, (480, 480), interpolation=cv2.INTER_AREA)[y0:y1, x0:x1]; a = d[..., 3:]; c = np.where(a > .002, d[..., :3] / np.maximum(a, .002), np.array(EDGE)); a = np.round(np.clip(a, 0, 1) * 15) / 15; c = np.round(np.clip(c, 0, 255) / 17) * 17
    return np.dstack([np.where(a > 0, c, 0), a[..., 0] * 255]).round().astype(np.uint8)
def save(n, a):
    b = io.BytesIO(); Image.fromarray(a, 'RGBA').save(b, 'PNG', optimize=True); open(f'{OUT}/{n}.png', 'wb').write(b.getvalue()); return len(b.getvalue())

def ink(a): x = np.where((a[:, :, 3] > 90).any(0))[0]; return x.min(), x.max() + 1      # 看得到的筆畫（含深棕邊）從第幾點到第幾點
def middle(a): y = np.where((a[:, :, 3] > 90).any(1))[0]; return (y.min() + y.max()) / 2
def recrop(a, l, r, up=0):
    """照看得到的筆畫重裁：左右各留 l、r 點；up＝往上移"""
    x0, x1 = ink(a); o = np.zeros((a.shape[0], x1 - x0 + l + r, 4), np.uint8); s0, s1 = max(0, x0 - l), min(a.shape[1], x1 + r); o[:, s0 - (x0 - l):s1 - (x0 - l)] = a[:, s0:s1]
    if up: o = np.roll(o, -up, 0); o[-up:] = 0
    return o
def narrow(c, to):
    """太寬的字從大圖重畫窄一點，窄到 to 點以內"""
    m, a, b = mask(TIME, c, TIME_H, 2.3); best = None
    for z in np.arange(.80, 1.0, .01):
        M = np.float32([[z, 0, N / 2 * (1 - z)], [0, 1, 0]]); t = shrink(sticker(cv2.warpAffine(m, M, (N, N), flags=cv2.INTER_AREA), 45, 6.0), int(a) - 5, int(math.ceil(b)) + 5, 240 - 66, 240 + 66); l, r = ink(t)
        if r - l > to: break
        best = t
    return best

def evenw(m, half):
    """筆畫調成手指的粗細"""
    u = (m > .5).astype(np.uint8); d = cv2.distanceTransform(u, cv2.DIST_L2, 5); sk = (d >= cv2.dilate(d, np.ones((3, 3), np.uint8)) - .01) & (d > 1); now = np.median(d[sk]) if sk.any() else 1; k = half * S - now; q = int(abs(k)) * 2 + 1; e = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (q, q)); return (cv2.dilate(u, e) if k > 0 else cv2.erode(u, e)).astype(np.float32)
def sand4(im, m, seed, deep, half, cast=0):
    """手指在沙上寫字：深的凹溝、兩旁推出來的沙堆、散開的碎沙，光從左上照；cast＝溝邊的影子落在溝底的濃度（筆畫粗的字要有，看起來才深）。回傳 (圖, 影響範圍 0–1)"""
    r = np.random.default_rng(seed); wx, wy = (field(r, 9 * S) - .5) * 2.2 * S, (field(r, 9 * S) - .5) * 2.2 * S; m = cv2.remap(m, _X + wx, _Y + wy, cv2.INTER_LINEAR); g = cv2.GaussianBlur(m, (0, 0), S * .65); u = ((g + (field(r, 1.5 * S) - .5) * .46 * (g > .05) * (g < .95)) > .5).astype(np.uint8)
    di, do = cv2.distanceTransform(u, cv2.DIST_L2, 5) / S, cv2.distanceTransform(1 - u, cv2.DIST_L2, 5) / S; t = do / 1.55; h = np.where(u > 0, -3.3 * deep * np.sin(np.clip(di / (half * .95), 0, 1) * np.pi / 2), t * np.exp(1 - t) * (.35 + 1.35 * np.clip(field(r, 3.6 * S) - .18, 0, 1)) * 1.75 * deep)
    h = h + (field(r, 1.0 * S) - .5) * .42 + np.clip(field(r, 1.7 * S) - .68, 0, 1) * 6.2 * np.exp(-do / 4.6) * (u < 1) * deep + np.clip(field(r, 2.0 * S) - .72, 0, 1) * 3.0 * (u > 0); h = cv2.GaussianBlur(h.astype(np.float32), (0, 0), S * .34)
    gx, gy = cv2.Sobel(h, cv2.CV_32F, 1, 0, ksize=3) / 8 * S, cv2.Sobel(h, cv2.CV_32F, 0, 1, ksize=3) / 8 * S; L = (-.56, -.60, .57); lam = (-gx * L[0] - gy * L[1] + L[2]) / np.sqrt(gx * gx + gy * gy + 1) / L[2]
    if cast:
        sh = np.zeros_like(h)
        for i in range(1, 9): t = i * .5 * S; sh = np.maximum(sh, cv2.warpAffine(h, np.float32([[1, 0, -L[0] * t], [0, 1, -L[1] * t]]), (h.shape[1], h.shape[0]), borderMode=cv2.BORDER_REPLICATE) - h - i * .5 * .80)
        lam = lam * (1 - cast * cv2.GaussianBlur(np.clip(sh / 1.1, 0, 1), (0, 0), S * .35) * (u > 0))
    a = np.clip(1 - (do - 5) / 4, 0, 1); f = 1 + (np.clip(lam, .16, 1.5) - 1) * a; wet = cv2.GaussianBlur(u.astype(np.float32), (0, 0), S * .5)[..., None] * min(1, deep)
    o = im * np.where(f[..., None] > 1, 1 + (f[..., None] - 1) * np.array((.52, .48, .42)), f[..., None] ** np.array((.80, .92, 1.05))) * (1 - wet * (1 - np.array((.70, .60, .49)))); return np.clip(o, 0, 255).astype(np.float32), a
def paint_sand(im, s, y, h, half, gap, seed, deep, tilt=7, jump=1.6, grow=.07):
    """一個字一個字寫：每個字歪一點、高低差一點、大小差一點"""
    r = np.random.default_rng(seed * 7 + 1); G = []
    for c in s: m, a, b = mask(HAND, c, h * (1 + r.uniform(-grow, grow)), 0); G.append((m, b - a, r.uniform(-tilt, tilt), r.uniform(-jump, jump)))
    x = 240 - (sum(g[1] for g in G) + gap * (len(s) - 1)) / 2; M = np.zeros((N, N), np.float32)
    for m, w, t, dy in G: R = cv2.getRotationMatrix2D((N / 2, N / 2), t, 1); R[0, 2] += (x + w / 2 - 240) * S; R[1, 2] += (y + dy - 240) * S; M = np.maximum(M, cv2.warpAffine(m, R, (N, N))); x += w + gap
    return sand4(im, evenw(M, half), seed, deep, half)[0]

SEEDS = (5, 7, 9, 10, 11, 12, 13, 14, 15, 16, 3, 8)
def scene4(sd):
    im = beach3(sd); im = paint_sand(im, 'RACINGS', RACE_Y, RACE_H, 2.2, 6.2, 5, 1.05); r = np.random.default_rng(sd + 70); a, b = (126, 355) if r.random() < .5 else (355, 126)
    return shell(star(im, a, 430 + r.uniform(-3, 3), 8.5, r.uniform(0, 72), 7), b, 431 + r.uniform(-3, 3), 8.5, r.uniform(-28, 28), 9)
def build():
    os.makedirs(OUT, exist_ok=True); info = {'odo': {}, 'odoY': ODO_Y, 'odoWide': ODO_W, 'odoGap': 6.5, 'kmGap': 12, 'dateX': DATE_X, 'weekX': WEEK_X, 'dateY': DATE_Y, 'skies': len(SEEDS)}; kb = {}
    # 儀表用：時間 0–9、冒號（每張一樣高，儀表照寬度接著排、整串置中）。數字全部做成一樣寬，冒號才會一直在錶面正中央（使用者 12/27 選的 B）
    t = {}
    for i, c in enumerate('0123456789:'): m, a, b = mask(TIME, c, TIME_H, 2.3); pad = 5 if c != ':' else 4; t[c] = shrink(sticker(m, 41 + i, 6.0), int(a) - pad, int(math.ceil(b)) + pad, 240 - 66, 240 + 66)
    up = round(middle(t[':']) - np.mean([middle(t[c]) for c in '0123456789'])); t['4'] = narrow('4', FOUR_W); kb['time'] = 0
    for c in t:
        l, r = ink(t[c]); w = r - l; a = (CELL - w) // 2 if c != ':' else 8; kb['time'] += save('time_' + (c if c != ':' else 'colon'), recrop(t[c], a, CELL - w - a if c != ':' else 8 + w % 2, up if c == ':' else 0))
    for i in range(1, 13): m, a, b = mask(TIME, f'{i}/', DATE_H, 2.6); kb['date'] = kb.get('date', 0) + save(f'month_{i}', shrink(sticker(m, 60 + i, 4.4), int(a) - 3, int(math.ceil(b)) + 1, 240 - 22, 240 + 22))
    for i in range(10): m, a, b = mask(TIME, str(i), DATE_H, 2.6); kb['date'] += save(f'day_{i}', shrink(sticker(m, 80 + i, 4.4), int(a) - 2, int(math.ceil(b)) + 2, 240 - 22, 240 + 22))
    for i, w in enumerate(('Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec')): m, a, b = mask(WEEK, w, DATE_H, 1.5, 'S'); kb['date'] += save(f'mon_{i + 1}', shrink(sticker(m, 100 + i, 4.4), int(a) - 2, int(math.ceil(b)) + 4, 240 - 22, 240 + 22))      # 備用的排法：26 Dec
    for i, w in enumerate(('Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat')): m, a, b = mask(WEEK, w, DATE_H, 1.5, 'S'); kb['date'] += save(f'week_{i}', shrink(sticker(m, 90 + i, 4.4), int(a) - 4, int(math.ceil(b)) + 4, 240 - 22, 240 + 22))
    # App 用：里程的數字和 km，疊在沙灘上
    base = beach3(SEEDS[0]); T = lambda g: cv2.warpAffine(g, np.float32([[1, 0, 0], [0, 1, (ODO_Y - 240) * S]]), (N, N))
    for i, c in enumerate(list('0123456789') + ['km']):
        m, a, b = mask(HAND, c, ODO_H, 0); d, al = sand4(base, evenw(T(m), ODO_HALF), 11 + i, ODO_DEEP, ODO_HALF, ODO_CAST); q = np.maximum(al, .004)[..., None]; col = np.clip((d - base) / q + base, 0, 255); p = 10; x0, x1, y0, y1 = int(a) - p, int(math.ceil(b)) + p, ODO_Y - 34, ODO_Y + 34
        D = cv2.resize(np.dstack([col * al[..., None], al]).astype(np.float32), (480, 480), interpolation=cv2.INTER_AREA)[y0:y1, x0:x1]; A = D[..., 3:]; kb['odo'] = kb.get('odo', 0) + save('odo_' + c, np.dstack([np.where(A > .002, D[..., :3] / np.maximum(A, .002), 0), A[..., 0] * 255]).clip(0, 255).round().astype(np.uint8)); info['odo'][c] = [round(a - x0, 2), round(b - a, 2)]
    for i, sd in enumerate(SEEDS): Image.fromarray(small(scene4(sd), 480)).save(f'{OUT}/sky_{i}.jpg', quality=95, subsampling=0); kb['sky'] = kb.get('sky', 0) + os.path.getsize(f'{OUT}/sky_{i}.jpg')
    json.dump(info, open(f'{OUT}/clock.json', 'w'))
    pack = {n.rsplit('.', 1)[0]: open(f'{OUT}/{n}', 'rb').read() for n in sorted(os.listdir(OUT))}; plistlib.dump(pack, open(PACK, 'wb'), fmt=plistlib.FMT_BINARY); print(len(pack), '個檔，共', os.path.getsize(PACK) // 1024, 'KB'); print({k: round(v / 1024) for k, v in kb.items()}, 'KB'); return info
def background(i, km):
    """App 做的事：底圖＋里程 → 一張圖"""
    info = json.load(open(f'{OUT}/clock.json')); im = Image.open(f'{OUT}/sky_{i}.jpg').convert('RGB'); s = list(str(km)) + ['km']; W_ = [info['odo'][c][1] for c in s]; g, k = info['odoGap'], info['kmGap']; all_ = sum(W_) + g * (len(s) - 2) + k; z = min(1, info['odoWide'] / all_); x = 240 - all_ * z / 2
    for j, c in enumerate(s):
        p = Image.open(f'{OUT}/odo_{c}.png'); w, h = p.size; q = p.resize((max(1, round(w * z)), max(1, round(h * z))), Image.LANCZOS) if z < 1 else p; im.paste(q, (round(x - info['odo'][c][0] * z), round(info['odoY'] - q.height / 2)), q); x += (W_[j] + (k if j == len(s) - 2 else g)) * z
    return im
def dash(bg, t, mo, d, w, gap=6):
    """儀表做的事：照每張圖的寬度接著排，整串置中"""
    im = bg.copy(); I = lambda n: Image.open(f'{OUT}/{n}.png')
    def put_(L, cx, cy, gaps=()):
        x = cx - (sum(i.width for i in L) + sum(gaps)) / 2
        for k, i in enumerate(L): im.paste(i, (round(x), round(cy - i.height / 2)), i); x += i.width + (gaps[k] if k < len(gaps) else 0)
    put_([I('time_' + (c if c != ':' else 'colon')) for c in t], 240, 240); put_([I(f'month_{mo}'), I(f'day_{d // 10}'), I(f'day_{d % 10}')], DATE_X, DATE_Y, (gap,)); put_([I(f'week_{w}')], WEEK_X, DATE_Y); return im
if __name__ == '__main__':
    import sys
    if 'only' not in sys.argv: build()
    n = 760; c = Image.new('RGB', (1640, 1640), (18, 18, 20)); d = ImageDraw.Draw(c)
    for i, a in enumerate(((0, 24049, '21:36', 12, 26, 6), (3, 24187, '07:58', 1, 4, 1), (5, 25310, '14:20', 2, 11, 4), (9, 101234, '18:45', 10, 30, 3))): im = dash(background(a[0], a[1]), *a[2:]).resize((n, n), Image.LANCZOS); disc(c, d, np.asarray(im), 30 + (i % 2) * 820, 30 + (i // 2) * 820, n)
    c.save(os.path.join(HERE, 'out', '時鐘頁_定稿.png'))
