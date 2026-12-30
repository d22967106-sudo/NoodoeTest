// 離線算路線：Valhalla（valhalla-mobile），參數照 map/check.py
import Foundation
import CoreLocation
import Valhalla

struct Turn: Identifiable {
    let id: Int, type: Int, b: Int       // b＝在路線的第幾點
    let text: String, road: String, symbol: String
    let km: Double                       // 走完這一步的距離
    let at: CLLocationCoordinate2D
    let main: Bool                       // 圖上機車道沒接好，暫時沿主線算
    let hook: Bool                       // 禁止直接左轉的路口，要兩段式左轉
    var out: Int? = nil                  // 圓環：在路線的第幾點離開
    var isTurn: Bool { ![0, 1, 2, 3, 4, 5, 6, 7, 8, 22, Self.via].contains(type) }
    static let via = 99                  // 中繼點
}

/// 中繼點：b＝在路線的第幾點，gap＝離最近的路幾公里
struct Via { let place: Place, b: Int, gap: Double }

struct RouteResult: Identifiable {
    let id = UUID()
    let km: Double, minutes: Int, seconds: Double, ms: Int
    let turns: [Turn]
    let line: [CLLocationCoordinate2D]
    let shapes: [String]
    let vias: [Via]
    let main: Bool, ferry: Bool
    let gapA: Double, gapB: Double       // 起點、終點離最近的路多遠（公里）
    var avoid: [CLLocationCoordinate2D] = []      // 算的時候避開的地方（封路）；騎車中重算也要帶著
    var turnCount: Int { turns.filter(\.isTurn).count }
}

final class Router: @unchecked Sendable {
    static let shared = Router()
    private var v: Valhalla?
    private let lock = NSLock()
    private static let base: [String: Any] = ["top_speed": 80, "use_ferry": 0.1, "use_tracks": 0, "use_trails": 0, "use_living_streets": 0.1, "use_tolls": 0]
    /// 選路「幾乎最短」（1.0.10 起）：這幾組設定各算一條，挑分數最低的，見 best()
    private static let sets: [[String: Any]] = {
        let l: [[String: Any]] = [["use_distance": 0.95], ["use_distance": 0.95, "alley_penalty": 120, "maneuver_penalty": 40], ["use_distance": 0.8], ["use_distance": 0.9, "maneuver_penalty": 120],
                                  ["use_distance": 0.98], ["use_distance": 1.0]]      // 最後兩組只有避開時用，見 best(near:)
        return l.map { x in Router.base.merging(x) { _, y in y } }
    }()

    /// 中繼點之間的每一段記著：走錯重算時，後面沒變的直接拿來用，中繼點再多也不會變慢
    private var memo: [String: (Resp.Trip, [CLLocationCoordinate2D])] = [:]

    func close() { lock.lock(); v?.close(); v = nil; memo = [:]; lock.unlock() }

