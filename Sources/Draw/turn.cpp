// 轉彎圖的畫圖核心。單位：地面公尺，轉彎點 (0,0)、車頭朝 +y；最後才斜看投影成 265×265
#include "turn.h"
#include "clipper2/clipper.engine.h"
#include "clipper2/clipper.offset.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <functional>
#include <map>
#include <set>
#include <unordered_map>
#include <vector>
#include <zlib.h>
#ifdef NT_TIME
#include <chrono>
#include <cstdio>
#endif

using namespace Clipper2Lib;
namespace {
constexpr double PI = 3.14159265358979323846, N = NT_SIDE, H = N / 2;
constexpr double W_FAST = 4.9, W_ROUTE = 8.3, W_ARROW = 6.25, HEAD_W = 15.8 * 1.12, HEAD_L = 15.4 * 1.12;
constexpr int SS = 4;                       // 放大 4 倍畫，再縮回來

// ───── 向量、折線 ─────
struct V { double x = 0, y = 0; };
inline V operator+(V a, V b) { return {a.x + b.x, a.y + b.y}; }
inline V operator-(V a, V b) { return {a.x - b.x, a.y - b.y}; }
inline V operator*(V a, double k) { return {a.x * k, a.y * k}; }
inline double len(V a) { return std::sqrt(a.x * a.x + a.y * a.y); }
inline double dist(V a, V b) { return len(a - b); }
inline double pmod(double a, double m) { double r = std::fmod(a, m); return r < 0 ? r + m : r; }
inline double bear(V a, V b) { return std::atan2(b.x - a.x, b.y - a.y) * 180 / PI; }
inline double dang(double a, double b) { return std::fabs(pmod(a - b + 90, 180) - 90); }      // 不分來回
inline double diff(double a, double b) { return std::fabs(pmod(a - b + 180, 360) - 180); }
inline double rad(double a) { return a * PI / 180; }
typedef std::vector<V> L;
inline double segd(V p, V a, V b, double *t = nullptr) {
    V d = b - a; double q = d.x * d.x + d.y * d.y, k = q > 0 ? std::max(0., std::min(1., ((p.x - a.x) * d.x + (p.y - a.y) * d.y) / q)) : 0;
    if (t) *t = k;
    return dist(p, a + d * k);
}
struct Poly {                               // 折線＋沿路距離
    L p; std::vector<double> s; double x0 = 1e18, y0 = 1e18, x1 = -1e18, y1 = -1e18;
    Poly() {}
    explicit Poly(L q) : p(std::move(q)) {
        s.resize(p.size()); double t = 0;
        for (size_t i = 0; i < p.size(); i++) { if (i) t += dist(p[i], p[i - 1]); s[i] = t; x0 = std::min(x0, p[i].x); x1 = std::max(x1, p[i].x); y0 = std::min(y0, p[i].y); y1 = std::max(y1, p[i].y); }
    }
    double total() const { return s.empty() ? 0 : s.back(); }
    V at(double d) const {
        if (d <= 0) return p[0];
        if (d >= s.back()) return p.back();
        size_t i = std::upper_bound(s.begin(), s.end(), d) - s.begin(); double m = s[i] - s[i - 1];
        return m > 0 ? p[i - 1] + (p[i] - p[i - 1]) * ((d - s[i - 1]) / m) : p[i];
    }
    double near(V q, double *z = nullptr) const {
        double b = 1e18, k;
        if (p.size() == 1) { if (z) *z = 0; return dist(q, p[0]); }
        for (size_t i = 0; i + 1 < p.size(); i++) { double d = segd(q, p[i], p[i + 1], &k); if (d < b) { b = d; if (z) *z = s[i] + (s[i + 1] - s[i]) * k; } }
        return b;
    }
    double where(V q) const { double z = 0; near(q, &z); return z; }
    double head(double z, double r) const { V a = at(z - r), b = at(z + r); return dist(a, b) < 1e-9 ? 999 : bear(a, b); }
    L sub(double a, double b) const { a = std::max(0., a); b = std::min(total(), b); L o{at(a)}; for (size_t i = 0; i < p.size(); i++) if (s[i] > a + 1e-9 && s[i] < b - 1e-9) o.push_back(p[i]); if (b > a) o.push_back(at(b)); return o; }
    bool far(const Poly &o, double r) const { return x0 - r > o.x1 || o.x0 - r > x1 || y0 - r > o.y1 || o.y0 - r > y1; }
    bool far(V q, double r) const { return q.x < x0 - r || q.x > x1 + r || q.y < y0 - r || q.y > y1 + r; }
};
inline double length(const L &p) { double t = 0; for (size_t i = 1; i < p.size(); i++) t += dist(p[i], p[i - 1]); return t; }
L fine(const L &l, double step) {
    L o{l[0]};
    for (size_t i = 0; i + 1 < l.size(); i++) { int n = std::max(1, int(dist(l[i], l[i + 1]) / step)); for (int k = 1; k <= n; k++) o.push_back(l[i] + (l[i + 1] - l[i]) * (double(k) / n)); }
    return o;
}
/// 拿掉幾乎在一直線上的點
void dpl_(const L &p, size_t a, size_t b, double e, L &o) {
    double m = -1; size_t j = 0; bool same = dist(p[a], p[b]) < 1e-9;
    for (size_t i = a + 1; i < b; i++) { double d = same ? dist(p[i], p[a]) : segd(p[i], p[a], p[b]); if (d > m) { m = d; j = i; } }
    if (m > e) { dpl_(p, a, j, e, o); dpl_(p, j, b, e, o); } else o.push_back(p[b]);
}
L dpl(const L &p, double e) { if (p.size() < 3) return p; L o{p[0]}; dpl_(p, 0, p.size() - 1, e, o); return o; }
/// 折點換成圓弧：緩彎用大圓弧，街角只磨一點；sharp＝超過這個角度就不動
L bend(const L &in, double rmax = 95, double sharp = 0, double big = 64, double corner = 2.2) {
    L p; for (V q : in) if (p.empty() || dist(q, p.back()) > .05) p.push_back(q);
    int n = int(p.size()); bool cl = n > 3 && dist(p[0], p[n - 1]) < .6;
    if (n < 3) return p;
    L o; if (!cl) o.push_back(p[0]);
    for (int i = cl ? 0 : 1; i < n - 1; i++) {
        V a = i ? p[i - 1] : p[n - 2], b = p[i], c = p[i + 1]; double l1 = dist(a, b), l2 = dist(b, c); V u = (b - a) * (1 / l1), v = (c - b) * (1 / l2);
        double th = std::acos(std::max(-1., std::min(1., u.x * v.x + u.y * v.y))) * 180 / PI;
        if (th < 2 || (sharp > 0 && th > sharp)) { o.push_back(b); continue; }
        double t = std::min({.5 * l1, .5 * l2, th < big ? rmax * std::tan(rad(th / 2)) : corner}); V s = b - u * t, e = b + v * t; int k = std::max(2, int(th / 5) + 1);
        for (int j = 0; j <= k; j++) { double z = double(j) / k; o.push_back(s * ((1 - z) * (1 - z)) + b * (2 * z * (1 - z)) + e * (z * z)); }
    }
    if (cl) o.push_back(o[0]); else o.push_back(p[n - 1]);
    L r; for (V q : o) if (r.empty() || dist(q, r.back()) > .02) r.push_back(q);
    return r;
}

// ───── 面（Clipper，單位公釐）─────
constexpr double U = 1000;
inline Point64 pt(V a) { return Point64(int64_t(std::llround(a.x * U)), int64_t(std::llround(a.y * U))); }
inline V vt(const Point64 &a) { return {a.x / U, a.y / U}; }
Path64 path(const L &l) { Path64 o; o.reserve(l.size()); for (V q : l) o.push_back(pt(q)); return o; }
Paths64 clip(ClipType t, const Paths64 &a, const Paths64 &b = {}) { Clipper64 c; c.AddSubject(a); if (!b.empty()) c.AddClip(b); Paths64 r; c.Execute(t, FillRule::NonZero, r); return r; }
/// 幾乎在一直線上的點拿掉（差不到 2.5 公分），越磨越多點才不會越來越慢
Paths64 slim(const Paths64 &g) {
    Paths64 o; o.reserve(g.size()); const double e = .025 * U;
    for (auto &p : g) {
        Path64 q; q.reserve(p.size()); size_t n = p.size(); if (n < 5) { o.push_back(p); continue; }
        size_t a = 0; q.push_back(p[0]);
        for (size_t i = 1; i < n; i++) {      // 從 a 拉到 i+1，中間的點都還在線旁邊就繼續
            size_t b = (i + 1) % n; double dx = double(p[b].x - p[a].x), dy = double(p[b].y - p[a].y), m = std::sqrt(dx * dx + dy * dy); bool ok = m > 0 && i - a < 40;
            for (size_t k = a + 1; ok && k <= i; k++) { double x = double(p[k].x - p[a].x), y = double(p[k].y - p[a].y), t = x * dx + y * dy; ok = std::fabs(x * dy - y * dx) <= e * m && t >= 0 && t <= m * m; }
            if (!ok || i == n - 1) { q.push_back(p[i]); a = i; }
        }
        o.push_back(q.size() > 2 ? q : p);
    }
    return o;
}
Paths64 grow(const Paths64 &a, double d, JoinType j = JoinType::Round, EndType e = EndType::Polygon, double miter = 2) { if (a.empty()) return a; ClipperOffset o(miter, .04 * U); o.AddPaths(a, j, e); Paths64 r; o.Execute(d * U, r); return e == EndType::Polygon ? slim(r) : r; }
Paths64 cut_lines(ClipType t, const Paths64 &lines, const Paths64 &b) { Clipper64 c; c.AddOpenSubject(lines); c.AddClip(b); Paths64 r, o; c.Execute(t, FillRule::NonZero, r, o); return o; }
inline double area(const Path64 &p) { return Area(p) / (U * U); }
void no_holes(Paths64 &g, double most) { g.erase(std::remove_if(g.begin(), g.end(), [&](const Path64 &p) { double a = area(p); return a < 0 && -a <= most; }), g.end()); }
L circle(V c, double r, int n = 40) { L o; for (int i = 0; i < n; i++) o.push_back({c.x + r * std::cos(2 * PI * i / n), c.y + r * std::sin(2 * PI * i / n)}); return o; }

// ───── 畫布 ─────
struct Col { uint8_t r, g, b; };
struct Skin { Col land, block, water, fast, fline, road, line, route, arrow, ink; };
const Skin DAY = {{226, 214, 196}, {214, 200, 179}, {170, 198, 206}, {221, 208, 189}, {135, 110, 87}, {255, 255, 255}, {122, 97, 74}, {112, 66, 48}, {206, 132, 96}, {44, 24, 18}};
const Skin NIGHT = {{38, 30, 24}, {48, 38, 31}, {34, 50, 60}, {45, 36, 30}, {124, 102, 85}, {152, 130, 109}, {17, 12, 9}, {122, 72, 54}, {226, 160, 128}, {30, 16, 12}};
struct View {
    double A, B, u, x0, y0; V off;
    double d(V p) const { return std::max(.3, 1 + u * (p.y - off.y)); }
    V px(V p) const { double k = d(p); return {x0 + B * (p.x - off.x) / k, y0 - A * (p.y - off.y) / k}; }
};
struct Canvas {
    static constexpr int M = NT_SIDE * SS;
    std::vector<uint8_t> c; std::vector<float> a; View v;
    Canvas(View w, Col k) : c(size_t(M) * M * 3), a(size_t(M + 2) * M, 0.f), v(w) { for (size_t i = 0; i < c.size(); i += 3) { c[i] = k.r; c[i + 1] = k.g; c[i + 2] = k.b; } }
    int y0 = M, y1 = -1;
    void edge(V p, V q) {                   // 邊界線留下的面積（精確的邊緣深淺）
        if (p.y == q.y) return;
        float dir = 1; if (p.y > q.y) { std::swap(p, q); dir = -1; }
        if (q.y <= 0 || p.y >= M) return;
        double k = (q.x - p.x) / (q.y - p.y), x = p.x; if (p.y < 0) { x -= p.y * k; p.y = 0; }
        int ya = int(p.y), yb = std::min(M, int(std::ceil(q.y))); y0 = std::min(y0, ya); y1 = std::max(y1, yb - 1);
        for (int y = ya; y < yb; y++) {
            float *r = &a[size_t(y) * (M + 2)]; double dy = std::min(y + 1., q.y) - std::max(double(y), p.y), xn = x + k * dy, d = dy * dir;
            double s = std::max(0., std::min(double(M), std::min(x, xn))), e = std::max(0., std::min(double(M), std::max(x, xn))); int i = int(s), j = int(std::ceil(e));
            if (j <= i + 1) { double m = .5 * (s + e) - i; r[i] += float(d - d * m); r[i + 1] += float(d * m); }
            else {
                double w = 1 / (e - s), f = s - i, a0 = .5 * w * (1 - f) * (1 - f), x1f = e - j + 1, am = .5 * w * x1f * x1f; r[i] += float(d * a0);
                if (j == i + 2) r[i + 1] += float(d * (1 - a0 - am));
                else { double a1 = w * (1.5 - f); r[i + 1] += float(d * (a1 - a0)); for (int z = i + 2; z < j - 1; z++) r[z] += float(d * w); double a2 = a1 + (j - i - 3) * w; r[j - 1] += float(d * (1 - a2 - am)); }
                r[j] += float(d * am);
            }
            x = xn;
        }
    }
    void flush(Col k) {
        for (int y = std::max(0, y0); y <= std::min(M - 1, y1); y++) {
            float *r = &a[size_t(y) * (M + 2)], s = 0; uint8_t *o = &c[size_t(y) * M * 3];
            for (int x = 0; x < M; x++, o += 3) { s += r[x]; r[x] = 0; float f = std::min(1.f, std::fabs(s)); if (f > .004f) { int q = int(f * 256 + .5f); o[0] = uint8_t((o[0] * (256 - q) + k.r * q + 128) >> 8); o[1] = uint8_t((o[1] * (256 - q) + k.g * q + 128) >> 8); o[2] = uint8_t((o[2] * (256 - q) + k.b * q + 128) >> 8); } }
            r[M] = r[M + 1] = 0;
        }
        y0 = M; y1 = -1;
    }
    void ring(const L &q) { V p{}, f{}; bool on = false; for (size_t i = 0; i < q.size(); i++) { V a_ = q[i], b = q[(i + 1) % q.size()]; int n = std::max(1, int(dist(a_, b) / 5)); for (int k = 0; k < n; k++) { V w = v.px(a_ + (b - a_) * (double(k) / n)) * SS; if (on) edge(p, w); else { f = w; on = true; } p = w; } } if (on) edge(p, f); }
    void fill(const Paths64 &g, Col k) { for (auto &p : g) { L q; q.reserve(p.size()); for (auto &z : p) q.push_back(vt(z)); if (q.size() > 2) ring(q); } flush(k); }
    /// 邊線：畫面上固定粗細，遠處稍微細一點
    std::vector<uint8_t> m; int bx0 = M, bx1 = -1, by0 = M, by1 = -1;
    void line(const L &g, double w) {
        if (g.size() < 2) return;
        if (m.empty()) m.assign(size_t(M) * M, 0);
        L f = fine(g, 6); std::vector<V> q; std::vector<double> z;
        for (V p : f) if (1 + v.u * (p.y - v.off.y) > .35) { q.push_back(v.px(p) * SS); z.push_back(1 / v.d(p)); }
        for (size_t i = 0; i + 1 < q.size();) {
            size_t j = std::min(q.size() - 1, i + 12); double t = 0; for (size_t k = i; k <= j; k++) t += z[k];
            double h = w * std::min(1.15, std::max(.62, std::pow(t / double(j - i + 1), .55))) * SS / 2; for (size_t k = i; k < j; k++) cap(q[k], q[k + 1], h); i = j;
        }
    }
    void cap(V a_, V b, double h) {
        double e = h + 1; int xa = std::max(0, int(std::min(a_.x, b.x) - e)), xb = std::min(M - 1, int(std::max(a_.x, b.x) + e)), ya = std::max(0, int(std::min(a_.y, b.y) - e)), yb = std::min(M - 1, int(std::max(a_.y, b.y) + e));
        if (xa > xb || ya > yb) return;
        bx0 = std::min(bx0, xa); bx1 = std::max(bx1, xb); by0 = std::min(by0, ya); by1 = std::max(by1, yb); V d = b - a_; double q = d.x * d.x + d.y * d.y;
        for (int y = ya; y <= yb; y++) { uint8_t *r = &m[size_t(y) * M]; for (int x = xa; x <= xb; x++) { double px = x + .5 - a_.x, py = y + .5 - a_.y, k = q > 0 ? std::max(0., std::min(1., (px * d.x + py * d.y) / q)) : 0, ux = px - d.x * k, uy = py - d.y * k, s = h + .5 - std::sqrt(ux * ux + uy * uy); if (s > 0) { uint8_t n = uint8_t(std::min(1., s) * 255); if (n > r[x]) r[x] = n; } } }
    }
    void ink(Col k) {
        for (int y = by0; y <= by1; y++) { uint8_t *r = &m[size_t(y) * M]; for (int x = bx0; x <= bx1; x++) if (r[x]) { int f = r[x] + (r[x] >> 7); r[x] = 0; uint8_t *o = &c[(size_t(y) * M + x) * 3]; o[0] = uint8_t((o[0] * (256 - f) + k.r * f + 128) >> 8); o[1] = uint8_t((o[1] * (256 - f) + k.g * f + 128) >> 8); o[2] = uint8_t((o[2] * (256 - f) + k.b * f + 128) >> 8); } }
        bx0 = by0 = M; bx1 = by1 = -1;
    }
};

// ───── 路 ─────
struct Road { Poly l; int c = 4; bool ride = true, mc = true, bridge = false, chan = false, single = false; int name = 0; };
struct Way { L q; std::vector<double> w; bool up = false, a = false, b = false; double c = 4, w0 = 7.3; int n = 0; std::vector<std::pair<bool, V>> dv; Poly l; };
struct Stroke { L p; int name = 0; bool link = false; };
typedef std::pair<int64_t, int64_t> K2;
inline K2 key(V q, double g) { return {std::llround(q.x / g), std::llround(q.y / g)}; }

/// 同一組裡剛好只有兩段碰在一起的點，把兩段接成一條
std::vector<L> merge(const std::vector<const L *> &in) {
    std::map<K2, std::vector<std::pair<int, int>>> E; std::vector<char> used(in.size(), 0); std::vector<L> out;
    for (int i = 0; i < int(in.size()); i++) { E[key(in[i]->front(), .2)].push_back({i, 0}); E[key(in[i]->back(), .2)].push_back({i, 1}); }
    auto next = [&](V at, int me) { auto &v = E[key(at, .2)]; if (v.size() != 2) return std::make_pair(-1, 0); auto o = v[0].first == me ? v[1] : v[0]; return o.first == me || used[o.first] ? std::make_pair(-1, 0) : o; };
    for (int i = 0; i < int(in.size()); i++) {
        if (used[i]) continue;
        used[i] = 1; L p = *in[i]; int last = i;
        for (;;) { auto o = next(p.back(), last); if (o.first < 0) break; used[o.first] = 1; last = o.first; const L &q = *in[last]; if (o.second == 0) p.insert(p.end(), q.begin() + 1, q.end()); else p.insert(p.end(), q.rbegin() + 1, q.rend()); }
        std::reverse(p.begin(), p.end()); last = i;
        for (;;) { auto o = next(p.back(), last); if (o.first < 0) break; used[o.first] = 1; last = o.first; const L &q = *in[last]; if (o.second == 0) p.insert(p.end(), q.begin() + 1, q.end()); else p.insert(p.end(), q.rbegin() + 1, q.rend()); }
        if (length(p) > .5) out.push_back(p);
    }
    return out;
}
/// 在路口把最順的兩條接成一條，一直接到沒有為止；same＝要同名
void join(std::vector<Stroke> &P, double lim, bool same) {
    struct End { int i, e; V d; };
    auto dir = [](const L &p, int e) { return e ? bear(p[p.size() - 2], p.back()) : bear(p[1], p[0]); };       // 往外的方向
    std::map<K2, std::vector<std::pair<int, int>>> E; std::vector<char> live(P.size(), 1);
    auto add = [&](int i) { if (P[i].p.size() < 2 || (!same && dist(P[i].p.front(), P[i].p.back()) < 1)) return; E[key(P[i].p.front(), 1.2)].push_back({i, 0}); E[key(P[i].p.back(), 1.2)].push_back({i, 1}); };
    for (int i = 0; i < int(P.size()); i++) add(i);
    struct Pair { double g; int i, e, j, h; bool operator<(const Pair &o) const { return std::tie(g, i, e, j, h) > std::tie(o.g, o.i, o.e, o.j, o.h); } };
    std::vector<Pair> H_;
    auto pairs = [&](K2 k) { auto &v = E[k]; for (size_t a = 0; a < v.size(); a++) for (size_t b = a + 1; b < v.size(); b++) { auto x = v[a], y = v[b]; if (x.first == y.first || !live[x.first] || !live[y.first] || (same && P[x.first].name != P[y.first].name)) continue; double g = diff(dir(P[x.first].p, x.second), dir(P[y.first].p, y.second) + 180); if (g < lim) { H_.push_back({g, x.first, x.second, y.first, y.second}); std::push_heap(H_.begin(), H_.end()); } } };
    std::vector<K2> ks; for (auto &x : E) ks.push_back(x.first);
    for (K2 k : ks) pairs(k);
    while (!H_.empty()) {
        std::pop_heap(H_.begin(), H_.end()); Pair t = H_.back(); H_.pop_back();
        if (!live[t.i] || !live[t.j]) continue;
        L a = P[t.i].p, b = P[t.j].p; if (!t.e) std::reverse(a.begin(), a.end()); if (t.h) std::reverse(b.begin(), b.end());
        a.insert(a.end(), b.begin() + 1, b.end()); live[t.i] = live[t.j] = 0; Stroke s; s.p = a; s.name = P[t.i].name; int n = int(P.size()); P.push_back(s); live.push_back(1); add(n);
        K2 k0 = key(a.front(), 1.2), k1 = key(a.back(), 1.2); pairs(k0); if (k1 != k0) pairs(k1);
    }
    std::vector<Stroke> o; for (size_t i = 0; i < P.size(); i++) if (live[i]) o.push_back(P[i]);
    P.swap(o);
}

#ifdef NT_TIME
static double tick(const char *n) { static auto t = std::chrono::steady_clock::now(); auto k = std::chrono::steady_clock::now(); double d = std::chrono::duration<double, std::milli>(k - t).count(); t = k; if (n) fprintf(stderr, "%s %.0f  ", n, d); return d; }
#define TICK(n) tick(n)
#else
#define TICK(n)
#endif
struct Engine {
    const nt_turn &t; double cu, su, kx; std::vector<Road> R; std::vector<L> water, green; Poly raw; V mid{}, e{}; View v{}; double zoom = 1; V goal{};
    explicit Engine(const nt_turn &t_) : t(t_) { cu = std::cos(rad(t.up)); su = std::sin(rad(t.up)); kx = 111320 * std::cos(rad(t.lat)); }
    V loc(double la, double lo) const { double x = (lo - t.lon) * kx, y = (la - t.lat) * 110570; return {x * cu - y * su, x * su + y * cu}; }

