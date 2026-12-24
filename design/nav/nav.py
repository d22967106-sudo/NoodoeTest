"""導航時儀表上的圖：在電腦上先畫樣張，定稿後照著寫進 Sources/Painter.swift
用法：nav.py 圖檔資料夾（要有 draw.sqlite、tiles.tar）輸出.png"""
import math, sqlite3, struct, sys, zlib, os
import cairocffi as C
import pangocffi, pangocairocffi
DATA, OUT = sys.argv[1], sys.argv[2]
db = sqlite3.connect(os.path.join(DATA, 'draw.sqlite')); SIZE = [0.01, 0.1, 1, 0.1, 1]; memo = {}
K = 'water land green edge road fast route arrow rim pin page ink sub line out trim'.split()
def skin(v): return dict(zip(K, [((h >> 16 & 255) / 255, (h >> 8 & 255) / 255, (h & 255) / 255) for h in v]))
DAY = skin([0xC4D8DE, 0xEEDFCC, 0xDDDCB4, 0xD9C3A8, 0xFFFFFF, 0xE3CDB3, 0xE0A468, 0x6E3209, 0xFFFBF5, 0xC4935F, 0xFBF6EF, 0x3A2618, 0x7D6450, 0xE5D3BF, 0xFFFFFF, 0x6E3209])
NIGHT = skin([0x1D2B30, 0x2B1D13, 0x2F2B18, 0x1A100A, 0x5A4230, 0x412E20, 0x9A5B28, 0xFFD08F, 0x1A100A, 0xEBC9A0, 0x1C110A, 0xEBC9A0, 0xC9AB8C, 0x4A3524, 0x000000, 0x1A100A])
def cell(z, x, y):
    k = z * 10_000_000_000 + y * 100_000 + x
    if k not in memo:
        r = db.execute('SELECT data FROM cell WHERE id=?', (k,)).fetchone(); memo[k] = zlib.decompress(r[0], -15) if r else b''
    return memo[k]
class Lens:
    def __init__(s, at, up, mpp, o, n):
        s.mpp, s.o, s.n, s.la, s.lo = mpp, o, n, at[0], at[1]; s.kx = 111320 * math.cos(math.radians(at[0])) / mpp; s.ky = 110570 / mpp; s.cu, s.su = math.cos(math.radians(up)), math.sin(math.radians(up))
    def px(s, la, lo):
        x, y = (lo - s.lo) * s.kx, (la - s.la) * s.ky; return s.o[0] + x * s.cu - y * s.su, s.o[1] - (x * s.su + y * s.cu)
    def box(s):
        r = math.hypot(s.o[0] - s.n / 2, s.o[1] - s.n / 2) + s.n / 2; return s.la - r / s.ky, s.lo - r / s.kx, s.la + r / s.ky, s.lo + r / s.kx
def load(v, z, want):
    q = SIZE[z]; s, w, n, e = v.box(); g = {}
    for y in range(math.floor(s / q), math.floor(n / q) + 1):
        for x in range(math.floor(w / q), math.floor(e / q) + 1):
            d = cell(z, x, y); i = 0
            if not d: continue
            o, E, N = v.px(y * q, x * q), v.px(y * q, x * q + q), v.px(y * q + q, x * q)
            ax, ay, bx, by = (E[0] - o[0]) / 8192, (E[1] - o[1]) / 8192, (N[0] - o[0]) / 8192, (N[1] - o[1]) / 8192
            while i + 3 <= len(d):
                c, m = d[i], d[i + 1] | d[i + 2] << 8; i += 3
                if i + 4 * m > len(d): break
                if want(c):
                    p = struct.unpack_from(f'<{2 * m}h', d, i); g.setdefault(c, []).append([(o[0] + p[j] * ax + p[j + 1] * bx, o[1] + p[j] * ay + p[j + 1] * by) for j in range(0, 2 * m, 2)])
                i += 4 * m
    return g
