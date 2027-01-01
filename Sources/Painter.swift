// 儀表圖（可可色）。道路、水域、綠地讀 draw2.sqlite（map/road.py 產生）；只有舊的 draw.sqlite 時轉彎圖用舊畫法，都沒有就只畫路線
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
    /// 道路帶著屬性（1.0.7 起的圖資），轉彎圖才畫得細
    private var rich = false
    var fine: Bool { lock.lock(); defer { lock.unlock() }; return db != nil && rich }

    func open(_ u: URL) {
        close()
        guard FileManager.default.fileExists(atPath: u.path) else { return }
        var d: OpaquePointer?
        if sqlite3_open_v2(u.path, &d, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK {
            var st: OpaquePointer?
            let r = sqlite3_prepare_v2(d, "SELECT data FROM road LIMIT 1", -1, &st, nil) == SQLITE_OK
            sqlite3_finalize(st)
            lock.lock(); db = d; rich = r; lock.unlock()
        } else { sqlite3_close(d) }
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        if let db { sqlite3_close(db) }
        db = nil; memo = [:]; order = []
    }

    private func blob(_ q: String) -> [UInt8] {
        var st: OpaquePointer?
        guard let db, sqlite3_prepare_v2(db, q, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let b = sqlite3_column_blob(st, 0),
              let raw = try? (Data(bytes: b, count: Int(sqlite3_column_bytes(st, 0))) as NSData).decompressed(using: .zlib) else { return [] }
        return [UInt8](raw as Data)
    }
    private func keep(_ k: Int, _ make: () -> [UInt8]) -> [UInt8] {
        if let m = memo[k] { return m }
        let r = make()
        memo[k] = r; order.append(k)
        if order.count > 160 { memo[order.removeFirst()] = nil }
        return r
    }
    /// 帶屬性的道路，一格的原始內容（格式見 map/road.py）
    func road(_ x: Int, _ y: Int) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return rich ? keep(-(y * 100_000 + x)) { blob("SELECT data FROM road WHERE id=\(y * 100_000 + x)") } : []
    }
    /// 這裡有沒有機車能走的路，方向跟 h 差 30 度以內、離 r 公尺以內。私人車道、停車場通道圖上本來就沒有
    func passes(_ p: CLLocationCoordinate2D, _ h: Double, _ r: Double) -> Bool {
        let fx = p.longitude / 0.01, fy = p.latitude / 0.01, cx = Int(fx.rounded(.down)), cy = Int(fy.rounded(.down))
        let kx = 111320 * cos(p.latitude * .pi / 180) * 0.01 / 8192, ky = 110570 * 0.01 / 8192
        for y in cy - 1...cy + 1 { for x in cx - 1...cx + 1 {
            let d = road(x, y), px = (fx - Double(x)) * 8192, py = (fy - Double(y)) * 8192
            let hit = d.withUnsafeBufferPointer { b -> Bool in
                var i = 0
                func vi() -> Int { var v = 0, s = 0; while i < b.count { let c = Int(b[i]); i += 1; v |= (c & 127) << s; s += 7; if c < 128 { break } }; return v & 1 == 1 ? -((v + 1) >> 1) : v >> 1 }
                while i + 8 <= b.count {
                    let a = b[i]; i += 3
                    var n = Int(b[i]); i += 1
                    if n > 127 { n = n & 127 | Int(b[i]) << 7; i += 1 }
                    guard i + 4 <= b.count else { return false }
                    var u = Int(Int16(bitPattern: UInt16(b[i]) | UInt16(b[i + 1]) << 8)), w = Int(Int16(bitPattern: UInt16(b[i + 2]) | UInt16(b[i + 3]) << 8)); i += 4
                    for _ in 1..<max(1, n) {
                        let u0 = (Double(u) - px) * kx, w0 = (Double(w) - py) * ky
                        u += vi(); w += vi()
                        guard a & 16 != 0 else { continue }
                        let dx = (Double(u) - px) * kx - u0, dy = (Double(w) - py) * ky - w0, q = dx * dx + dy * dy
                        guard q > 1e-4 else { continue }
                        let k = min(1, max(0, -(u0 * dx + w0 * dy) / q))
                        if hypot(u0 + k * dx, w0 + k * dy) <= r { let g = abs(Router.diff(h, atan2(dx, dy) * 180 / .pi)); if min(g, 180 - g) <= 30 { return true } }
                    }
                }
                return false
            }
            if hit { return true }
        } }
        return false
    }
    /// 水域、綠地（最細的那層），轉彎圖用
    func area(_ x: Int, _ y: Int) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        return rich ? keep(-(y * 100_000 + x) - 20_000_000_000) { blob("SELECT data FROM cell WHERE id=\(y * 100_000 + x)") } : []
    }
    /// 一格的內容：[類別 u8｜點數 u16｜(x i16, y i16)…]，從格子西南角算，一格 8192 單位。新圖資的道路另外存，最細的那層在這裡接回來
    func cell(_ z: Int, _ x: Int, _ y: Int) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        let k = z * 10_000_000_000 + y * 100_000 + x
        return keep(k) {
            let a = blob("SELECT data FROM cell WHERE id=\(k)")
            return z == 0 && rich ? a + Self.plain(blob("SELECT data FROM road WHERE id=\(k)")) : a
        }
    }
    /// 帶屬性的道路換成一般的格式；機車不能走的快速道路、高架算第 0 類
    private static func plain(_ d: [UInt8]) -> [UInt8] {
        var o: [UInt8] = []
        o.reserveCapacity(d.count * 2)
        d.withUnsafeBufferPointer { p in
            var i = 0
            func vi() -> Int { var v = 0, s = 0; while i < p.count { let b = Int(p[i]); i += 1; v |= (b & 127) << s; s += 7; if b < 128 { break } }; return v & 1 == 1 ? -((v + 1) >> 1) : v >> 1 }
            func put(_ v: Int) { let u = UInt16(bitPattern: Int16(clamping: v)); o.append(UInt8(u & 255)); o.append(UInt8(u >> 8)) }
            while i + 8 <= p.count {
                let a = Int(p[i]); i += 3
                var n = Int(p[i]); i += 1
                if n > 127 { n = n & 127 | Int(p[i]) << 7; i += 1 }
                guard i + 4 <= p.count else { return }
                var x = Int(Int16(bitPattern: UInt16(p[i]) | UInt16(p[i + 1]) << 8)), y = Int(Int16(bitPattern: UInt16(p[i + 2]) | UInt16(p[i + 3]) << 8)); i += 4
                o.append(UInt8(a & 8 == 0 ? 0 : a & 7)); o.append(UInt8(n & 255)); o.append(UInt8(n >> 8)); put(x); put(y)
                for _ in 1..<max(1, n) { x += vi(); y += vi(); put(x); put(y) }
            }
        }
        return o
    }
}

