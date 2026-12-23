"""沙灘粉筆風「換儀表原始頁」圖檔產生器（整合版，取代沙盒裡散落的 board4/5/9/10/11/12 + genfiles）。
用法：python3 skin_gen.py  → 在 out/ 產出 26 個檔 + 預覽.png
設計＝使用者 12/23 定稿「沙灘」：深藍天、design-2 雲分布、碧綠海、浪花、沙灘；車速數字和弧線天藍（儀表自己染），時間白色。
基礎（粉筆顆粒、字型 Damion）沿用同資料夾的 board.py / board2.py。只換「原始頁（Default_Dashboard）」實際會顯示的 26 個檔。"""
import os, sys, math, json, shutil, numpy as np, cv2
HERE = os.path.dirname(os.path.abspath(__file__)); DESIGN = os.path.dirname(HERE)
# board2 期待字型在 /home/claude/chalk/f/damion/...；若不在就從 repo 的 design/fonts 複製
_fdir = '/home/claude/chalk/f/damion/package/files'
if not os.path.exists(_fdir + '/damion-latin-400-normal.woff'):
    os.makedirs(_fdir, exist_ok=True); shutil.copy(DESIGN + '/fonts/damion-latin-400-normal.woff', _fdir + '/damion-latin-400-normal.woff')
sys.path.insert(0, DESIGN)
from board2 import *                      # board, field, chalk, put, text, glyph, rough, seg, small, disc, W, GRAIN, streak, S, N, Image, ImageDraw, ImageFont, np, cv2, math
from PIL import Image, ImageDraw, ImageFont

# ───── 角度、座標（原 board4：0 在 −135°、140 在 +135°，正上方 0°）─────
A0, SPAN, VMAX = -135.0, 270.0, 140
def P(v, r): a = math.radians(A0 + SPAN * v / VMAX); return 240 + r * math.sin(a), 240 - r * math.cos(a)
def arc(a, b, r): n = max(6, int(abs(b - a) * 1.2)); return [P(a + (b - a) * i / n, r) for i in range(n + 1)]
_yy, _xx = np.mgrid[:N, :N].astype(np.float32)
TH = np.degrees(np.arctan2(_xx - N / 2, -(_yy - N / 2))); RR = np.hypot(_xx - N / 2, _yy - N / 2) / S
YY, XX = np.mgrid[:N, :N].astype(np.float32) / S          # 480 單位座標（y=列、x=行）

# ───── 顏色 ─────
SKY = (120, 204, 239); PALE = (196, 232, 247); FOAM = (244, 250, 252); INKN = (9, 30, 66); CREAM = (252, 246, 226)

# ───── 底圖畫法（原 board5 / board9-11 的子集）─────
def lay(im, a, c): return im * (1 - a[..., None]) + np.array(c, np.float32) * a[..., None]
def soft(mask, s=.6): return cv2.GaussianBlur(mask.astype(np.float32), (0, 0), S * s)
def grad(stops):
    ys = [p[0] for p in stops]; return np.stack([np.interp(YY, ys, [p[1][i] for p in stops]) for i in range(3)], -1).astype(np.float32)
def tint(base):
    im = board().astype(np.float32); g = im.mean(2); g = g / g.mean(); return np.array(base, np.float32) * (g[..., None] ** 1.05)
def fillchalk(seed, mask, press=1.0):
    r = np.random.default_rng(seed); g = .55 * GRAIN + .75 * ((streak(-38, 46, seed) - .5) * 5)
    a = np.clip(.86 + .10 * press - .20 * g + (field(r, 16 * S) - .5) * .35, 0, 1)
    e = np.clip((cv2.GaussianBlur(mask, (0, 0), S * 1.1) - .45 + (field(r, 2.2 * S) - .5) * .7) * 3 + .4, 0, 1)
    return np.clip(a * e, 0, 1)
def pastel(im, mask, col, seed, press=1.0, al=1.0):
    a = fillchalk(seed, mask.astype(np.float32), press) * al
    c = col if isinstance(col, np.ndarray) else np.array(col, np.float32); a = a[..., None]; return im * (1 - a) + c * a
def curve(m, pts, w, r, k=2):
    q = []
    for (x0, y0), (x1, y1) in zip(pts, pts[1:]):
        n = max(2, int(math.hypot(x1 - x0, y1 - y0) / 3)); q += [(x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n) for i in range(n)]
    rough(m, q + [pts[-1]], w, r, k)
def stroke(im, pts, col, w, seed, k=3, press=1.12):
    r = np.random.default_rng(seed); m = np.zeros((N, N), np.float32); rough(m, pts, w, r, k); return put(im, m, col, seed, press)
