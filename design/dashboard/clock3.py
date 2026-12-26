"""沙灘時鐘頁第 3 版（使用者 12/26 21:27：里程數字畫好看、融入一點；雲隨機；字換顏色；選 B＝加日期和星期）
時間、日期、星期由儀表自己走（圖是我們畫的）；里程寫在沙灘上，畫在底圖裡，App 換底圖
用法：python3 clock3.py → out/時鐘頁_選顏色.png"""
from pages import *

HZ = 304                                  # 海平線：時間（192–288）剛好在天空裡
shore = lambda x: 366 - .055 * (x - 60) - 5 * np.sin((x - 30) / 66.) - 2.2 * np.sin(x / 21.)
SAND = grad([(330, (222, 196, 150)), (372, (234, 211, 168)), (480, (243, 224, 186))])
INK = {'可可': ((112, 66, 48), (253, 242, 222)), '焦糖奶茶': ((240, 200, 148), (70, 40, 26)), '芒果黃': ((255, 208, 92), (22, 46, 92)),
       '珊瑚橘': ((255, 146, 104), (255, 246, 230)), '海水綠': ((166, 240, 222), (12, 50, 84)), '貝殼粉': ((255, 190, 182), (84, 38, 58))}

def puff(im, x, y, w, h, r, far=0.):
    """一朵雲：幾團大小不一的雲頭，邊上再長小雲泡，底部平平的；far＝越遠越淡越藍"""
    s = int(r.integers(1 << 30)); k = max(3, int(w / h * r.uniform(1.5, 2.3))); us = np.sort(np.linspace(-.78, .78, k) + r.uniform(-.16, .16, k)); top = r.uniform(-.5, .5); C = []
    for u in us:
        e = math.exp(-((u - top) / r.uniform(.42, .8)) ** 2) * r.uniform(.72, 1.08) * (1 - .55 * abs(u) ** 2.5); q = h * (.20 + .34 * e); cx, cy = x + u * w / 2, y - h * max(.06, e - .5)
        C.append((cx, cy, q * r.uniform(1.0, 1.25), q))
        for t in np.arange(200, 345, 34) + r.uniform(-12, 12): z = q * r.uniform(.30, .52); C.append((cx + (q + z * .1) * 1.05 * math.cos(math.radians(t)), cy + (q + z * .1) * math.sin(math.radians(t)), z * 1.1, z))
    for u, v in ((-1, us[0]), (1, us[-1])): z = h * r.uniform(.12, .2); C.append((x + (v + u * .16) * w / 2, y - z * .5, z * 1.6, z))
    wob = y + h * .05 + 1.6 * np.sin(XX / r.uniform(7, 12) + s % 7) + 1.0 * np.sin(XX / 3.7 + s % 5)
    def U(dx, dy, k, yb):
        m = np.zeros((N, N), np.uint8)
        for a, b, p, q in C: cv2.ellipse(m, (int((a + dx) * S), int((b + dy) * S)), (max(1, int(p * k * S)), max(1, int(q * k * S))), 0, 0, 360, 255, -1)
        return (m > 0).astype(np.float32) * (YY < yb)
    mixc = lambda c, d: tuple(a * (1 - far) + b * far for a, b in zip(c, d))
    im = pastel(im, U(0, 0, 1.0, wob), mixc((128, 178, 212), (112, 170, 216)), s, 1.35); im = pastel(im, U(-h * .03, -h * .07, .90, wob - h * .10), mixc((202, 226, 236), (150, 196, 228)), s + 1, 1.35)
    return pastel(im, U(-h * .05, -h * .12, .78, wob - h * .22), mixc((255, 250, 236), (206, 226, 236)), s + 2, 1.6)

def sky(im, seed):
    """雲：數量、大小、位置、形狀都隨機；避開時間和日期，也不會左右對稱"""
    r = np.random.default_rng(seed); P = []; keep = [(76, 176, 404, 304), (138, 122, 342, 176)]      # 時間、日期
    def free(x, y, w, h, gap):
        a = (x - w / 2, y - h, x + w / 2, y + 3)
        if any(a[0] < k[2] and a[2] > k[0] and a[1] < k[3] and a[3] > k[1] for k in keep): return False
        return all(abs(x - u) > (w + p) / 2 + gap or abs(y - h / 2 - v + q / 2) > (h + q) / 2 + gap * .45 for u, v, p, q in P) and not any(abs((x - 240) + (u - 240)) < 34 and abs(y - v) < 22 for u, v, p, q in P)
    def put_(n, W, H, X, Y, gap, far=0.):
        nonlocal im
        for _ in range(n):
            for _ in range(120):
                w = r.uniform(*W); h = w * r.uniform(*H); x, y = r.uniform(*X), r.uniform(*Y); d = math.hypot(x - 240, y - h / 2 - 240)
                if d < 225 + w * .2 and free(x, y, w, h, gap): P.append((x, y, w, h)); im = puff(im, x, y, w, h, r, far); break
    put_(int(r.integers(2, 5)), (46, 130), (.10, .17), (30, 450), (HZ - 5, HZ - 1), 6, .55)            # 海平線上遠遠的一排
    put_(int(r.integers(1, 3)), (112, 176), (.30, .42), (60, 420), (72, 126), 10)                        # 大朵
    put_(int(r.integers(2, 4)), (58, 96), (.28, .46), (60, 420), (56, 172), 8, .1)                       # 中朵
    put_(int(r.integers(3, 6)), (22, 44), (.28, .42), (14, 466), (110, 268), 8, .25)                     # 零星小朵
    for _ in range(int(r.integers(5, 9))):
        x, y, w = r.uniform(50, 430), r.uniform(40, 290), r.uniform(16, 46)
        if not any(k[0] - 8 < x < k[2] + 8 and k[1] < y < k[3] for k in keep[:1]): im = wisp(im, x, y, w, (176, 214, 234), int(r.integers(1 << 30)), 2.6)
    return im