def line(c, l):
    c.move_to(*l[0])
    for p in l[1:]: c.line_to(*p)
def ground(c, v, k, z, w, land=3):
    c.set_source_rgb(*k['water']); c.paint()
    def fill(ls, col):
        c.set_source_rgb(*k[col])
        for l in ls or []: line(c, l); c.close_path(); c.fill()
    fill(load(v, land, lambda t: t == 7).get(7), 'land')
    g = load(v, z, lambda t: t > 5 or t in w); fill(g.get(9), 'green'); fill(g.get(8), 'water'); fill(g.get(7), 'land'); c.set_line_join(C.LINE_JOIN_ROUND)
    def roads(i, wide, col, cap):
        if i not in g: return
        c.set_source_rgb(*k[col]); c.set_line_width(wide); c.set_line_cap(cap)
        for l in g[i]: line(c, l)
        c.stroke()
    roads(6, max(2, 8 / v.mpp), 'water', C.LINE_CAP_ROUND)
    if 0 in w: roads(0, w[0], 'fast', C.LINE_CAP_ROUND)
    L = [i for i in (5, 4, 3, 2, 1) if i in w]
    for i in L:
        if w[i] >= 4: roads(i, w[i] + 2.4, 'edge', C.LINE_CAP_BUTT)
    for i in L: roads(i, w[i], 'road', C.LINE_CAP_ROUND)
def clean(q, d=2.5):
    if not q: return q
    o = [q[0]]
    for p in q[1:]:
        if math.dist(p, o[-1]) >= d: o.append(p)
    if q[-1] != o[-1]:
        if len(o) > 1: o[-1] = q[-1]
        else: o.append(q[-1])
    return o
def stroke(c, q, w, col, cap=C.LINE_CAP_ROUND):
    if len(q) < 2: return
    c.set_source_rgb(*col); c.set_line_width(w); c.set_line_join(C.LINE_JOIN_ROUND); c.set_line_cap(cap); line(c, q); c.stroke()
def smooth(q, r):
    """把折角磨圓：每個角往兩邊各退 r，用曲線接起來"""
    if len(q) < 3: return q
    o = [q[0]]
    for a, b, d in zip(q, q[1:], q[2:]):
        u, w = math.dist(a, b), math.dist(b, d); m = min(r, u / 2, w / 2)
        if m < 1: o.append(b); continue
        p, e = (b[0] + (a[0] - b[0]) * m / u, b[1] + (a[1] - b[1]) * m / u), (b[0] + (d[0] - b[0]) * m / w, b[1] + (d[1] - b[1]) * m / w)
        for t in (0, .25, .5, .75, 1): o.append(((1 - t) ** 2 * p[0] + 2 * t * (1 - t) * b[0] + t * t * e[0], (1 - t) ** 2 * p[1] + 2 * t * (1 - t) * b[1] + t * t * e[1]))
    return o + [q[-1]]
def arrow(c, q, k, w, rim=None, col='arrow'):
    if len(q) < 2: return
    rim = max(3, w * .13) if rim is None else rim; n, wide = w * 1.5, w * 2.35; tip = q[-1]; r = list(q); s = 0
    while len(r) > 1:
        a, b = r[-1], r[-2]; d = math.dist(a, b)
        if s + d >= n: m = (n - s) / d; r[-1] = (a[0] + (b[0] - a[0]) * m, a[1] + (b[1] - a[1]) * m); break
        s += d; r.pop()
    b = r[-1]; m = max(.01, math.dist(tip, b)); ux, uy = (tip[0] - b[0]) / m, (tip[1] - b[1]) / m; base = (tip[0] - ux * n, tip[1] - uy * n); body = r + [(base[0] + ux * 2, base[1] + uy * 2)]
    def head(g, cl):
        h = wide / 2 + g * 1.4; c.move_to(tip[0] + ux * g * 1.5, tip[1] + uy * g * 1.5); c.line_to(base[0] - uy * h - ux * g, base[1] + ux * h - uy * g); c.line_to(base[0] + uy * h - ux * g, base[1] - ux * h - uy * g); c.close_path()
        c.set_source_rgb(*cl); c.set_line_join(C.LINE_JOIN_ROUND); c.set_line_width(w * .16); c.fill_preserve(); c.stroke()
    stroke(c, body, w + rim * 2, k['rim'], C.LINE_CAP_ROUND); head(rim, k['rim']); stroke(c, body, w, k[col], C.LINE_CAP_ROUND); head(0, k[col])