def cloud_(im, x, y, w, h, seed, top=CREAM, sh=(132, 184, 214), mid=(196, 222, 232)):
    r = np.random.default_rng(seed); n = max(5, int(w / 11)); C = []
    for i in range(n):
        u = (i + .5) / n * 2 - 1; e = (1 - abs(u) ** 1.8); q = h * (.26 + .30 * e) * r.uniform(.85, 1.2); C.append((x + u * w / 2 * .88, y - h * .62 * e * r.uniform(.55, 1.0), q))
    for i in range(n // 2):
        u = r.uniform(-.45, .45); C.append((x + u * w / 2, y - h * r.uniform(.35, .72), h * r.uniform(.2, .34)))
    def U(dx, dy, k, yb):
        m = np.zeros((N, N), np.float32)
        for a, b, q in C: m = np.maximum(m, (np.hypot(XX - a - dx, (YY - b - dy) * 1.06) < q * k).astype(np.float32))
        return m * (YY < yb)
    wob = y + h * .06 + 2.2 * np.sin(XX / 9 + seed) + 1.3 * np.sin(XX / 4.1)
    im = pastel(im, U(0, 0, 1.0, wob), sh, seed + 1, 1.25); im = pastel(im, U(-h * .03, -h * .08, .90, wob - h * .13), mid, seed + 2, 1.25)
    return pastel(im, U(-h * .05, -h * .13, .80, wob - h * .27), top, seed + 3, 1.5)
def wisp(im, x, y, w, col, seed, k=4):
    r = np.random.default_rng(seed); m = np.zeros((N, N), np.float32); curve(m, [(x - w / 2, y), (x - w * .1, y - 1.6), (x + w / 2, y + .6)], k, r, 2); return put(im, m, col, seed, 1.05)
def over(im, ty=446, seed=11, ky=286, cy=214):
    """刻度、數字、km/h、里程框底、Racing S；字描深藍邊，壓在雲上也看得到"""
    r = np.random.default_rng(seed); f = 'B'
    im = lay(im, np.clip(cv2.GaussianBlur(((np.abs(XX - 240) < 100) & (np.abs(YY - cy) < 62)).astype(np.float32), (0, 0), S * 17), 0, 1) * .45, INKN)
    im = lay(im, cv2.GaussianBlur(((RR > 202) & (np.abs(TH) <= 136.5)).astype(np.float32), (0, 0), S * 1.2) * .93, INKN)
    im = lay(im, soft((np.abs(XX - 241.5) < 64) & (np.abs(YY - 371.5) < 19), 2) * .80, INKN)
    m = np.zeros((N, N), np.float32); rough(m, arc(-.8, 140.6, 201.5), 2.8, r, 2)
    for v in range(0, 141, 10):
        big = v % 20 == 0; rough(m, seg(P(v, 232), P(v + r.normal(0, .15), (208 if big else 220) + r.normal(0, 1.5))), 7 if big else 4.2, r)
    im = put(im, m, W, 21, 1.12); m = np.zeros((N, N), np.float32)
    for v in range(0, 141, 20):
        z = 50.0; a = math.radians(A0 + SPAN * v / VMAX); ro = float(r.normal(0, 2.5))
        while True:
            q = glyph(f, str(v), z, ro, .35); e = (q.width * abs(math.sin(a)) + q.height * abs(math.cos(a))) / 2 / S
            if 195 - 2 * e >= 127 or z < 30: break
            z -= 1.5
        x, y = P(v, 195 - e); text(m, f, str(v), x, y, z, rot=ro, extra=.35)
    text(m, f, 'km/h', 240, ky, 34, extra=-.1); text(m, f, 'Racing S', 240, ty, 37, rot=2, extra=.15)
    k = int(5.2 * S) | 1; o = cv2.GaussianBlur(cv2.dilate(m, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k))), (0, 0), S * 1.1); im = lay(im, np.clip(o * 1.1, 0, 1) * .80, INKN)
    return put(im, m, W, 22, 1.28)
