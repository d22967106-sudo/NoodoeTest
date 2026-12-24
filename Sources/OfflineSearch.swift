// 離線搜尋：照 map/search.py 改寫
import Foundation
import SQLite3
import CoreLocation

struct Place: Identifiable, Codable, Hashable {
    let name: String, detail: String, lat: Double, lon: Double
    var pass: Bool? = nil                   // true＝只經過，不會叫人停（用來指定走哪條路）
    var stop: Bool { pass != true }
    var id: String { "\(name)|\(lat)|\(lon)" }
    var at: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

func kmBetween(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double {
    hypot((a - c) * 110.57, (b - d) * 111.32 * cos(a * .pi / 180))
}

enum TW {
    static func nfkc(_ s: String) -> String { s.precomposedStringWithCompatibilityMapping.lowercased() }
    static func norm(_ s: String) -> String {
        var o = String.UnicodeScalarView()
        for c in nfkc(s).unicodeScalars {
            switch c {
            case "臺": o.append("台")
            case "郷": o.append("鄉")
            case "恒": o.append("恆")
            case "巿": o.append("市")
            default:
                let v = c.value
                if (48...57).contains(v) || (97...122).contains(v) || (0x3400...0x9fff).contains(v) || (0x3040...0x30ff).contains(v) || (0xac00...0xd7a3).contains(v) { o.append(c) }
            }
        }
        return String(o)
    }
    static func normAddr(_ s: String) -> String {
        var t = nfkc(s).replacingOccurrences(of: "臺", with: "台")
        t = sub("\\s+", "", t)
        t = sub("(?<=[0-9])(?:之|[‐‑–—−])(?=[0-9])", "-", t)
        for (i, c) in zip("123456789", "一二三四五六七八九") { t = sub("(?<![0-9])\(i)段", "\(c)段", t) }
        return t
    }
    static func sub(_ p: String, _ r: String, _ s: String) -> String { s.replacingOccurrences(of: p, with: r, options: .regularExpression) }
    static func match(_ p: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: p), let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: s).map { String(s[$0]) } ?? "" }
    }
}

final class OfflineSearch: @unchecked Sendable {
    static var shared: OfflineSearch?
    struct Hit { let score: Double, name: String, kind: String, area: String, lat: Double, lon: Double }
    private struct Cand { var m: Int; let name: String, kind: String; let w: Int, d: Int, la: Int, lo: Int }
    private var db: OpaquePointer?
    private var dist: [Int: String] = [:]
    private var pre: [String: Set<Int>] = [:]
    /// 有號誌、禁止直接左轉的路口（機車要兩段式左轉）；dir＝進路口的方向，-1＝不分方向
    private(set) var hooks: [(lat: Double, lon: Double, dir: Double)] = []
    private static let alias = ["小七": "7eleven", "711": "7eleven", "7-11": "7eleven", "7-eleven": "7eleven", "統一超商": "7eleven", "中油": "台灣中油"]
    private static let kinds = ["加油站": "加油站", "超商": "便利商店", "便利商店": "便利商店", "廁所": "廁所", "停車場": "停車場", "機車行": "機車行", "醫院": "醫院", "警察局": "警察局", "藥局": "藥局"]
    private static let land: Set<String> = ["地名", "自然景點", "景點", "湖潭", "古蹟", "車站", "學校", "市場夜市"]
    /// 泛稱：很多地方剛好就叫這個名字，近的優先
    private static let common: Set<String> = ["溫泉", "夜市", "市場", "公園", "老街", "步道", "瀑布", "沙灘", "燈塔", "圖書館", "國小", "國中", "民宿", "露營區", "觀景台"]
    private static let shops: Set<String> = ["便利商店", "加油站", "超市", "商店", "餐廳", "咖啡飲料", "銀行", "郵局", "藥局"]

