// 路線的幾何、要在儀表上提示的彎、跟著定位走
import Foundation
import CoreLocation

/// 一筆定位；speed 公尺／秒（小於 0＝沒有）、course 行進方向（nil＝沒有）
struct Fix { var at: CLLocationCoordinate2D, acc: Double, speed: Double, course: Double?, time: Double }

struct NavTurn {
    let s: Double                      // 從起點算幾公尺
    let type: Int                      // Valhalla 的動作代碼，4＝目的地
    let text: String, road: String, symbol: String
    let hook: Bool
    var out: Double? = nil             // 圓環：從起點算幾公尺的地方離開
    var last: Double { out ?? s }
    var end: Bool { type == 4 }
    var via: Bool { type == Turn.via }
    var left: Bool { (12...16).contains(type) }
    /// 儀表上條的字，越短越大
    var word: String {
        if hook { return "兩段左轉" }
        switch type {
        case 4: return "目的地"
        case Turn.via: return "中繼點"
        case 9: return "靠右前"
        case 10: return "右轉"
        case 11: return "右後轉"
        case 12, 13: return "迴轉"
        case 14: return "左後轉"
        case 15: return "左轉"
        case 16: return "靠左前"
        case 18, 20, 23: return "靠右"
        case 19, 21, 24: return "靠左"
        case 26: return text.contains("第") ? "圓環第\(text.filter(\.isNumber))出口" : "圓環"
        default: return "直走"
        }
    }
    /// 儀表內建圖示：遠、近（500 公尺內）
    var icon: (UInt8, UInt8) {
        switch type {
        case 4, Turn.via: return (1, 2)      // 中繼點也用「目的地」圖示，官方在這台車上用過
        case 9: return (30, 31)
        case 10: return (23, 24)
        case 11: return (15, 16)
        case 12: return (42, 43)
        case 13: return (40, 41)
        case 14: return (13, 14)
        case 15: return (21, 22)
        case 16: return (28, 29)
        case 18, 20, 23: return (19, 20)
        case 19, 21, 24: return (17, 18)
        case 26: return (25, 25)
        default: return (34, 35)
        }
    }
}

final class Track: @unchecked Sendable {
    let line: [CLLocationCoordinate2D], s: [Double], turns: [NavTurn], seconds: Double
    let vias: [(place: Place, s: Double)]                       // 中繼點，從起點算幾公尺
    let bends: [(from: Double, by: Double)]                     // 每個彎：進去的方向、轉幾度
    var total: Double { s[s.count - 1] }
    let no: Int                                                 // 第幾條路線，圖的名字用
    let route: RouteResult                                      // 比對前面的施工要用
    var signs: Signs                                            // 儀表上條寫的路名
    /// 沿路每一小段叫什麼路要問路線引擎（台北到墾丁約 0.02 秒），在背景做；還沒問到以前用轉彎那條的路名
    func learn() -> Track { signs = Signs(self, Router.shared.names(route)); return self }
    private let before: Int                                     // 之前已經過了幾個中繼點，編號接著算
    private static let lock = NSLock()
    private static var made = 0
    private static func number() -> Int { lock.lock(); defer { lock.unlock() }; made += 1; return made }
    private static let skip: Set<Int> = [0, 1, 2, 3, 4, 5, 6, 7, 8, 17, 22, 25, 27, 28, 29, 37, 38]   // 出發、直走、匯入等，不用提示