HZ = 322
def scene():
    """只有風景：天空、雲、海、沙灘"""
    im = tint((16, 40, 76)); g = grad([(0, (12, 56, 138)), (180, (18, 78, 166)), (HZ, (70, 154, 214))]); im = pastel(im, YY < HZ + 2, g, 101, 1.35)
    for q in ((136, 70, 104, 28, 3), (346, 78, 112, 32, 14), (80, 208, 72, 30, 25), (402, 206, 70, 27, 36), (140, 298, 74, 17, 47), (338, 300, 80, 18, 58), (72, 318, 60, 13, 69), (410, 318, 60, 12, 70)):
        im = cloud_(im, *q)
    for i, (x, y, w) in enumerate(((240, 64, 40), (192, 114, 26), (292, 116, 30), (116, 222, 40), (368, 220, 36), (196, 308, 30), (288, 309, 30), (94, 274, 26), (388, 274, 26))):
        im = wisp(im, x, y, w, (176, 214, 234), 120 + i, 3)
    im = pastel(im, (YY < HZ + 2) & (YY > HZ - 2 - 4.5 * np.abs(np.sin(XX / 34)) - 1.6 * np.sin(XX / 11)), (54, 100, 148), 71, 1.3)   # 遠山
    sea = grad([(HZ, (22, 98, 158)), (345, (28, 134, 176)), (380, (58, 176, 190)), (428, (150, 218, 212))]); sh = lambda x: 441 - .135 * (x - 60) - 7 * np.sin((x - 40) / 74.)
    im = pastel(im, YY >= HZ, sea, 102, 1.4); im = pastel(im, YY > sh(XX) + 7, grad([(380, (226, 202, 160)), (480, (240, 220, 182))]), 103, 1.5); im = pastel(im, (YY > sh(XX) + 4) & (YY < sh(XX) + 17), (196, 172, 132), 104, 1.0, .75)
    xs = np.arange(6, 476, 3.0)
    im = stroke(im, [(x, sh(x) + 4) for x in xs], FOAM, 9, 81, 5, 1.2); im = stroke(im, [(x, sh(x) - 9 + 2.4 * math.sin(x / 13)) for x in xs], FOAM, 3.6, 82); im = stroke(im, [(x, sh(x) - 21 + 3 * math.sin(x / 19 + 1)) for x in xs], (198, 236, 232), 2.4, 83, 2)
    for i, (y, a, b) in enumerate(((330, 150, 220), (333, 280, 345), (341, 60, 110), (344, 340, 420), (352, 206, 280))):
        im = stroke(im, [(x, y + 1.2 * math.sin(x / 8)) for x in np.arange(a, b, 3.0)], (168, 224, 226), 1.9, 90 + i, 1)
    return im
def beach(): return over(scene())

