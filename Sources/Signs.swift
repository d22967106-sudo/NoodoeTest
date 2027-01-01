// 儀表第 1 頁上條寫的路名（1/2 定案）：直走寫正在騎的路，快到彎寫要轉進去的路
import UIKit

struct Signs {
    /// 每個彎（跟 Track.turns 同一個順序）要轉進去的路；空的＝照舊寫左轉、右轉
    private(set) var turns: [String] = []
    /// 從第幾公尺起騎在哪條路上；空的＝沒有名字
    private(set) var road: [(s: Double, name: String)] = []

    init() {}
    /// e＝沿路每一小段的路名，a、b 是路線的第幾點；沒有就用轉彎那條的路名代替
    init(_ t: Track, _ e: [(a: Int, b: Int, names: [String])]) {
        var l: [(a: Double, b: Double, name: String)] = []
        for x in e where x.a < t.s.count && x.b < t.s.count && x.b > x.a {
            let n = Self.pick(x.names), a = t.s[x.a], b = t.s[x.b]
            if let z = l.last, z.name == n, a - z.b < 1 { l[l.count - 1].b = b } else { l.append((a, b, n)) }
        }
        turns = Array(repeating: "", count: t.turns.count)
        // 一段＝從這個彎（圓環算出口）到下一個彎；中繼點不算彎
        let real = t.turns.indices.filter { !t.turns[$0].end && !t.turns[$0].via }, from = [0.0] + real.map { t.turns[$0].last }, to = real.map { t.turns[$0].s } + [t.total]
        var k = 0
        for j in from.indices {
            let a = from[j], b = max(a, to[j])
            while k < l.count, l[k].b <= a { k += 1 }
            var q: [(a: Double, b: Double, name: String)] = [], i = k
            while i < l.count, l[i].a < b { let x = max(a, l[i].a), y = min(b, l[i].b); if y - x > 0.5 { q.append((x, y, l[i].name)) }; i += 1 }
            var now = ""
            if q.isEmpty { now = j > 0 ? Self.pick([t.turns[real[j - 1]].road]) : "" } else if j == 0 { now = q.first { $0.name != "" }?.name ?? "" } else { now = Self.turn(q, a) }
            if j > 0 { turns[real[j - 1]] = now }
            put(a, now)
            // 沒轉彎就改名：150 公尺以上才換，短橋、路口不換
            for x in q where x.b - x.a >= 150 && x.name != now { put(x.a, x.name); now = x.name }
        }
    }
    private mutating func put(_ s: Double, _ n: String) { if road.last?.name != n { road.append((s, n)) } }
    /// 轉進去寫哪條：第一條 80 公尺以上的；都很短就挑合起來最長的；騎了 100 公尺以上才有名字就不寫
    private static func turn(_ q: [(a: Double, b: Double, name: String)], _ a: Double) -> String {
        let n = q.filter { $0.name != "" }
        guard let f = n.first, f.a - a <= 100 else { return "" }
        if let x = n.first(where: { $0.b - $0.a >= 80 }) { return x.name }
        var sum: [String: Double] = [:]
        for x in n { sum[x.name, default: 0] += x.b - x.a }
        return n.max { sum[$0.name]! < sum[$1.name]! }!.name
    }
    /// 第 x 公尺在 road 的第幾項。now＝剛才在第幾項：定位往回飄 30 公尺以內不換回去，字才不會跳來跳去
    func index(_ x: Double, _ now: Int = 0) -> Int {
        var j = min(max(0, now), max(0, road.count - 1))
        while j + 1 < road.count, x >= road[j + 1].s { j += 1 }
        while j > 0, x < road[j].s - 30 { j -= 1 }
        return j
    }
    func name(_ x: Double) -> String { road.last { $0.s <= x }?.name ?? "" }

    // MARK: 寫成什麼字
    private static let lane = try! NSRegularExpression(pattern: "機慢車|慢車道|機車(專用)?道|機車專用"), number = try! NSRegularExpression(pattern: "^(台|臨)?[0-9]+[甲乙丙丁戊己臨]*線?$"), alley = try! NSRegularExpression(pattern: "\\d+ *巷.*$"), lanes = try! NSRegularExpression(pattern: "(?:段|路|街|大道)([^段路街]{1,6}巷.*)$")
    private static func find(_ r: NSRegularExpression, _ s: String, _ g: Int = 0) -> String? {
        let n = s as NSString
        return r.firstMatch(in: s, range: NSRange(location: 0, length: n.length)).map { n.substring(with: $0.range(at: g)) }
    }
    /// 一段路有好幾個名字時挑一個。只有編號（省道、縣道）的不算名字；機車專用道、慢車道統一寫「機慢車道」
    static func pick(_ n: [String]) -> String {
        func han(_ s: String) -> Bool { s.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) } }
        guard let s = n.first(where: { han($0) && find(number, $0) == nil }) else { return "" }
        return find(lane, s) != nil ? "機慢車道" : s
    }
    /// 儀表上寫的：巷子只寫「316巷」「正隆巷」，括號裡的不寫
    static func short(_ s: String) -> String {
        var t = s
        if let i = t.firstIndex(where: { $0 == "（" || $0 == "(" }), i > t.startIndex { t = String(t[..<i]) }
        t = t.replacingOccurrences(of: " ", with: "")
        if t.contains("巷") || t.contains("弄") { t = find(alley, t) ?? find(lanes, t, 1) ?? t }
        return t
    }
    static let wide = 205.0      // 上條放字的寬度
    private static func width(_ s: String, _ z: Double) -> Double { Double((s as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: z, weight: .bold)]).width) }
    /// 一行放得下（字 24 以上）就一行，不行分兩行（字 22）；兩行也放不下回 nil
    static func lines(_ s: String) -> [(text: String, size: Double)]? {
        guard !s.isEmpty else { return nil }
        let w = width(s, 42), z = w <= wide ? 42 : (42 * wide / w * 0.98).rounded(.down)
        if z >= 24 { return [(s, z)] }
        let c = Array(s)
        var best: (Double, Int)?
        for i in 1..<max(1, c.count) {
            let a = width(String(c[..<i]), 22), b = width(String(c[i...]), 22)
            guard max(a, b) <= wide else { continue }
            let nice = "段路街道橋巷線".contains(c[i - 1]) && !"段".contains(c[i]), k = max(a, b) + (nice ? 0 : 70)      // 盡量在「路」「段」後面斷開
            if best == nil || k < best!.0 { best = (k, i) }
        }
        return best.map { [(String(c[..<$0.1]), 22), (String(c[$0.1...]), 22)] }
    }
    private static var memo: [String: String] = [:]
    private static let lock = NSLock()
    /// 上條要寫的字；空的＝沒有名字，或兩行也放不下
    static func text(_ name: String) -> String {
        guard !name.isEmpty else { return "" }
        lock.lock(); defer { lock.unlock() }
        if let m = memo[name] { return m }
        let s = short(name), r = lines(s) == nil ? "" : s
        if memo.count > 500 { memo = [:] }
        memo[name] = r
        return r
    }
}
