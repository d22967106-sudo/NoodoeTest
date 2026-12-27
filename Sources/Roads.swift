// 省道的封閉和管制：警廣即時路況（政府資料開放授權條款第 1 版，不用金鑰，約 450 KB）。
// 內容是自由文字，封閉時段也寫在字裡，所以只挑出來、把原文給車主看，讓他自己選避開或照走。
// 判斷規則先在電腦上用 12/28 的真實內容試過（map/pbs.json 是挑出來的樣本，SelfTest 會再跑一次）
import Foundation
import CoreLocation

/// 正規表示式，編好的留著重用
enum Rx {
    private static let lock = NSLock()
    private static var memo: [String: NSRegularExpression] = [:]
    private static func get(_ p: String) -> NSRegularExpression? {
        lock.lock(); defer { lock.unlock() }
        if let x = memo[p] { return x }
        let x = try? NSRegularExpression(pattern: p)
        memo[p] = x
        return x
    }
    static func has(_ p: String, _ s: String) -> Bool { get(p)?.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) != nil }
    /// 每個符合的地方：從第幾個字開始、到哪裡，和括號裡的內容
    static func all(_ p: String, _ s: String) -> [(from: Int, to: Int, g: [String?])] {
        let n = s as NSString
        return (get(p)?.matches(in: s, range: NSRange(location: 0, length: n.length)) ?? []).map { m in
            (m.range.location, m.range.location + m.range.length, (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? nil : n.substring(with: m.range(at: $0)) })
        }
    }
}

/// 一處封閉或管制
struct Shut: Identifiable, Sendable, Equatable {
    let road: String                    // 「3」「14甲」，和離線圖檔裡的路名一樣
    let a: Double?, b: Double?          // 從幾公里到幾公里
    let lat: Double, lon: Double
    let level: Int                      // 2＝過不去，1＝要等放行
    let kind: String                    // 全線封閉、夜間封閉、預警性封閉、部分日子不開放、定時放行
    let until: Date?, text: String, mod: String
    /// 同一處同一種封閉，更新過也算同一個（車主選過的就不用再問）
    var id: String { "\(road)|\(Int(a ?? -1))|\(Int(b ?? -1))|\(kind)" }
    var at: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
    private static func km(_ x: Double) -> String { abs(x - x.rounded()) < 0.05 ? "\(Int(x.rounded()))" : String(format: "%.1f", x) }
    var place: String {
        guard let a else { return "" }
        let z = b ?? a
        return z - a < 1 ? "\(Self.km(a)) 公里處" : "\(Self.km(a))–\(Self.km(z)) 公里"
    }
    var title: String { "台\(road)線 \(place)\(kind)" }
    /// 到什麼時候
    var end: String {
        guard let until else { return "沒寫到什麼時候" }
        let c = Calendar(identifier: .gregorian), y = c.component(.year, from: until)
        return "到 " + (y == c.component(.year, from: Date()) ? "" : "\(y) 年 ") + "\(c.component(.month, from: until)) 月 \(c.component(.day, from: until)) 日"
    }

