// 省道的封閉和管制：警廣即時路況（政府資料開放授權條款第 1 版，不用金鑰，約 450 KB）。
// 內容是自由文字，封閉時段也寫在字裡，所以只挑出來、把原文給車主看，讓他自己選避開或照走。
// 判斷規則先在電腦上用 12/28 的真實內容試過（map/pbs.json 是挑出來的樣本，SelfTest 會再跑一次）。在哪裡：照省道里程牌，見 Posts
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

/// 省道里程牌：省道上一個點大約是幾公里（公路局「省道里程坐標」，Resources/posts.txt 由 map/posts.py 產生）
enum Posts {
    private struct P { let k: Double, la: Double, lo: Double }
    private static let book: [String: [P]] = {
        guard let u = Bundle.main.url(forResource: "posts", withExtension: "txt"), let t = try? String(contentsOf: u, encoding: .utf8) else { return [:] }
        var o: [String: [P]] = [:]
        for l in t.split(separator: "\n") {
            let w = l.split(separator: " ")
            guard let road = w.first else { continue }
            var q: [P] = [], k = 0, la = 0, lo = 0
            for x in w.dropFirst() {
                let v = x.split(separator: ",").compactMap { Int($0) }
                guard v.count == 3 else { continue }
                k += v[0]; la += v[1]; lo += v[2]
                q.append(P(k: Double(k) / 100, la: Double(la) / 1e5, lo: Double(lo) / 1e5))
            }
            o[String(road)] = q
        }
        return o
    }()
    static func has(_ road: String) -> Bool { book[road] != nil }
    /// 離牌子的連線超過 600 公尺就不算（抽查 9 條省道，路上的點最遠 431 公尺）
    static func km(_ road: String, _ p: CLLocationCoordinate2D) -> Double? {
        guard let l = book[road], l.count > 1 else { return nil }
        let kx = 111320 * cos(p.latitude * .pi / 180), ky = 110570.0
        var best = 600.0, at: Double?
        for i in 1..<l.count {
            let a = l[i - 1], b = l[i]
            if b.k - a.k > 3 { continue }      // 中間斷掉
            let ax = (a.lo - p.longitude) * kx, ay = (a.la - p.latitude) * ky
            if abs(ax) + abs(ay) > 9000 { continue }
            let dx = (b.lo - a.lo) * kx, dy = (b.la - a.la) * ky, q = dx * dx + dy * dy
            let t = q == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / q)), d = hypot(ax + t * dx, ay + t * dy)
            if d < best { best = d; at = a.k + (b.k - a.k) * t }
        }
        return at
    }
}

/// 名字對到過的橋、隧道。避開以後的新路線不會再經過它，要記得是哪一座，才知道有沒有真的避開
private enum Spots {
    struct One { let names: Set<String>, lo: Double, hi: Double }
    private static let lock = NSLock()
    private static var book: [String: One] = [:]
    static func get(_ id: String) -> One? { lock.lock(); defer { lock.unlock() }; return book[id] }
    static func put(_ id: String, _ x: One) { lock.lock(); book[id] = x; lock.unlock() }
}