    init(_ r: RouteResult, before: Int = 0) {
        no = Self.number(); self.before = before; route = r; signs = Signs()
        var l = r.line
        while l.count < 2 { l.append(l.last ?? CLLocationCoordinate2D(latitude: 23.75, longitude: 120.95)) }
        var a = [0.0]
        for i in 1..<l.count { a.append(a[i - 1] + Router.km(l[i - 1], l[i]) * 1000) }
        line = l; s = a; seconds = r.seconds
        vias = r.vias.map { ($0.place, a[min($0.b, a.count - 1)]) }
        var t = r.turns.filter { !Self.skip.contains($0.type) && $0.b < a.count }.map { NavTurn(s: a[$0.b], type: $0.type, text: $0.text, road: $0.road, symbol: $0.symbol, hook: $0.hook, out: $0.out.map { a[min($0, a.count - 1)] }) }
        t.append(NavTurn(s: a[a.count - 1], type: 4, text: "目的地", road: "", symbol: "flag.checkered", hook: false))
        turns = t
        func way(_ x: Double, _ y: Double) -> Double {      // 這時候還不能用自己的方法
            func at(_ d: Double) -> CLLocationCoordinate2D {
                let d = min(max(d, 0), a[a.count - 1])
                var i = 0, j = a.count - 1
                while i < j - 1 { let m = (i + j) / 2; if a[m] <= d { i = m } else { j = m } }
                let w = a[i + 1] - a[i], k = w > 0 ? (d - a[i]) / w : 0
                return CLLocationCoordinate2D(latitude: l[i].latitude + (l[i + 1].latitude - l[i].latitude) * k, longitude: l[i].longitude + (l[i + 1].longitude - l[i].longitude) * k)
            }
            return Router.bearing(at(x), at(y))
        }
        bends = t.map { let h = way($0.s - 25, max(0.5, $0.s - 2)); return (h, abs(Router.diff(way($0.s + 2, $0.s + 25), h))) }
        signs = Signs(self, [])
    }

    /// 在 x 公尺的是第幾個中繼點（只經過的不算）
    func stopNo(_ x: Double) -> Int { before + (vias.filter { $0.place.stop }.firstIndex { abs($0.s - x) < 1 } ?? 0) + 1 }

    /// 走到 d 公尺時在第幾段
    func index(_ d: Double) -> Int {
        var a = 0, b = s.count - 1
        while a < b - 1 { let m = (a + b) / 2; if s[m] <= d { a = m } else { b = m } }
        return a
    }
    func point(_ d: Double) -> CLLocationCoordinate2D {
        let d = min(max(d, 0), total), i = index(d), w = s[i + 1] - s[i], k = w > 0 ? (d - s[i]) / w : 0
        return CLLocationCoordinate2D(latitude: line[i].latitude + (line[i + 1].latitude - line[i].latitude) * k, longitude: line[i].longitude + (line[i + 1].longitude - line[i].longitude) * k)
    }
    /// a 到 b 公尺的方向，0＝北、90＝東
    func heading(_ a: Double, _ b: Double) -> Double { let h = Router.bearing(point(a), point(b)); return h < 0 ? h + 360 : h }
    func part(_ a: Double, _ b: Double) -> [CLLocationCoordinate2D] {
        let a = max(0, a), b = min(max(a, b), total), i = index(a), j = index(b)
        return [point(a)] + (j > i ? Array(line[(i + 1)...j]) : []) + [point(b)]
    }
    /// 在 d 公尺之後的第一個彎
    func next(_ d: Double) -> Int { turns.firstIndex { $0.s > d } ?? turns.count - 1 }
    /// 畫面上要提示的彎：圓環要離開了才換下一個
    func shown(_ d: Double) -> Int { turns.firstIndex { $0.last > d } ?? turns.count - 1 }
}