# ───── 會動的元件（原 board5.cell / spr）：車速數字、時間 ─────
def cell(s, w, h, size, seed, press=1.1, extra=.6):
    m = np.zeros((N, N), np.float32); text(m, 'B', s, 240, 240, size, extra=extra); a = chalk(m, seed, press)
    a = cv2.resize(a, (480, 480), interpolation=cv2.INTER_AREA); return a[240 - h // 2:240 - h // 2 + h, 240 - w // 2:240 - w // 2 + w]
def spr(im, mask, x, y, w, h, col, levels):
    a = np.round(np.clip(mask, 0, 1) * (levels - 1)) / (levels - 1); im[y:y + h, x:x + w] = im[y:y + h, x:x + w] * (1 - a[..., None]) + np.array(col, np.float32) * a[..., None]
def whitecell(c, w, h, size, seed):
    mm = np.zeros((N, N), np.float32); text(mm, 'B', c, 240, 240, size, extra=1.2); a = chalk(mm, seed, 1.5)
    a = cv2.resize(a, (480, 480), interpolation=cv2.INTER_AREA)[240 - h // 2:240 - h // 2 + h, 240 - w // 2:240 - w // 2 + w]
    img = np.zeros((h, w, 4), np.uint8); img[..., :3] = 255; img[..., 3] = np.clip(a * 255, 0, 255).astype(np.uint8); return img

# ───── 產出 26 個檔 ─────
def main():
    OUT = os.path.join(HERE, 'out'); os.makedirs(OUT, exist_ok=True); man = {}
    bg = np.clip(small(beach(), 480), 0, 255).astype(np.uint8)
    Image.fromarray(bg).save(OUT + '/BG_kmh_4_140.jpg', quality=88); man['BG_kmh_4_140.jpg'] = 'Default_Dashboard/BG_kmh_4_140.jpg'
    digA = {}
    for d in range(10):
        a = cell(str(d), 64, 90, 86, 70 + d, 1.35, 1.0); digA[d] = a
        np.clip(a * 255, 0, 255).astype(np.uint8).tofile(OUT + '/speed_digit_%d-fs8.raw' % d); man['speed_digit_%d-fs8.raw' % d] = 'Default_Dashboard/speed_digit_%d-fs8.raw' % d
    # 弧線：整條 L4、位移 (6,6)、高位元組在左；儀表照車速露出 0..現在
    r = np.random.default_rng(5); m = np.zeros((N, N), np.float32); rough(m, arc(0, 140, 217.8), 25, r, 6)
    arcN = chalk(m, 31, 1.3) * (RR > 204) * (RR < 231.5)
    arc480 = cv2.resize(arcN.astype(np.float32), (480, 480), interpolation=cv2.INTER_AREA); arcCrop = arc480[6:405, 6:476]
    q = np.clip(np.round(arcCrop * 15), 0, 15).astype(np.uint8); packed = (q[:, 0::2] << 4) | q[:, 1::2]
    packed.astype(np.uint8).tofile(OUT + '/speed_indicator_full-fs8.raw'); man['speed_indicator_full-fs8.raw'] = 'Default_Dashboard/speed_indicator_full-fs8.raw'
    tdA = {}
    for d in range(10):
        im = whitecell(str(d), 14, 20, 21, 90 + d); tdA[d] = im; Image.fromarray(im, 'RGBA').save(OUT + '/time_digit_%d.png' % d); man['time_digit_%d.png' % d] = 'Default_Dashboard/time_digit_%d.png' % d
    cola = np.zeros((20, 8), np.uint8)
    for cy in (6, 14): cv2.circle(cola, (3, cy), 1, 255, -1, cv2.LINE_AA)
    col = np.zeros((20, 8, 4), np.uint8); col[..., :3] = 255; col[..., 3] = cola; Image.fromarray(col, 'RGBA').save(OUT + '/time_delimiter.png'); man['time_delimiter.png'] = 'Default_Dashboard/time_delimiter.png'
    # 原本的 km/h 貼圖、K 標誌、指針：改成透明/全 0，蓋掉（都畫進底圖了）
    Image.fromarray(np.zeros((14, 50, 4), np.uint8), 'RGBA').save(OUT + '/kmh.png'); man['kmh.png'] = 'Default_Dashboard/kmh.png'
    Image.fromarray(np.zeros((32, 60, 4), np.uint8), 'RGBA').save(OUT + '/KC_logo.png'); man['KC_logo.png'] = 'Default_Dashboard/KC_logo.png'
    np.zeros(2880, np.uint8).tofile(OUT + '/needle'); man['needle'] = 'Default_Dashboard/needle'
    json.dump(man, open(OUT + '/filemap.json', 'w'), ensure_ascii=False, indent=0)
    # 預覽：照儀表拼法合成（弧線露出 0..speed 染天藍、車速數字天藍、時間白）
    gy, gx = np.mgrid[:480, :480].astype(np.float32); th480 = np.degrees(np.arctan2(gx - 240, -(gy - 240)))
    def compose(speed, clock='19:26'):
        im = bg.astype(np.float32)
        amask = np.zeros((480, 480), np.float32); amask[6:405, 6:476] = arcCrop   # 弧線強度（和寫進檔案的同一份）
        amask = amask * (th480 <= A0 + SPAN * speed / VMAX) * (th480 >= -135.5)
        a = amask[..., None]; im = im * (1 - a) + np.array(SKY, np.float32) * a
        s = str(speed); x = {1: 208, 2: 176, 3: 144}[len(s)]
        for i, c in enumerate(s): spr(im, digA[int(c)], x + 64 * i, 172, 64, 90, SKY, 256)
        X = 204
        for c in clock:
            if c == ':': spr(im, col[..., 3] / 255., X, 128, 8, 20, (240, 240, 240), 16); X += 8
            else: spr(im, tdA[int(c)][..., 3] / 255., X, 128, 14, 20, (240, 240, 240), 16); X += 14
        p = Image.fromarray(np.clip(im, 0, 255).astype(np.uint8)).resize((1440, 1440), Image.LANCZOS); dd = ImageDraw.Draw(p)
        dd.rectangle((184 * 3, 358 * 3, 299 * 3, 385 * 3), outline=(255, 255, 255), width=4)
        fo = ImageFont.truetype('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf', 52)
        for i, c in enumerate('016512'): dd.text(((191 + 18 * i) * 3 + 6, 358 * 3 + 8), c, font=fo, fill=(255, 255, 255))
        return np.asarray(p)
    c = Image.new('RGB', (900, 1180), (18, 18, 20)); dd = ImageDraw.Draw(c)
    disc(c, dd, cv2.resize(compose(65), (820, 820)), 40, 60, 820)
    for i, sp in enumerate((0, 108)): disc(c, dd, cv2.resize(compose(sp), (400, 400)), 40 + i * 440, 900, 400)
    t = ImageFont.truetype('/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc', 34, index=3)
    dd.text((40, 18), '儀表拼出來的樣子（左下 0、右下 108）', font=t, fill=(240, 240, 235)); c.save(OUT + '/預覽.png')
    print('輸出', len(man), '個檔到', OUT)
    return man

if __name__ == '__main__':
    main()