    void read() {
        double reach = 640; auto keep = [&](const L &p) { double a = 1e9, b = -1e9, c = 1e9, d = -1e9; for (V q : p) { a = std::min(a, q.x); b = std::max(b, q.x); c = std::min(c, q.y); d = std::max(d, q.y); } return a < reach && b > -reach && c < reach && d > -330; };
        for (int i = 0; i < t.cell_n; i++) {
            const nt_cell &q = t.cells[i]; const uint8_t *p = q.road, *z = p + q.road_n; double la = q.row * .01, lo = q.col * .01, k = .01 / 8192;
            while (p + 8 <= z) {
                int a = p[0], nm = p[1] | p[2] << 8; p += 3; int n = *p++; if (n & 128) n = (n & 127) | int(*p++) << 7;
                auto i16 = [&] { int r = int16_t(p[0] | p[1] << 8); p += 2; return r; };
                auto vi = [&] { int r = 0, sh = 0, b; do { b = *p++; r |= (b & 127) << sh; sh += 7; } while (b & 128 && p < z && sh < 28); return r & 1 ? -((r + 1) >> 1) : r >> 1; };
                if (p + 4 > z) break;
                int x = i16(), y = i16(); L l; l.reserve(size_t(n)); l.push_back(loc(la + y * k, lo + x * k));
                for (int j = 1; j < n && p < z; j++) { x += vi(); if (p >= z) break; y += vi(); l.push_back(loc(la + y * k, lo + x * k)); }
                if (l.size() < 2 || !keep(l)) continue;
                Road r; r.c = a & 7; r.ride = a >> 3 & 1; r.mc = a >> 4 & 1; r.bridge = a >> 5 & 1; r.chan = a >> 6 & 1; r.single = a >> 7 & 1; r.name = nm; r.l = Poly(l); R.push_back(r);
            }
            p = q.area; z = p + q.area_n;
            while (p + 3 <= z) {
                int c = p[0], n = p[1] | p[2] << 8; p += 3; if (p + 4 * n > z) break;
                if (c == 8 || c == 9) { L l; for (int j = 0; j < n; j++) l.push_back(loc(la + int16_t(p[4 * j + 2] | p[4 * j + 3] << 8) * k, lo + int16_t(p[4 * j] | p[4 * j + 1] << 8) * k)); if (l.size() > 3 && keep(l)) (c == 8 ? water : green).push_back(l); }
                p += 4 * n;
            }
        }
    }
    /// 路線、要指到哪裡、縮放、中心
    void aim() {
        L r; for (int i = 0; i < t.route_n; i++) { V q = loc(t.route[2 * i], t.route[2 * i + 1]); if (r.empty() || dist(q, r.back()) >= 2.5 || i == t.route_n - 1) { if (i == t.route_n - 1 && r.size() > 1 && dist(q, r.back()) < 2.5) r.back() = q; else r.push_back(q); } }
        goal = r.back(); L pts{{0, 0}}; for (int i = 0; i < t.more_n; i++) pts.push_back(loc(t.more[2 * i], t.more[2 * i + 1])); e = pts.back();
        double D = 0; for (V q : pts) D = std::max(D, len(q));
        std::set<std::pair<int, int>> arms;
        for (auto &x : R) if (x.ride && !x.chan && x.c < 4) for (size_t i = 0; i + 1 < x.l.p.size(); i++) { V a = x.l.p[i], b = x.l.p[i + 1]; double p = len(a), q = len(b); if ((p - 60) * (q - 60) < 0) { V m = a + (b - a) * ((60 - p) / (q - p)); arms.insert({int(std::lround(pmod(bear({0, 0}, m), 360) / 14)), x.name}); } }
        double z0 = D < 14 && arms.size() <= 5 ? 1.7 : D < 14 ? 1.15 : std::max(.62, std::min(1.25, 40 / D)); zoom = z0 > 1.5 ? 1.8 : z0; v.x0 = v.y0 = 132.5;
        if (D > 45) { V m{}; for (V q : pts) m = m + q; m = m * (1. / pts.size()); double k = 1 + .0031 * z0 * m.y; v.x0 = 132.5 - m.x * 1.47 * z0 / k; v.y0 = 134 + m.y * .82 * z0 / k; }
        v.A = .73 * zoom; v.B = 1.45 * zoom; v.u = .0022 * zoom;
        // 同方向連轉兩次的大路口：從停止線就開始斜，圖的中心也放在那裡
        Poly l(r); double a = l.where({0, 0}), b = l.where(e); mid = {0, 0};
        if (t.ring || b - a < 14) { raw = Poly(dpl(r, t.ring ? .6 : 2.5)); return; }
        raw = Poly(dpl(r, 2.5)); auto P = [&](double z) { return l.at(std::min(l.total(), std::max(0., z))); }; auto sg = [](double x, double y) { return pmod(y - x + 540, 360) - 180; };
        double h0 = bear(P(a - 25), P(a - 1)), h1 = bear(P(a + 1), P(b - 1)), h2 = bear(P(b + 1), P(b + 30)), t1 = sg(h0, h1), t2 = sg(h1, h2);
        if (t1 * t2 < 0 || std::fabs(t1 + t2) < 60) return;
        double g = bear(l.at(std::max(0., a - 30)), {0, 0}), ux = std::sin(rad(g)), uy = std::cos(rad(g)), ex = std::fabs(e.x * uy - e.y * ux) / std::tan(rad(37)) - (e.x * ux + e.y * uy);
        if (ex <= 3 || ex > 45) return;
        mid = l.at(a - ex); L q = dpl(l.sub(0, a - ex), 2.5), w = dpl(l.sub(b, l.total()), 2.5); q.insert(q.end(), w.begin(), w.end()); raw = Poly(q);
    }
    /// 一頭停在路口、一路貼著同名的路走的專用道：原廠不當成一條路，畫細線
    void hug() {
        std::map<int, std::vector<int>> G; for (int i = 0; i < int(R.size()); i++) if (R[i].ride && !R[i].mc) G[R[i].name].push_back(i);
        for (auto &kv : G) {
            if (!kv.first) continue;
            std::vector<const Road *> host; for (auto &x : R) if (x.mc && x.name == kv.first && !x.chan) host.push_back(&x);
            if (host.empty()) continue;
            std::vector<Stroke> S; for (int i : kv.second) { Stroke s; s.p = R[i].l.p; S.push_back(s); } join(S, 48, true);
            for (auto &q : S) {
                L f = fine(q.p, 5); int tot = 0, hit = 0;
                for (size_t i = 0; i + 1 < f.size(); i++) { V m = (f[i] + f[i + 1]) * .5; double g = bear(f[i], f[i + 1]); tot++; for (auto h : host) { if (h->l.far(m, 17)) continue; double z; if (h->l.near(m, &z) < 17 && dang(h->l.head(z, 3), g) < 22 && h->l.head(z, 3) != 999) { hit++; break; } } }
                double stop = std::min({len(q.p[0]), dist(q.p[0], e), len(q.p.back()), dist(q.p.back(), e)}); Poly l(q.p);
                if (stop < 70 && (hit > .55 * tot || l.total() < 80)) for (int i : kv.second) if (l.near(R[i].l.p[R[i].l.p.size() / 2]) < .5 && l.near(R[i].l.p[0]) < .5) R[i].ride = false;
            }
        }
    }
    /// 整理路：同名的接成一條，貼著走的左轉專用道不畫、尾端畫成斜線，其他小路照實際彎度
    std::vector<Stroke> strokes() {
        std::map<std::pair<int, bool>, std::vector<const L *>> G; for (auto &x : R) if (x.ride) G[{x.name, x.chan}].push_back(&x.l.p);
        std::vector<Stroke> S, T; for (auto &kv : G) for (auto &l : merge(kv.second)) { Stroke s; s.p = l; s.name = kv.first.first; (kv.first.second ? T : S).push_back(s); }
        std::map<int, std::vector<std::pair<V, V>>> O; for (auto &y : R) if (y.ride && !y.chan && y.c < 5) for (size_t i = 0; i + 1 < y.l.p.size(); i++) { V a = y.l.p[i], b = y.l.p[i + 1]; if (std::min(len(a), len(b)) < 260 && dist(a, b) > 1e-6) O[y.name].push_back({a, b}); }
        auto parallel = [&](const L &p) { if (length(p) < 45) return false; double n = 0; std::map<int, double> k; for (size_t i = 0; i + 1 < p.size(); i++) { double l = dist(p[i], p[i + 1]), g = bear(p[i], p[i + 1]); V m = (p[i] + p[i + 1]) * .5; n += l; for (auto &o : O) for (auto &s : o.second) if (segd(m, s.first, s.second) < 17 && dang(bear(s.first, s.second), g) < 20) { k[o.first] += l; break; } } double b = 0; for (auto &x : k) b = std::max(b, x.second); return b > .7 * n; };
        std::vector<Stroke> par, rest; for (auto &x : T) (parallel(x.p) ? par : rest).push_back(x);
        join(S, 48, true); std::vector<L> extra;
        for (auto &x : par) {
            int h = -1; double best = -1e18; L f = fine(x.p, 5);
            for (int i = 0; i < int(S.size()); i++) { Poly q(S[i].p); double n = 0; for (V z : f) n += q.near(z) < 17; n -= q.near(x.p[0]); if (n > best) { best = n; h = i; } }
            if (h < 0) continue;
            Poly l(S[h].p); double a = l.where(x.p.front()), b = l.where(x.p.back()); if (a > b) std::swap(a, b); a = std::max(0., a - 5); b = std::min(l.total(), b + 25); V pa = l.at(a), pb = l.at(b); double off = 0; for (V q : l.sub(a, b)) off = std::max(off, segd(q, pa, pb));
            if (dist(pa, pb) > 1e-6 && off < 11) { L n; if (a > 1) n = l.sub(0, a); n.push_back(pa); n.push_back(pb); if (b < l.total() - 1) { L w = l.sub(b, l.total()); n.insert(n.end(), w.begin(), w.end()); } L c; for (V q : n) if (c.empty() || dist(q, c.back()) > .5) c.push_back(q); if (c.size() > 1) S[h].p = c; }
            Poly g(S[h].p); V en[2] = {x.p.front(), x.p.back()};
            for (int i = 0; i < 2; i++) { double z, lat = g.near(en[i], &z); if (lat < 13) continue; double sg = g.where(en[1 - i]) > z ? 1 : -1; extra.push_back({g.at(std::min(g.total(), std::max(0., z + sg * lat / std::tan(rad(28))))), en[i]}); }
        }
        join(S, 22, false); std::vector<Stroke> o; for (auto &x : S) { Stroke s; s.p = dpl(x.p, 1.9); o.push_back(s); }
        for (auto &x : rest) { Stroke s; s.link = true; bool st = length(x.p) < 90 && dist(x.p.front(), x.p.back()) > 1e-6; for (V q : x.p) st = st && segd(q, x.p.front(), x.p.back()) < 3.2; s.p = st ? L{x.p.front(), x.p.back()} : dpl(x.p, 1.2); o.push_back(s); }
        for (auto &x : extra) { Stroke s; s.p = x; s.link = true; o.push_back(s); }
        return o;
    }
    // 附近的路，用格子找才快
    static constexpr double G = 14; std::unordered_map<int64_t, std::vector<std::pair<int, int>>> grid; std::map<K2, L> ends; std::vector<V> nodes; bool nnear(V q) const { K2 k = key(q, 3); for (int a = -1; a <= 1; a++) for (int b = -1; b <= 1; b++) { auto i = nd.find({k.first + a, k.second + b}); if (i != nd.end()) for (V z : i->second) if (dist(z, q) <= 2.5) return true; } return false; }
    std::map<K2, std::vector<V>> nd;
    static int64_t gk(int x, int y) { return int64_t(x + 100000) * 1000000 + (y + 100000); }
    void index() {
        for (int i = 0; i < int(R.size()); i++) { auto &p = R[i].l.p; for (int j = 0; j + 1 < int(p.size()); j++) { int n = std::max(1, int(dist(p[j], p[j + 1]) / G) + 1), lx = 1 << 30, ly = 0; for (int k = 0; k <= n; k++) { V q = p[j] + (p[j + 1] - p[j]) * (double(k) / n); int x = int(std::floor(q.x / G)), y = int(std::floor(q.y / G)); if (x == lx && y == ly) continue; lx = x; ly = y; grid[gk(x, y)].push_back({i, j}); } } }
        std::map<K2, std::vector<V>> E, F; for (auto &x : R) for (V q : {x.l.p.front(), x.l.p.back()}) { E[key(q, 2)].push_back(q); if (x.ride) F[key(q, 2)].push_back(q); }
        for (auto &k : E) if (k.second.size() > 2) nd[key(k.second[0], 3)].push_back(k.second[0]);
        for (auto &k : F) if (k.second.size() > 2) nodes.push_back(k.second[0]);
    }
    template <class F> void around(V q, F f) const { int x = int(std::floor(q.x / G)), y = int(std::floor(q.y / G)); for (int a = -1; a <= 1; a++) for (int b = -1; b <= 1; b++) { auto i = grid.find(gk(x + a, y + b)); if (i != grid.end()) for (auto &s : i->second) f(s.first, s.second); } }
    static bool meet(V a, V b, V c, V d, V &o) { V r = b - a, s = d - c; double q = r.x * s.y - r.y * s.x; if (std::fabs(q) < 1e-12) return false; V w = c - a; double t = (w.x * s.y - w.y * s.x) / q, u = (w.x * r.y - w.y * r.x) / q; if (t < -1e-9 || t > 1 + 1e-9 || u < -1e-9 || u > 1 + 1e-9) return false; o = a + r * t; return true; }
    static L crosses(const Poly &a, const Poly &b) { L o; for (size_t i = 0; i + 1 < a.p.size(); i++) { V p = a.p[i], q = a.p[i + 1]; if (std::max(p.x, q.x) < b.x0 || std::min(p.x, q.x) > b.x1 || std::max(p.y, q.y) < b.y0 || std::min(p.y, q.y) > b.y1) continue; for (size_t j = 0; j + 1 < b.p.size(); j++) { V z; if (meet(p, q, b.p[j], b.p[j + 1], z)) { bool dup = false; for (V k : o) dup = dup || dist(k, z) < .6; if (!dup) o.push_back(z); } } } return o; }