    private func engine() throws -> Valhalla {
        lock.lock(); defer { lock.unlock() }
        if let v { return v }
        let x = try make("valhalla.json", wide: false)
        v = x
        return x
    }
    /// 長途中段要找多細，寫在 valhalla.json 的 hierarchy_limits。引擎原本的值只看大路：宜蘭到台東會繞武嶺和西部，639 公里；放寬以後 297。
    /// 不要用 disable_hierarchy_pruning 全部都找：避開迴轉那種第一次找不到路的，會找遍全台灣，瞬間多吃 300 MB（12/28 量到）；給 trace_attributes 還會當掉
    private func make(_ name: String, wide: Bool) throws -> Valhalla {
        guard let u = Bundle.main.url(forResource: "valhalla", withExtension: "json"),
              var j = try JSONSerialization.jsonObject(with: Data(contentsOf: u)) as? [String: Any],
              var m = j["mjolnir"] as? [String: Any] else { throw Err("App 裡的設定檔讀不到") }
        m["tile_extract"] = MapData.tar.path
        j["mjolnir"] = m
        if wide, var l = j["service_limits"] as? [String: Any], var h = l["hierarchy_limits"] as? [String: Any], var t = j["thor"] as? [String: Any] {
            let far: [String: Any] = ["0": 100_000_000.0, "1": 100_000, "2": 50_000], up: [String: Any] = ["1": 20_000, "2": 5_000]
            for k in ["unidirectional_astar", "bidirectional_astar"] {
                h[k] = ["max_allowed_up_transitions": up, "max_expand_within_distance": far]
                var a = t[k] as? [String: Any] ?? [:]
                a["hierarchy_limits"] = ["max_up_transitions": up, "expand_within_distance": far]
                t[k] = a
            }
            l["hierarchy_limits"] = h; j["service_limits"] = l; j["thor"] = t
        }
        let c = MapData.dir.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: j, options: [.withoutEscapingSlashes]).write(to: c, options: .atomic)
        return try Valhalla(configPath: c.path)
    }

    private func json(_ o: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.withoutEscapingSlashes]), as: UTF8.self)
    }

    private struct Resp: Decodable {
        struct Trip: Decodable { let legs: [Leg]; let summary: Sum }
        struct Leg: Decodable { let maneuvers: [Man]; let shape: String }
        struct Sum: Decodable { let length: Double; let time: Double; let has_toll: Bool?; let has_ferry: Bool? }
        struct Man: Decodable {
            let type: Int, length: Double, begin_shape_index: Int
            let street_names: [String]?, begin_street_names: [String]?, roundabout_exit_count: Int?, toll: Bool?
        }
        struct Alt: Decodable { let trip: Trip }
        let trip: Trip, alternates: [Alt]?
    }

    /// opt＝用第幾組設定；big＝另外開的、找得更細的引擎
    private func ask(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ avoid: [CLLocationCoordinate2D] = [], opt: Int, reach: Int = 40, big: Valhalla? = nil) throws -> Resp.Trip {
        try asks(a, b, h, avoid, opt: opt, reach: reach, big: big, more: 0).trip
    }
    /// more＝另外多要幾條備選
    private func asks(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ avoid: [CLLocationCoordinate2D], opt: Int, reach: Int = 40, big: Valhalla?, more: Int) throws -> Resp {
        var from: [String: Any] = ["lat": a.latitude, "lon": a.longitude, "radius": h == nil ? 40 : 20]
        if let h { from["heading"] = (Int(h.rounded()) + 720) % 360; from["heading_tolerance"] = 60 }   // 騎車中重算：順著車頭方向
        var rq: [String: Any] = [
            "locations": [from, ["lat": b.latitude, "lon": b.longitude, "radius": reach]],
            "costing": "motorcycle", "costing_options": ["motorcycle": Self.sets[opt]], "directions_type": "maneuvers", "units": "kilometers", "roundabout_exits": true]
        let d = Self.km(a, b), mid = CLLocationCoordinate2D(latitude: (a.latitude + b.latitude) / 2, longitude: (a.longitude + b.longitude) / 2)
        let no = avoid.filter { Self.km($0, mid) < d / 2 + 40 }.prefix(900)      // 離這一段很遠的不用給
        if more > 0 { rq["alternates"] = more }
        if !no.isEmpty { rq["exclude_locations"] = no.map { ["lat": $0.latitude, "lon": $0.longitude] } }
        let raw: String
        do { raw = try (big ?? engine()).route(rawRequest: try json(rq)) } catch let e as Err { throw e } catch {
            let s = String(describing: error)
            if s.contains("442") || s.contains("No path") { throw Err("找不到機車可以騎的路線") }
            if s.contains("171") || s.contains("No suitable edges") { throw Err("起點或終點附近沒有機車可以騎的路") }
            throw Err("算路線失敗：\(s.prefix(160))")
        }
        return try JSONDecoder().decode(Resp.self, from: Data(raw.utf8))
    }

    // ---- 以下照 map/plan.py，兩邊要一起改 ----
    static func km(_ p: CLLocationCoordinate2D, _ q: CLLocationCoordinate2D) -> Double { kmBetween(p.latitude, p.longitude, q.latitude, q.longitude) }
    static func bearing(_ p: CLLocationCoordinate2D, _ q: CLLocationCoordinate2D) -> Double {
        atan2((q.longitude - p.longitude) * cos(p.latitude * .pi / 180), q.latitude - p.latitude) * 180 / .pi
    }
    static func diff(_ a: Double, _ b: Double) -> Double {
        var d = (a - b + 540).truncatingRemainder(dividingBy: 360)
        if d < 0 { d += 360 }
        return d - 180
    }
    /// 從第 i 點往前或往後走約 18 公尺的點
    static func along(_ l: [CLLocationCoordinate2D], _ i: Int, _ step: Int) -> CLLocationCoordinate2D {
        var i = i, s = 0.0
        while i + step >= 0, i + step < l.count, s < 0.018 { s += km(l[i], l[i + step]); i += step }
        return l[i]
    }
    private static let side: [Int: Int] = [9: 1, 10: 1, 11: 1, 18: 1, 20: 1, 23: 1, 14: -1, 15: -1, 16: -1, 19: -1, 21: -1, 24: -1]
    private static let fork: Set<Int> = [18, 19, 20, 21, 23, 24]

    private struct Step { var type: Int, km: Double, b: Int, names: [String], main: Bool, exit: Int?, out: Int? = nil }
    private static func steps(_ m: [Resp.Man]) -> [Step] {
        var o: [Step] = [], ring: [String] = []
        for x in m {
            let a = x.begin_street_names ?? [], z = x.street_names ?? []
            if x.type == 27, let p = o.last, p.type == 26 {      // 出圓環併回進圓環（跟關掉出口提示時一樣），只多記住從哪裡出去
                o[o.count - 1] = Step(type: 26, km: p.km + x.length, b: p.b, names: ring + z, main: p.main || x.toll ?? false, exit: p.exit, out: x.begin_shape_index)
                continue
            }
            if x.type == 26 { ring = a }
            o.append(Step(type: x.type, km: x.length, b: x.begin_shape_index, names: a + z, main: x.toll ?? false, exit: x.roundabout_exit_count))
        }
        return o
    }
    /// 兩個彎同方向、隔不到 60 公尺，又回到同一條路＝其實是迴轉
    private static func back(_ p: Step, _ m: Step, _ z: Step, _ l: [CLLocationCoordinate2D]) -> Bool {
        guard let a = side[m.type], let b = side[z.type], a == b, m.km <= 0.06, !Set(p.names).isDisjoint(with: z.names) else { return false }
        return abs(diff(bearing(l[z.b], along(l, z.b, 1)), bearing(along(l, m.b, -1), l[m.b]))) > 150
    }
    /// 每個迴轉「橫越分隔島」那一小段的中點
    private static func uturns(_ ms: [Step], _ l: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
        func mid(_ j: Int) -> CLLocationCoordinate2D {
            j + 1 < l.count ? CLLocationCoordinate2D(latitude: (l[j].latitude + l[j + 1].latitude) / 2, longitude: (l[j].longitude + l[j + 1].longitude) / 2) : l[j]
        }
        var o: [CLLocationCoordinate2D] = []
        for (i, m) in ms.enumerated() {
            if i > 0, i < ms.count - 2, back(ms[i - 1], m, ms[i + 1], l) { o.append(mid(m.b)); continue }
            guard m.type == 12 || m.type == 13 else { continue }
            let h = bearing(along(l, m.b, -1), l[m.b])
            var j = m.b, s = 0.0, hit = false
            while j + 1 < l.count, s < 0.06 {
                let d = abs(diff(bearing(l[j], l[j + 1]), h))
                if d > 50, d < 130 { hit = true; break }
                s += km(l[j], l[j + 1]); j += 1
            }
            o.append(mid(hit ? j : m.b))
        }
        return o
    }

    /// 其中一條走法：分數、路線、迴轉點、用第幾組設定算的
    private struct Pick { var score: Double, trip: Resp.Trip, line: [CLLocationCoordinate2D], u: [CLLocationCoordinate2D], opt: Int
        /// 中繼點要不要往回走，彎只算 60 公尺：用 400 會變成四成都要迴轉
        var near: Double { score - (Router.each - 0.06) * Router.bends(trip) }
    }
    /// 少一個彎，值得多騎幾公里。12/30 車主說「彎少跟距離少取個平衡，跟 Google 差不多就好」：拿 13 條公共地點的路線跟 Google 機車模式比，0.4 最接近
    private static let each = 0.4
    /// 先算哪幾組。出發前第 1、3 組各多要兩條備選，騎車中不要
    private static let order = [1, 0, 3, 2]
    private static func bends(_ t: Resp.Trip) -> Double { Double(t.legs.first?.maneuvers.filter { (9...16).contains($0.type) }.count ?? 0) }
    /// 巷子、車道、停車場共幾公里；旁邊有機慢車道的主線（圖上借用收費標記）共幾公里、每段的中點。讀不到（約千分之三）當成沒有
    private func look(_ t: Resp.Trip, _ l: [CLLocationCoordinate2D]) -> (alley: Double, main: Double, mid: [CLLocationCoordinate2D]) {
        guard let g = t.legs.first, let (es, k) = trace(g.shape, l, ["edge.length", "edge.use", "edge.toll", "edge.begin_shape_index", "edge.end_shape_index"]) else { return (0, 0, []) }
        var o = (alley: 0.0, main: 0.0, mid: [CLLocationCoordinate2D]())
        for e in es {
            let d = (e["length"] as? NSNumber)?.doubleValue ?? 0
            if ["alley", "driveway", "parking_aisle"].contains(e["use"] as? String ?? "") { o.alley += d }
            guard (e["toll"] as? NSNumber)?.boolValue == true else { continue }
            o.main += d
            guard var i = (e["begin_shape_index"] as? NSNumber)?.intValue, let j = (e["end_shape_index"] as? NSNumber)?.intValue, i + k >= 0, i < j, j + k < l.count else { continue }
            var r = d / 2, w = Self.km(l[i + k], l[i + k + 1])
            while r > w, i + 1 < j { r -= w; i += 1; w = Self.km(l[i + k], l[i + k + 1]) }
            let p = l[i + k], q = l[i + k + 1], f = w > 0 ? min(1, r / w) : 0
            o.mid.append(.init(latitude: p.latitude + (q.latitude - p.latitude) * f, longitude: p.longitude + (q.longitude - p.longitude) * f))
        }
        return o
    }
    /// 分數，越低越好：公里數，加上一個彎算 400 公尺、巷子算一倍半、旁邊有機慢車道的主線算兩倍半、迴轉算 150 公尺
    private func rate(_ t: Resp.Trip, _ l: [CLLocationCoordinate2D], _ u: Int) -> Double {
        let x = look(t, l)
        return t.summary.length + Self.each * Self.bends(t) + 0.5 * x.alley + 1.5 * x.main + 0.15 * Double(u)
    }

    /// 有迴轉時避開迴轉點重算，多走不到 0.4 公里、60 秒就用新的；已經超過就不用再試
    private func dodge(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ shut: [CLLocationCoordinate2D], _ w: Pick, _ big: Valhalla?) -> Pick {
        guard let end = w.line.last else { return w }
        let s0 = w.trip.summary, far = Self.km(b, end)
        var top = w, time = 0.0, u = w.u, avoid: [CLLocationCoordinate2D] = []
        for _ in 0..<4 {
            avoid += u
            guard let x = try? ask(a, b, h, shut + avoid, opt: w.opt, big: big), let g = x.legs.first, x.summary.length <= s0.length + 0.4, x.summary.time <= s0.time + 60 else { break }
            let m = Self.decode(g.shape)
            guard let e = m.last else { break }
            u = Self.uturns(Self.steps(g.maneuvers), m)
            if Self.km(b, e) <= far + 0.03, (u.count, x.summary.time) < (top.u.count, time) { top = Pick(score: 0, trip: x, line: m, u: u, opt: w.opt); time = x.summary.time }
            if u.isEmpty { break }
        }
        top.score = rate(top.trip, top.line, top.u.count)
        return top
    }

    /// 要算前幾組。出發前規劃算四組；長途、有中繼點只算兩組（平均差不到 0.1 公里）；騎車中要快：兩組，直線 12 公里以上一組
    private static func count(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ via: Bool) -> Int {
        let d = km(a, b)
        return h != nil ? (d < 12 ? 2 : 1) : via || d >= 40 ? 2 : 4
    }
    /// 算前 n 組，挑分數最低的。1.0.9 以前只算一條，而且是用秒數選：小路的每個路口都被引擎罰分，會選又遠又慢的大路（12/28 查到）
    private func best(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ shut: [CLLocationCoordinate2D], _ n: Int, near: Bool = false) throws -> Pick {
        // 避開封閉的長途：另外開一個找得更細的，才不會漏掉旁邊的便道；用完就丟，把多用的記憶體還回去
        let big = try !shut.isEmpty && Self.km(a, b) > (near ? 12 : 40) ? make("wide.json", wide: true) : nil
        // 車主按「避開」：一定挑公里數最短的（12/30 他說「一定找最短距離」），彎多一點沒關係；差 30 公尺以內才看分數
        if near {
            let l = [5, 0, 4].compactMap { i -> Pick? in
                guard let t = try? ask(a, b, nil, shut, opt: i, big: big), let g = t.legs.first else { return nil }
                let l = Self.decode(g.shape)
                return l.isEmpty ? nil : Pick(score: rate(t, l, 0), trip: t, line: l, u: [], opt: i)
            }
            guard let m = l.map(\.trip.summary.length).min(), let w = l.filter({ $0.trip.summary.length <= m + 0.03 }).min(by: { $0.score < $1.score }) else { throw Err("算路線失敗：沒有別的路") }
            return w
        }
        var pool: [Pick] = [], seen: Set<String> = [], fail: Error = Err("算路線失敗：沒有結果")
        for (k, i) in Self.order.prefix(n).enumerated() {
            if k == 2, pool.isEmpty { break }      // 兩組都到不了，後面的也一樣
            do {
                let r = try asks(a, b, h, shut, opt: i, big: big, more: h == nil && (i == 1 || i == 3) ? 2 : 0)
                for t in [r.trip] + (r.alternates ?? []).map(\.trip) {
                    guard let g = t.legs.first, seen.insert(g.shape).inserted else { continue }
                    let l = Self.decode(g.shape), u = Self.uturns(Self.steps(g.maneuvers), l)
                    if !l.isEmpty { pool.append(Pick(score: rate(t, l, 0), trip: t, line: l, u: u, opt: i)) }
                }
            } catch { fail = error }
        }
        // 從最有希望的開始避開迴轉；後面的不可能更好就不用算
        var top: Pick?
        for (_, w) in pool.enumerated().sorted(by: { ($0.element.score, $0.offset) < ($1.element.score, $1.offset) }) {
            if let top, top.score <= w.score { break }
            let x = w.u.isEmpty ? w : dodge(a, b, h, shut, w, big)
            if x.score < (top?.score ?? .infinity) { top = x }
        }
        guard var out = top else { throw fail }
        // 出發前：還有走到旁邊有機慢車道的主線，就避開那幾段再找，一樣比分數（騎車中要快，不找）
        let x = h == nil ? look(out.trip, out.line) : (alley: 0, main: 0, mid: [])
        if x.main > 0.05 {
            for i in [1, 3] {
                var no = x.mid
                for _ in 0..<3 {
                    guard let t = try? ask(a, b, nil, shut + no.prefix(max(0, 50 - shut.count)), opt: i, big: big), let g = t.legs.first else { break }
                    let l = Self.decode(g.shape)
                    guard !l.isEmpty else { break }
                    let u = Self.uturns(Self.steps(g.maneuvers), l), c = rate(t, l, u.count)
                    if c < out.score { out = Pick(score: c, trip: t, line: l, u: u, opt: i) }
                    let more = look(t, l).mid
                    if more.isEmpty || no.count >= 50 { break }
                    no += more
                }
            }
        }
        return out
    }

    private static func kind(_ d: Double) -> Int {
        let a = abs(d), r = d > 0
        return a < 25 ? 8 : a < 55 ? (r ? 9 : 16) : a <= 130 ? (r ? 10 : 15) : (r ? 11 : 14)
    }
    /// 快慢車道互換（30 公尺內左轉又右轉回同一條路）併成直走；15 公尺內連兩個彎併成一個
    private static func tidy(_ m: [Resp.Man], _ l: [CLLocationCoordinate2D]) -> [Step] {
        var ms = steps(m)
        guard var last = ms.first else { return [] }
        var out: [Step] = [], i = 1
        while i < ms.count {
            let x = ms[i]
            if i + 1 < ms.count - 1, back(last, x, ms[i + 1], l) {
                let z = ms[i + 1]
                ms[i + 1] = Step(type: side[x.type] == 1 ? 12 : 13, km: x.km + z.km, b: x.b, names: z.names, main: x.main || z.main, exit: z.exit)
                i += 1
                continue
            }
            if i + 1 < ms.count - 1, x.km <= 0.0305, let sx = side[x.type], let sz = side[ms[i + 1].type] {
                let z = ms[i + 1], same = !Set(last.names).isDisjoint(with: z.names), f = fork.contains(x.type) || fork.contains(z.type)
                let d = diff(bearing(l[z.b], along(l, z.b, 1)), bearing(along(l, x.b, -1), l[x.b]))
                if same, !f, sx != sz, abs(d) < 40 {
                    last.km += x.km + z.km; last.main = last.main || x.main || z.main
                    i += 2
                    continue
                }
                let k = kind(d)
                if x.km <= 0.0155, abs(d) <= 165, !(k == 8 && f) {
                    ms[i + 1] = Step(type: k, km: x.km + z.km, b: x.b, names: z.names, main: x.main || z.main, exit: z.exit)
                    i += 1
                    continue
                }
            }
            out.append(last); last = x
            i += 1
        }
        out.append(last)
        return out
    }
    // ---- 以上照 map/plan.py ----

    /// heading＝騎車中重算時的車頭方向；via＝依序經過的中繼點；avoid＝不能走的地方
    func route(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, heading: Double? = nil, via: [Place] = [], avoid: [CLLocationCoordinate2D] = []) throws -> RouteResult {
        let t0 = Date(), hooks = OfflineSearch.shared?.hooks ?? [], near = heading == nil && !avoid.isEmpty
        var line: [CLLocationCoordinate2D] = [], turns: [Turn] = [], shapes: [String] = [], vias: [Via] = []
        var km = 0.0, sec = 0.0, main = false, ferry = false, from = a, head = heading
        for (n, to) in (via.map(\.at) + [b]).enumerated() {
            var part: (Resp.Trip, [CLLocationCoordinate2D])
            do {
                if n > 0 { part = try leg(from, to, head, avoid, near) } else { let w = try best(from, to, head, avoid, Self.count(from, to, head, !via.isEmpty), near: near); part = (w.trip, w.line) }
            } catch {
                if via.isEmpty { throw error }
                throw Err("往「\(n < via.count ? via[n].name : "目的地")」：\(error.localizedDescription)")
            }
            let (t, l) = part
            guard let g = t.legs.first, let last = l.last else { throw Err("算路線失敗：沒有結果") }
            let off = max(0, line.count - 1)
            line += line.isEmpty ? l : Array(l.dropFirst())
            var ms = Self.tidy(g.maneuvers, l)
            if n > 0, let s = ms.first {      // 上一段的終點到這一段的第一個彎
                ms.removeFirst()
                let by = head.map { l.count > 1 ? Self.diff(Self.bearing(l[0], Self.along(l, 0, 1)), $0) : 0 } ?? 0
                if via[n - 1].stop {   // 中繼點到下一個彎的距離，寫在中繼點那一行
                    if let v = turns.popLast() { turns.append(Turn(id: v.id, type: v.type, b: v.b, text: abs(by) > 120 ? "中繼點，之後往回走" : v.text, road: v.road, symbol: v.symbol, km: s.km, at: v.at, main: s.main, hook: false)) }
                } else if abs(by) > 40 {   // 只經過的點剛好在路口：照一般的彎提示
                    let k = abs(by) > 150 ? 13 : Self.kind(by), (w, icon) = Self.words(k, nil)
                    turns.append(Turn(id: turns.count, type: k, b: off, text: w, road: Self.road(s.names), symbol: icon, km: s.km, at: l[0], main: s.main, hook: false))
                } else if let v = turns.popLast() {
                    turns.append(Turn(id: v.id, type: v.type, b: v.b, text: v.text, road: v.road, symbol: v.symbol, km: v.km + s.km, at: v.at, main: v.main || s.main, hook: v.hook))
                }
            }
            for m in ms {
                let p = l.indices.contains(m.b) ? l[m.b] : to
                if n < via.count, (4...6).contains(m.type) {
                    if !via[n].stop { continue }      // 只經過的點不用提示
                    turns.append(Turn(id: turns.count, type: Turn.via, b: off + m.b, text: "中繼點", road: via[n].name, symbol: "mappin", km: 0, at: p, main: false, hook: false))
                    continue
                }
                var hook = false
                if [14, 15, 16].contains(m.type), l.indices.contains(m.b) {
                    let h = Self.bearing(Self.along(l, m.b, -1), p)
                    hook = hooks.contains { kmBetween(p.latitude, p.longitude, $0.lat, $0.lon) < 0.045 && ($0.dir < 0 || abs(Self.diff(h, $0.dir)) < 40) }
                }
                let (w, icon) = Self.words(m.type, m.exit)
                turns.append(Turn(id: turns.count, type: m.type, b: off + m.b, text: w, road: Self.road(m.names), symbol: icon, km: m.km, at: p, main: m.main, hook: hook, out: m.out.map { off + $0 }))
            }
            if n < via.count { vias.append(Via(place: via[n], b: line.count - 1, gap: Self.km(to, last))) }
            km += t.summary.length; sec += t.summary.time; shapes.append(g.shape)
            main = main || t.summary.has_toll ?? false; ferry = ferry || t.summary.has_ferry ?? false
            from = last
            let p = Self.along(l, l.count - 1, -1)
            if Self.km(p, last) > 0.005 { head = Self.bearing(p, last) }
        }
        return RouteResult(km: km, minutes: max(1, Int((sec / 60).rounded())), seconds: sec, ms: Int(Date().timeIntervalSince(t0) * 1000),
                           turns: turns, line: line, shapes: shapes, vias: vias, main: main, ferry: ferry,
                           gapA: line.first.map { Self.km(a, $0) } ?? 0, gapB: line.last.map { Self.km(b, $0) } ?? 0, avoid: avoid)
    }

    /// 中繼點之後的一段：照原方向往前走；要多騎 0.4 公里以上的話，就直接從中繼點往回走
    private func leg(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ shut: [CLLocationCoordinate2D], _ near: Bool = false) throws -> (Resp.Trip, [CLLocationCoordinate2D]) {
        let way = h.map { Int(($0 + 720).truncatingRemainder(dividingBy: 360) / 10) } ?? -1
        let k = String(format: "%.5f,%.5f,%.5f,%.5f,%d", a.latitude, a.longitude, b.latitude, b.longitude, near ? -2 : way) + shut.map { String(format: "|%.5f,%.5f", $0.latitude, $0.longitude) }.joined()
        lock.lock(); let old = memo[k]; lock.unlock()
        if let old { return old }
        var w = try best(a, b, h, shut, 2, near: near)
        if !near, h != nil, let x = try? best(a, b, nil, shut, 2), w.near > x.near + 0.4 { w = x }
        let p = (w.trip, w.line)
        lock.lock(); if memo.count > 400 { memo = [:] }; memo[k] = p; lock.unlock()
        return p
    }

    /// 往 h 方向走 m 公尺
    static func move(_ p: CLLocationCoordinate2D, _ h: Double, _ m: Double) -> CLLocationCoordinate2D {
        let r = h * .pi / 180
        return .init(latitude: p.latitude + m * cos(r) / 110570, longitude: p.longitude + m * sin(r) / (111320 * cos(p.latitude * .pi / 180)))
    }

    /// 騎車中重算。沒照走的次數越多，越順著車主走：
    /// 來不及轉的彎不叫他轉，直走過去再說（最多多 40 秒）；第二次起離目的地 1.5 公里內就不管哪一側，周圍 110 公尺內挑最近的
    func again(_ x: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D, heading h: Double?, speed v: Double, strays: Int, via: [Place], avoid: [CLLocationCoordinate2D] = []) throws -> RouteResult {
        let t0 = Date(), b = to
        var r = try route(x, b, heading: h, via: via, avoid: avoid)
        guard h != nil, v > 4 else { return r }
        let need = max(v * 4 + 10, strays > 2 ? 250 : strays > 1 ? 120 : strays > 0 ? 100 : 0) / 1000, most = r.seconds + 40
        var pre: [CLLocationCoordinate2D] = [], gone = 0.0, spent = 0.0
        for _ in 0..<4 {
            guard let t = r.turns.first(where: \.isTurn), t.b > 0, t.b < r.line.count, (r.vias.first?.b ?? Int.max) > t.b else { break }
            var d = 0.0
            for i in 1...t.b { d += Self.km(r.line[i - 1], r.line[i]) }
            guard gone + d < need else { break }
            let hin = Self.bearing(Self.along(r.line, t.b, -1), r.line[t.b]), q = Self.move(r.line[t.b], hin, 25)      // 直走過這個路口
            guard let n = try? route(q, b, heading: hin, via: via, avoid: avoid), n.line.count > 1, Self.km(q, n.line[0]) < 0.015,
                  abs(Self.diff(Self.bearing(n.line[0], Self.along(n.line, 0, 1)), hin)) < 50 else { break }
            let used = r.seconds * d / max(0.001, r.km) + 3
            guard spent + used + n.seconds < most else { break }
            pre += r.line[0...t.b]; gone += d + 0.025; spent += used; r = n
        }
        guard !pre.isEmpty else { return r }
        let k = pre.count
        return RouteResult(km: r.km + gone, minutes: max(1, Int(((r.seconds + spent) / 60).rounded())), seconds: r.seconds + spent, ms: Int(Date().timeIntervalSince(t0) * 1000),
                           turns: r.turns.enumerated().map { i, t in Turn(id: t.id, type: t.type, b: i == 0 ? 0 : t.b + k, text: t.text, road: t.road, symbol: t.symbol, km: i == 0 ? t.km + gone : t.km, at: i == 0 ? pre[0] : t.at, main: t.main, hook: t.hook) },
                           line: pre + r.line, shapes: r.shapes, vias: r.vias.map { Via(place: $0.place, b: $0.b + k, gap: $0.gap) }, main: r.main, ferry: r.ferry, gapA: Self.km(x, pre[0]), gapB: r.gapB, avoid: avoid)
    }

    /// 目的地的另一側是不是比較近；沒有比較好回 nil。要試算 17 次，所以先換上 again 算好的，再在背景慢慢試
    func closer(_ x: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D, heading h: Double?, speed v: Double, strays: Int, avoid: [CLLocationCoordinate2D] = []) -> RouteResult? {
        let b = side(x, to, h, avoid)
        return Self.km(b, to) < 0.005 ? nil : try? again(x, b, heading: h, speed: v, strays: strays, via: [], avoid: avoid)
    }

    /// 騎幾公里、最後離目的地幾公里，合起來算多遠：走路 1 公尺當成騎 5.3 公尺
    static func reach(_ ride: Double, _ walk: Double) -> Double { ride + 5.3 * walk }
    /// 目的地周圍 60、110 公尺各取 8 個點試算，挑「騎的＋走的」最少的；差不到 100 公尺就不換
    private func side(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D, _ h: Double?, _ shut: [CLLocationCoordinate2D]) -> CLLocationCoordinate2D {
        func cost(_ q: CLLocationCoordinate2D, _ reach: Int) -> (Double, CLLocationCoordinate2D)? {
            guard let t = try? ask(a, q, h, shut, opt: 1, reach: reach), let g = t.legs.first else { return nil }
            let l = Self.decode(g.shape)
            guard let e = l.last else { return nil }
            let gap = Self.km(b, e)
            return reach == 40 || gap < 0.13 ? (Self.reach(t.summary.length + 0.06 * Self.bends(t) + 0.15 * Double(Self.uturns(Self.steps(g.maneuvers), l).count), gap), e) : nil
        }
        guard let now = cost(b, 40) else { return b }
        var top = (now.0 - 0.1, b)
        for m in [60.0, 110] { for i in 0..<8 { if let c = cost(Self.move(b, Double(i) * 45, m), 5), c.0 < top.0 { top = c } } }
        return top.1
    }

    /// 路線每一小段在圖上的資料，和開頭略過幾點。從中繼點往回走的那段，第一點會重複，不拿掉的話整段讀不到（200 段有 13 段）
    private func trace(_ shape: String, _ l: [CLLocationCoordinate2D], _ want: [String]) -> ([[String: Any]], Int)? {
        var k = 0
        while k < l.count - 2, Self.km(l[k], l[k + 1]) < 0.0005 { k += 1 }
        var rq: [String: Any] = ["shape_match": "edge_walk", "costing": "motorcycle", "costing_options": ["motorcycle": Self.base], "filters": ["attributes": want, "action": "include"] as [String: Any]]
        if k == 0 { rq["encoded_polyline"] = shape } else { rq["shape"] = l[k...].map { ["lat": $0.latitude, "lon": $0.longitude] } }
        guard let t = try? json(rq), let s = try? engine().traceAttributes(rawRequest: t),
              let j = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any], let es = j["edges"] as? [[String: Any]] else { return nil }
        return (es, k)
    }

    /// 路線走到「旁邊有機慢車道的主線」共幾公里，測試用
    func mains(_ r: RouteResult) -> Double {
        r.shapes.reduce(0.0) { s, x in (trace(x, Self.decode(x), ["edge.length", "edge.toll"])?.0 ?? []).reduce(s) { $0 + (($1["toll"] as? NSNumber)?.boolValue == true ? ($1["length"] as? NSNumber)?.doubleValue ?? 0 : 0) } }
    }

    /// 路線經過的道路編號，回報問題時用
    func ways(_ r: RouteResult) -> String {
        var o: [Int] = []
        for shape in r.shapes {
            guard let (es, _) = trace(shape, Self.decode(shape), ["edge.way_id"]) else { return "讀不到" }
            for e in es { if let w = (e["way_id"] as? NSNumber)?.intValue, o.last != w { o.append(w) } }
        }
        return o.prefix(400).map(String.init).joined(separator: ",")
    }

    /// 路線每一小段的路名（省道是「3」「14甲」這種號碼），a、b＝在路線的第幾點
    func names(_ r: RouteResult) -> [(a: Int, b: Int, names: [String])] {
        let ls = r.shapes.map { Self.decode($0) }
        // 沒照轉時先直走的那段接在最前面，不在 shapes 裡，要往後推
        var o: [(a: Int, b: Int, names: [String])] = [], off = max(0, r.line.count - 1 - ls.reduce(0) { $0 + max(0, $1.count - 1) })
        for (shape, l) in zip(r.shapes, ls) {
            if let (es, k) = trace(shape, l, ["edge.names", "edge.begin_shape_index", "edge.end_shape_index"]) {
                for e in es {
                    guard let a = (e["begin_shape_index"] as? NSNumber)?.intValue, let b = (e["end_shape_index"] as? NSNumber)?.intValue else { continue }
                    o.append((a + k + off, b + k + off, e["names"] as? [String] ?? []))
                }
            }
            off += max(0, l.count - 1)
        }
        return o
    }
    /// 路線上的封閉和管制
    /// 照現在出發算幾點會經過：前面留 30 分、後面多留四成再加 30 分，這段時間都沒在封才算過得去
    /// pos＝已經騎到第幾公尺（騎車中用）
    func hits(_ r: RouteResult, _ all: [Shut], from pos: Double = 0) -> [Hit] {
        guard !all.isEmpty else { return [] }
        let now = Roads.now(), pace = r.seconds / max(1, r.km * 1000)
        return Roads.hits(r.line, names(r), all).compactMap { h in
            var h = h
            let a = max(0, h.s - pos), z = max(a, h.end - pos)
            h.eta = now + a * pace * 1.2
            let idle = !h.shut.busy(max(now, now + a * pace - 1800), now + z * pace * 1.4 + 1800)
            if h.shut.level == 0, idle { return nil }      // 經過時沒在施工
            h.clear = h.shut.level == 2 && idle
            return h
        }
    }

    static func road(_ n: [String]) -> String {
        let han: (String) -> Bool = { $0.unicodeScalars.contains { (0x4e00...0x9fff).contains($0.value) } }
        return n.first(where: { han($0) && !($0.hasPrefix("台") && $0.hasSuffix("線")) }) ?? n.first(where: han) ?? n.first ?? ""
    }

    static func words(_ t: Int, _ exit: Int?) -> (String, String) {
        switch t {
        case 1, 2, 3: return ("出發", "location.fill")
        case 4: return ("到達", "flag.checkered")
        case 5: return ("到達（在右邊）", "flag.checkered")
        case 6: return ("到達（在左邊）", "flag.checkered")
        case 7, 8, 22: return ("直走", "arrow.up")
        case 9: return ("微右轉", "arrow.up.right")
        case 10: return ("右轉", "arrow.turn.up.right")
        case 11: return ("急右轉", "arrow.turn.right.down")
        case 12: return ("迴轉", "arrow.uturn.right")
        case 13: return ("迴轉", "arrow.uturn.left")
        case 14: return ("急左轉", "arrow.turn.left.down")
        case 15: return ("左轉", "arrow.turn.up.left")
        case 16: return ("微左轉", "arrow.up.left")
        case 17: return ("直走進匝道", "arrow.up")
        case 18: return ("靠右進匝道", "arrow.up.right")
        case 19: return ("靠左進匝道", "arrow.up.left")
        case 20: return ("從右邊離開", "arrow.up.right")
        case 21: return ("從左邊離開", "arrow.up.left")
        case 23: return ("靠右", "arrow.up.right")
        case 24: return ("靠左", "arrow.up.left")
        case 25, 37, 38: return ("匯入", "arrow.merge")
        case 26: return ("進圓環" + (exit.map { "，第 \($0) 個出口出去" } ?? ""), "arrow.counterclockwise")
        case 27: return ("離開圓環", "arrow.up.right")
        case 28: return ("上渡輪", "ferry")
        case 29: return ("下渡輪", "ferry")
        default: return ("繼續", "arrow.up")
        }
    }

    static func decode(_ s: String) -> [CLLocationCoordinate2D] {
        var r: [CLLocationCoordinate2D] = [], la = 0, lo = 0, i = 0
        let b = Array(s.utf8)
        func next() -> Int {
            var x = 0, k = 0
            while i < b.count {
                let c = Int(b[i]) - 63
                i += 1
                x |= (c & 31) << k; k += 5
                if c < 32 { break }
            }
            return x & 1 == 1 ? ~(x >> 1) : x >> 1
        }
        while i < b.count {
            la += next(); lo += next()
            r.append(.init(latitude: Double(la) / 1e6, longitude: Double(lo) / 1e6))
        }
        return r
    }
}
