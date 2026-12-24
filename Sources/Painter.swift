// 奶茶色的儀表圖。道路、水域、綠地讀 draw.sqlite（map/draw.py 產生）；沒有這個檔時只畫路線
import UIKit
import SQLite3
import CoreLocation

final class DrawData: @unchecked Sendable {
    static let shared = DrawData()
    static let size: [Double] = [0.01, 0.1, 1, 0.1, 1]     // 每一層一格幾度
    private var db: OpaquePointer?
    private var memo: [Int: [UInt8]] = [:], order: [Int] = []
    private let lock = NSLock()
    var ready: Bool { lock.lock(); defer { lock.unlock() }; return db != nil }

    func open(_ u: URL) {
        close()
        guard FileManager.default.fileExists(atPath: u.path) else { return }
        var d: OpaquePointer?
        if sqlite3_open_v2(u.path, &d, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK { lock.lock(); db = d; lock.unlock() } else { sqlite3_close(d) }
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        if let db { sqlite3_close(db) }
        db = nil; memo = [:]; order = []
    }

    /// 一格的內容：[類別 u8｜點數 u16｜(x i16, y i16)…]，從格子西南角算，一格 8192 單位
    func cell(_ z: Int, _ x: Int, _ y: Int) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        let k = z * 10_000_000_000 + y * 100_000 + x
        if let m = memo[k] { return m }
        var st: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, "SELECT data FROM cell WHERE id=\(k)", -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var r: [UInt8] = []
        if sqlite3_step(st) == SQLITE_ROW, let b = sqlite3_column_blob(st, 0),
           let raw = try? (Data(bytes: b, count: Int(sqlite3_column_bytes(st, 0))) as NSData).decompressed(using: .zlib) { r = [UInt8](raw as Data) }
        memo[k] = r; order.append(k)
        if order.count > 240 { memo[order.removeFirst()] = nil }
        return r
    }
}