def pin(c, p, k, z, via=False):
    """目的地：奶茶色、深色邊；中繼點用箭頭的顏色"""
    o = (p[0], p[1] - 24 * z)
    def path(): c.new_path(); c.arc(o[0], o[1], 13 * z, math.pi * 5 / 6, math.pi / 6); c.line_to(*p); c.close_path()
    c.set_line_join(C.LINE_JOIN_ROUND)
    if not via: path(); c.set_source_rgb(*k['rim']); c.set_line_width(4.3 * z); c.stroke()
    path(); c.set_source_rgb(*k['arrow' if via else 'pin']); c.fill_preserve(); c.set_source_rgb(*k['rim' if via else 'trim']); c.set_line_width((2.5 if via else 1.7) * z); c.stroke()
    c.arc(o[0], o[1], 5 * z, 0, 7); c.set_source_rgb(*k['rim']); c.fill()
def text(c, s, x, y, size, col, bold=True, most=None, align=.5):
    while True:
        lay = pangocairocffi.create_layout(c); lay.font_description = f = pangocffi.FontDescription(); f.family = 'Noto Sans CJK TC'; f.weight = 700 if bold is True else (400 if not bold else bold); f.set_absolute_size(pangocffi.units_from_double(size)); lay.font_description = f; lay.text = s
        w, h = [pangocffi.units_to_double(v) for v in lay.get_size()]
        if most is None or w <= most or size < 8: break
        size *= max(.6, most / w) * .995
    c.move_to(x - w * align, y - h / 2); c.set_source_rgb(*col); pangocairocffi.show_layout(c, lay); return w
def rr(c, x, y, w, h, r):
    c.new_path(); c.arc(x + w - r, y + r, r, -math.pi / 2, 0); c.arc(x + w - r, y + h - r, r, 0, math.pi / 2); c.arc(x + r, y + h - r, r, math.pi / 2, math.pi); c.arc(x + r, y + r, r, math.pi, math.pi * 1.5); c.close_path()
# ---- 路線
class Track:
    def __init__(s, L, turns):
        s.l = L; s.s = [0]
        for a, b in zip(L, L[1:]): s.s.append(s.s[-1] + math.hypot((a[0] - b[0]) * 110570, (a[1] - b[1]) * 111320 * math.cos(math.radians(a[0]))))
        s.total = s.s[-1]; s.turns = [(s.s[b], t) for t, b in turns] + [(s.total, 4)]
    def point(s, d):
        import bisect
        d = min(max(d, 0), s.total); i = min(max(bisect.bisect_right(s.s, d) - 1, 0), len(s.s) - 2); w = s.s[i + 1] - s.s[i]; k = (d - s.s[i]) / w if w else 0
        a, b = s.l[i], s.l[i + 1]; return a[0] + (b[0] - a[0]) * k, a[1] + (b[1] - a[1]) * k
    def heading(s, a, b):
        p, q = s.point(a), s.point(b); return math.degrees(math.atan2((q[1] - p[1]) * math.cos(math.radians(p[0])), q[0] - p[0]))
    def part(s, a, b): a, b = max(0, a), min(max(a, b), s.total); return [s.point(a)] + [p for p, d in zip(s.l, s.s) if a < d < b] + [s.point(b)]