    init?(_ file: URL) {
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { return nil }
        rows("SELECT id,city,name FROM district", []) { s in
            let i = Self.int(s, 0), a = Self.text(s, 1), b = Self.text(s, 2)
            self.dist[i] = a + b
            let c = TW.norm(a), n = TW.norm(b), short = String(c.dropLast())
            for p in Set([c + n, short + n, n, c, short]) where p.count > 1 { self.pre[p, default: []].insert(i) }
        }
        if dist.isEmpty { sqlite3_close(db); db = nil; return nil }
        rows("SELECT lat,lon,b FROM hook", []) { s in self.hooks.append((Double(Self.int(s, 0)) / 1e5, Double(Self.int(s, 1)) / 1e5, Double(Self.int(s, 2)))) }
    }
    deinit { if db != nil { sqlite3_close(db) } }

    private static func int(_ s: OpaquePointer, _ i: Int32) -> Int { Int(sqlite3_column_int64(s, i)) }
    private static func text(_ s: OpaquePointer, _ i: Int32) -> String { sqlite3_column_text(s, i).map { String(cString: $0) } ?? "" }
    private func rows(_ sql: String, _ args: [String], _ f: (OpaquePointer) -> Void) {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else { return }
        defer { sqlite3_finalize(s) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() { sqlite3_bind_text(s, Int32(i + 1), a, -1, copy) }
        while sqlite3_step(s) == SQLITE_ROW { f(s) }
    }

    /// 拿掉開頭的縣市、鄉鎮市區
    private func region(_ q: String) -> (String, Set<Int>?) {
        let c = Array(q)
        guard c.count > 2 else { return (q, nil) }
        for n in stride(from: min(c.count - 1, 8), to: 1, by: -1) {
            if let s = pre[String(c[..<n])] { return (String(c[n...]), s) }
        }
        return (q, nil)
    }

    private func lead(_ s: String) -> Int { Int(s.prefix { $0.isASCII && $0.isNumber }) ?? 0 }

    func address(_ text: String) -> [Hit] {
        let q = TW.sub("^[0-9]{3,6}(?=[^0-9])", "", TW.normAddr(text))
        let m = TW.match("^(.*?[^0-9-])([0-9]+(?:-[0-9]+)*)(?:號.*)?$", q)
        let num = m?[2]
        let (rest, ids) = region(m?[1] ?? q)
        var st = TW.sub("^[^路街道段巷弄]{1,4}[里村](?=.)", "", rest)
        st = TW.sub("^[0-9]+鄰", "", st)
        var r: [Hit] = []
        rows("SELECT d,lat,lon,data FROM street WHERE key=?", [st]) { s in
            let d = Self.int(s, 0)
            if let ids, !ids.contains(d) { return }
            var la = Self.int(s, 1), lo = Self.int(s, 2), shown = "", exact = num == nil
            if let num, let p = sqlite3_column_blob(s, 3),
               let raw = try? (Data(bytes: p, count: Int(sqlite3_column_bytes(s, 3))) as NSData).decompressed(using: .zlib) {
                let b = [UInt8](raw as Data)
                if let k = b.firstIndex(of: 0) {
                    let ns = String(decoding: b[..<k], as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                    let v = self.lead(num)
                    let j = ns.firstIndex(of: num) ?? ns.indices.min { abs(self.lead(ns[$0]) - v) < abs(self.lead(ns[$1]) - v) } ?? 0
                    let o = k + 1 + 4 * j
                    if o + 3 < b.count {
                        shown = ns[j]; exact = shown == num
                        la += Int(Int16(bitPattern: UInt16(b[o]) | UInt16(b[o + 1]) << 8))
                        lo += Int(Int16(bitPattern: UInt16(b[o + 2]) | UInt16(b[o + 3]) << 8))
                    }
                }
            }
            r.append(Hit(score: num == nil ? 80 : exact ? 100 : 40, name: st + (shown.isEmpty ? "" : shown + "號") + (exact ? "" : "（最近的門牌）"),
                         kind: "地址", area: self.dist[d] ?? "", lat: Double(la) / 1e5, lon: Double(lo) / 1e5))
        }
        return r
    }

    private static func score(_ k: String, _ x: String) -> Int {
        var b = 0
        for (j, a) in k.split(separator: "|").enumerated() where a.contains(x) {
            if a == x { b = max(b, 100); continue }
            b = max(b, (a.hasPrefix(x) ? 64 : a.hasSuffix(x) ? 62 : 46) - min(20, a.count - x.count) - (j > 0 ? 12 : 0))
        }
        return b
    }

    func places(_ text: String, _ lat: Double, _ lon: Double) -> [Hit] {
        var q = TW.norm(text)
        q = TW.norm(Self.alias[text.trimmingCharacters(in: .whitespaces).lowercased()] ?? Self.alias[q] ?? q)
        guard !q.isEmpty else { return [] }
        func far(_ la: Int, _ lo: Int) -> Double { kmBetween(lat, lon, Double(la) / 1e5, Double(lo) / 1e5) }
        func hit(_ sc: Double, _ n: String, _ k: String, _ d: Int, _ la: Int, _ lo: Int) -> Hit {
            Hit(score: sc, name: n, kind: k, area: dist[d] ?? "", lat: Double(la) / 1e5, lon: Double(lo) / 1e5)
        }
        if let kd = Self.kinds[q] {   // 分類：只看遠近
            var r: [Hit] = []
            rows("SELECT name,kind,d,lat,lon FROM place WHERE kind=?", [kd]) { s in
                let la = Self.int(s, 3), lo = Self.int(s, 4)
                r.append(hit(200 - far(la, lo), Self.text(s, 0), Self.text(s, 1), Self.int(s, 2), la, lo))
            }
            return r
        }
        var c: [Int: Cand] = [:]
        func add(_ x: String, _ ids: Set<Int>?) {
            rows("SELECT id,name,key,kind,w,d,lat,lon FROM place WHERE key LIKE ?", ["%\(x)%"]) { s in
                let d = Self.int(s, 5)
                if let ids, !ids.contains(d) { return }
                let i = Self.int(s, 0), m = Self.score(Self.text(s, 2), x)
                if let o = c[i], o.m >= m { return }
                c[i] = Cand(m: m, name: Self.text(s, 1), kind: Self.text(s, 3), w: Self.int(s, 4), d: d, la: Self.int(s, 6), lo: Self.int(s, 7))
            }
        }
        add(q, nil)
        let same = c.values.filter { $0.m == 100 }, spot = same.contains { Self.land.contains($0.kind) }      // 名字完全一樣的；spot＝是地標
        let chain = !spot && c.values.filter { $0.m >= 50 && Self.shops.contains($0.kind) }.count > 15   // 連鎖店：近的優先
        // 一般名詞（民宿、洗車、牙醫）：不要先跑出 100 公里外剛好就叫這個名字的
        let near = Self.common.contains(q) || (!chain && !spot && !same.contains { $0.w >= 45 } && c.values.filter { $0.m >= 40 }.count > 25)
        let (rest, ids) = region(q)
        if let ids, rest != q { add(rest, ids) }
        return c.sorted { $0.key < $1.key }.map { _, v in
            let f = far(v.la, v.lo)
            return hit((chain && v.m >= 50) || (near && v.m >= 40) ? 150 - f : Double(v.m) + 0.6 * Double(v.w) - 9 * log10(1 + f), v.name, v.kind, v.d, v.la, v.lo)
        }
    }

    /// 地圖上選的點，用最近的地點當名字
    func nearest(_ lat: Double, _ lon: Double) -> String? {
        let a = Int(lat * 1e5), b = Int(lon * 1e5)
        var r: String?
        rows("SELECT name FROM place WHERE lat BETWEEN \(a - 300) AND \(a + 300) AND lon BETWEEN \(b - 300) AND \(b + 300) AND name<>'' ORDER BY (lat-\(a))*(lat-\(a))+(lon-\(b))*(lon-\(b)) LIMIT 1", []) { r = Self.text($0, 0) }
        return r
    }

    func find(_ text: String, _ lat: Double = 23.9, _ lon: Double = 120.7, _ n: Int = 5) -> [Place] {
        var out: [Place] = []
        for h in (address(text) + places(text, lat, lon)).sorted(by: { $0.score > $1.score }) {
            let x = Place(name: h.name, detail: "\(h.area)・\(h.kind)", lat: h.lat, lon: h.lon)
            if !out.contains(x) { out.append(x) }
            if out.count == n { break }
        }
        return out
    }
}