    // MARK: 判斷文字
    private static let fast: Set<Int> = [61, 62, 63, 64, 65, 66, 68, 72, 74, 76, 78, 82, 84, 86, 88]      // 快速公路，機車本來就不能走
    private static let cond = "不排除|必要時|如遇|若遇|遇颱風|視現場|視邊坡|視天候|得視|除警消"                // 「如果…就封」不算
    private static let shut = "全車道|全線封閉|全橋封閉|全橋|封閉全|封閉雙向車道|雙向車道封閉|南北向車道|東西向車道|雙向封閉|道路封閉|封閉道路|路段封閉|封路|夜間封閉|預警性[^,]{0,4}封閉|禁止人車通行|不開放通行|交通中斷|道路中斷|無法通行"
    private static let lane = "一車道|1車道|外車道|內車道|外側|內側|慢車道|路肩|匝道|單向|單線|入口|出口|引道"      // 只封一部分車道，過得去
    /// 全形換半形、<br> 換行
    static func half(_ s: String) -> String {
        var u = String.UnicodeScalarView()
        for c in s.unicodeScalars { u.append(c.value >= 0xFF01 && c.value <= 0xFF5E ? Unicode.Scalar(c.value - 0xFEE0)! : c) }
        var t = String(u).replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: "[ \\t\\u3000]+", with: " ", options: .regularExpression).replacingOccurrences(of: " *\\n *", with: "\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private static let cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Taipei") ?? .current; return c }()
    static func day(_ y: Int, _ m: Int, _ d: Int) -> Date? {
        let c = DateComponents(year: y, month: m, day: d)
        guard let x = cal.date(from: c), cal.component(.day, from: x) == d else { return nil }
        return x
    }
    /// 文字裡的日期。open＝「自…起」的開頭，不能當成結束
    private static func dates(_ t: String, _ year: Int, _ month: Int) -> [(at: Date, open: Bool)] {
        var o: [(Date, Bool)] = [], y = year
        let n = t as NSString
        for m in Rx.all("(?:(\\d{3})年)?(\\d{1,2})月(\\d{1,2})日(?:(?:至|~|-)(\\d{1,2})日)?|(\\d{3})/(\\d{1,2})/(\\d{1,2})", t) {
            let v = m.g.map { $0.flatMap { Int($0) } }
            if let r = v[5], let mo = v[6], let d = v[7] {
                y = r + 1911
                if let x = day(y, mo, d) { o.append((x, false)) }
            } else if let mo = v[2], let d = v[3] {
                if let r = v[1] { y = r + 1911 } else if o.isEmpty, mo < month - 6 { y = year + 1 }
                if let x = day(y, mo, d) { o.append((x, v[4] == nil && m.from > 0 && n.substring(with: NSRange(location: m.from - 1, length: 1)) == "自")) }
                if let z = v[4], let x = day(y, mo, z) { o.append((x, false)) }
            }
        }
        return o
    }

    /// 回 nil＝格式看不懂
    static func parse(_ d: Data, now: Date = Date()) -> [Shut]? {
        guard let book = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let rows = book["result"] as? [[String: Any]] else { return nil }
        let today = cal.startOfDay(for: now)
        var o = rows.compactMap { one($0, today) }
        o.sort { $0.mod > $1.mod }
        var k: [Shut] = []      // 同一處常有好幾筆，留最新的
        for x in o where !k.contains(where: { $0.road == x.road && $0.level == x.level && abs(($0.a ?? 0) - (x.a ?? 0)) < 1 && abs(($0.b ?? 0) - (x.b ?? 0)) < 1 }) { k.append(x) }
        return k
    }
    private static func one(_ r: [String: Any], _ today: Date) -> Shut? {
        func str(_ k: String) -> String { (r[k] as? String) ?? (r[k] as? NSNumber)?.stringValue ?? "" }
        let area = half(str("areaNm")) + " " + half(str("road"))
        guard let g = Rx.all("台(\\d{1,2})([甲乙丙丁戊己])?線?\\s*$", area.trimmingCharacters(in: .whitespaces)).first?.g, let num = g[1].flatMap({ Int($0) }), !fast.contains(num),
              let la = Double(str("y1")), let lo = Double(str("x1")), la > 21, la < 26.5, lo > 118, lo < 123 else { return nil }
        var t = half(str("comment")), a: Double?, b: Double?
        if let m = Rx.all("^\\S{0,4}?在([\\d.]+)公里(?:到([\\d.]+)公里)?(?:之間)?", t).first {
            a = m.g[1].flatMap { Double($0) }; b = m.g[2].flatMap { Double($0) } ?? a
            if let x = a, let y = b, y < x { a = y; b = x }
            t = (t as NSString).substring(from: m.to).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var strong = false, timed = false, word = ""
        for s in t.split(whereSeparator: { "。;\n".contains($0) }).map(String.init) {
            var skip = false
            let one = s.contains("單線")
            for c in s.split(separator: ",").map(String.init) {
                if Rx.has(cond, c) { skip = true }      // 後面整句都是有條件的
                if skip { continue }
                if Rx.has(shut, c), !Rx.has(lane, c) {
                    if Rx.has("管制通行|放行", c) { timed = true } else if c.contains("封閉") || !Rx.has("進行.{0,14}(工程|清理|作業)|於全車道", c) { strong = true; word += c + "|" }
                }
                if !one, c.contains("放行") || c.contains("開放時段") || c.contains("開放通行時間") { timed = true }
            }
        }
        if Rx.has("調撥|單線雙向", t), !Rx.has("夜間|預警", word) { strong = false }      // 有一邊可以走
        guard strong || timed else { return nil }
        let h = str("happendate").split(separator: "-").compactMap { Int($0) }, from = h.count == 3 ? day(h[0], h[1], h[2]) ?? today : today
        let d = dates(t, cal.component(.year, from: from), cal.component(.month, from: from))
        var end = d.filter { !$0.open }.map(\.at).max()
        if d.isEmpty, !t.contains("每日"), Rx.has("今\\(?\\d*\\)?日|翌\\(?\\d*\\)?日上|翌\\(\\d+\\)日|明天|今晚|傍晚", t) { end = cal.date(byAdding: .day, value: 1, to: from) }
        if let end, end < today { return nil }                                                                 // 過期了
        if let s = d.map(\.at).min(), let z = cal.date(byAdding: .day, value: 2, to: today), s > z { return nil }      // 還沒開始
        let kind = !strong ? "定時放行" : Rx.has("夜間|晚間|晚上|翌日|隔日", t) ? "夜間封閉" : word.contains("預警") ? "預警性封閉" : word.contains("不開放通行") ? "部分日子不開放" : "全線封閉"
        return Shut(road: (g[1] ?? "") + (g[2] ?? ""), a: a, b: b, lat: la, lon: lo, level: strong ? 2 : 1, kind: kind, until: end, text: t, mod: str("modDttm"))
    }
}