N = 265
def disc(k, draw):
    f = C.ImageSurface(C.FORMAT_ARGB32, N, N); c = C.Context(f); c.arc(N / 2, N / 2, N / 2, 0, 7); c.clip(); draw(c); return f
def turn(t, i, stage, k, hook=False):
    """轉彎圖：stage 1＝遠、2＝近。箭頭粗 27／38"""
    s, y = t.turns[i]; half = N / 2; least = 118 if stage == 1 else 80 if y == 26 else 56; join = 220 if stage == 1 else 75; last, j, n = s, i, 1
    while y != 4 and n < 3 and j + 1 < len(t.turns) and t.turns[j + 1][1] != 4 and t.turns[j + 1][0] - last <= join and t.turns[j + 1][0] - s <= join * 1.7: j += 1; last = t.turns[j][0]; n += 1
    frm = t.turns[i - 1][0] + 3 if i else 0; up = t.heading(max(s - 32, min(frm, s - 7)), s - 2) if s > 8 else t.heading(s, s + 20); c0 = t.point(s); v = Lens(c0, up, least / half, (half, half), N)
    if last > s:
        w = Lens(c0, up, 1, (0, 0), N); q = [w.px(*p) for p in t.part(s - least * .35, last + least * .45)]; xs, ys = [p[0] for p in q], [p[1] for p in q]; cx, cy = (min(xs) + max(xs)) / 2, (min(ys) + max(ys)) / 2
        m = max(least, max(math.hypot(p[0] - cx, p[1] - cy) for p in q) * 1.12) / half; v = Lens(c0, up, m, (half - cx / m, half - cy / m), N)
    z = min(1.25, max(.62, (.98 / v.mpp) ** .42)); sh = 27 if stage == 1 else 38
    if last > s: sh = min(sh, 30 if stage == 2 else 24)
    if y == 26: sh = 26
    same = y in (12, 13); dx = (-23 if y == 13 else 23) * (1.6 if stage == 2 else 1.2) if same else 0
    def ln(a, b):
        if not dx or b <= s: return clean([v.px(*p) for p in t.part(a, b)])
        return clean(([(p[0] - dx, p[1]) for p in (v.px(*q) for q in t.part(a, s))] if a < s else []) + [(p[0] + dx, p[1]) for p in (v.px(*q) for q in t.part(max(a, s), b))])
    def draw(c):
        ground(c, v, k, 0, {1: 20 * z, 2: 18 * z, 3: 15 * z, 4: 11 * z, 0: 15 * z} if stage == 2 else {1: 17 * z, 2: 16 * z, 3: 14 * z, 4: 10 * z, 5: 5 * z, 0: 15 * z})
        r = smooth(ln(s - 800, last + 800), sh * .55); stroke(c, r, sh + 11, k['edge']); stroke(c, r, sh + 6, k['route'])
        if y == 4: pin(c, v.px(*t.point(t.total)), k, 3.5); return
        far = (max(72, 110 / v.mpp) if y == 26 else 74 + sh * .9); q = ln(s - (112 if stage == 2 else 92) * v.mpp, last + far * v.mpp); less = far - (min(t.total, last + far * v.mpp) - last) / v.mpp
        if less > 1 and len(q) > 1: p, o = q[-1], q[-2]; d = max(.01, math.dist(p, o)); q[-1] = (p[0] + (p[0] - o[0]) / d * less, p[1] + (p[1] - o[1]) / d * less)
        arrow(c, smooth(q, sh * .55), k, sh)
        e = v.px(*t.point(t.total)); tip = q[-1]
        if math.dist(e, tip) > 40: pin(c, e, k, 1.5)
        if hook: pill(c, '兩段左轉', half, 34, k)
    return disc(k, draw)
