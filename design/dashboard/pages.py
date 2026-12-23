"""沙灘風「自訂頁」示意圖：時速頁＋時鐘頁。用法：python3 pages.py → out/自訂頁.png
位置照專案交接的「頁面格式」：車速、時分由儀表置中在 (240,240)；弧線半徑 204–231、單一顏色；里程 6 格的位置可以自訂"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from skin_gen import *

def ink(im, m, col, seed, press=1.25):
    """粉筆字加深藍邊，壓在雲或海上也看得清楚"""
    k = int(5.2 * S) | 1
    o = cv2.GaussianBlur(cv2.dilate(m, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k))), (0, 0), S * 1.1)
    return put(lay(im, np.clip(o * 1.1, 0, 1) * .80, INKN), m, col, seed, press)

def speed_page(bg, speed, odo):
    im = over(bg, ky=313, cy=240)
    # 里程框畫在底圖上，數字用自己的粉筆字
    m = np.zeros((N, N), np.float32); r = np.random.default_rng(7); x0, x1, y0, y1 = 178, 302, 352, 390
    for p, q in (((x0 - 2, y0 + 1), (x1 + 2, y0 - 1)), ((x1, y0 - 3), (x1 + 1, y1 + 2)), ((x1 + 2, y1), (x0 - 2, y1 + 1)), ((x0, y1 + 2), (x0 + 1, y0 - 2))):
        rough(m, seg(p, q, 16), 3.0, r, 2)
    text(m, 'B', odo, 240, 371, 32, extra=.1, cells=18.8); im = put(im, m, W, 34, 1.22)
    # 會動的弧線由儀表畫，只有單一顏色，沒有粉筆顆粒
    a = np.clip((RR - 204) * S + .5, 0, 1) * np.clip((231 - RR) * S + .5, 0, 1) * (TH >= -135) * (TH <= A0 + SPAN * speed / VMAX)
    im = lay(im, cv2.GaussianBlur(a.astype(np.float32), (0, 0), S * .3), SKY)
    m = np.zeros((N, N), np.float32); text(m, 'B', str(speed), 240, 240, 104, extra=1.0); return put(im, m, SKY, 33, 1.35)

def clock_page(bg, t, date, week):
    im = lay(bg, np.exp(-(((XX - 240) / 175) ** 2 + ((YY - 236) / 92) ** 2) ** 1.6) * .42, INKN)
    m = np.zeros((N, N), np.float32); clock_(m, 'B', t, 240, 240, 116); im = ink(im, m, W, 41, 1.35)
    m = np.zeros((N, N), np.float32); text(m, 'B', date, 240, 158, 48, extra=.3); text(m, 'B', week, 240, 332, 44, extra=.2)
    text(m, 'B', 'Racing S', 240, 446, 37, rot=2, extra=.15); return ink(im, m, W, 42)

if __name__ == '__main__':
    bg = scene(); n = 760; c = Image.new('RGB', (1640, 900), (18, 18, 20)); d = ImageDraw.Draw(c)
    t = ImageFont.truetype('/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc', 44, index=3)
    for i, (s, im) in enumerate((('時速頁', speed_page(bg.copy(), 65, '024049')), ('時鐘頁', clock_page(bg.copy(), '19:26', '12/23', 'Wed')))):
        x, y = 30 + i * 820, 100; disc(c, d, small(im, n), x, y, n); w = d.textlength(s, font=t); d.text((x + n / 2 - w / 2, 18), s, font=t, fill=(240, 240, 235))
    os.makedirs(os.path.join(HERE, 'out'), exist_ok=True); c.save(os.path.join(HERE, 'out', '自訂頁.png'))
    # 給官方 App「背景」用的底圖：只有風景、刻度、km/h、字樣，不含會動的東西
    Image.fromarray(small(over(scene(), ky=313, cy=240), 960)).save(os.path.join(HERE, 'out', '沙灘時速頁底圖.png'))