    /// 每條路切成平面和橋上，算出沿路每一點該畫多寬
    std::vector<Way> ways() {
        std::vector<Way> O; double top = std::min(620., v.y0 / std::max(.08, v.A - v.u * v.y0) + 60), low = -(N - v.y0) / (v.A + v.u * (N - v.y0)) - 60;
        for (auto &s : strokes()) {
            if (s.p.size() < 2 || length(s.p) < 2) continue;
            L q = fine(bend(s.p), 2.2);
            {   // 看不到的兩頭先切掉
                auto in = [&](V z) { double w = (N / 2) / v.B * (1 + v.u * std::max(0., z.y + 70)) + 60; return z.y - mid.y < top && z.y - mid.y > low && std::fabs(z.x - mid.x) < w + std::fabs(v.x0 - H); }; size_t a = 0, b = q.size(); while (a < b && !in(q[a])) a++; while (b > a && !in(q[b - 1])) b--; if (b < a + 2) continue; if (a > 0) a--; if (b < q.size()) b++; q = L(q.begin() + long(a), q.begin() + long(b));
            }
            int m = int(q.size()); if (m < 2) continue;
            std::vector<const Road *> inf(size_t(m - 1), nullptr); std::vector<char> br(size_t(m - 1), 0);
            for (int i = 0; i + 1 < m; i++) {
                V z = (q[i] + q[i + 1]) * .5; double g = bear(q[i], q[i + 1]), best = 1e18;
                around(z, [&](int r, int j) { const Road &x = R[r]; if (!x.ride) return; double d = segd(z, x.l.p[j], x.l.p[j + 1]); if (d < 10) { double k = d + dang(bear(x.l.p[j], x.l.p[j + 1]), g) * .25; if (k < best) { best = k; inf[i] = &x; } } });
                br[i] = inf[i] && inf[i]->bridge;
            }
            int n = m - 1;
            for (int i = 0; i < n;) { int j = i; while (j < n && br[j] == br[i]) j++; if ((j - i) * 2.2 < 14 && i > 0) std::fill(br.begin() + i, br.begin() + j, br[i - 1]); i = j; }
            for (int i = 0; i < n;) {       // 橋下真的有別的路經過，才分上下層
                int j = i; while (j < n && br[j] == br[i]) j++;
                if (br[i]) {
                    Poly l(L(q.begin() + i, q.begin() + j + 1)); bool hit = false;
                    for (auto &x : R) { if (hit) break; if (x.l.far(l, 0)) continue; for (V z : crosses(l, x.l)) { double k = x.l.where(z), a = l.head(l.where(z), 2), b = x.l.head(k, 2); if (b != 999 && dang(b, a) > 18 && std::min(k, x.l.total() - k) > 2.5 && !nnear(z)) { hit = true; break; } } }
                    if (!hit) std::fill(br.begin() + i, br.begin() + j, 0);
                }
                i = j;
            }
            std::vector<int> cs, ls; for (auto x : inf) { cs.push_back(x ? x->c : 5); ls.push_back(x ? !x->single : 0); } std::sort(cs.begin(), cs.end()); std::sort(ls.begin(), ls.end()); int c = cs[size_t(n / 2)]; double w0 = c == 5 ? 5. : s.link && !ls[size_t(n / 2)] ? 5.6 : 7.3;
            for (int i = 0; i < n;) { int j = i; while (j < n && br[j] == br[i]) j++; Way o; o.q = L(q.begin() + i, q.begin() + j + 1); o.up = br[i]; o.c = c + (s.link ? .5 : 0); o.w0 = w0; o.a = i > 0; o.b = j < n; o.n = n; o.l = Poly(o.q); O.push_back(o); i = j; }
        }
        lanes(O); return O;
    }
    /// 並排的車道：中間留一條清楚的線；快併在一起的地方，小的那條慢慢收窄
    void lanes(std::vector<Way> &O) {
        for (int n = 0; n < int(O.size()); n++) {
            Way &o = O[n]; int m = int(o.q.size()); std::vector<double> T(size_t(m), -1);
            for (int k = 0; k < int(O.size()); k++) {
                const Way &p = O[k]; if (k == n || p.up != o.up || p.l.far(o.l, 10)) continue;
                std::vector<double> D(size_t(m), -1); std::vector<char> sd(size_t(m), 0); double reach = (o.w0 + p.w0) / 2 + 2.4; int cnt = 0;
                for (int i = 0; i < m; i++) { V q = o.q[i]; if (p.l.far(q, reach)) continue; double z, d = p.l.near(q, &z); if (d > reach || z < .5 || z > p.l.total() - .5) continue; V u = p.l.at(z - 3), w = p.l.at(z + 3), a = o.q[std::max(0, i - 1)], b = o.q[std::min(m - 1, i + 1)]; if (dist(u, w) < 1e-9 || dang(bear(u, w), bear(a, b)) > 15) continue; D[i] = d; sd[i] = (w.x - u.x) * (q.y - u.y) - (w.y - u.y) * (q.x - u.x) > 0; cnt++; }
                if (cnt < 14) continue;
                std::vector<double> X; for (V z : crosses(o.l, p.l)) if (!nnear(z)) X.push_back(o.l.where(z));
                for (int i = 0; i < m;) {
                    if (D[i] < 0) { i++; continue; }
                    int j = i; while (j < m && D[j] >= 0 && sd[j] == sd[i]) j++;
                    bool ok = (j - i) * 2.2 >= 30; for (double z : X) ok = ok && !(z > i * 2.2 - 12 && z < j * 2.2 + 12);
                    if (ok) {
                        for (int h = i; h < j; h++) {
                            double d = D[h], w2 = p.w0, val = -1, cut = -1; bool tight = d <= (o.w0 + w2) / 2;
                            if (std::fabs(o.c - p.c) < .6 && std::fabs(o.w0 - w2) < 1) { if (tight) val = std::max({d, o.w0 - d, 3.}); if (d > 4.7 && n < k) cut = d / 2; }
                            else if (std::make_pair(o.c, -o.n) > std::make_pair(p.c, -p.n)) { if (tight) val = std::max(2 * (d - w2 / 2), 3.); if (d > w2 / 2 + 1.5) cut = tight ? d - w2 / 2 : (d - w2 / 2 + o.w0 / 2) / 2; }
                            if (val >= 0) T[h] = T[h] < 0 ? val : std::min(T[h], val);
                            V q = o.q[h], z = p.l.at(p.l.where(q)); if (cut >= 0 && d > 1e-6) o.dv.push_back({true, q + (z - q) * (cut / d)}); else o.dv.push_back({false, {}});
                        }
                        o.dv.push_back({false, {}});
                    }
                    i = j;
                }
            }
            std::vector<double> f(size_t(m), 0); for (int i = 0; i < m; i++) f[i] = T[i] < 0 ? o.w0 : T[i];
            o.w.resize(size_t(m)); for (int i = 0; i < m; i++) { double s = 0; for (int k = -5; k <= 5; k++) s += f[std::max(0, std::min(m - 1, i + k))]; o.w[i] = s / 11; }
        }
        std::map<K2, std::vector<std::pair<int, int>>> E; for (int i = 0; i < int(O.size()); i++) { E[key(O[i].q.front(), 1.2)].push_back({i, 0}); E[key(O[i].q.back(), 1.2)].push_back({i, 1}); }
        auto out = [&](std::pair<int, int> z) { const L &q = O[z.first].q; int n = int(q.size()); return z.second ? bear(q[n - 1], q[std::max(0, n - 4)]) : bear(q[0], q[std::min(3, n - 1)]); };
        for (auto &kv : E) {       // 接起來的兩頭一樣寬
            auto &x = kv.second; std::vector<std::tuple<double, int, int>> g; for (int i = 0; i < int(x.size()); i++) for (int j = i + 1; j < int(x.size()); j++) { double a = diff(out(x[i]), out(x[j])); if (a >= 150) g.push_back({-a, i, j}); }
            std::sort(g.begin(), g.end()); std::set<int> done;
            for (auto &q : g) {
                int i = std::get<1>(q), j = std::get<2>(q); if (done.count(i) || done.count(j)) continue; done.insert(i); done.insert(j);
                auto &a = O[x[i].first].w, &b = O[x[j].first].w; double m = ((x[i].second ? a.back() : a.front()) + (x[j].second ? b.back() : b.front())) / 2;
                for (int z : {i, j}) { auto &w = O[x[z].first].w; bool en = x[z].second; int n = int(w.size()), k = std::min(n, 14); double d = m - (en ? w.back() : w.front()); for (int h = 0; h < k; h++) { double s = double(h) / k; w[en ? n - 1 - h : h] += d * (1 - s) * (1 - s) * (1 + 2 * s); } }
            }
        }
    }
    static void sides(const L &q, const std::vector<double> &w, L &r, L &l) {
        int n = int(q.size()); std::vector<V> D(size_t(n - 1)); for (int i = 0; i + 1 < n; i++) D[i] = (q[i + 1] - q[i]) * (1 / std::max(1e-6, dist(q[i], q[i + 1])));
        for (int i = 0; i < n; i++) { V a = D[std::max(0, i - 1)], b = D[std::min(n - 2, i)], m = a + b; double k = len(m); m = k > 0 ? m * (1 / k) : b; double h = w[i] / 2 / std::max(.75, m.x * b.x + m.y * b.y); r.push_back({q[i].x + m.y * h, q[i].y - m.x * h}); l.push_back({q[i].x - m.y * h, q[i].y + m.x * h}); }
    }
    static void strip(const L &q, const std::vector<double> &w, Paths64 &g) {
        L r, l; sides(q, w, r, l); int n = int(q.size());
        for (int i = 0; i + 1 < n; i += 12) { int j = std::min(n - 1, i + 12); L p(r.begin() + i, r.begin() + j + 1); for (int k = j; k >= i; k--) p.push_back(l[k]); g.push_back(path(p)); }
        Poly s(q); for (int i = 1; i + 1 < n; i++) { V a = (q[i] - q[i - 1]) * (1 / std::max(1e-6, dist(q[i], q[i - 1]))), b = (q[i + 1] - q[i]) * (1 / std::max(1e-6, dist(q[i], q[i + 1]))); if (a.x * b.x + a.y * b.y < .96 && std::min(s.s[i], s.total() - s.s[i]) > w[i] / 2) g.push_back(path(circle(q[i], w[i] / 2))); }
    }
    /// 路面：合成一整片，路口的轉角磨圓，太小的島補起來
    Paths64 surface(const std::vector<const Way *> &O, const std::vector<V> &nodes_) {
        Paths64 g; std::map<K2, std::vector<std::pair<V, double>>> E;
        for (auto o : O) { strip(o->q, o->w, g); E[key(o->q.front(), 1.5)].push_back({o->q.front(), o->w.front()}); E[key(o->q.back(), 1.5)].push_back({o->q.back(), o->w.back()}); }
        for (auto &kv : E) { double w = 1e9; int n = 0; for (int a = -1; a <= 1; a++) for (int b = -1; b <= 1; b++) { auto i = E.find({kv.first.first + a, kv.first.second + b}); if (i != E.end()) for (auto &x : i->second) { w = std::min(w, x.second); n++; } } if (n > 1) g.push_back(path(circle(kv.second[0].first, w / 2))); }
        TICK("·帶子"); g = clip(ClipType::Union, g); TICK("·合併");
        for (double r : {3., 2.1, 1.4, .9}) {
            Paths64 q_ = grow(g, r); TICK("·外"); q_ = grow(q_, -r); TICK("·內"); Paths64 add = clip(ClipType::Difference, q_, g), ok; TICK("·差");
            for (auto &p : add) { double a = area(p); if (a <= 0 || a >= (r > 2 ? 50 : 14)) continue; bool in = a < 6; if (!in) { V m = vt(p[0]); for (V n : nodes_) { if (dist(n, m) > 45) continue; for (auto &z : p) if (dist(vt(z), n) <= 15) { in = true; break; } if (in) break; } } if (in) ok.push_back(p); }
            if (ok.empty()) continue;
            ok = grow(ok, .03); ok.insert(ok.end(), g.begin(), g.end()); g = clip(ClipType::Union, ok); TICK("·補");
        }
        no_holes(g, 42); g = grow(grow(g, -.45), .45); g = grow(grow(g, .97), -.97); no_holes(g, 42); return g;
    }
    /// 綠地、空地：整個街廓塗滿，邊緣剛好藏在路底下（跟原廠一樣）
    void blocks(Canvas &c, Col k) {
        const int Q = 420, W = 2 * Q; std::vector<uint8_t> wall(size_t(W) * W, 0), gr(size_t(W) * W, 0); if (green.empty()) return;
        for (auto &x : R) if (x.c < 5) for (size_t i = 0; i + 1 < x.l.p.size(); i++) { V a = x.l.p[i], b = x.l.p[i + 1]; a = {a.x + Q, Q - a.y}; b = {b.x + Q, Q - b.y}; int xa = std::max(0, int(std::min(a.x, b.x) - 2)), xb = std::min(W - 1, int(std::max(a.x, b.x) + 2)), ya = std::max(0, int(std::min(a.y, b.y) - 2)), yb = std::min(W - 1, int(std::max(a.y, b.y) + 2)); for (int y = ya; y <= yb; y++) for (int z = xa; z <= xb; z++) if (segd({z + .5, y + .5}, a, b) <= 1.1) wall[size_t(y) * W + z] = 1; }
        for (auto &l : green) for (int y = 0; y < W; y++) { double Y = Q - (y + .5); std::vector<double> xs; for (size_t i = 0; i < l.size(); i++) { V a = l[i], b = l[(i + 1) % l.size()]; if ((a.y > Y) != (b.y > Y)) xs.push_back(a.x + (b.x - a.x) * (Y - a.y) / (b.y - a.y) + Q); } std::sort(xs.begin(), xs.end()); for (size_t i = 0; i + 1 < xs.size(); i += 2) for (int x = std::max(0, int(std::ceil(xs[i] - .5))); x < std::min(double(W), xs[i + 1] - .5); x++) gr[size_t(y) * W + x] = 1; }
        std::vector<int> st; std::vector<uint8_t> seen = wall, M(size_t(W) * W, 0); bool any = false;
        for (int s = 0; s < W * W; s++) {
            if (seen[s]) continue;
            st.clear(); st.push_back(s); seen[s] = 1; size_t h = 0; int hit = 0;
            while (h < st.size()) { int i = st[h++], x = i % W, y = i / W; hit += gr[i]; if (x > 0 && !seen[i - 1]) { seen[i - 1] = 1; st.push_back(i - 1); } if (x < W - 1 && !seen[i + 1]) { seen[i + 1] = 1; st.push_back(i + 1); } if (y > 0 && !seen[i - W]) { seen[i - W] = 1; st.push_back(i - W); } if (y < W - 1 && !seen[i + W]) { seen[i + W] = 1; st.push_back(i + W); } }
            if (hit > .42 * st.size() && st.size() > 900) { any = true; for (int i : st) M[i] = 1; }
        }
        if (!any) return;
        for (int r = 0; r < 2; r++) { std::vector<uint8_t> o = M; for (int y = 1; y < W - 1; y++) for (int x = 1; x < W - 1; x++) { size_t i = size_t(y) * W + x; if (!M[i] && (M[i - 1] || M[i + 1] || M[i - W] || M[i + W])) o[i] = 1; } M.swap(o); }
        for (int y = 0; y < Canvas::M; y++) { double d = v.y0 - (y + .5) / SS, q = v.A - v.u * d; if (q < .05) continue; double Y = d / q, m = (1 + v.u * Y) / v.B; int j = int(std::lround(Q - (Y + mid.y))); if (j < 0 || j >= W) continue; uint8_t *o = &c.c[size_t(y) * Canvas::M * 3]; for (int x = 0; x < Canvas::M; x++) { int i = int(std::lround(((x + .5) / SS - v.x0) * m + mid.x + Q)); if (i >= 0 && i < W && M[size_t(j) * W + i]) { o[3 * x] = k.r; o[3 * x + 1] = k.g; o[3 * x + 2] = k.b; } } }
    }
    static bool inside(V q, const Path64 &p) { return PointInPolygon(pt(q), p) != PointInPolygonResult::IsOutside; }
    void lines(Canvas &c, const L &g, double w, const std::function<bool(V)> &skip) {      // skip 裡的那幾段不畫
        L r; for (V q : fine(g, .5)) { if (skip(q)) { c.line(r, w); r.clear(); } else r.push_back(q); } c.line(r, w);
    }
    void draw(uint8_t *rgba, double *place) {
        TICK(nullptr); read(); TICK("讀"); aim(); hug(); index(); TICK("整理"); v.off = mid; const Skin &k = t.night ? NIGHT : DAY; Canvas c(v, k.land); blocks(c, k.block); TICK("街廓");
        { Paths64 w; for (auto &l : water) { Path64 p = path(l); if (area(p) < 0) std::reverse(p.begin(), p.end()); w.push_back(p); } if (!w.empty()) c.fill(clip(ClipType::Union, w), k.water); }
        {   // 快速道路、匝道、高架：照原廠，兩條細線
            std::vector<const L *> f; for (auto &x : R) if (!x.ride) f.push_back(&x.l.p);
            auto m = merge(f); std::sort(m.begin(), m.end(), [](const L &a, const L &b) { return length(a) < length(b); });
            for (auto &l : m) { L q = bend(dpl(l, 1.2)), a, b; if (q.size() < 2) continue; std::vector<double> w(q.size(), W_FAST); Paths64 g; strip(q, w, g); sides(q, w, a, b); c.fill(clip(ClipType::Union, g), k.fast); c.line(a, .8); c.line(b, .8); c.ink(k.fline); }
        }
        TICK("細線"); auto O = ways(); TICK("路");
        for (bool up : {false, true}) {
            std::vector<const Way *> u; for (auto &o : O) if (o.up == up) u.push_back(&o);
            if (u.empty()) continue;
            TICK("-"); Paths64 g = surface(u, up ? std::vector<V>() : nodes), cut, disc; TICK("路面");
            for (auto o : u) for (bool en : {false, true}) if (en ? o->b : o->a) { int n = int(o->q.size()); V p = en ? o->q[n - 1] : o->q[0], q = en ? o->q[n - 2] : o->q[1], d = (q - p) * (1 / std::max(1e-6, dist(p, q))); double h = (en ? o->w.back() : o->w.front()) / 2 - .25; V a{p.x - d.y * h, p.y + d.x * h}, b{p.x + d.y * h, p.y - d.x * h}; cut.push_back(path({a - d * 1.1, b - d * 1.1, b + d * 1.1, a + d * 1.1})); }
            for (auto &p : cut) if (area(p) < 0) std::reverse(p.begin(), p.end());
            c.fill(g, k.road);
            for (auto &p : g) { L l; for (auto &z : p) l.push_back(vt(z)); l.push_back(l[0]); if (cut.empty()) c.line(l, 1.0); else lines(c, l, 1.0, [&](V q) { for (auto &z : cut) if (inside(q, z)) return true; return false; }); }
            c.ink(k.line); bool any = false; for (auto o : u) any = any || o->dv.size() > 9;
            if (any) {      // 並排車道的分隔線，路口裡不畫
                for (size_t i = 0; i < u.size(); i++) for (size_t j = i + 1; j < u.size(); j++) {
                    const Poly &a = u[i]->l, &b = u[j]->l; if (a.far(b, .6)) continue;
                    L x = crosses(a, b); auto put = [&](V q) { for (V z : x) if (dist(z, q) < 2) return; x.push_back(q); }; for (V q : {a.p.front(), a.p.back()}) if (b.near(q) < .6) put(q); for (V q : {b.p.front(), b.p.back()}) if (a.near(q) < .6) put(q);
                    for (V q : x) { double h = dang(a.head(a.where(q), 3), b.head(b.where(q), 3)); if (h > 24) disc.push_back(path(circle(q, (u[i]->w0 + u[j]->w0) / 2 / std::max(.45, std::fabs(std::sin(rad(h)))) * .62))); }
                }
                if (!disc.empty()) disc = grow(grow(clip(ClipType::Union, disc), 10), -9);
                Paths64 inn = grow(g, -.4), dv;
                for (auto o : u) { L r; auto end = [&] { if (r.size() > 9) dv.push_back(path(dpl(r, .5))); r.clear(); }; for (auto &q : o->dv) if (q.first) r.push_back(q.second); else end(); end(); }
                if (!dv.empty()) { dv = cut_lines(ClipType::Intersection, dv, inn); if (!disc.empty() && !dv.empty()) dv = cut_lines(ClipType::Difference, dv, disc); for (auto &p : dv) { L l; for (auto &z : p) l.push_back(vt(z)); if (l.size() > 1 && length(l) > 9) c.line(l, .85); } c.ink(k.line); }
            }
            if (up && !cut.empty()) c.fill(clip(ClipType::Union, cut), k.road);
        }
        TICK("畫"); arrow(c, k); finish(c, rgba); TICK("箭頭");
        V p[3] = {v.px({0, 0}), v.px(e), v.px(goal)}; for (int i = 0; i < 3; i++) { place[2 * i] = p[i].x; place[2 * i + 1] = p[i].y; }
    }
    void arrow(Canvas &c, const Skin &k) {
        L rl = bend(raw.p, 60, 30); double real = Poly(rl).total();
        if (t.arrow && t.end < 150 && rl.size() > 1) { V a = rl.back(), b = Poly(rl).at(real - 6); double m = dist(a, b); if (m > .5) rl.push_back(a + (a - b) * (150 / m)); }      // 彎過去就到了：箭頭還是畫完整
        const double big = std::max(1., 1 / zoom);      // 拉遠看的大圓環：箭頭不跟著變細
        Poly rt(rl); double a0 = rt.where(mid), d = rt.where(e), u0 = a0, u1 = d; auto out = [&](double z) { return dist(v.px(rt.at(z)), {H, H}) > H + 14; };
        while (u0 > 0 && !out(u0)) u0 -= 2;
        while (u1 < real && !out(u1)) u1 += 2;
        L q = rt.sub(std::max(0., u0), std::min(real, u1)); if (q.size() > 1) c.fill(grow({path(q)}, W_ROUTE / 2 * big, JoinType::Miter, EndType::Round, 3), k.route);
        if (!t.arrow) return;
        double stop = real > d + 1 ? 1e9 : 70; V z0 = v.px(e); while (d < rt.total() && dist(v.px(rt.at(d)), {H, H}) < H - 3.5 && (d < real || dist(v.px(rt.at(d)), z0) < stop)) d += .5;
        V tip = rt.at(d), b = rt.at(d - HEAD_L * big), w = (tip - b) * (1 / std::max(1e-6, dist(tip, b))); double st = std::max(0., a0 - 53 / std::pow(zoom, .7)); L bd = rt.sub(st, d - HEAD_L * big + .3); if (bd.size() < 2) return;
        Paths64 g = grow({path(bd)}, W_ARROW / 2 * big, JoinType::Miter, EndType::Butt, 3), h{path({tip, {b.x - w.y * HEAD_W / 2 * big, b.y + w.x * HEAD_W / 2 * big}, {b.x + w.y * HEAD_W / 2 * big, b.y - w.x * HEAD_W / 2 * big}})}; if (area(h[0]) < 0) std::reverse(h[0].begin(), h[0].end()); g.insert(g.end(), h.begin(), h.end()); g = clip(ClipType::Union, g); c.fill(g, k.arrow);
        V p0 = rt.at(st), p1 = rt.at(st + 3), n = (p1 - p0) * (1 / std::max(1e-6, dist(p0, p1))), a{p0.x - n.y * 9 * big, p0.y + n.x * 9 * big}, o{p0.x + n.y * 9 * big, p0.y - n.x * 9 * big};
        for (auto &p : g) { L l; for (auto &z : p) l.push_back(vt(z)); l.push_back(l[0]); lines(c, l, 1.05, [&](V q) { return segd(q, a, o) < .4; }); } c.ink(k.ink);
    }
    static void finish(const Canvas &c, uint8_t *o) {
        const int M = Canvas::M; for (int y = 0; y < NT_SIDE; y++) for (int x = 0; x < NT_SIDE; x++) { int s[3] = {0, 0, 0}; for (int j = 0; j < SS; j++) { const uint8_t *p = &c.c[(size_t(y * SS + j) * M + x * SS) * 3]; for (int i = 0; i < SS * 3; i++) s[i % 3] += p[i]; } double a = std::max(0., std::min(1., H - std::hypot(x + .5 - H, y + .5 - H) + .5)); for (int i = 0; i < 3; i++) *o++ = uint8_t((s[i] + SS * SS / 2) / (SS * SS)); *o++ = uint8_t(std::lround(a * 255)); }
    }
};
}      // namespace