def pill(c, s, x, y, k, size=28):
    lay = pangocairocffi.create_layout(c); f = pangocffi.FontDescription(); f.family = 'Noto Sans CJK TC'; f.weight = 700; f.set_absolute_size(pangocffi.units_from_double(size)); lay.font_description = f; lay.text = s; w = pangocffi.units_to_double(lay.get_size()[0]) + 28; h = size * 1.45
    rr(c, x - w / 2, y - h / 2, w, h, h / 2); c.set_source_rgb(*k['ink']); c.fill(); text(c, s, x, y - 1, size, k['page'])
SH = {15: [(0, 62), (0, -20), (-74, -20)], 10: [(0, 62), (0, -20), (74, -20)], 16: [(0, 62), (0, 8), (-52, -52)], 9: [(0, 62), (0, 8), (52, -52)], 14: [(0, 60), (0, -18), (-46, 34)], 11: [(0, 60), (0, -18), (46, 34)],
      13: [(26, 60), (26, -14), (14, -34), (-8, -34), (-22, -14), (-22, 44)], 12: [(-26, 60), (-26, -14), (-14, -34), (8, -34), (22, -14), (22, 44)], 0: [(0, 66), (0, -66)]}
WORD = {15: '左轉', 10: '右轉', 16: '靠左前', 9: '靠右前', 14: '左後轉', 11: '右後轉', 12: '迴轉', 13: '迴轉', 26: '圓環', 19: '靠左', 18: '靠右', 4: '目的地', 99: '中繼點', 0: '直走'}
def glyph(c, y, x0, y0, z, k, w=24, rim=0):
    """小箭頭；z＝大小，60 單位＝一半高"""
    q = SH.get(y, SH[0]); xs, ys = [a for a, _ in q], [b for _, b in q]; cx, cy = (min(xs) + max(xs)) / 2, (min(ys) + max(ys)) / 2; arrow(c, smooth([(x0 + (a - cx) * z, y0 + (b - cy) * z) for a, b in q], 14 * z), k, w * z, rim=rim)
def straight(nxt, k):
    """離下一個彎 500 公尺以上：大大的直走，下面寫接著怎麼轉"""
    def draw(c):
        c.set_source_rgb(*k['land']); c.paint(); c.set_source_rgb(*k['road']); c.set_line_width(92); c.move_to(N / 2, 300); c.line_to(N / 2, -30); c.stroke()
        arrow(c, [(N / 2, 196), (N / 2, 24)], k, 46)
        h = 66; c.rectangle(0, N - h, N, h); c.set_source_rgb(*k['ink']); c.fill()
        if nxt in (4, 99): text(c, '接著到' + ('了' if nxt == 4 else '中繼點'), N / 2, N - h / 2 - 5, 27, k['page'], most=170)
        else:
            text(c, '接著', N / 2 + 2, N - h / 2 - 6, 28, k['page'], align=1); glyph(c, nxt, N / 2 + 34, N - h / 2 - 5, .42, dict(k, arrow=k['page']))
    return disc(k, draw)
def card(kind, k, n=1):
    def draw(c):
        c.set_source_rgb(*k['land']); c.paint()
        if kind == 'end':
            pin(c, (N / 2, 190), k, 4.3); text(c, '目的地', N / 2, 222, 34, k['ink'])
        if kind == 'via':
            pin(c, (N / 2, 190), k, 4.3, True); c.arc(N / 2, 190 - 24 * 4.3, 36, 0, 7); c.set_source_rgb(*k['rim']); c.fill(); text(c, str(n), N / 2, 190 - 24 * 4.3 - 1, 54, k['arrow']); text(c, '中繼點', N / 2, 222, 34, k['ink'])
        if kind == 'done':
            c.arc(N / 2, 112, 66, 0, 7); c.set_source_rgb(*k['arrow']); c.fill(); c.set_source_rgb(*k['rim']); c.set_line_width(17); c.set_line_cap(C.LINE_CAP_ROUND); c.set_line_join(C.LINE_JOIN_ROUND); c.move_to(N / 2 - 31, 114); c.line_to(N / 2 - 8, 137); c.line_to(N / 2 + 33, 90); c.stroke(); text(c, '到了', N / 2, 213, 46, k['ink'])
        if kind == 'again':
            c.set_line_width(22); c.set_line_cap(C.LINE_CAP_BUTT); c.set_source_rgb(*k['arrow']); c.arc(N / 2, 108, 48, math.radians(-50), math.radians(225)); c.stroke()
            a = math.radians(-50); p = (N / 2 + 48 * math.cos(a), 108 + 48 * math.sin(a)); u = (math.sin(a), -math.cos(a)); q = (math.cos(a), math.sin(a)); c.move_to(p[0] + u[0] * 36, p[1] + u[1] * 36); c.line_to(p[0] + q[0] * 29, p[1] + q[1] * 29); c.line_to(p[0] - q[0] * 29, p[1] - q[1] * 29); c.close_path(); c.fill(); text(c, '換路線中', N / 2, 213, 38, k['ink'])
    return disc(k, draw)