extension UIColor {
    convenience init(hex h: UInt32) { self.init(red: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
}

/// 白天奶茶色、晚上深咖啡色
struct Skin {
    let water, land, green, edge, road, fast, route, arrow, rim, pin, page, ink, sub, line, out, trim, bar, word: UIColor      // pin＝目的地圖釘（奶茶色），trim＝它的邊；bar、word＝上條的底和字
    private init(_ v: [UInt32]) {
        let c = v.map { UIColor(hex: $0) }
        water = c[0]; land = c[1]; green = c[2]; edge = c[3]; road = c[4]; fast = c[5]; route = c[6]; arrow = c[7]; rim = c[8]; pin = c[9]; page = c[10]; ink = c[11]; sub = c[12]; line = c[13]; out = c[14]; trim = c[15]; bar = c[16]; word = c[17]
    }
    static let day = Skin([0xAAC6CE, 0xE2D6C4, 0xD6C8B3, 0xB9A58C, 0xFFFFFF, 0xDDD0BD, 0x704230, 0xCE8460, 0x2C1812, 0xC4935F, 0xFBF6EF, 0x3A2618, 0x7D6450, 0xE5D3BF, 0xFFFFFF, 0x704230, 0x704230, 0xFFFBF5])
    static let night = Skin([0x22323C, 0x261E18, 0x30261F, 0x110C09, 0x98826D, 0x2D241E, 0x7A4836, 0xE2A080, 0x1E100C, 0xEBC9A0, 0x1C110A, 0xEBC9A0, 0xC9AB8C, 0x4A3524, 0x000000, 0x1A100A, 0xE2A080, 0x1E100C])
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
    // MARK: 第 1 頁中間（265×265 PNG，圓形、車頭朝上）。版面在 design/nav/nav.py 先畫過樣張
    private static let mid = 265.0
    private static func png(_ w: Double, _ h: Double, _ draw: (CGContext) -> Void) -> Data {
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1; f.opaque = false; f.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: f).pngData { draw($0.cgContext) }
    }
    private static func disc(_ draw: (CGContext) -> Void) -> Data {
        png(mid, mid) { c in c.addEllipse(in: CGRect(x: 0, y: 0, width: mid, height: mid)); c.clip(); draw(c) }
    }

    /// 轉彎圖：照原廠的比例斜看，一個路口一張；連著的彎畫在同一張。畫圖的核心是 C++（Sources/Draw/turn.cpp），電腦上跑同一份程式比對過
    static func turn(_ t: Track, _ i: Int, night: Bool) -> Data {
        if DrawData.shared.fine, let d = junction(t, i, night) { return d }
        return flat(t, i, stage: 2, night: night)
    }
    /// 停在停止線看出去的方向（轉彎點前 95～40 公尺）；差太多就用最後一段
    private static func facing(_ t: Track, _ i: Int) -> Double {
        let s = t.turns[i].s, p = i > 0 ? t.turns[i - 1].last : -8, u = s > 8 ? t.heading(max(s - 32, min(p + 3, s - 7)), s - 2) : t.heading(s, s + 20), a = max(p + 8, s - 95)
        if s - 40 - a < 25 { return u }
        let b = t.heading(a, s - 40)
        return abs(Router.diff(b, u)) < 50 ? b : u
    }
    private static func junction(_ t: Track, _ i: Int, _ night: Bool) -> Data? {
        let a = t.turns[i], s = a.s, c = t.point(s), spot = a.end || a.via
        var e = a.last, j = i, more: [Double] = [], route: [Double] = []
        func add(_ d: Double) { let p = t.point(d); more += [p.latitude, p.longitude] }
        if a.out != nil { for k in 1...8 { add(s + (e - s) * Double(k) / 8) } }
        while !spot, j + 1 < t.turns.count, !t.turns[j + 1].end, !t.turns[j + 1].via, t.turns[j + 1].s - e <= 50 { j += 1; e = t.turns[j].last; add(e) }
        for p in t.part(s - 400, max(s + 700, e + 400)) { route += [p.latitude, p.longitude] }
        let r = nt_reach() + 150, dy = r / 110570, dx = r / (111320 * cos(c.latitude * .pi / 180))
        var buf: [UInt8] = [0], at: [(Int, Int, Int, Int, Int, Int)] = []
        for y in Int(((c.latitude - dy) * 100).rounded(.down))...Int(((c.latitude + dy) * 100).rounded(.down)) { for x in Int(((c.longitude - dx) * 100).rounded(.down))...Int(((c.longitude + dx) * 100).rounded(.down)) {
            let w = DrawData.shared.road(x, y), z = DrawData.shared.area(x, y)
            at.append((buf.count, w.count, buf.count + w.count, z.count, y, x)); buf += w; buf += z
        } }
        var px = [UInt8](repeating: 0, count: 265 * 265 * 4), place = [Double](repeating: 0, count: 6)
        let ok = buf.withUnsafeBufferPointer { b in route.withUnsafeBufferPointer { rp in more.withUnsafeBufferPointer { mp in
            let cells = at.map { nt_cell(road: b.baseAddress! + $0.0, road_n: Int32($0.1), area: b.baseAddress! + $0.2, area_n: Int32($0.3), row: Int32($0.4), col: Int32($0.5)) }
            return cells.withUnsafeBufferPointer { cp in
                var q = nt_turn(cells: cp.baseAddress, cell_n: Int32(cp.count), route: rp.baseAddress, route_n: Int32(rp.count / 2), lat: c.latitude, lon: c.longitude, more: mp.baseAddress, more_n: Int32(mp.count / 2),
                                up: facing(t, i), ring: a.out == nil ? 0 : 1, night: night ? 1 : 0, arrow: spot ? 0 : 1, end: t.total - s)
                return nt_draw(&q, &px, &place)
            }
        } } }
        guard ok == 0 else { return nil }
        let k = night ? Skin.night : Skin.day, here = CGPoint(x: place[0], y: place[1]), goal = CGPoint(x: place[4], y: place[5]), show = CGPoint(x: place[2], y: place[3])
        if spot || (t.total - s < 700 && hypot(goal.x - 132.5, goal.y - 24 - 132.5) < 104 && hypot(goal.x - show.x, goal.y - show.y) > 44) {
            over(&px) { c in
                if !spot { pin(c, goal, k, 1.5); return }
                let z = 3.1, no = a.via ? t.stopNo(s) : 0
                pin(c, here, k, z, a.via ? k.arrow : nil, a.via ? 8.6 : 5)
                if a.via { text("\(no)", here.x, here.y - 24 * z, no > 99 ? 23 : no > 9 ? 32 : 39, k.arrow, .heavy) }
            }
        }
        var out = [UInt8](repeating: 0, count: small)
        let n = nt_png(px, 265, 265, Int32(small), &out, Int32(small))
        return n > 0 ? Data(out[0..<Int(n)]) : nil
    }
    /// 在 C++ 畫好的圖上再畫圖釘、數字
    private static func over(_ px: inout [UInt8], _ draw: (CGContext) -> Void) {
        let keep = px
        px.withUnsafeMutableBytes { b in
            guard let c = CGContext(data: b.baseAddress, width: 265, height: 265, bitsPerComponent: 8, bytesPerRow: 1060, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            c.translateBy(x: 0, y: 265); c.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(c); draw(c); UIGraphicsPopContext()
        }
        for i in stride(from: 3, to: px.count, by: 4) { px[i] = keep[i] }
    }

    /// 舊畫法（只有舊圖資時用）。stage 1＝遠（半徑 118 公尺）、2＝近（56 公尺，箭頭 38 點粗）
    private static func flat(_ t: Track, _ i: Int, stage: Int, night: Bool) -> Data {
        let n = mid, half = n / 2, k = night ? Skin.night : Skin.day, a = t.turns[i], s = a.s, round = a.type == 26
        let least = stage == 1 ? 118.0 : round ? 80 : 56, join = stage == 1 ? 220.0 : 75
        var last = s, j = i, count = 1
        while !a.end, !a.via, count < 3, j + 1 < t.turns.count, !t.turns[j + 1].end, !t.turns[j + 1].via, t.turns[j + 1].s - last <= join, t.turns[j + 1].s - s <= join * 1.7 { j += 1; last = t.turns[j].s; count += 1 }
        let from = i > 0 ? t.turns[i - 1].s + 3 : 0
        let up = s > 8 ? t.heading(max(s - 32, min(from, s - 7)), s - 2) : t.heading(s, s + 20), c0 = t.point(s)
        var v = Lens(c0, up: up, mpp: least / half, o: CGPoint(x: half, y: half + (a.end || a.via ? 44 : 0)), n: n)      // 圖釘在點的上方，往下移才放得下
        if last > s {   // 連續彎：縮放到全部放得下
            let w = Lens(c0, up: up, mpp: 1, o: .zero, n: n), q = t.part(s - least * 0.35, last + least * 0.45).map { w.px($0) }
            let xs = q.map(\.x), ys = q.map(\.y), cx = (xs.min()! + xs.max()!) / 2, cy = (ys.min()! + ys.max()!) / 2
            let r = max(least, q.map { hypot($0.x - cx, $0.y - cy) }.max()! * 1.12), m = r / half
            v = Lens(c0, up: up, mpp: m, o: CGPoint(x: half - cx / m, y: half - cy / m), n: n)
        }
        let w: Double = round ? 26 : last > s ? (stage == 2 ? 30 : 24) : stage == 2 ? 38 : 27      // 箭頭多粗
        // 迴轉：去程和回程太近時往兩邊移開，才看得出來
        var dx = 0.0
        if a.type == 12 || a.type == 13 {
            let p = v.px(t.point(s - 25)), q = v.px(t.point(s + 25)), far = hypot(p.x - q.x, p.y - q.y)
            dx = max(0, w * 1.9 - far) / 2 * (a.type == 13 ? -1 : 1)
        }
        func line(_ x: Double, _ y: Double) -> [CGPoint] {
            if dx == 0 || y <= s { return clean(t.part(x, y).map { let p = v.px($0); return CGPoint(x: p.x - dx, y: p.y) }) }
            return clean((x < s ? t.part(x, s).map { let p = v.px($0); return CGPoint(x: p.x - dx, y: p.y) } : []) + t.part(max(x, s), y).map { let p = v.px($0); return CGPoint(x: p.x + dx, y: p.y) })
        }
        let z = min(1.25, max(0.62, pow(0.98 / v.mpp, 0.42)))
        let roads: [Int: Double] = stage == 2 ? [1: 20 * z, 2: 18 * z, 3: 15 * z, 4: 11 * z, 0: 15 * z] : [1: 17 * z, 2: 16 * z, 3: 14 * z, 4: 10 * z, 5: 5 * z, 0: 15 * z]
        let way = smooth(line(s - 800, last + 800), w * 0.55), end = v.px(t.point(t.total)), here = v.px(c0)
        var tip: [CGPoint] = []
        if !a.end, !a.via {
            let far = round ? max(72, 110 / v.mpp) : 74 + w * 0.9
            tip = line(s - (stage == 2 ? 112 : 92) * v.mpp, last + far * v.mpp)
            let less = far - (min(t.total, last + far * v.mpp) - last) / v.mpp      // 彎過去就到了：箭頭還是畫完整
            if less > 1, tip.count > 1 {
                let p = tip[tip.count - 1], o = tip[tip.count - 2], d = max(0.01, hypot(p.x - o.x, p.y - o.y))
                tip[tip.count - 1] = CGPoint(x: p.x + (p.x - o.x) / d * less, y: p.y + (p.y - o.y) / d * less)
            }
            tip = smooth(tip, w * 0.55)
        }
        let no = a.via ? t.stopNo(s) : 0
        func draw(_ roads: [Int: Double]) -> Data { disc { c in
            ground(c, v, k, 0, 3, roads)
            stroke(c, way, w + 11, k.edge); stroke(c, way, w + 6, k.route)
            if a.end || a.via {
                let p = a.end ? end : here, z = 3.5
                pin(c, p, k, z, a.via ? k.arrow : nil, a.via ? 8.6 : 5)
                if a.via { text("\(no)", p.x, p.y - 24 * z, no > 99 ? 26 : no > 9 ? 36 : 44, k.arrow, .heavy) }
            } else {
                arrow(c, tip, k, w)
                if let q = tip.last, hypot(end.x - q.x, end.y - q.y) > 40 { pin(c, end, k, 1.5) }
            }
        } }
        var d = Data()
        for least in [5, 4, 3] {   // 巷子太密就不畫最小的路，縮到官方傳過的大小以內
            d = draw(roads.filter { $0.key <= least })
            if d.count <= small { break }
        }
        return d
    }

    /// 離下一個彎還很遠：直走。跟轉彎圖同一個視角、同一種線，箭頭放大（使用者 12/27 選的 A，樣張尺寸直接搬過來）；下面寫接著怎麼轉
    static func straight(_ next: NavTurn, night: Bool) -> Data {
        let k = night ? Skin.night : Skin.day, z = 4.3
        func at(_ x: Double, _ y: Double) -> CGPoint { let u = 1 + 0.0022 * z * y; return CGPoint(x: 132.5 + 1.45 * z * x / u, y: 158 - 0.73 * z * y / u) }
        return disc { c in
            func shape(_ v: [(Double, Double)], _ col: UIColor, _ rim: UIColor?) {
                c.addLines(between: v.map { at($0.0, $0.1) }); c.closePath(); c.setFillColor(col.cgColor)
                guard let rim else { c.fillPath(); return }
                c.setStrokeColor(rim.cgColor); c.setLineWidth(1.6); c.setLineJoin(.miter); c.drawPath(using: .fillStroke)
            }
            k.land.setFill(); c.fill(CGRect(x: 0, y: 0, width: mid, height: mid))
            let w = 4.15, s = 3.125, h = 8.848, neck = 44.6
            shape([(-w, -60), (-w, 150), (w, 150), (w, -60)], k.route, nil)
            shape([(-s, -9), (-s, neck), (-h, neck), (0, 60), (h, neck), (s, neck), (s, -9)], k.arrow, k.rim)
            k.route.setFill(); c.fill(CGRect(x: 0, y: 203, width: mid, height: 62))
            let ink = night ? k.ink : k.word
            if let q = nib(next.type) {
                text("接著", 92, 229, 30, ink, .bold)
                thin(c, q.map { CGPoint(x: 168 + $0.x, y: 229 + $0.y) }, next.type == 10 || next.type == 15 ? 12 : 11, k.arrow)
            } else { text("接著" + (next.end || next.via ? "到" : "") + (next.type == 26 ? "圓環" : next.word), 132.5, 225, 25, ink, .bold, 156) }
        }
    }
    /// 「接著」後面的小箭頭：右、左、靠右、靠左。其他的縮到這麼小會糊成一團，用寫的
    private static func nib(_ type: Int) -> [CGPoint]? {
        switch type {
        case 10, 15: return [(-17.0, 18.0), (-17, -5), (25, -5)].map { CGPoint(x: type == 15 ? -$0.0 : $0.0, y: $0.1) }
        case 9, 18, 20, 23, 16, 19, 21, 24: return [(-13.0, 21.0), (-13, 6), (15, -22)].map { CGPoint(x: [16, 19, 21, 24].contains(type) ? -$0.0 : $0.0, y: $0.1) }
        default: return nil
        }
    }
    /// 跟轉彎圖同一種線的小箭頭：直角、平頭、不描邊
    private static func thin(_ c: CGContext, _ q: [CGPoint], _ w: Double, _ col: UIColor) {
        let t = q[q.count - 1], b = q[q.count - 2], m = hypot(t.x - b.x, t.y - b.y), ux = (t.x - b.x) / m, uy = (t.y - b.y) / m, h = w * 1.35
        let e = CGPoint(x: t.x - ux * w * 2.3, y: t.y - uy * w * 2.3)
        c.setStrokeColor(col.cgColor); c.setLineWidth(w); c.setLineCap(.butt); c.setLineJoin(.miter)
        c.addLines(between: Array(q.dropLast()) + [CGPoint(x: e.x + ux, y: e.y + uy)]); c.strokePath()
        c.addLines(between: [t, CGPoint(x: e.x - uy * h, y: e.y + ux * h), CGPoint(x: e.x + uy * h, y: e.y - ux * h)]); c.closePath()
        c.setFillColor(col.cgColor); c.fillPath()
    }
    /// 換路線超過 1 秒、到達時的圖
    static func card(done: Bool, night: Bool) -> Data {
        let k = night ? Skin.night : Skin.day, h = mid / 2
        return disc { c in
            k.land.setFill(); c.fill(CGRect(x: 0, y: 0, width: mid, height: mid))
            c.setLineCap(.round); c.setLineJoin(.round)
            if done {
                c.setFillColor(k.arrow.cgColor); c.fillEllipse(in: CGRect(x: h - 66, y: 46, width: 132, height: 132))
                stroke(c, [CGPoint(x: h - 31, y: 114), CGPoint(x: h - 8, y: 137), CGPoint(x: h + 33, y: 90)], 17, k.rim)
                text("到了", h, 213, 46, k.ink, .bold)
            } else {
                let a = -50.0 * .pi / 180, p = CGPoint(x: h + 48 * cos(a), y: 108 + 48 * sin(a))
                c.setStrokeColor(k.arrow.cgColor); c.setLineWidth(22); c.setLineCap(.butt)
                c.addArc(center: CGPoint(x: h, y: 108), radius: 48, startAngle: a, endAngle: 225 * .pi / 180, clockwise: false); c.strokePath()
                c.move(to: CGPoint(x: p.x + sin(a) * 36, y: p.y - cos(a) * 36))
                c.addLine(to: CGPoint(x: p.x + cos(a) * 29, y: p.y + sin(a) * 29)); c.addLine(to: CGPoint(x: p.x - cos(a) * 29, y: p.y - sin(a) * 29))
                c.closePath(); c.setFillColor(k.arrow.cgColor); c.fillPath()
                text("換路線中", h, 213, 38, k.ink, .bold)
            }
        }
    }

    // MARK: 第 1 頁上下兩條（原廠放路名的位置）
    /// 上條 265×92：最上面是現在幾點（使用者 12/28 選的位置），下面是路名或動作，放不下就分兩行；then＝馬上接著的彎，小箭頭放在時間右邊（使用者 1/2 的主意）
    static func top(_ word: String, then: Int?, now: String, night: Bool) -> Data {
        let k = night ? Skin.night : Skin.day
        return png(265, 92) { c in
            text(now, 132.5, 16, 31, k.ink, .bold)
            if let then, let q = shape(then) {
                bar(c, CGRect(x: 186, y: 1, width: 44, height: 31), 15.5, k.bar)
                glyph(c, q, 208, 16.5, 0.2, k.word, (11...14).contains(then) ? 20 : 27)
            }
            bar(c, CGRect(x: 18, y: 38, width: 229, height: 53), 26.5, k.bar)
            let l = Signs.lines(word) ?? [(word, 42)]
            if l.count == 2 { for (i, x) in l.enumerated() { text(x.text, 132.5, 53 + 23 * Double(i), x.size, k.word, .bold, Signs.wide + 1) } } else { text(l[0].text, 132.5, 64, l[0].size, k.word, .bold, Signs.wide + 1) }
        }
    }
    /// 下條 251×77：幾點到、還剩多少。sky＝前面有雨（0，right 是幾分鐘後）或還在雨裡（1，right 是幾分鐘後出去）
    /// dig＝快到施工：左邊換成三角錐和還有多遠（1 公里、800 公尺…施工中）
    static func low(_ eta: String, _ right: String, sky: Int? = nil, dig: String? = nil, night: Bool) -> Data {
        let k = night ? Skin.night : Skin.day
        return png(251, 77) { c in
            bar(c, CGRect(x: 0, y: 4, width: 251, height: 70), 23, k.line); bar(c, CGRect(x: 2, y: 6, width: 247, height: 66), 21, k.page)
            // 縮小的倍數取整齊的數字：每一種字體大小系統都會留一份快取（約 0.15 MB），大小一直變會越騎越吃記憶體
            let a = dig ?? eta + " 到", lead = dig == nil ? 0.0 : 42.0, icon = sky == nil ? 0.0 : 49.0, big = sky == nil ? 29.0 : 31.0, x = wide(a, 33), y = wide(right, big), all = lead + x + y + icon
            let z = sky == nil ? min(1, floor(206 / all * 40) / 40) : min(0.85, floor((dig == nil ? 999 : 206) / all * 40) / 40), x0 = 125.5 - (all * z + 22) / 2, q = x0 + (lead + x) * z + 22      // 天氣那種固定大小，分鐘變了不會忽大忽小
            if dig != nil { cone(c, x0 + 17 * z, 39, 38 * z, k.arrow, k.page) }
            text(a, x0 + (lead + x / 2) * z, 39, 33 * z, k.ink, .bold); text(right, q + (icon + y / 2) * z, 39, big * z, k.ink, .bold)
            k.sub.setFill(); c.fill(CGRect(x: x0 + (lead + x) * z + 10, y: 26, width: 2, height: 27))
            if let sky { weather(c, sky, q + 22 * z, sky == 0 ? 39 : 39.5, 44 * z, k.arrow) }
        }
    }
    /// 三角錐，高 h，中心在 (x, y)
    private static func cone(_ c: CGContext, _ x: Double, _ y: Double, _ h: Double, _ col: UIColor, _ gap: UIColor) {
        let w = h * 0.86, top = y - h / 2
        func part(_ a: Double, _ b: Double, _ f: UIColor) {
            func half(_ t: Double) -> Double { w * (0.06 + 0.30 * t) }
            c.beginPath(); c.move(to: CGPoint(x: x - half(a), y: top + h * 0.86 * a)); c.addLine(to: CGPoint(x: x + half(a), y: top + h * 0.86 * a))
            c.addLine(to: CGPoint(x: x + half(b), y: top + h * 0.86 * b)); c.addLine(to: CGPoint(x: x - half(b), y: top + h * 0.86 * b)); c.closePath()
            c.setFillColor(f.cgColor); c.fillPath()
        }
        bar(c, CGRect(x: x - w / 2, y: y + h * 0.34, width: w, height: h * 0.16), h * 0.05, col)
        part(0, 1, col); part(0.28, 0.44, gap); part(0.64, 0.80, gap)
    }
    /// 天氣圖示，寬約 s：0 雲和雨、1 太陽
    private static func weather(_ c: CGContext, _ sky: Int, _ x: Double, _ y: Double, _ s: Double, _ col: UIColor) {
        let u = s / 100
        c.setFillColor(col.cgColor); c.setStrokeColor(col.cgColor); c.setLineWidth(9 * u); c.setLineCap(.round)
        func ball(_ a: Double, _ b: Double, _ r: Double) { c.fillEllipse(in: CGRect(x: x + (a - r) * u, y: y + (b - r) * u, width: 2 * r * u, height: 2 * r * u)) }
        func line(_ a: Double, _ b: Double, _ d: Double, _ e: Double) { c.move(to: CGPoint(x: x + a * u, y: y + b * u)); c.addLine(to: CGPoint(x: x + d * u, y: y + e * u)); c.strokePath() }
        if sky == 0 {
            ball(-6, -22, 27); ball(20, -15, 21); bar(c, CGRect(x: x - 45 * u, y: y - 23 * u, width: 90 * u, height: 38 * u), 19 * u, col)
            for a in [-24.0, 2, 28] { line(a, 27, a - 9, 46) }
        } else {
            ball(0, 0, 23)
            for i in 0..<8 { let a = Double(i) * .pi / 4; line(34 * cos(a), 34 * sin(a), 45 * cos(a), 45 * sin(a)) }
        }
    }
    private static func bar(_ c: CGContext, _ r: CGRect, _ e: CGFloat, _ col: UIColor) {
        c.addPath(UIBezierPath(roundedRect: r, cornerRadius: e).cgPath); c.setFillColor(col.cgColor); c.fillPath()
    }
    private static func wide(_ s: String, _ size: Double) -> Double { (s as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: size, weight: .bold)]).width }