/// 路線上碰到的一處。s＝在路線的第幾公尺；sure＝路名也對得上；cut＝要避開的話，告訴路線引擎哪些點不能走
struct Hit: Identifiable, Sendable {
    let shut: Shut, s: Double, sure: Bool, cut: [CLLocationCoordinate2D]
    var id: String { shut.id }
}

@MainActor final class Roads: ObservableObject {
    static let shared = Roads()
    @Published private(set) var list: [Shut] = []
    private(set) var at: Date?                  // 這份資料什麼時候抓的
    private(set) var fail = ""                  // 上次為什麼沒抓到
    var passed = Set<String>()                  // 車主已經選過的（避開或照走），這趟不再問
    var log: ((String) -> Void)?
    private var job: Task<Void, Never>?, tried = Date.distantPast
    private nonisolated static let url = URL(string: "https://rtr.pbs.gov.tw/NMP103_PbsWS/resources/roadData/opendata")!
    private nonisolated static var file: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("pbs.json") }
    static var on: Bool { !UserDefaults.standard.bool(forKey: "roadsOff") }
    /// 還能用：抓不到新的時，半天內的舊資料也比沒有好
    var usable: Bool { at.map { -$0.timeIntervalSinceNow < 43_200 } ?? false }
    #if targetEnvironment(simulator)
    static var stub: (@Sendable () async -> Data?)?       // 測試：不上網，改用存好的內容
    func forget() { list = []; at = nil; fail = ""; try? FileManager.default.removeItem(at: Self.file) }
    #endif

    /// 資料比 fresh 秒舊就重新抓，最多等 most 秒；沒等到也會在背景抓完，下次就有
    func load(most: Double, fresh: Double = 600) async {
        guard Self.on else { return }
        if at == nil { await old() }
        if let at, -at.timeIntervalSinceNow < fresh { return }
        if job == nil {
            guard fail.isEmpty || -tried.timeIntervalSinceNow > 60 else { return }      // 剛剛才失敗，不要一直重抓
            tried = Date()
            job = Task { await fetch(); job = nil }
        }
        let t = Date()
        while job != nil, -t.timeIntervalSinceNow < most { try? await Task.sleep(nanoseconds: 100_000_000) }
    }
    /// 上次存的
    private func old() async {
        let r = await Task.detached { () -> (Date, [Shut])? in
            guard let t = (try? FileManager.default.attributesOfItem(atPath: Self.file.path))?[.modificationDate] as? Date, -t.timeIntervalSinceNow < 43_200, let d = try? Data(contentsOf: Self.file), let l = Shut.parse(d) else { return nil }
            return (t, l)
        }.value
        if at == nil, let r { at = r.0; list = r.1 }
    }
    private func fetch() async {
        let t = Date()
        #if targetEnvironment(simulator)
        if let f = Self.stub {
            if let d = await f(), let l = Shut.parse(d) { take(.success((d.count, l)), t) } else { take(.failure(Err("測試：沒有資料")), t) }
            return
        }
        #endif
        take(await Task.detached(priority: .userInitiated) { await Self.get() }.value, t)
    }
    private nonisolated static func get() async -> Result<(Int, [Shut]), Err> {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 12; c.timeoutIntervalForResource = 25
        let s = URLSession(configuration: c)
        defer { s.finishTasksAndInvalidate() }
        do {
            let (d, x) = try await s.data(from: url), code = (x as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return .failure(Err("警廣網站回 \(code)")) }
            guard let l = Shut.parse(d) else { return .failure(Err("警廣的資料看不懂")) }
            try? d.write(to: file)
            return .success((d.count, l))
        } catch { return .failure(Err(error.localizedDescription)) }
    }
    private func take(_ r: Result<(Int, [Shut]), Err>, _ t: Date) {
        switch r {
        case .success(let x):
            at = Date(); list = x.1; fail = ""
            log?(String(format: "🚧 警廣路況 %d KB、%.1f 秒：省道封閉 %d 處、定時放行 %d 處", x.0 / 1024, -t.timeIntervalSinceNow, x.1.filter { $0.level == 2 }.count, x.1.filter { $0.level == 1 }.count))
        case .failure(let e):
            fail = e.s
            log?("⚠️ 沒查到省道封閉：\(e.s)")
        }
    }

    /// 路線會碰到哪些。離路線 35 公尺內就算（抽查過 60 筆，座標離路 中位 4、九成 18 公尺）；封一長段的，從另一頭進去座標會很遠，改看有沒有走同一條省道
    nonisolated static func hits(_ line: [CLLocationCoordinate2D], _ names: [(a: Int, b: Int, names: [String])], _ all: [Shut]) -> [Hit] {
        guard line.count > 1, !all.isEmpty else { return [] }
        var s = [0.0]
        s.reserveCapacity(line.count)
        for i in 1..<line.count { s.append(s[i - 1] + Router.km(line[i - 1], line[i]) * 1000) }
        func at(_ v: Double) -> CLLocationCoordinate2D {
            var a = 0, b = s.count - 1
            while a < b - 1 { let m = (a + b) / 2; if s[m] <= v { a = m } else { b = m } }
            let w = s[a + 1] - s[a], k = w > 0 ? min(1, max(0, (v - s[a]) / w)) : 0
            return .init(latitude: line[a].latitude + (line[a + 1].latitude - line[a].latitude) * k, longitude: line[a].longitude + (line[a + 1].longitude - line[a].longitude) * k)
        }
        var out: [Hit] = []
        for x in all {
            let kx = 111320 * cos(x.lat * .pi / 180), ky = 110570.0
            var best = (d: 1e9, s: 0.0)
            for i in 0..<(line.count - 1) {
                let ax = (line[i].longitude - x.lon) * kx, ay = (line[i].latitude - x.lat) * ky
                if abs(ax) + abs(ay) > best.d * 1.5 + 3000 { continue }
                let dx = (line[i + 1].longitude - line[i].longitude) * kx, dy = (line[i + 1].latitude - line[i].latitude) * ky, q = dx * dx + dy * dy
                let t = q == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / q)), d = hypot(ax + t * dx, ay + t * dy)
                if d < best.d { best = (d, s[i] + t * (s[i + 1] - s[i])) }
            }
            let span = ((x.b ?? 0) - (x.a ?? 0)) * 1000
            let mine = names.filter { $0.names.contains(x.road) && $0.b < s.count }.map { (s[$0.a], s[$0.b]) }
            var here = best.s, sure = false
            if best.d <= 35 { sure = mine.contains { $0.0 - 300 < here && here < $0.1 + 300 } } else if span >= 300 {
                var top = span * 1.05 + 300, found = false
                for m in mine {
                    let c = (m.0 + m.1) / 2, d = Router.km(at(c), x.at) * 1000
                    if d <= top { top = d; here = c; found = true }
                }
                if !found { continue }
            } else { continue }
            if x.level == 1, !sure { continue }
            var cut = [here]
            if span > 500 {      // 封一長段：座標只有一頭，不知道往哪個方向，兩邊都照這條省道取點
                let z = mine.filter { $0.1 > here - span && $0.0 < here + span }.map { (max($0.0, here - span), min($0.1, here + span)) }
                let step = max(250, z.reduce(0) { $0 + $1.1 - $1.0 } / 40)
                var left = 0.0
                for (a, b) in z { var v = a + left; while v <= b { cut.append(v); v += step }; left = v - b }
            }
            out.append(Hit(shut: x, s: here, sure: sure, cut: cut.prefix(40).map(at)))
        }
        return out.sorted { $0.s < $1.s }
    }
}