/// 該轉的路口有沒有轉：過了路口以後，比「照轉的話現在該在哪」和「直直騎過去」哪個比較像（位置和車頭方向合起來比，1 度當成 0.309 公尺）。
/// 12/30 用電腦試 700 條隨機路線加定位誤差：超過 10 秒才發現的，前面有路 1.3% → 0.2%、圖上沒有路 3.7% → 0；4,802 次照轉多誤判 7 次
struct Turned {
    let i: Int, s: Double                                      // 第幾個彎、在路線幾公尺
    var road: [CLLocationCoordinate2D] = []                    // 直走那條路（先算好的備用路線），沒有就只比直線
    private let h: Double, left: Bool, q: CLLocationCoordinate2D, fx: Double, fy: Double, kx: Double, line: [CLLocationCoordinate2D]
    private var lean = 0.0, seen = 0                           // 進路口前平均往右偏幾公尺（靠右騎＋定位飄移）
    private(set) var rode: Double?                             // 過路口以後騎了幾公尺
    private var hit = 0
    init(_ t: Track, _ i: Int) {
        self.i = i; s = t.turns[i].s; h = t.bends[i].from; left = t.turns[i].left || [19, 21, 24].contains(t.turns[i].type); q = t.point(s)
        let r = h * .pi / 180
        fx = sin(r); fy = cos(r); kx = 111320 * cos(q.latitude * .pi / 180)
        line = [q, Router.move(q, h, 420)]
    }
    /// 離這條線最近的地方：距離加上方向差
    static func off(_ p: CLLocationCoordinate2D, _ l: [CLLocationCoordinate2D], _ c: Double) -> Double {
        let kx = 111320 * cos(p.latitude * .pi / 180)
        var best = Double.infinity
        for i in 1..<max(1, l.count) {
            let x = (l[i - 1].longitude - p.longitude) * kx, y = (l[i - 1].latitude - p.latitude) * 110570
            let dx = (l[i].longitude - l[i - 1].longitude) * kx, dy = (l[i].latitude - l[i - 1].latitude) * 110570, n = dx * dx + dy * dy
            guard n > 1e-4 else { continue }
            let k = min(1, max(0, -(x * dx + y * dy) / n))
            best = min(best, hypot(x + k * dx, y + k * dy) + 0.309 * abs(Router.diff(c, atan2(dx, dy) * 180 / .pi)))
        }
        return best
    }
    /// true＝沒有轉。slow＝正在減速
    mutating func feed(_ t: Track, _ f: Fix, _ v: Double, _ c: Double?, _ dt: Double, slow: Bool) -> Bool {
        let x = (f.at.longitude - q.longitude) * kx, y = (f.at.latitude - q.latitude) * 110570, along = x * fx + y * fy
        guard let r0 = rode else {
            if along > -6 { if hypot(x, y) < 45 { rode = max(0, along) } } else if along > -160, v > 3 {
                let a = t.heading(max(0, s + along - 8), s + along + 8), r = a * .pi / 180, n = t.point(s + along)
                let e = (f.at.longitude - n.longitude) * kx * cos(r) - (f.at.latitude - n.latitude) * 110570 * sin(r)
                if abs(Router.diff(a, h)) < 25, abs(e) < 40 { seen += 1; lean += (e - lean) * max(0.2, 1 / Double(seen)) }
            }
            return false
        }
        let r = r0 + v * min(dt, 10)
        rode = r
        // 兩段式左轉：剛過路口還在減速，是要去待轉區，不算（1/1 電腦試：待轉區離轉彎點 32 公尺時誤判 26% → 3%）
        if left, slow, r0 < 60 { hit = 0; return false }
        guard let c, v >= 3 else { return false }
        guard along >= (left ? (v < 6.5 ? 34 : 30) : 12) else { hit = 0; return false }
        let p = CLLocationCoordinate2D(latitude: f.at.latitude + lean * fx / 110570, longitude: f.at.longitude - lean * fy / kx)
        let a = Self.off(p, t.part(s + r - 50 - 0.1 * r, s + r + 15 + 0.1 * r), c), b = min(Self.off(p, line, c), Self.off(p, road, c))
        hit = a - b > max(8, 0.65 * f.acc) && b < 12 + f.acc ? hit + 1 : 0
        if hit >= (f.acc > 20 ? 5 : 3) { hit = 0; return true }
        return false
    }
}