    /// 小箭頭的形狀，(0,0) 附近、60 單位＝一半高
    private static func shape(_ type: Int) -> [CGPoint]? {
        func p(_ v: [(Double, Double)], _ flip: Bool) -> [CGPoint] { v.map { CGPoint(x: flip ? -$0.0 : $0.0, y: $0.1) } }
        switch type {
        case 10, 15: return p([(0, 62), (0, -20), (74, -20)], type == 15)
        case 9, 16, 18, 20, 23, 19, 21, 24: return p([(0, 62), (0, 8), (52, -52)], [16, 19, 21, 24].contains(type))
        case 11, 14: return p([(0, 60), (0, -18), (46, 34)], type == 14)
        case 12, 13: return p([(-26, 60), (-26, -14), (-14, -34), (8, -34), (22, -14), (22, 44)], type == 13)
        default: return nil
        }
    }
    private static func glyph(_ c: CGContext, _ q: [CGPoint], _ x: Double, _ y: Double, _ z: Double, _ col: UIColor, _ w: Double = 24) {
        let xs = q.map(\.x), ys = q.map(\.y), cx = (xs.min()! + xs.max()!) / 2, cy = (ys.min()! + ys.max()!) / 2
        arrow(c, smooth(q.map { CGPoint(x: x + ($0.x - cx) * z, y: y + ($0.y - cy) * z) }, 14 * z), nil, w * z, col)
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
            for x in t.vias where x.s > pos && x.place.stop { pin(c, v.px(t.point(x.s)), k, 0.95, k.arrow) }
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
            for x in t.vias where x.s > pos - 50 && x.s < pos + 1200 && x.place.stop { pin(c, v.px(t.point(x.s)), k, 1.2, k.arrow) }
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
    /// 把折角磨圓：每個角往兩邊各退 r，用曲線接起來
    private static func smooth(_ q: [CGPoint], _ r: Double) -> [CGPoint] {
        guard q.count > 2 else { return q }
        var o = [q[0]]
        for i in 1..<q.count - 1 {
            let a = q[i - 1], b = q[i], d = q[i + 1], u = hypot(a.x - b.x, a.y - b.y), w = hypot(d.x - b.x, d.y - b.y), m = min(r, u / 2, w / 2)
            if m < 1 { o.append(b); continue }
            let p = CGPoint(x: b.x + (a.x - b.x) * m / u, y: b.y + (a.y - b.y) * m / u), e = CGPoint(x: b.x + (d.x - b.x) * m / w, y: b.y + (d.y - b.y) * m / w)
            for t in [0.0, 0.25, 0.5, 0.75, 1] {
                let x = (1 - t) * (1 - t), y = 2 * t * (1 - t), z = t * t
                o.append(CGPoint(x: x * p.x + y * b.x + z * e.x, y: x * p.y + y * b.y + z * e.y))
            }
        }
        return o + [q[q.count - 1]]
    }
    private static func arrow(_ c: CGContext, _ q: [CGPoint], _ k: Skin, _ w: Double) { arrow(c, q, k.rim, w, k.arrow) }
    /// 折線最後一段換成箭頭；rim＝外框的顏色，nil＝不描
    private static func arrow(_ c: CGContext, _ q: [CGPoint], _ rim: UIColor?, _ w: Double, _ col: UIColor) {
        guard q.count > 1, let tip = q.last else { return }
        let len = w * 1.5, wide = w * 2.35, edge = max(3, w * 0.13)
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
            c.closePath(); c.setFillColor(col.cgColor); c.setStrokeColor(col.cgColor); c.setLineJoin(.round); c.setLineWidth(w * 0.16); c.drawPath(using: .fillStroke)
        }
        if let rim { stroke(c, body, w + edge * 2, rim); head(edge, rim) }
        stroke(c, body, w, col); head(0, col)
    }
    /// 圖釘。沒給顏色＝目的地：奶茶色，多一圈深色邊，在淺色地圖上才清楚；中繼點用箭頭的顏色
    private static func pin(_ c: CGContext, _ p: CGPoint, _ k: Skin, _ z: Double, _ col: UIColor? = nil, _ hole: Double = 5) {
        let o = CGPoint(x: p.x, y: p.y - 24 * z), b = CGMutablePath()
        b.addArc(center: o, radius: 13 * z, startAngle: .pi * 5 / 6, endAngle: .pi / 6, clockwise: false)
        b.addLine(to: p); b.closeSubpath()
        c.setLineJoin(.round)
        if col == nil { c.addPath(b); c.setStrokeColor(k.rim.cgColor); c.setLineWidth(4.3 * z); c.strokePath() }
        c.addPath(b); c.setFillColor((col ?? k.pin).cgColor); c.setStrokeColor((col == nil ? k.trim : k.rim).cgColor); c.setLineWidth((col == nil ? 1.7 : 2.5) * z); c.drawPath(using: .fillStroke)
        c.setFillColor(k.rim.cgColor); c.fillEllipse(in: CGRect(x: o.x - hole * z, y: o.y - hole * z, width: hole * 2 * z, height: hole * 2 * z))
    }
    private static func text(_ s: String, _ x: Double, _ y: Double, _ size: Double, _ col: UIColor, _ weight: UIFont.Weight, _ most: Double = 460) {
        var a: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: col], z = (s as NSString).size(withAttributes: a)
        if z.width > most { a[.font] = UIFont.systemFont(ofSize: floor(max(size * 0.62, size * most / z.width * 0.98)), weight: weight); z = (s as NSString).size(withAttributes: a) }   // 太長先縮小，再不行就截掉
        var t = s
        while z.width > most, t.count > 2 { t = String(t.dropLast(2)) + "…"; z = (t as NSString).size(withAttributes: a) }
        (t as NSString).draw(at: CGPoint(x: x - z.width / 2, y: y - z.height / 2), withAttributes: a)
    }
}