extern "C" {
double nt_reach(void) { return 640; }
int32_t nt_draw(const nt_turn *t, uint8_t *rgba, double *place) {
    if (!t || !rgba || t->route_n < 2) return -1;
    try { Engine e(*t); double p[6]; e.draw(rgba, p); if (place) std::memcpy(place, p, sizeof p); return 0; } catch (...) { return -2; }
}
int32_t nt_png(const uint8_t *src, int32_t w, int32_t h, int32_t limit, uint8_t *out, int32_t cap) {
    size_t n = size_t(w) * h; std::unordered_map<uint32_t, int> cnt; for (size_t i = 0; i < n; i++) if (src[4 * i + 3] == 255) cnt[uint32_t(src[4 * i]) << 16 | src[4 * i + 1] << 8 | src[4 * i + 2]]++;
    std::vector<std::pair<int, uint32_t>> top; for (auto &x : cnt) top.push_back({x.second, x.first}); std::sort(top.rbegin(), top.rend()); std::set<uint32_t> main; for (size_t i = 0; i < top.size() && i < 12; i++) main.insert(top[i].second);
    std::vector<uint8_t> a(n * 4), raw; std::vector<uint8_t> z;
    for (int q : {1, 6, 10, 16, 24, 32, 48, 64}) {
        for (size_t i = 0; i < n; i++) { const uint8_t *s = src + 4 * i; uint8_t *d = &a[4 * i]; bool m = q == 1 || main.count(uint32_t(s[0]) << 16 | s[1] << 8 | s[2]); for (int j = 0; j < 3; j++) d[j] = m ? s[j] : uint8_t(std::min(255, (s[j] + q / 2) / q * q)); d[3] = s[3]; if (!d[3]) d[0] = d[1] = d[2] = 0; }
        raw.clear(); raw.reserve(n * 4 + h); int B = w * 4; std::vector<uint8_t> f[5]; for (auto &x : f) x.resize(size_t(B));
        for (int y = 0; y < h; y++) {      // 每一列選最好壓的方式
            const uint8_t *c = &a[size_t(y) * B], *u = y ? c - B : nullptr; long best = 1L << 60; int k = 0;
            for (int m = 0; m < 5; m++) { long s = 0; for (int i = 0; i < B; i++) { int l = i > 3 ? c[i - 4] : 0, t = u ? u[i] : 0, g = u && i > 3 ? u[i - 4] : 0, p = 0; if (m == 1) p = l; else if (m == 2) p = t; else if (m == 3) p = (l + t) / 2; else if (m == 4) { int e = l + t - g, pa = std::abs(e - l), pb = std::abs(e - t), pc = std::abs(e - g); p = pa <= pb && pa <= pc ? l : pb <= pc ? t : g; } uint8_t v = uint8_t(c[i] - p); f[m][i] = v; s += v < 128 ? v : 256 - v; } if (s < best) { best = s; k = m; } }
            raw.push_back(uint8_t(k)); raw.insert(raw.end(), f[k].begin(), f[k].end());
        }
        uLongf m = compressBound(uLong(raw.size())); z.resize(m); if (compress2(z.data(), &m, raw.data(), uLong(raw.size()), 9) != Z_OK) return -1; z.resize(m);
        if (int32_t(m) + 57 <= limit) break;
    }
    if (int32_t(z.size()) + 57 > std::min(limit, cap)) return -1;
    uint8_t *p = out; auto be = [&](uint32_t v) { for (int i = 24; i >= 0; i -= 8) *p++ = uint8_t(v >> i); }; auto chunk = [&](const char *id, const uint8_t *d, uint32_t m) { be(m); uint8_t *s = p; std::memcpy(p, id, 4); p += 4; if (m) std::memcpy(p, d, m); p += m; be(uint32_t(crc32(0, s, m + 4))); };
    const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10}; std::memcpy(p, sig, 8); p += 8; uint8_t hd[13] = {uint8_t(w >> 24), uint8_t(w >> 16), uint8_t(w >> 8), uint8_t(w), uint8_t(h >> 24), uint8_t(h >> 16), uint8_t(h >> 8), uint8_t(h), 8, 6, 0, 0, 0};
    chunk("IHDR", hd, 13); chunk("IDAT", z.data(), uint32_t(z.size())); chunk("IEND", nullptr, 0); return int32_t(p - out);
}
}