/// 沿著路線走到哪裡、有沒有走錯。做法和參數用 247 條真的路線加上定位誤差試過（2,639 公里誤判 0 次）：
/// 漏轉中位 3 秒發現（1.0.2 是 5 到 7 秒）；兩段式左轉還在待轉時不會提早換下一個彎
struct Follower {
    enum Event { case ok, weak, off }      // weak＝訊號太弱不採用；off＝走錯了，要重新算
    let t: Track
    private(set) var pos = 0.0             // 沿路線走了幾公尺
    private(set) var speed = 0.0
    private(set) var gap = 0.0             // 離路線幾公尺
    private(set) var time: Double?         // 最後一次採用的定位時間
    private var course: Double?            // 最後的車頭方向，停下來也留著
    private var good: Double?              // 最後一次對得上路線的時間
    private var at: CLLocationCoordinate2D?            // 最後一次採用的定位
    private var dead: (pos: Double, at: Double)?       // 沒有定位時用儀表車速推算到哪裡
    private var bad = 0, back = 0, wrong = 0, miss = 0
    private var last4: [Double] = [], halted = 0                                       // 最近 4 次的車速；儀表說車停著連續幾次
    private var astray = (n: 0, m: 0.0, from: 0.0), asked = -1e9                        // 車頭跟路線都對不上：連續幾次、騎了幾公尺、開始時離路線多遠；上次查地圖的時間
    private var through: [Int: (rode: Double?, hit: Int)] = [:]                         // 過了路口還一直直走
    private var cuts: [Turned] = [], roads: [Int: [CLLocationCoordinate2D]] = [:]      // 正在看的彎；直走那條路
    /// 先算好的備用路線：第 i 個彎沒轉、直直騎過去的話會走的路
    mutating func beyond(_ i: Int, _ l: Track) {
        let r = [t.point(t.turns[i].s)] + l.part(0, 670)
        roads = [i: r]
        for k in cuts.indices where cuts[k].i == i { cuts[k].road = r }
    }
    /// 最近跟著路線走時平均偏幾公尺（定位飄移＋靠右騎）。判斷走錯的門檻跟著它放寬，不只信手機回報的精度；換路線時帶過去
    private(set) var drift: Double
    init(_ t: Track, at: Double = 0, drift: Double = 25) { self.t = t; pos = at; self.drift = drift }

    /// 路線 a 到 b 公尺之間，離 p 最近的點；方向不合、離預期位置 go 太遠的扣分
    private func nearest(_ p: CLLocationCoordinate2D, _ course: Double?, _ a: Double, _ b: Double, _ go: Double) -> (s: Double, d: Double, g: Double)? {
        let kx = 111320 * cos(p.latitude * .pi / 180), ky = 110570.0
        var i = t.index(max(0, a)), best: (c: Double, s: Double, d: Double, g: Double)?
        while i < t.line.count - 1, t.s[i] <= b {
            let x = (t.line[i].longitude - p.longitude) * kx, y = (t.line[i].latitude - p.latitude) * ky
            let dx = (t.line[i + 1].longitude - t.line[i].longitude) * kx, dy = (t.line[i + 1].latitude - t.line[i].latitude) * ky, q = dx * dx + dy * dy
            if q > 0 {
                let k = min(1, max(0, -(x * dx + y * dy) / q)), d = hypot(x + k * dx, y + k * dy)
                let g = course.map { abs(Router.diff($0, atan2(dx, dy) * 180 / .pi)) } ?? 0
                let s = t.s[i] + k * (t.s[i + 1] - t.s[i]), c = d + (g < 50 ? 0 : g < 100 ? 12 : 30) + 0.03 * min(300, abs(s - go))
                if best == nil || c < best!.c - 1e-9 { best = (c, s, d, g) }
            }
            i += 1
        }
        return best.map { ($0.s, $0.d, $0.g) }
    }

    /// parked＝儀表說車停著：定位這時候常常自己飄，不能當成在騎（1/1 電腦試，原本的誤判有很多是這樣來的）
    mutating func feed(_ raw: Fix, parked: Bool = false) -> Event {
        guard raw.acc >= 0, raw.acc <= 65 else { return .weak }
        var f = raw
        if parked, f.speed < 4 { f.speed = 0; f.course = nil; halted += 1 } else { halted = 0 }
        let dt = time.map { max(0, f.time - $0) } ?? 0
        if dt > 3.5 || halted > 3 { fresh() }
        var e = follow(f)
        if e == .ok, let c = f.course, speed >= 1.8, adrift(f, c, min(dt, 3)) { e = .off }
        if e == .ok, straight(f, min(dt, 10)) { e = .off }
        if e == .off { fresh(); bad = 0; wrong = 0; miss = 0 }
        return e
    }
    private mutating func fresh() { astray = (0, 0, 0); through = [:] }