/// 一處封閉或管制
struct Shut: Identifiable, Sendable, Equatable {
    let road: String                    // 「3」「14甲」，和離線圖檔裡的路名一樣
    let a: Double?, b: Double?          // 從幾公里到幾公里
    let lat: Double, lon: Double
    let level: Int                      // 2＝過不去，1＝要等放行，0＝過得去，但有施工或封一部分（kind 寫封哪裡）
    let kind: String                    // 全線封閉、夜間封閉、預警性封閉、部分日子不開放、定時放行
    let until: Date?, text: String, mod: String
    var way = 0                         // 只封一邊：1＝往南、往東（里程變大），-1＝往北、往西；0＝兩邊都封
    var hours: [Span] = []              // 每天幾點到幾點封；空的＝整天，或看不懂（照整天算，照舊問車主）
    var days: Set<Int> = []             // 整天不開放的星期幾（一＝0）
    var since: Date?                    // 從哪一天起
    var dots: [[Double]] = []           // 公路局清單附的整段路，每隔約 200 公尺一點（緯度、經度）
    /// 幾分到幾分；跨過半夜的後面比前面小
    struct Span: Equatable, Sendable { let a: Int, b: Int }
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
        let c = Self.cal, y = c.component(.year, from: until)
        return "到 " + (y == c.component(.year, from: Date()) ? "" : "\(y) 年 ") + "\(c.component(.month, from: until)) 月 \(c.component(.day, from: until)) 日"
    }

    /// 封閉的時段：「每天 22:00 到隔天 6:00」。整天封回空的
    var clock: String {
        var o: [String] = []
        if !days.isEmpty { o.append("每週" + days.sorted().map { ["一", "二", "三", "四", "五", "六", "日"][$0] }.joined(separator: "、") + "整天") }
        if !hours.isEmpty { o.append("每天 " + hours.map { "\(Self.hm($0.a)) 到\($0.b <= $0.a ? "隔天 " : " ")\(Self.hm($0.b))" }.joined(separator: "、")) }
        return o.joined(separator: "，")
    }
    private static func hm(_ m: Int) -> String { String(format: "%d:%02d", m / 60, m % 60) }
    /// a 到 b 這段時間會不會碰到封閉
    func busy(_ a: Date, _ b: Date) -> Bool {
        if hours.isEmpty, days.isEmpty { return true }
        var t = a
        while t <= b {
            let c = Self.cal.dateComponents([.hour, .minute, .weekday], from: t), n = (c.hour ?? 0) * 60 + (c.minute ?? 0), day = Self.cal.startOfDay(for: t)
            if days.contains(((c.weekday ?? 2) + 5) % 7) { return true }
            for x in hours.isEmpty ? (days.isEmpty ? [Span(a: 0, b: 1440)] : []) : hours {
                let over = x.b <= x.a, on = over ? n >= x.a || n < x.b : n >= x.a && n < x.b
                let own = over && n < x.b ? Self.cal.date(byAdding: .day, value: -1, to: day) ?? day : day      // 半夜過後算前一天的
                if on, since.map({ own >= $0 }) ?? true, !dots.isEmpty || (until.map({ own <= $0 }) ?? true) { return true }      // 公路局寫的解除日是預計，不當真
            }
            t += 600
        }
        return false
    }

    /// 在里程牌的幾公里到幾公里，前後多抓 0.6：文字寫的公里數和牌子，抽查 4 座橋、隧道最多差 0.45。警廣的座標落在別的地方（差 1 公里以上）的話，那裡也算
    func zones(_ more: Double = 0.6) -> [(lo: Double, hi: Double)] {
        guard let a, Posts.has(road) else { return [] }
        let w = max(0, (b ?? a) - a)
        var z = [(lo: a - more, hi: a + w + more)]
        if let c = Posts.km(road, at), abs(c - a) > 1 { z.append((lo: c - more, hi: c + w + more)) }
        return z
    }

    // MARK: 判斷文字
    private static let fast: Set<Int> = [61, 62, 63, 64, 65, 66, 68, 72, 74, 76, 78, 82, 84, 86, 88]      // 快速公路，機車本來就不能走
    // 下面這些字和規則跟 map/shut.py 一樣，那邊先用真實內容試過；要改兩邊一起改
    private static let cond = "不排除|必要時|如遇|若遇|遇颱風|視現場|視邊坡|視天候|得視|除警消"      // 「如果…就封」不算
    private static let shut = "全車道|全線封閉|全橋封閉|全橋|封閉全|封閉雙向|雙向車道封閉|南北向車道|東西向車道|雙向封閉|道路封閉|封閉道路|路段封閉|封路|夜間封閉|預警性[^,]{0,4}封閉|禁止人車通行|不開放通行|交通中斷|道路中斷|無法通行|阻斷|(?:雙向|全線|道路|交通|路段)不通|全面封閉|全封閉|暫時封閉|禁止通行|只出不進"
    private static let lane = "一車道|1車道|外車道|內車道|外側|內側|慢車道|路肩|匝道|單向|單線|入口|出口|引道|緊急車道|專用道|路口|禁止通行大|(?:大型|貨|客|聯結|砂石)車[^,]{0,4}禁止通行"      // 只封一部分，過得去
    private static let side = "北上|北向|西行|西向|逆向|南下|南向|東行|東向|順向", up = "南下|南向|東行|東向|順向"      // 里程往南、往東變大
    private static let share = "調撥|單線雙向|雙向輪放|雙向通行|各一車道"      // 封一邊，另一邊兩個方向輪流走
    private static let span = "(凌晨|清晨|上午|早上|中午|下午|傍晚|晚上|晚間|夜間|每晚)?(\\d{1,2})(?::(\\d{2})|[時點](?:(\\d{2})分?)?)起?(?:至至|至|~|-|到)(翌日|隔日|隔天|次日|當日)?(凌晨|清晨|上午|早上|中午|下午|傍晚|晚上|晚間|夜間|每晚)?(\\d{1,2})(?::(\\d{2})|[時點](?:(\\d{2})分?)?)"
    private static let opens = "^(?:\\(.\\))?當?日?(?:起|(?:上午|下午|晚上|晚間)?\\d{1,2}(?:[時點](?:\\d{1,2}分)?|:\\d\\d)起)"
    private static let same = "^(?:\\(.\\))?當?日?(?:上午|下午|晚上|晚間)?\\d{1,2}(?:[時點](?:\\d{1,2}分)?|:\\d\\d)起?(?:至|~|-)(翌日|隔日|隔天|次日)?(?:上午|下午|晚上|晚間)?\\d{1,2}(?:[時點:])"
    private static let next = "^(?:\\(.\\))?當?日?(?:上午|下午|晚上|晚間)?\\d{1,2}(?:[時點](?:\\d{1,2}分)?|:\\d\\d)起?(?:至|~|-)(\\d{1,2})日"
    private static let off = "每[週周](?:星期)?([一二三四五六日天、及和與週周星期]+?)(?:管制)?不開放"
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
                if let x = day(y, mo, d) {
                    let rest = n.substring(from: m.to)
                    o.append((x, v[4] == nil && ((m.from > 0 && n.substring(with: NSRange(location: m.from - 1, length: 1)) == "自") || Rx.has(opens, rest))))      // 「於…起」也是開頭（12/29 台8線被當成過期）
                    if v[4] == nil, let z = Rx.all(same, rest).first, let e = cal.date(byAdding: .day, value: z.g[1] == nil ? 0 : 1, to: x) { o.append((e, false)) }
                    if v[4] == nil, let z = Rx.all(next, rest).first?.g[1].flatMap({ Int($0) }), let e = day(y, mo, z) { o.append((e, false)) }
                }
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
        for x in o where !k.contains(where: { $0.road == x.road && $0.level == x.level && abs(($0.a ?? 0) - (x.a ?? 0)) < 1 && abs(($0.b ?? 0) - (x.b ?? 0)) < 1 && (x.level > 0 || $0.since == x.since) }) { k.append(x) }      // 施工常一天一筆，今天和明天的都要留
        return k
    }
    private static func cut(_ s: String, _ by: String) -> [String] { s.split(whereSeparator: { by.contains($0) }).map(String.init) }
    /// 過不過得去、要不要等放行、只封哪一邊、封閉的那幾句
    private static func judge(_ t: String) -> (Bool, Bool, Int, String) {
        var strong = false, timed = false, word = "", ways = Set<Int>()
        for s in cut(t, "。;\n") {
            var skip = false
            let single = s.contains("單線"), shared = Rx.has(share, s)
            for c in cut(s, ",") {
                if Rx.has(cond, c) { skip = true }      // 後面整句都是有條件的
                if skip { continue }
                let c1 = c.replacingOccurrences(of: "南北向|東西向|南北雙向|東西雙向", with: "雙向", options: .regularExpression)
                let l = Set(Rx.all(side, c1).compactMap { $0.g[0] }.map { Rx.has(up, $0) })
                if Rx.has(lane, c) {
                } else if l.count == 1, !c1.contains("雙向"), c.contains("封閉"), Rx.has("(\(side)).{0,3}(車道|線)?.{0,6}封閉|封閉.{0,8}(\(side))", c) {
                    if !shared { strong = true; word += c + "|"; ways.insert(l.contains(true) ? 1 : -1) }
                } else if Rx.has(shut, c) {
                    if Rx.has("管制通行|放行", c), !c.contains("道路封閉管制") { timed = true } else if c.contains("封閉") || !Rx.has("進行.{0,14}(工程|清理|作業)|於全車道", c) { strong = true; word += c + "|"; ways.insert(0) }
                }
                if !single && c.contains("放行") || c.contains("開放時段") || c.contains("開放通行時間") { timed = true }
            }
        }
        if Rx.has("調撥|單線雙向", t), !Rx.has("夜間|預警", word) { strong = false }      // 有一邊可以走
        return (strong, timed, ways.count == 1 ? ways.first ?? 0 : 0, word)
    }
    /// 過得去、但有施工或封一部分的，寫成一句；不用通知的回 nil（12/29 他說「有封路施工，單向也通知」）
    private static func work(_ t: String) -> String? {
        guard Rx.has("工程|施工|作業|刨|銑|修復|修護|整修|重鋪|挖掘|管線|鋪設|封閉", t), !Rx.has("已排除|高乘載|無佔用車道|未佔用車道", t) else { return nil }
        let l = Set(Rx.all("(\(side))(?:車道|線)?[^,。;\n]{0,6}封閉|封閉[^,。;\n]{0,8}?(\(side))", t).compactMap { $0.g[1] ?? $0.g[2] })
        if let a = l.first { return (l.count == 1 ? "只封\(a)" : "封一邊") + (Rx.has(share, t) ? "，借對向車道走" : "") }
        if Rx.has("單線|輪放", t) { return "單線輪流通行" }
        if t.contains("單向"), Rx.has(share, t) { return "封一邊，借對向車道走" }
        if Rx.has("綠美化|路容|割草|垃圾|清洗|巡查|修剪", t), !t.contains("封閉") { return nil }      // 例行整理，沒封車道就不列
        if Rx.has("機車道|機慢車|機踏車", t) { return "機車道施工" }
        if Rx.has("(?:外側|內側|內外|慢|外|內|一|1|單|部分|中間)車道|車道縮減|車道封閉|封閉車道", t) { return "封部分車道" }
        if Rx.has("路肩|分隔島|安全島|停靠避車彎", t) { return nil }
        return "施工管制"
    }
    private static func minute(_ g: ArraySlice<String?>) -> Int {
        let g = Array(g), w = g[0] ?? ""
        var h = Int(g[1] ?? "") ?? 0
        if ["下午", "傍晚", "晚上", "晚間", "夜間", "每晚"].contains(w), h < 12, w == "下午" || h >= 5 { h += 12 }
        return min(1440, h * 60 + (Int(g[2] ?? g[3] ?? "") ?? 0))
    }
    /// 每天封的時段；看不懂回空的
    private static func hours(_ t: String) -> [Span] {
        var shuts: [(Int, Int)] = [], free: [(Int, Int)] = [], other: [(Int, Int)] = []
        for s in cut(t, "。;\n") where !s.hasPrefix("放行時段") {
            let n = s as NSString
            for m in Rx.all(span, s) {
                let a = minute(m.g[1...4])
                var b = minute(m.g[6...9])
                if m.g[1] != nil, m.g[5] == nil, m.g[6] == nil, b <= a, b + 720 < 1440, b + 720 > a { b += 720 }      // 「下午1時至5時」
                if a == b { continue }
                let pre = n.substring(to: m.from).components(separatedBy: CharacterSet(charactersIn: ",(")).last ?? ""
                var tail = n.substring(from: m.to)
                while tail.hasPrefix(")") { tail.removeFirst() }
                let post = tail.components(separatedBy: CharacterSet(charactersIn: ",(")).first ?? "", w = pre + post
                if Rx.has("放行|車輛淨空|不管制", w) { continue }
                if Rx.has("封閉|封路|關閉", w) { shuts.append((a, b)) } else if Rx.has("通行|開放|進入", w), !post.contains("管制") { free.append((a, b)) } else { other.append((a, b)) }
            }
        }
        if shuts.isEmpty, free.isEmpty { shuts = other }
        if shuts.isEmpty, free.isEmpty { return [] }
        var on = [Bool](repeating: !free.isEmpty, count: 1440)
        func fill(_ l: [(Int, Int)], _ v: Bool) { for (a, b) in l { for i in a..<(b > a ? b : b + 1440) { on[i % 1440] = v } } }
        fill(free, false); fill(shuts, true)
        if on.allSatisfy({ $0 }) || !on.contains(true) { return [] }
        return (0..<1440).filter { on[$0] && !on[($0 + 1439) % 1440] }.map { i in
            var j = i
            while on[j % 1440] { j += 1 }
            return Span(a: i, b: j % 1440)
        }
    }
    private static func days(_ t: String) -> Set<Int> {
        var o = Set<Int>()
        for m in Rx.all(off, t) {
            guard let w = m.g[1], !w.contains("至") else { continue }
            for c in w { if let i = Array("一二三四五六日").firstIndex(of: c == "天" ? "日" : c) { o.insert(i) } }
        }
        return o
    }
    /// 公路局「省道管制路段」（data.gov.tw 107483，KML）：夜間封閉、坍方斷路，有起訖時間和整段路的位置。回 nil＝格式看不懂
    static func control(_ d: Data) -> [Shut]? {
        guard let t = String(data: d, encoding: .utf8), t.contains("<kml") else { return nil }
        return t.components(separatedBy: "<Placemark").dropFirst().compactMap { one(control: $0) }
    }
    private static func one(control s: String) -> Shut? {
        func between(_ a: String, _ b: String) -> String { s.range(of: a).flatMap { x in s.range(of: b, range: x.upperBound..<s.endIndex).map { String(s[x.upperBound..<$0.lowerBound]) } } ?? "" }
        func f(_ k: String) -> String { half(between("name=\"\(k)\">", "</SimpleData>").replacingOccurrences(of: "<![CDATA[", with: "").replacingOccurrences(of: "]]>", with: "")) }
        let how = f("IMPLEMENT"), why = f("STATUS"), type = f("DISASTER_KIND")
        guard let g = Rx.all("台(\\d{1,2})([甲乙丙丁戊己])?(臨\\d*)?線?(\\d+)K(?:\\+?(\\d+))?(?:~(\\d+)K(?:\\+?(\\d+))?)?", f("ROUTE")).first?.g, let num = g[1].flatMap({ Int($0) }), !fast.contains(num),
              f("NOTICE_CATEGORY") != "災情", !Rx.has("單線|1車道|一車道|引導|慢行|雙向通行", how + why) else { return nil }
        func km(_ k: String?, _ m: String?) -> Double? { k.flatMap { Double($0) }.map { $0 + (Double(m ?? "") ?? 0) / 1000 } }
        guard let k = km(g[4], g[5]) else { return nil }
        let z = km(g[6], g[7]) ?? k, road = (g[1] ?? "") + (g[2] ?? "") + (g[3] ?? "")
        var dots: [[Double]] = [], last: CLLocationCoordinate2D?
        for w in between("<coordinates>", "</coordinates>").split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\r" || $0 == "\t" }) {
            let v = w.split(separator: ",").compactMap { Double($0) }
            guard v.count >= 2 else { continue }
            let p = CLLocationCoordinate2D(latitude: v[1], longitude: v[0])
            if let l = last, Router.km(l, p) < 0.2 { continue }
            dots.append([v[1], v[0]]); last = p
        }
        guard let one = dots.first, let two = dots.last else { return nil }
        let lo = min(k, z), when = hours(how), off = days(how)
        // 線的哪一頭是起點不一定：挑里程對得上的那一頭
        let at = [one, two].min { p, q in abs((Posts.km(road, .init(latitude: p[0], longitude: p[1])) ?? 1e6) - lo) < abs((Posts.km(road, .init(latitude: q[0], longitude: q[1])) ?? 1e6) - lo) } ?? one
        let kind = !off.isEmpty ? "部分日子不開放" : when.contains { $0.b <= $0.a } ? "夜間封閉" : type.contains("預警") ? "預警性封閉" : type.contains("坍方") || type.contains("落石") ? "坍方封閉" : "全線封閉"
        let end = f("RELEASE_TIME").prefix(10).split(separator: "-").compactMap { Int($0) }
        return Shut(road: road, a: lo, b: max(k, z), lat: at[0], lon: at[1], level: 2, kind: kind, until: end.count == 3 ? day(end[0], end[1], end[2]).flatMap { $0 < cal.startOfDay(for: Roads.now()) ? nil : $0 } : nil,
                    text: (how.isEmpty ? "" : how + "\n") + "原因：" + why, mod: f("NOTICE_TIME"), hours: when, days: off, dots: dots)
    }
    /// 兩份合起來。同一段兩邊都有的留警廣的；警廣只寫晚上封、公路局說整天封（剛坍方）的，兩個都留
    static func merge(_ p: [Shut], _ c: [Shut]) -> [Shut] {
        p + c.filter { x in
            !p.contains { y in
                guard y.level == 2, let a = x.a, let b = x.b else { return false }
                if x.road.contains("臨") { return y.text.contains("台\(x.road)線") }
                guard y.road == x.road, let c = y.a, let d = y.b, min(b, d) - max(a, c) >= 0.6 * (b - a) - 0.01 else { return false }
                return !x.hours.isEmpty || !x.days.isEmpty || (y.hours.isEmpty && y.days.isEmpty)
            }
        }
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
        let (strong, timed, way, word) = judge(t)
        let part = strong || timed ? nil : work(t)
        guard strong || timed || part != nil else { return nil }
        let h = str("happendate").split(separator: "-").compactMap { Int($0) }, from = h.count == 3 ? day(h[0], h[1], h[2]) ?? today : today
        let d = dates(t, cal.component(.year, from: from), cal.component(.month, from: from))
        var end = d.filter { !$0.open }.map(\.at).max()
        if d.isEmpty, !t.contains("每日"), Rx.has("今\\(?\\d*\\)?日|翌\\(?\\d*\\)?日上|翌\\(\\d+\\)日|明天|今晚|傍晚", t) { end = cal.date(byAdding: .day, value: 1, to: from) }
        let when = strong || part != nil ? hours(t) : [], late = when.contains { $0.b <= $0.a }      // 封到隔天早上的，最後一天過了半夜還算
        if let end, (late ? cal.date(byAdding: .day, value: 1, to: end) ?? end : end) < today { return nil }                                                                 // 過期了
        if let s = d.map(\.at).min(), let z = cal.date(byAdding: .day, value: 2, to: today), s > z { return nil }      // 還沒開始
        let kind = part ?? (!strong ? "定時放行" : way != 0 ? "單向封閉（往\(way > 0 ? "南、往東" : "北、往西")）" : Rx.has("夜間|晚間|晚上|翌日|隔日", t) ? "夜間封閉" : word.contains("預警") ? "預警性封閉" : word.contains("不開放通行") ? "部分日子不開放" : "全線封閉")
        return Shut(road: (g[1] ?? "") + (g[2] ?? ""), a: a, b: b, lat: la, lon: lo, level: strong ? 2 : timed ? 1 : 0, kind: kind, until: end, text: t, mod: str("modDttm"), way: way, hours: when, days: strong || part != nil ? days(t) : [], since: d.map(\.at).min())
    }
}