def beach3(seed=5):
    im = tint((16, 40, 76)); g = grad([(0, (14, 66, 150)), (170, (30, 98, 184)), (HZ, (104, 178, 224))]); under = np.where(YY[..., None] < HZ, g * .78, np.where(YY[..., None] < shore(XX)[..., None] + 6, grad([(HZ, (20, 92, 146)), (368, (120, 196, 196))]), SAND * .88)); im = im * .25 + under * .75; im = pastel(im, YY < HZ + 2, g, 101, 1.35); im = sky(im, seed)
    im = pastel(im, (YY < HZ + 2) & (YY > HZ - 1.5 - 4.0 * np.abs(np.sin(XX / 37 + .6)) - 1.5 * np.sin(XX / 12)), (62, 112, 158), 71, 1.3)
    im = pastel(im, YY >= HZ, grad([(HZ, (22, 100, 160)), (320, (28, 136, 178)), (342, (62, 180, 192)), (368, (160, 224, 214))]), 102, 1.4)
    sh = shore; im = pastel(im, YY > sh(XX) + 5, SAND, 103, 1.6)
    im = pastel(im, (YY > sh(XX) + 3) & (YY < sh(XX) + 12), (196, 168, 124), 104, 1.0, .8); xs = np.arange(0, 482, 3.0)      # 剛被水打濕的沙
    im = stroke(im, [(x, sh(x) + 2) for x in xs], FOAM, 7.5, 81, 5, 1.25); im = stroke(im, [(x, sh(x) - 8 + 2 * math.sin(x / 13)) for x in xs], FOAM, 3.0, 82); im = stroke(im, [(x, sh(x) - 17 + 2.4 * math.sin(x / 19 + 1)) for x in xs], (198, 236, 232), 2.0, 83, 2)
    r = np.random.default_rng(seed + 900)
    for i in range(6): y = r.uniform(HZ + 7, 338); a = r.uniform(20, 420); im = stroke(im, [(x, y + 1.1 * math.sin(x / 8)) for x in np.arange(a, a + r.uniform(26, 74), 3.0)], (168, 224, 226), 1.7, 90 + i, 1)
    return im

def carve(im, m, seed=1, deep=1.0):
    """在沙上寫字：凹下去的地方深，左上的邊有影子，右下的邊和外圍的小沙堆受光"""
    r = np.random.default_rng(seed); b = np.clip(cv2.GaussianBlur(m, (0, 0), S * .7) + (field(r, 1.6 * S) - .5) * .34 * (cv2.GaussianBlur(m, (0, 0), S * 1.2) > .04), 0, 1); u = np.clip((b - .42) * 5 + .5, 0, 1)
    f = cv2.GaussianBlur(u, (0, 0), S * 1.5); sh = lambda a, d: np.roll(np.roll(a, int(d * S), 0), int(d * S), 1); lit = np.clip(sh(f, 1.7) - sh(f, -1.7), -1, 1)
    rim = np.clip(cv2.GaussianBlur(cv2.dilate(u, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (int(5.4 * S) | 1,) * 2)), (0, 0), S * 1.0) - u, 0, 1) * (.55 + .7 * field(r, 3.2 * S))
    im = lay(im, np.clip(rim * (.40 + 1.0 * np.clip(-lit, 0, 1)), 0, .85), (255, 246, 222)); im = lay(im, np.clip(rim * np.clip(lit, 0, 1) * .9, 0, .6), (170, 132, 88))
    n = .84 + .32 * field(r, 1.1 * S); im = lay(im, u * .92 * deep, (128, 84, 48)); im = im * (1 - u[..., None] * (1 - n[..., None]) * .55)
    im = lay(im, u * np.clip(-lit, 0, 1) * .85, (70, 42, 24)); return lay(im, u * np.clip(lit, 0, 1) * .55, (208, 168, 118))