def top(word, k, then=None):
    """上條 265×92：動作，字高 50"""
    f = C.ImageSurface(C.FORMAT_ARGB32, 265, 92); c = C.Context(f); rr(c, 18, 24, 229, 62, 31); c.set_source_rgb(*k['arrow']); c.fill(); cc = k['rim']
    if then: w = 74; text(c, word, 100, 54, 44, cc, most=118); rr(c, 164, 33, 74, 44, 22); c.set_source_rgb(*k['rim']); c.fill(); glyph(c, then, 201, 55, .27, k, w=27)
    else: text(c, word, 132.5, 54, 48, cc, most=205)
    return f
def bottom(eta, left, k):
    """下條 251×77：幾點到、還剩多少"""
    f = C.ImageSurface(C.FORMAT_ARGB32, 251, 77); c = C.Context(f); rr(c, 1, 5, 249, 68, 22); c.set_source_rgb(*k['page']); c.fill_preserve(); c.set_source_rgb(*k['line']); c.set_line_width(2); c.stroke()
    z = 1.0; m = C.Context(C.ImageSurface(C.FORMAT_ARGB32, 1, 1)); w = [text(m, eta + ' 到', 0, 0, 33, k['ink']), text(m, left, 0, 0, 29, k['ink'])]; z = min(1, 206 / sum(w)); x = 125.5 - (sum(w) * z + 22) / 2
    text(c, eta + ' 到', x, 38, 33 * z, k['ink'], align=0); c.move_to(x + w[0] * z + 11, 25); c.line_to(x + w[0] * z + 11, 53); c.stroke(); text(c, left, x + w[0] * z + 22, 38, 29 * z, k['ink'], align=0); return f
def dash(pic, k, up=None, down=None, note=''):
    f = C.ImageSurface(C.FORMAT_ARGB32, 480, 520); c = C.Context(f); c.arc(240, 240, 240, 0, 7); c.set_source_rgb(*k['out']); c.fill_preserve(); c.set_source_rgb(.55, .55, .55); c.set_line_width(2); c.stroke(); c.save(); c.arc(240, 240, 239, 0, 7); c.clip()
    for g, x, y in ((pic, 107.5, 107.5), (up, 107.5, 15.5), (down, 114.5, 372.5)):
        if g: c.set_source_surface(g, x, y); c.paint()
    c.set_source_rgba(.5, .5, .5, .55)
    for x, s in ((54, '原廠\n箭頭'), (426, '原廠\n距離')):
        c.set_dash([5, 5]); c.set_line_width(1.5); rr(c, x - 38, 196, 76, 88, 12); c.stroke(); c.set_dash([])
        for a, b in enumerate(s.split('\n')): text(c, b, x, 226 + a * 28, 20, (.5, .5, .5))
    c.restore(); text(c, note, 240, 501, 25, (.2, .2, .2)); return f
def png(f):
    import io
    b = io.BytesIO(); f.write_to_png(b); return len(b.getvalue())