extension UIColor {
    convenience init(hex h: UInt32) { self.init(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
}

/// 白天奶茶色、晚上深咖啡色
struct Skin {
    let water, land, green, edge, road, fast, route, arrow, rim, pin, page, ink, sub, line, out: UIColor
    private init(_ v: [UInt32]) {
        let c = v.map { UIColor(hex: $0) }
        water = c[0]; land = c[1]; green = c[2]; edge = c[3]; road = c[4]; fast = c[5]; route = c[6]; arrow = c[7]; rim = c[8]; pin = c[9]; page = c[10]; ink = c[11]; sub = c[12]; line = c[13]; out = c[14]
    }
    static let day = Skin([0xC4D8DE, 0xEEDFCC, 0xDDDCB4, 0xCDB497, 0xFFFFFF, 0xDFC7AB, 0xD9A066, 0x8A4513, 0xFFFBF5, 0xAE5A4D, 0xFBF6EF, 0x3A2618, 0x7D6450, 0xE5D3BF, 0xFFFFFF])
    static let night = Skin([0x1D2B30, 0x2B1D13, 0x2F2B18, 0x1A100A, 0x6B5039, 0x412E20, 0x9A5B28, 0xFFC886, 0x1A100A, 0xFFF3E2, 0x1C110A, 0xFFF3E2, 0xC9AB8C, 0x4A3524, 0x000000])
}

/// 把經緯度換成圖上的點；up＝圖的上方是哪個方向（度），mpp＝一點幾公尺，o＝at 在圖上的位置
struct Lens {
    let mpp: Double, o: CGPoint, n: Double
    private let la: Double, lo: Double, kx: Double, ky: Double, cu: Double, su: Double
    init(_ at: CLLocationCoordinate2D, up: Double, mpp: Double, o: CGPoint, n: Double) {
        self.mpp = mpp; self.o = o; self.n = n
        la = at.latitude; lo = at.longitude
        kx = 111320 * cos(at.latitude * .pi / 180) / mpp; ky = 110570 / mpp
        cu = cos(up * .pi / 180); su = sin(up * .pi / 180)
    }
    func px(_ lat: Double, _ lon: Double) -> CGPoint {
        let x = (lon - lo) * kx, y = (lat - la) * ky
        return CGPoint(x: o.x + x * cu - y * su, y: o.y - (x * su + y * cu))
    }
    func px(_ c: CLLocationCoordinate2D) -> CGPoint { px(c.latitude, c.longitude) }
    /// 畫面最多看得到的範圍
    var box: (s: Double, w: Double, n: Double, e: Double) {
        let r = hypot(o.x - n / 2, o.y - n / 2) + n / 2, a = r / ky, b = r / kx   // 圖都是圓的
        return (la - a, lo - b, la + a, lo + b)
    }
}

enum Painter {
    // MARK: 轉彎圖（265×265 PNG，圓形、車頭朝上）
    /// stage 1＝遠（半徑 130 公尺）、2＝近（62 公尺）；後面緊接著的彎會畫在同一張
    static func turn(_ t: Track, _ i: Int, stage: Int, night: Bool) -> Data {
        let n = 265.0, half = n / 2, k = night ? Skin.night : Skin.day, a = t.turns[i], s = a.s
        let least = stage == 1 ? 130.0 : a.type == 26 ? 85 : 62, join = stage == 1 ? 220.0 : 75
        var last = s, j = i, count = 1
        while !a.end, !a.via, count < 3, j + 1 < t.turns.count, !t.turns[j + 1].end, !t.turns[j + 1].via, t.turns[j + 1].s - last <= join, t.turns[j + 1].s - s <= join * 1.7 { j += 1; last = t.turns[j].s; count += 1 }
        let from = i > 0 ? t.turns[i - 1].s + 3 : 0
        let up = s > 8 ? t.heading(max(s - 32, min(from, s - 7)), s - 2) : t.heading(s, s + 20), c0 = t.point(s)
        var v = Lens(c0, up: up, mpp: least / half, o: CGPoint(x: half, y: half), n: n)
        if last > s {   // 連續彎：縮放到全部放得下
            let w = Lens(c0, up: up, mpp: 1, o: .zero, n: n), q = t.part(s - least * 0.35, last + least * 0.45).map { w.px($0) }
            let xs = q.map(\.x), ys = q.map(\.y), cx = (xs.min()! + xs.max()!) / 2, cy = (ys.min()! + ys.max()!) / 2
            let r = max(least, q.map { hypot($0.x - cx, $0.y - cy) }.max()! * 1.06), m = r / half
            v = Lens(c0, up: up, mpp: m, o: CGPoint(x: half - cx / m, y: half - cy / m), n: n)
        }
        // 在同一條線上迴轉：回程往旁邊移，才看得出來
        let same = (a.type == 12 || a.type == 13) && Router.km(t.point(s - 22), t.point(s + 22)) < 0.008, dx = same ? (a.type == 13 ? -30.0 : 30) : 0
        func line(_ x: Double, _ y: Double) -> [CGPoint] {
            if dx == 0 || y <= s { return clean(t.part(x, y).map { v.px($0) }) }
            return clean((x < s ? t.part(x, s).map { v.px($0) } : []) + t.part(max(x, s), y).map { let p = v.px($0); return CGPoint(x: p.x + dx, y: p.y) })
        }
        let z = min(1.25, max(0.62, pow(0.98 / v.mpp, 0.42))), w = 23 * min(1.1, max(0.8, z))
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1; f.opaque = false; f.preferredRange = .standard
        let roads: [Int: Double] = [1: 17 * z, 2: 16 * z, 3: 14 * z, 4: 11 * z, 5: 6 * z, 0: 15 * z]
        func draw(_ roads: [Int: Double]) -> Data { UIGraphicsImageRenderer(size: CGSize(width: n, height: n), format: f).pngData { x in
            let c = x.cgContext
            c.addEllipse(in: CGRect(x: 0, y: 0, width: n, height: n)); c.clip()
            ground(c, v, k, 0, 3, roads)
            let r = line(s - 800, last + 800)
            stroke(c, r, w + 5, night ? k.rim : k.edge); stroke(c, r, w, k.route)
            let end = v.px(t.point(t.total))
            if a.end { pin(c, end, k, 1.35) } else if a.via { pin(c, v.px(c0), k, 1.35) } else {
                let far = a.type == 26 ? max(72, 110 / v.mpp) : 72.0
                var q = line(s - 44 * v.mpp, last + far * v.mpp)
                let less = far - (min(t.total, last + far * v.mpp) - last) / v.mpp   // 彎過去就到了：箭頭還是畫完整
                if less > 1, q.count > 1 {
                    let p = q[q.count - 1], o = q[q.count - 2], d = max(0.01, hypot(p.x - o.x, p.y - o.y))
                    q[q.count - 1] = CGPoint(x: p.x + (p.x - o.x) / d * less, y: p.y + (p.y - o.y) / d * less)
                }
                arrow(c, q, k, w * 0.68)
                if let tip = q.last, hypot(end.x - tip.x, end.y - tip.y) > 40 { pin(c, end, k, 1.1) }
            }
            if a.hook || a.via { pill(c, a.via ? "中繼點" : "兩段左轉", CGPoint(x: half, y: 29), k) }
        } }
        var d = Data()
        for least in [5, 4, 3] {   // 巷子太密就不畫最小的路，縮到官方傳過的大小以內
            d = draw(roads.filter { $0.key <= least })
            if d.count <= small { break }
        }
        return d
    }

    // MARK: 全螢幕頁（480×480 JPEG）
    /// 剩下的整條路線，北方朝上
    static func wholeLens(_ t: Track, _ pos: Double) -> Lens {
        let l = t.part(pos, t.total), la = l.map(\.latitude), lo = l.map(\.longitude)
        let c = CLLocationCoordinate2D(latitude: (la.min()! + la.max()!) / 2, longitude: (lo.min()! + lo.max()!) / 2), w = Lens(c, up: 0, mpp: 1, o: .zero, n: 480)
        let r = l.map { let p = w.px($0); return hypot(p.x, p.y) }.max()!
        return Lens(c, up: 0, mpp: max(0.8, r / 172), o: CGPoint(x: 240, y: 252), n: 480)
    }
    static func whole(_ t: Track, _ pos: Double, _ v: Lens, night: Bool) -> Data {
        page(night) { c, k in
            let e = v.mpp * 0.48   // 畫面寬幾公里
            if e < 3.5 { ground(c, v, k, 0, 3, [0: 4, 1: 7, 2: 6, 3: 4.5, 4: 2.5]) }
            else if e < 9 { ground(c, v, k, 0, 3, [0: 3.5, 1: 5.5, 2: 4.5, 3: 3]) }
            else if e < 35 { ground(c, v, k, 1, 3, [0: 3, 1: 4.5, 2: 3]) }
            else if e < 90 { ground(c, v, k, 1, 3, [0: 2.2, 1: 3, 2: 1.6]) }
            else { ground(c, v, k, 2, 4, [0: 1.5, 1: 2]) }
            let q = clean(t.part(pos, t.total).map { v.px($0) })
            stroke(c, q, 13, k.rim); stroke(c, q, 8.5, k.arrow)
            for x in t.vias where x.s > pos { pin(c, v.px(t.point(x.s)), k, 0.95) }
            pin(c, v.px(t.point(t.total)), k, 1.5)
        }
    }
    /// 附近的地圖，車頭朝上，目前位置在 (240, 320)
    static func nearLens(_ t: Track, _ pos: Double) -> Lens { Lens(t.point(pos), up: t.heading(pos - 8, pos + 22), mpp: 1.35, o: CGPoint(x: 240, y: 320), n: 480) }
    static func near(_ t: Track, _ pos: Double, _ v: Lens, night: Bool) -> Data {
        page(night) { c, k in
            ground(c, v, k, 0, 3, [1: 15, 2: 13, 3: 11, 4: 8, 5: 4, 0: 12])
            let q = clean(t.part(pos - 700, pos + 1200).map { v.px($0) })
            stroke(c, q, 19, k.rim); stroke(c, q, 13, k.arrow)
            for x in t.vias where x.s > pos - 50 && x.s < pos + 1200 { pin(c, v.px(t.point(x.s)), k, 1.2) }
            if t.total - pos < 1200 { pin(c, v.px(t.point(t.total)), k, 1.5) }
        }
    }
    static func info(_ name: String, eta: String, left: String, km: String, battery: Int, via: String = "", night: Bool) -> Data {
        page(night) { c, k in
            k.page.setFill(); c.fill(CGRect(x: 0, y: 0, width: 480, height: 480))
            text(name, 240, 86, 34, k.ink, .bold, 300)
            text("到達", 240, 138, 24, k.sub, .regular)
            text(eta, 240, 196, 80, k.ink, .bold)
            k.line.setFill(); c.fill(CGRect(x: 90, y: 258, width: 300, height: 2)); c.fill(CGRect(x: 239, y: 276, width: 2, height: 70))
            text("還有", 152, 288, 22, k.sub, .regular); text(left, 152, 326, 32, k.ink, .bold, 160)
            text("距離", 328, 288, 22, k.sub, .regular); text(km, 328, 326, 32, k.ink, .bold, 160)
            if !via.isEmpty { text(via, 240, 384, 25, k.ink, .bold, 320) }
            if battery >= 0 { text("手機電量 \(battery)%", 240, via.isEmpty ? 392 : 426, via.isEmpty ? 24 : 22, k.sub, .regular) }
        }
    }

    // MARK: 零件
    /// 官方在這台車上傳完、導航更新也有引用的整頁圖，最大 38,830 bytes（12/16 早上側錄，分 3 段）。不送比它大的
    static let limit = 37_000
    /// 轉彎圖也一樣：官方在這台車上傳過最大的是 31,680 bytes
    static let small = 31_600
    private static func page(_ night: Bool, _ draw: (CGContext, Skin) -> Void) -> Data {
        let f = UIGraphicsImageRendererFormat(), k = night ? Skin.night : Skin.day, r = CGRect(x: 0, y: 0, width: 480, height: 480)
        f.scale = 1; f.opaque = true; f.preferredRange = .standard
        let i = UIGraphicsImageRenderer(size: r.size, format: f).image { x in
            k.out.setFill(); x.cgContext.fill(r)
            x.cgContext.addEllipse(in: r); x.cgContext.clip()
            draw(x.cgContext, k)
        }
        var d = Data()
        for q in [0.72, 0.62, 0.52, 0.42, 0.32, 0.22, 0.1] {   // 道路太密就降畫質，降到放得下為止
            d = i.jpegData(compressionQuality: q) ?? Data()
            if d.count <= limit { break }
        }
        return d
    }

    /// 底圖：海、陸地、綠地、水域、道路。w＝各類道路畫多寬，沒列的不畫；國道快速道路壓在最下面（機車不能走）
    private static func ground(_ c: CGContext, _ v: Lens, _ k: Skin, _ z: Int, _ land: Int, _ w: [Int: Double]) {
        let all = CGRect(x: 0, y: 0, width: v.n, height: v.n)
        guard DrawData.shared.ready else { k.land.setFill(); c.fill(all); return }
        func fill(_ l: [[CGPoint]]?, _ col: UIColor) { c.setFillColor(col.cgColor); for p in l ?? [] { c.addLines(between: p); c.closePath(); c.fillPath() } }
        k.water.setFill(); c.fill(all)
        fill(load(v, land) { $0 == 7 }[7], k.land)
        let g = load(v, z) { $0 > 5 || w[$0] != nil }
        fill(g[9], k.green); fill(g[8], k.water); fill(g[7], k.land)
        c.setLineJoin(.round)
        func roads(_ i: Int, _ wide: Double, _ col: UIColor, _ cap: CGLineCap) {
            guard let l = g[i] else { return }
            c.setStrokeColor(col.cgColor); c.setLineWidth(wide); c.setLineCap(cap)
            for p in l { c.addLines(between: p) }
            c.strokePath()
        }
        roads(6, max(2, 8 / v.mpp), k.water, .round)
        if let x = w[0] { roads(0, x, k.fast, .round) }
        let list = [5, 4, 3, 2, 1].filter { w[$0] != nil }
        for i in list where w[i]! >= 4 { roads(i, w[i]! + 2.4, k.edge, .butt) }
        for i in list { roads(i, w[i]!, k.road, .round) }
    }

    /// 讀畫面內的格子，直接換成圖上的點，依類別分好；擠在一起的點略過，縮得很小時才不會慢
    private static func load(_ v: Lens, _ z: Int, _ want: (Int) -> Bool) -> [Int: [[CGPoint]]] {
        let q = DrawData.size[z], b = v.box, edge = 24.0
        var g: [Int: [[CGPoint]]] = [:]
        for y in Int((b.s / q).rounded(.down))...Int((b.n / q).rounded(.down)) { for x in Int((b.w / q).rounded(.down))...Int((b.e / q).rounded(.down)) {
            let d = DrawData.shared.cell(z, x, y)
            if d.isEmpty { continue }
            let la = Double(y) * q, lo = Double(x) * q, o = v.px(la, lo), e = v.px(la, lo + q), n = v.px(la + q, lo)
            let ax = (e.x - o.x) / 8192, ay = (e.y - o.y) / 8192, bx = (n.x - o.x) / 8192, by = (n.y - o.y) / 8192
            d.withUnsafeBufferPointer { p in
                var i = 0
                while i + 3 <= p.count {
                    let c = Int(p[i]), m = Int(p[i + 1]) | Int(p[i + 2]) << 8
                    i += 3
                    guard i + 4 * m <= p.count else { break }
                    if !want(c) { i += 4 * m; continue }
                    var l: [CGPoint] = [], last = CGPoint(x: 1e9, y: 1e9), x0 = 1e9, x1 = -1e9, y0 = 1e9, y1 = -1e9
                    for j in 0..<m {
                        let s = Double(Int16(bitPattern: UInt16(p[i]) | UInt16(p[i + 1]) << 8)), u = Double(Int16(bitPattern: UInt16(p[i + 2]) | UInt16(p[i + 3]) << 8))
                        i += 4
                        let a = CGPoint(x: o.x + s * ax + u * bx, y: o.y + s * ay + u * by)
                        x0 = min(x0, a.x); x1 = max(x1, a.x); y0 = min(y0, a.y); y1 = max(y1, a.y)
                        if abs(a.x - last.x) + abs(a.y - last.y) >= 0.9 || (j == m - 1 && c < 7) { l.append(a); last = a }
                    }
                    if l.count > (c > 6 ? 2 : 1), x1 > -edge, x0 < v.n + edge, y1 > -edge, y0 < v.n + edge { g[c, default: []].append(l) }
                }
            }
        } }
        return g
    }

    /// 太近的點拿掉，線條才平順
    private static func clean(_ q: [CGPoint]) -> [CGPoint] {
        guard var last = q.first else { return q }
        var o = [last]
        for p in q.dropFirst() where hypot(p.x - last.x, p.y - last.y) >= 2.5 { o.append(p); last = p }
        if let e = q.last, e != last { if o.count > 1 { o[o.count - 1] = e } else { o.append(e) } }
        return o
    }
    private static func stroke(_ c: CGContext, _ q: [CGPoint], _ w: Double, _ col: UIColor, _ cap: CGLineCap = .round) {
        guard q.count > 1 else { return }
        c.setStrokeColor(col.cgColor); c.setLineWidth(w); c.setLineJoin(.round); c.setLineCap(cap)
        c.addLines(between: q); c.strokePath()
    }
    /// 折線最後一段換成箭頭
    private static func arrow(_ c: CGContext, _ q: [CGPoint], _ k: Skin, _ w: Double) {
        guard q.count > 1, let tip = q.last else { return }
        let len = w * 2.3, wide = w * 2.5, rim = 2.2
        var r = q, s = 0.0
        while r.count > 1 {
            let a = r[r.count - 1], b = r[r.count - 2], d = hypot(a.x - b.x, a.y - b.y)
            if s + d >= len { let m = (len - s) / d; r[r.count - 1] = CGPoint(x: a.x + (b.x - a.x) * m, y: a.y + (b.y - a.y) * m); break }
            s += d; r.removeLast()
        }
        let b = r[r.count - 1], m = max(0.01, hypot(tip.x - b.x, tip.y - b.y)), ux = (tip.x - b.x) / m, uy = (tip.y - b.y) / m
        let base = CGPoint(x: tip.x - ux * len, y: tip.y - uy * len), body = r + [CGPoint(x: base.x + ux * 2, y: base.y + uy * 2)]
        func head(_ g: Double, _ col: UIColor) {
            let h = wide / 2 + g * 1.4
            c.move(to: CGPoint(x: tip.x + ux * g * 1.5, y: tip.y + uy * g * 1.5))
            c.addLine(to: CGPoint(x: base.x - uy * h - ux * g, y: base.y + ux * h - uy * g))
            c.addLine(to: CGPoint(x: base.x + uy * h - ux * g, y: base.y - ux * h - uy * g))
            c.closePath(); c.setFillColor(col.cgColor); c.fillPath()
        }
        stroke(c, body, w + rim * 2, k.rim, .butt); head(rim, k.rim)
        stroke(c, body, w, k.arrow, .butt); head(0, k.arrow)
    }
    private static func pin(_ c: CGContext, _ p: CGPoint, _ k: Skin, _ z: Double) {
        let o = CGPoint(x: p.x, y: p.y - 24 * z), b = CGMutablePath()
        b.addArc(center: o, radius: 13 * z, startAngle: .pi * 5 / 6, endAngle: .pi / 6, clockwise: false)
        b.addLine(to: p); b.closeSubpath()
        c.addPath(b); c.setFillColor(k.pin.cgColor); c.setStrokeColor(k.rim.cgColor); c.setLineWidth(2.5 * z); c.setLineJoin(.round); c.drawPath(using: .fillStroke)
        c.setFillColor(k.rim.cgColor); c.fillEllipse(in: CGRect(x: o.x - 5 * z, y: o.y - 5 * z, width: 10 * z, height: 10 * z))
    }
    private static func text(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ col: UIColor, _ weight: UIFont.Weight, _ most: Double = 460) {
        var a: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: col], z = (s as NSString).size(withAttributes: a)
        if z.width > most { a[.font] = UIFont.systemFont(ofSize: max(size * 0.62, size * most / z.width), weight: weight); z = (s as NSString).size(withAttributes: a) }   // 太長先縮小，再不行就截掉
        var t = s
        while z.width > most, t.count > 2 { t = String(t.dropLast(2)) + "…"; z = (t as NSString).size(withAttributes: a) }
        (t as NSString).draw(at: CGPoint(x: x - z.width / 2, y: y - z.height / 2), withAttributes: a)
    }
    private static func pill(_ c: CGContext, _ s: String, _ p: CGPoint, _ k: Skin) {
        c.addPath(UIBezierPath(roundedRect: CGRect(x: p.x - 60, y: p.y - 16, width: 120, height: 32), cornerRadius: 16).cgPath)
        c.setFillColor(k.ink.cgColor); c.fillPath()
        text(s, p.x, p.y, 23, k.page, .semibold)
    }
}