    /// 方向不對：前 30 到後 41 公尺的路線，沒有一段跟車頭差 50 度以內，連續 4 次、騎了 15 公尺，而且離路線越來越遠。
    /// 這時候地圖上真的有別條路就算走錯；沒有路（加油站、停車場）就等到騎了 40 公尺
    private mutating func adrift(_ f: Fix, _ c: Double, _ dt: Double) -> Bool {
        let a = max(0, pos - 60), b = pos + 80, w = nearest(f.at, nil, a, b, (a + b) / 2), d = w?.d ?? 999, z = d < 50 ? max(pos, w!.s) : pos
        var g = Double.infinity
        if z < t.total - 60 {
            for o in stride(from: -30.0, to: Double(Int(41 + f.acc)), by: 10) where z + o >= 0 && z + o < t.total - 12 { g = min(g, abs(Router.diff(c, t.heading(z + o, min(t.total, z + o + 10))))) }
        }
        guard g.isFinite, g > 50 else { astray = (0, 0, 0); return false }
        if astray.n == 0 { astray.from = d }
        astray.n += 1; astray.m += speed * dt
        guard astray.n >= 4, astray.m >= 15 * (f.acc > 20 ? 1.3 : 1), d - astray.from >= 8 else { return false }
        if astray.m >= 40 { return true }
        guard f.time - asked > 1.5 else { return false }
        asked = f.time
        return DrawData.shared.passes(f.at, c, 10 + 0.6 * f.acc)
    }
    /// 該轉卻直走：過路口右轉 22、左轉 34 公尺了，車頭還朝著進路口的方向，跟轉完以後的路線都差 45 度以上，連續 4 次
    private mutating func straight(_ f: Fix, _ dt: Double) -> Bool {
        var hit = false
        for (i, n) in t.turns.enumerated() where !n.end && !n.via && t.bends[i].by >= 50 {
            guard var x = through[i] ?? (n.s > pos - 20 && n.s < pos + 80 ? (nil, 0) : nil) else { continue }
            defer { through[i] = x }
            let h = t.bends[i].from, o = t.point(n.s), r = h * .pi / 180
            let dx = (f.at.longitude - o.longitude) * 111320 * cos(o.latitude * .pi / 180), dy = (f.at.latitude - o.latitude) * 110570, along = dx * sin(r) + dy * cos(r)
            guard let was = x.rode else { if along > -6, hypot(dx, dy) < 45 { x.rode = max(0, along) }; continue }
            let rode = was + speed * dt
            x.rode = rode
            guard rode <= 300, let c = f.course, speed >= 1.8 else { continue }
            let left = n.left || [19, 21, 24].contains(n.type)
            var g = Double.infinity
            for e in stride(from: 4.0, to: Double(Int(rode + 20 + f.acc)), by: 10) where n.s + e < t.total - 12 { g = min(g, abs(Router.diff(c, t.heading(n.s + e, min(t.total, n.s + e + 10))))) }
            x.hit = along >= (left ? 34 : 22) * (f.acc > 20 ? 1.3 : 1) && abs(Router.diff(c, h)) < 35 && g.isFinite && g > 45 ? x.hit + 1 : 0
            if x.hit >= 4 { hit = true }
        }
        return hit
    }