/// 路線上碰到的一處。s＝在路線的第幾公尺；sure＝一定會經過（不然是「可能」）；exact＝知道是哪座橋、隧道；mark＝地圖上標的位置；cut＝要避開的話，告訴路線引擎哪些點不能走
struct Hit: Identifiable, Sendable {
    let shut: Shut, s: Double, sure: Bool, exact: Bool, mark: CLLocationCoordinate2D, cut: [CLLocationCoordinate2D]
    var id: String { shut.id }
    var end = 0.0                       // 離開封閉那段是第幾公尺
    var core: (a: Double, b: Double)?   // 公告寫的那段本身（s、end 前後多抓了 600 公尺），儀表提醒用
    var eta: Date?                      // 大約幾點經過
    var clear = false                   // 照現在出發，經過時剛好沒在封
    var other = false                   // 只封對向，騎的這邊沒封
    /// 會擋到路，要問車主
    var stop: Bool { shut.level == 2 && !clear && !other }
    /// 過得去，但要讓車主知道：施工、封一邊、封部分車道
    var note: Bool { shut.level == 0 || (other && !clear) }
}

@MainActor final class Roads: ObservableObject {
    static let shared = Roads()
    @Published private(set) var list: [Shut] = []
    private(set) var at: Date?                  // 這份資料什麼時候抓的
    private(set) var fail = ""                  // 上次為什麼沒抓到
    var passed = Set<String>()                  // 車主已經選過的（避開或照走），這趟不再問
    var log: ((String) -> Void)?
    private var job: Task<Void, Never>?, tried = Date.distantPast
    private var pbs: [Shut] = [], ctl: [Shut] = []
    private(set) var ctlAt: Date?               // 公路局那份什麼時候抓的
    private nonisolated static let ctlURL = URL(string: "https://bobe168.tw/api/motcthb/opendata/getControlEvent")!
    private nonisolated static var ctlFile: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("control.kml") }
    /// 公路局的管制清單還能用
    var control: Bool { ctlAt.map { -$0.timeIntervalSinceNow < 43_200 } ?? false }
    #if targetEnvironment(simulator)
    nonisolated(unsafe) static var fake: Date?            // 測試：假裝現在是幾點
    static var stub2: (@Sendable () async -> Data?)?      // 測試：公路局那份
    nonisolated static func now() -> Date { fake ?? Date() }
    #else
    nonisolated static func now() -> Date { Date() }
    #endif
    private nonisolated static let url = URL(string: "https://rtr.pbs.gov.tw/NMP103_PbsWS/resources/roadData/opendata")!
    private nonisolated static var file: URL { FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("pbs.json") }
    static var on: Bool { !UserDefaults.standard.bool(forKey: "roadsOff") }
    /// 還能用：抓不到新的時，半天內的舊資料也比沒有好
    var usable: Bool { at.map { -$0.timeIntervalSinceNow < 43_200 } ?? false }
    #if targetEnvironment(simulator)
    static var stub: (@Sendable () async -> Data?)?       // 測試：不上網，改用存好的內容
    func forget() { list = []; pbs = []; ctl = []; at = nil; ctlAt = nil; fail = ""; try? FileManager.default.removeItem(at: Self.file); try? FileManager.default.removeItem(at: Self.ctlFile) }
    #endif

    /// 資料比 fresh 秒舊就重新抓，最多等 most 秒；沒等到也會在背景抓完，下次就有
    func load(most: Double, fresh: Double = 600) async {
        guard Self.on else { return }
        if at == nil { await old() }
        if let at, -at.timeIntervalSinceNow < fresh { return }
        if job == nil {
            guard fail.isEmpty || -tried.timeIntervalSinceNow > 60 else { return }      // 剛剛才失敗，不要一直重抓
            tried = Date()
            job = Task {
                async let a: Void = fetch(), b: Void = second()
                _ = await (a, b)
                job = nil
            }
        }
        let t = Date()
        while job != nil, -t.timeIntervalSinceNow < most { try? await Task.sleep(nanoseconds: 100_000_000) }
    }
    /// 上次存的
    private func old() async {
        let r = await Task.detached { () -> (Date, [Shut])? in
            guard let t = (try? FileManager.default.attributesOfItem(atPath: Self.file.path))?[.modificationDate] as? Date, -t.timeIntervalSinceNow < 43_200, let d = try? Data(contentsOf: Self.file), let l = Shut.parse(d, now: Roads.now()) else { return nil }
            return (t, l)
        }.value
        if at == nil, let r { at = r.0; pbs = r.1; list = Shut.merge(pbs, ctl) }
        let c = await Task.detached { () -> (Date, [Shut])? in
            guard let t = (try? FileManager.default.attributesOfItem(atPath: Self.ctlFile.path))?[.modificationDate] as? Date, -t.timeIntervalSinceNow < 43_200, let d = try? Data(contentsOf: Self.ctlFile), let l = Shut.control(d) else { return nil }
            return (t, l)
        }.value
        if ctlAt == nil, let c { ctlAt = c.0; ctl = c.1; list = Shut.merge(pbs, ctl) }
    }
    /// 公路局的管制清單，約 1.5 MB。抓不到不影響警廣那份
    private func second() async {
        let t = Date()
        var d: Data?, why = "沒有資料"
        #if targetEnvironment(simulator)
        if let f = Self.stub2 { d = await f() } else if Self.stub == nil { (d, why) = await Self.pull() }
        #else
        (d, why) = await Self.pull()
        #endif
        guard let d, let l = await Task.detached(priority: .userInitiated, operation: { Shut.control(d) }).value else { log?("⚠️ 沒查到公路局管制：\(d == nil ? why : "資料看不懂")"); return }
        ctl = l; ctlAt = Date(); list = Shut.merge(pbs, ctl)
        log?(String(format: "🚧 公路局管制 %d KB、%.1f 秒：%d 處", d.count / 1024, -t.timeIntervalSinceNow, l.count))
    }
    private nonisolated static func pull() async -> (Data?, String) {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8; c.timeoutIntervalForResource = 15
        let s = URLSession(configuration: c)
        defer { s.finishTasksAndInvalidate() }
        do {
            let (d, x) = try await s.data(from: ctlURL), code = (x as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { return (nil, "網站回 \(code)") }
            try? d.write(to: ctlFile)
            return (d, "")
        } catch { return (nil, error.localizedDescription) }
    }
    private func fetch() async {
        let t = Date()
        #if targetEnvironment(simulator)
        if let f = Self.stub {
            if let d = await f(), let l = Shut.parse(d, now: Roads.now()) { take(.success((d.count, l)), t) } else { take(.failure(Err("測試：沒有資料")), t) }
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
            guard let l = Shut.parse(d, now: Roads.now()) else { return .failure(Err("警廣的資料看不懂")) }
            try? d.write(to: file)
            return .success((d.count, l))
        } catch { return .failure(Err(error.localizedDescription)) }
    }
    private func take(_ r: Result<(Int, [Shut]), Err>, _ t: Date) {
        switch r {
        case .success(let x):
            at = Date(); pbs = x.1; list = Shut.merge(pbs, ctl); fail = ""
            log?(String(format: "🚧 警廣路況 %d KB、%.1f 秒：省道封閉 %d 處、定時放行 %d 處、施工 %d 處", x.0 / 1024, -t.timeIntervalSinceNow, x.1.filter { $0.level == 2 }.count, x.1.filter { $0.level == 1 }.count, x.1.filter { $0.level == 0 }.count))
        case .failure(let e):
            fail = e.s
            log?("⚠️ 沒查到省道封閉：\(e.s)")
        }
    }

    /// 路線會碰到哪些。位置照官方里程牌算，不能只看警廣給的座標：座標常往前偏 0.2 到 1.2 公里（員林一橋偏 820 公尺），
    /// 照座標避開會在錯的地方繞一下，又騎回封閉的那座橋。路線在同一條省道上、公里數碰得到封閉那段的每一小段，都不能走
    nonisolated static func hits(_ line: [CLLocationCoordinate2D], _ names: [(a: Int, b: Int, names: [String])], _ all: [Shut]) -> [Hit] {
        guard line.count > 1, !all.isEmpty else { return [] }
        var s = [0.0]
        s.reserveCapacity(line.count)
        for i in 1..<line.count { s.append(s[i - 1] + Router.km(line[i - 1], line[i]) * 1000) }
        struct Bit { let a: Int, b: Int, mid: CLLocationCoordinate2D, names: [String], lo: Double, hi: Double }      // lo > hi＝不知道幾公里
        func half(_ a: Int, _ b: Int) -> CLLocationCoordinate2D {      // 這一小段的正中間：避開時路線引擎才不會認成旁邊的路口
            let v = (s[a] + s[b]) / 2
            var i = a
            while i < b - 1, s[i + 1] <= v { i += 1 }
            let w = s[i + 1] - s[i], k = w > 0 ? min(1, max(0, (v - s[i]) / w)) : 0
            return .init(latitude: line[i].latitude + (line[i + 1].latitude - line[i].latitude) * k, longitude: line[i].longitude + (line[i + 1].longitude - line[i].longitude) * k)
        }
        var seen: [String: [Bit]] = [:]
        func bits(_ road: String) -> [Bit] {
            if let x = seen[road] { return x }
            var o: [Bit] = []
            for e in names where e.a < e.b && e.b < s.count && e.names.contains(road) {
                let m = half(e.a, e.b), k = [line[e.a], m, line[e.b]].compactMap { Posts.km(road, $0) }
                o.append(Bit(a: e.a, b: e.b, mid: m, names: e.names, lo: k.min() ?? 1, hi: k.max() ?? 0))
            }
            seen[road] = o
            return o
        }
        func over(_ e: Bit, _ z: [(lo: Double, hi: Double)]) -> Bool { z.contains { min(e.hi, $0.hi) - max(e.lo, $0.lo) > 0.02 } }
        var out: [Hit] = []
        for x in all {
            let mine = bits(x.road), z = x.zones(), span = max(0, (x.b ?? 0) - (x.a ?? 0))
            func same(_ e: Bit) -> [String] { e.names.filter { $0.count > 2 && ($0.hasSuffix("橋") || $0.hasSuffix("隧道")) && x.text.contains($0) } }
            if !z.isEmpty, span <= 1.5, Spots.get(x.id) == nil {      // 文字裡寫的橋或隧道剛好在路線上：位置就確定了，只避開那一座，不用多繞
                let m = mine.filter { over($0, x.zones(1.6)) && !same($0).isEmpty }
                if let lo = m.map(\.lo).min(), let hi = m.map(\.hi).max() { Spots.put(x.id, .init(names: Set(m.flatMap(same)), lo: lo, hi: hi)) }
            }
            let spot = Spots.get(x.id)
            var part: [Bit], sure = false
            if let spot {
                part = mine.filter { e in !spot.names.isDisjoint(with: e.names) || (spot.names.count > 1 && (e.lo + e.hi) / 2 > spot.lo && (e.lo + e.hi) / 2 < spot.hi) }
                sure = true
            } else if !z.isEmpty {
                part = mine.filter { over($0, z) }
                let core = x.zones(x.level < 2 ? 0.3 : 0.1)
                sure = part.contains { over($0, core) }
            } else { part = mine.filter { Router.km($0.mid, x.at) <= 1 + span } }
            if part.isEmpty, x.dots.count > 1 {      // 公路局附的線：路線有一段貼著它走才算（臨時便道、圖上編號不同的）
                let near = line.indices.dropFirst().filter { i in x.dots.contains { d in abs(d[0] - line[i].latitude) < 0.002 && abs(d[1] - line[i].longitude) < 0.002 } }
                var cut: [(Int, CLLocationCoordinate2D)] = []
                for d in x.dots {
                    let kx = 111320 * cos(d[0] * .pi / 180), ky = 110570.0
                    var best = 25.0, hit: (Int, CLLocationCoordinate2D)?
                    for i in Set(near.flatMap { [$0, min($0 + 1, line.count - 1)] }) where i > 0 {
                        let p = line[i - 1], q = line[i], ax = (p.longitude - d[1]) * kx, ay = (p.latitude - d[0]) * ky, dx = (q.longitude - p.longitude) * kx, dy = (q.latitude - p.latitude) * ky, l = dx * dx + dy * dy
                        let t = l == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / l)), m = hypot(ax + t * dx, ay + t * dy)
                        if m < best { best = m; hit = (i, .init(latitude: p.latitude + (q.latitude - p.latitude) * t, longitude: p.longitude + (q.longitude - p.longitude) * t)) }
                    }
                    if let hit { cut.append(hit) }
                }
                guard cut.count >= min(3, x.dots.count), let a = cut.map(\.0).min(), let b = cut.map(\.0).max(), let p = cut.first(where: { $0.0 == a })?.1 else { continue }
                var h = Hit(shut: x, s: s[a], sure: true, exact: true, mark: p, cut: cut.map(\.1))
                h.end = s[b]
                out.append(h)
                continue
            }
            if part.isEmpty {      // 圖上的路沒有寫這個省道編號：座標剛好在路線上才算
                guard spot == nil, x.level == 2 else { continue }
                var best = (d: 1e9, i: 0, t: 0.0)
                let kx = 111320 * cos(x.lat * .pi / 180), ky = 110570.0
                for i in 0..<(line.count - 1) {
                    let ax = (line[i].longitude - x.lon) * kx, ay = (line[i].latitude - x.lat) * ky
                    if abs(ax) + abs(ay) > best.d * 1.5 + 3000 { continue }
                    let dx = (line[i + 1].longitude - line[i].longitude) * kx, dy = (line[i + 1].latitude - line[i].latitude) * ky, q = dx * dx + dy * dy
                    let t = q == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / q)), d = hypot(ax + t * dx, ay + t * dy)
                    if d < best.d { best = (d, i, t) }
                }
                guard best.d <= 20, !mine.contains(where: { $0.a <= best.i && best.i < $0.b }) else { continue }
                let i = best.i, p = CLLocationCoordinate2D(latitude: line[i].latitude + (line[i + 1].latitude - line[i].latitude) * best.t, longitude: line[i].longitude + (line[i + 1].longitude - line[i].longitude) * best.t)
                out.append(Hit(shut: x, s: s[i] + (s[i + 1] - s[i]) * best.t, sure: false, exact: false, mark: p, cut: [p]))
                continue
            }
            if x.level < 2, !sure { continue }
            // 只封一個方向的：騎的方向相反就只通知、不問。看不出方向的照問
            var other = false
            if x.way != 0 {
                let mine = part.filter { e in
                    guard let p = Posts.km(x.road, line[e.a]), let q = Posts.km(x.road, line[e.b]), abs(q - p) > 0.01 else { return true }
                    return (q > p ? 1 : -1) == x.way
                }
                if mine.isEmpty { other = true } else { part = mine }
            }
            // 標在最像的地方：公里數離文字寫的最近的那一小段
            let lo = spot?.lo ?? x.a ?? 0, hi = spot?.hi ?? (x.a ?? 0) + span
            func off(_ e: Bit) -> Double { max(0, max(lo - e.hi, e.lo - hi)) }
            let m = part.min { off($0) < off($1) } ?? part[0]
            var h = Hit(shut: x, s: s[m.a], sure: sure, exact: spot != nil, mark: m.mid, cut: part.map(\.mid))
            h.end = s[part.map(\.b).max() ?? m.b]; h.other = other
            if spot == nil, let a = x.a {      // 一點一點對里程牌，找公告寫的起點和終點
                let b = x.b ?? a
                let q = part.flatMap { Array($0.a...$0.b) }.compactMap { i in Posts.km(x.road, line[i]).map { (s[i], max(0, max(a - $0, $0 - b))) } }
                if let least = q.map(\.1).min() { let l = q.filter { $0.1 <= least + 0.03 }.map(\.0); h.core = (l.min() ?? h.s, l.max() ?? h.end) }
            }
            out.append(h)
        }
        return out.sorted { $0.s < $1.s }
    }
}