def sand_text(im, km, y=407, size=60):
    m = np.zeros((N, N), np.float32); a = glyph('B', str(km), size, 0, .5); b = glyph('B', 'km', size * .72, 0, .25); g = 13 * S; w = a.width + g + b.width; X = int(240 * S - w / 2); q = Image.new('L', (N, N), 0)
    q.paste(255, (X, int(y * S - a.height / 2)), a); q.paste(255, (X + a.width + g, int(y * S + a.height / 2 - b.height)), b); return carve(im, np.asarray(q, np.float32) / 255, 3)

def ink3(im, m, col, edge, seed, press=1.4, wide=6.0):
    k = int(wide * S) | 1; o = cv2.GaussianBlur(cv2.dilate(m, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k))), (0, 0), S * .8); d = np.roll(o, int(2.2 * S), 0)
    im = lay(im, np.clip(cv2.GaussianBlur(d, (0, 0), S * 2.2), 0, 1) * .30, (10, 34, 74)); return put(lay(im, np.clip(o * 1.15, 0, 1) * .96, edge), m, col, seed, press)

def star(im, x, y, r_, rot, seed):
    """小海星"""
    a = np.arctan2(YY - y, XX - x) - math.radians(rot); d = np.hypot(XX - x, YY - y); k = r_ * (.50 + .50 * np.abs(np.cos(a * 2.5)) ** 1.5); m = np.clip((k - d) * 1.4 + .5, 0, 1).astype(np.float32); im = lay(im, cv2.GaussianBlur(np.roll(np.roll(m, int(1.8 * S), 0), int(1.4 * S), 1), (0, 0), S * 1.0) * .55, (142, 102, 64))
    im = pastel(im, m, (232, 122, 84), seed, 1.5); return pastel(im, np.clip((k * .52 - d) * 1.2 + .5, 0, 1), (250, 176, 128), seed + 1, 1.2, .8)
def shell(im, x, y, r_, rot, seed):
    """小貝殼"""
    c, s = math.cos(math.radians(rot)), math.sin(math.radians(rot)); u, v = (XX - x) * c + (YY - y) * s, -(XX - x) * s + (YY - y) * c; a = np.arctan2(u, -v); d = np.hypot(u, v); k = r_ * (1 + .05 * np.cos(a * 11)); m = (np.clip((k - d) * 1.4 + .5, 0, 1) * (np.abs(a) < 1.15)).astype(np.float32); m = np.maximum(m, ((np.abs(u) < r_ * .26) & (np.abs(v) < r_ * .16)).astype(np.float32))
    im = lay(im, cv2.GaussianBlur(np.roll(np.roll(m, int(1.8 * S), 0), int(1.4 * S), 1), (0, 0), S * 1.0) * .55, (142, 102, 64)); im = pastel(im, m, (255, 236, 220), seed, 1.5); return lay(im, m * np.clip(np.cos(a * 11) * -2 - .6, 0, 1) * (d > r_ * .25) * .75, (222, 150, 128))
def page3(bg, t, km, date, week, name):
    col, edge = INK[name]; im = sand_text(bg, km); m = np.zeros((N, N), np.float32); clock_(m, 'B', t, 240, 240, 124); im = ink3(im, m, col, edge, 41, 1.75)
    m = np.zeros((N, N), np.float32); text(m, 'B', date, 190, 148, 50, extra=.5); text(m, 'B', week, 306, 148, 46, extra=.4); im = ink3(im, m, col, edge, 42, 1.75, 5.0)
    m = np.zeros((N, N), np.float32); text(m, 'B', 'Racing S', 240, 453, 30, rot=2, extra=.1); im = carve(im, m, 4, .8); r = np.random.default_rng(km); a, b = (146, 334) if r.random() < .5 else (334, 146); return shell(star(im, a, 447 + r.uniform(-4, 3), 9.5, r.uniform(0, 72), 7), b, 450 + r.uniform(-4, 3), 9.5, r.uniform(-28, 28), 9)

if __name__ == '__main__':
    import time; t0 = time.time(); n = 500; W_, H_ = 1640, 1230; c = Image.new('RGB', (W_, H_), (18, 18, 20)); d = ImageDraw.Draw(c); f = ImageFont.truetype('/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc', 36, index=3)
    for i, k in enumerate(INK):
        x, y = 35 + (i % 3) * 535, 78 + (i // 3) * 600; im = page3(beach3(5 + i), '21:26', 24049, '12/26', 'Sat', k); disc(c, d, small(im, n), x, y, n); s = f'{i + 1} {k}'; w = d.textlength(s, font=f); d.text((x + n / 2 - w / 2, y - 66), s, font=f, fill=(240, 240, 235)); print(k, round(time.time() - t0, 1))
    os.makedirs(os.path.join(HERE, 'out'), exist_ok=True); c.save(os.path.join(HERE, 'out', '時鐘頁_選顏色.png'))