    private mutating func follow(_ f: Fix) -> Event {
        let first = time == nil, dt = time.map { max(0, f.time - $0) } ?? 0
        var v = f.speed
        if v < 0 {      // 室內、訊號差時 iPhone 不給速度（12/25 手機實測）。不能一直沿用剛才的，不然騎進地下停車場會以為還在騎：用兩次定位的距離估，只會變慢
            v = speed
            if let p = at, dt > 0.5 { v = min(v, Router.km(p, f.at) * 1000 / dt) }
        }
        let go = dead.map { $0.pos + speed * min(max(0, f.time - $0.at), 180) } ?? pos + speed * min(dt, 180)
        let a = first ? pos : min(pos, go) - 70, b = first ? pos + 160 : max(go, pos) + max(70, v * max(dt, 1) * 2 + 60), c = v > 2.5 ? f.course : nil
        if let c { course = c }
        let base = max(min(f.acc, 40) * 0.6, drift), tol = 30 + base
        var w = nearest(f.at, c, a, b, go)
        // 出隧道剛好停紅燈，車速是 0，只找附近會找不到：從上次對得上的時間算，可能騎了多遠就往前找多遠
        if first || good != nil, (w?.d ?? 1e9) > tol {
            let far = first ? pos + 400 : pos + 30 * min(f.time - good!, 1800) + 60
            if far > b, let n = nearest(f.at, c, b, far, go), n.d <= tol { w = n }
        }
        time = f.time; at = f.at; speed = v; dead = nil
        last4 = (last4 + [v]).suffix(4)
        let slow = v < 0.8 * (last4.max() ?? 0)
        for (i, n) in t.turns.enumerated() where n.s > pos + 6 && n.s < pos + 170 && !n.end && !n.via && t.bends[i].by >= 40 && !cuts.contains(where: { $0.i == i }) {
            var k = Turned(t, i); k.road = roads[i] ?? []; cuts.append(k)
        }
        cuts.removeAll { k in k.rode.map { $0 > 420 || k.s + $0 > t.total - 30 } ?? (pos > k.s + 60) }
        var past = false
        for k in cuts.indices { if cuts[k].feed(t, f, v, c, dt, slow: slow) { past = true } }
        defer { if past { bad = 0; wrong = 0; miss = 0 } }
        guard let m = w else { return past ? .off : .ok }
        if m.d <= tol { good = f.time }
        gap = m.d
        let ahead = c != nil && m.s < t.total - 3 ? abs(Router.diff(c!, t.heading(m.s + 1, m.s + 14))) : 0
        let kx = 111320 * cos(f.at.latitude * .pi / 180)
        var wide = false, gone = false, near = false, keep = Double.infinity
        for (i, n) in t.turns.enumerated() where n.s >= pos - 100 && n.s <= max(m.s, pos) + 100 {
            // 左轉常要兩段式：先往前騎、再待轉，不算走錯；到中繼點附近會找地方停，也放寬
            if n.left && abs(n.s - pos) < 45 || n.via && abs(n.s - pos) < 100 { wide = true }
            if !n.end, t.bends[i].by >= 40, abs(n.s - m.s) < 22 + base { near = true }        // 剛要轉或剛轉完，車頭和路線對不上是正常的
            guard !n.end, t.bends[i].by >= 40, let h = course, abs(Router.diff(h, t.bends[i].from)) < 35 else { continue }   // 車頭還朝著進路口的方向
            if m.s > n.s - 1, m.s < n.s + 26, n.s >= pos - 0.6 { keep = min(keep, n.s) }                                    // 還沒真的轉過去：先停在這個彎
            guard c != nil, v > 3, ahead > 35, m.d > 8 + base, !n.via else { continue }
            let p = t.point(n.s), r = t.bends[i].from * .pi / 180
            let along = (f.at.longitude - p.longitude) * kx * sin(r) + (f.at.latitude - p.latitude) * 110570 * cos(r)       // 直直騎過路口幾公尺
            let turnLeft = n.left || [19, 21, 24].contains(n.type), far: Double = turnLeft ? (v > 6.5 ? 26 : 34) : 8
            if along < 90 + base, along > far + base * 1.1 { gone = true }
        }
        miss = gone ? miss + 1 : 0
        wrong = c != nil && m.g > 125 && v > 2.5 && m.d < tol ? wrong + 1 : 0      // 往回騎：時速 9 以上就看
        if m.d > tol + (wide ? 12 : 0) { bad += v <= 1.5 ? 0 : ahead > 35 ? 3 : 1 } else if ahead > 45, m.d > 11 + base * 1.6, v > 3, !wide, !near { bad += m.d > 20 + base ? 3 : 2 } else {
            bad = 0
            if ahead < 25, !near, v > 2 { drift += (min(28, m.d) - drift) * 0.08 }
            let s = min(m.s, keep - 0.5)
            if s >= pos || first { pos = s; back = 0 } else if v > 1.5, m.s < pos - 3 {   // 往回跳先不理，連續 4 次才算真的
                back += 1
                if back >= 4 { pos = s; back = 0 }
            } else { back = 0 }
        }
        if past || miss >= 2 || bad >= 5 || wrong >= 5 { bad = 0; wrong = 0; miss = 0; return .off }
        return .ok
    }

    /// 推算現在走到哪裡（多算 0.8 秒，補上傳輸和下一次更新前的時間）；隧道裡沒有定位時用最後的車速推，最多推 5 分鐘。
    /// 不越過下一個彎：要等定位確認真的轉過去
    func now(_ at: Double) -> Double {
        guard let time, bad == 0, dead != nil || speed >= 1 else { return pos }
        let dt = min(at - (dead?.at ?? time) + 0.8, 300)
        guard dt > 0 else { return dead?.pos ?? pos }
        return min((dead?.pos ?? pos) + (speed >= 1 ? speed * dt : 0), max(pos, t.turns[t.next(pos)].s + 3), t.total)
    }
    /// 沒有定位時，改用儀表回報的車速（公尺／秒）推算；停在隧道裡就不會一直往前跑
    mutating func roll(_ v: Double, _ at: Double) {
        guard let time, bad == 0 else { return }
        let from = dead?.at ?? time
        guard at > from else { return }
        dead = ((dead?.pos ?? pos) + (speed + v) / 2 * min(at - from, 60), at)
        speed = v
    }
}

/// 模擬行駛：沿著路線走，轉彎前減速，途中停兩次
struct Drive {
    let t: Track
    private(set) var s = 0.0, v = 0.0, hold = 0.0
    private var last: Double?, stops: [Double]
    init(_ t: Track) { self.t = t; stops = t.total > 800 ? [t.total * 0.3, t.total * 0.65] : [] }
    var moving: Bool { v > 0.5 }
    mutating func step(_ now: Double, _ rate: Double) -> Fix {
        let real = last.map { min(3, now - $0) } ?? 1
        last = now
        if hold > 0 { hold -= real; v = 0 } else {
            var left = real * rate
            while left > 0 {   // 每半秒算一次，加速時才不會衝過頭
                let dt = min(0.5, left), n = t.turns.first { $0.s > s + 0.5 }?.s ?? t.total
                left -= dt
                var top = min(12.5, sqrt(25 + 3.2 * max(0, n - s)))
                if let x = stops.first {
                    if x - s < 3 { stops.removeFirst(); hold = 10; v = 0; break }
                    top = min(top, 1 + sqrt(3.2 * max(0, x - s)))
                }
                v = min(top, v + 1.8 * dt)
                s = min(t.total, s + v * dt)
            }
        }
        return Fix(at: t.point(s), acc: 5, speed: v * rate, course: v > 1 ? t.heading(s - 3, s + 3) : nil, time: now)
    }
}

enum Sun {
    /// 天黑了沒（日落約 10 分鐘後到日出約 10 分鐘前）
    static func night(_ c: CLLocationCoordinate2D, _ at: Date) -> Bool {
        let r: Double = .pi / 180, j: Double = at.timeIntervalSince1970 / 86400 - 10957.5   // 2000 年起的天數
        let g: Double = (357.529 + 0.98560028 * j) * r
        let k: Double = 1.915 * sin(g) + 0.02 * sin(2 * g)
        let l: Double = (280.459 + 0.98564736 * j + k) * r, e: Double = 23.439 * r
        let ra: Double = atan2(cos(e) * sin(l), cos(l)), dec: Double = asin(sin(e) * sin(l))
        let st: Double = (18.697374558 + 24.06570982441908 * j) * 15 + c.longitude
        let h: Double = st * r - ra, a: Double = c.latitude * r
        let up: Double = sin(a) * sin(dec) + cos(a) * cos(dec) * cos(h)
        return asin(up) < -3 * r
    }
}
