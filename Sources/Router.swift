// 離線算路線：Valhalla（valhalla-mobile），參數照 map/check.py
import Foundation
import CoreLocation
import Valhalla

struct Turn: Identifiable {
    let id: Int, type: Int
    let text: String, road: String, symbol: String
    let km: Double                       // 走完這一步的距離
    let at: CLLocationCoordinate2D
    let main: Bool                       // 圖上機車道沒接好，暫時沿主線算
    var isTurn: Bool { ![0, 1, 2, 3, 4, 5, 6, 7, 8, 22].contains(type) }
}

struct RouteResult: Identifiable {
    let id = UUID()
    let km: Double, minutes: Int, ms: Int
    let turns: [Turn]
    let line: [CLLocationCoordinate2D]
    let shape: String
    let main: Bool, ferry: Bool
    let gapA: Double, gapB: Double       // 起點、終點離最近的路多遠（公里）
    var turnCount: Int { turns.filter(\.isTurn).count }
}

final class Router: @unchecked Sendable {
    static let shared = Router()
    private var v: Valhalla?
    private let lock = NSLock()
    private static let options: [String: Any] = ["motorcycle": ["top_speed": 80, "use_ferry": 0.1, "use_tracks": 0, "use_trails": 0, "use_living_streets": 0.1, "use_tolls": 0]]

    func close() { lock.lock(); v?.close(); v = nil; lock.unlock() }

    private func engine() throws -> Valhalla {
        lock.lock(); defer { lock.unlock() }
        if let v { return v }
        guard let u = Bundle.main.url(forResource: "valhalla", withExtension: "json"),
              var j = try JSONSerialization.jsonObject(with: Data(contentsOf: u)) as? [String: Any],
              var m = j["mjolnir"] as? [String: Any] else { throw Err("App 裡的設定檔讀不到") }
        m["tile_extract"] = MapData.tar.path
        j["mjolnir"] = m
        let c = MapData.dir.appendingPathComponent("valhalla.json")
        try JSONSerialization.data(withJSONObject: j, options: [.withoutEscapingSlashes]).write(to: c)
        let x = try Valhalla(configPath: c.path)
        v = x
        return x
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
        let trip: Trip
    }

    func route(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) throws -> RouteResult {
        let t0 = Date()
        let rq: [String: Any] = [
            "locations": [["lat": a.latitude, "lon": a.longitude, "radius": 40], ["lat": b.latitude, "lon": b.longitude, "radius": 40]],
            "costing": "motorcycle", "costing_options": Self.options, "directions_type": "maneuvers", "units": "kilometers"]
        let raw: String
        do { raw = try engine().route(rawRequest: try json(rq)) } catch let e as Err { throw e } catch {
            let s = String(describing: error)
            if s.contains("442") || s.contains("No path") { throw Err("找不到機車可以騎的路線") }
            if s.contains("171") || s.contains("No suitable edges") { throw Err("起點或終點附近沒有機車可以騎的路") }
            throw Err("算路線失敗：\(s.prefix(160))")
        }
        let r = try JSONDecoder().decode(Resp.self, from: Data(raw.utf8))
        guard let leg = r.trip.legs.first else { throw Err("算路線失敗：沒有結果") }
        let line = Self.decode(leg.shape)
        let turns = leg.maneuvers.enumerated().map { i, m -> Turn in
            let road = Self.road((m.begin_street_names ?? []) + (m.street_names ?? []))
            let (t, s) = Self.words(m.type, m.roundabout_exit_count)
            return Turn(id: i, type: m.type, text: t, road: road, symbol: s, km: m.length, at: line.indices.contains(m.begin_shape_index) ? line[m.begin_shape_index] : b, main: m.toll ?? false)
        }
        return RouteResult(km: r.trip.summary.length, minutes: max(1, Int((r.trip.summary.time / 60).rounded())), ms: Int(Date().timeIntervalSince(t0) * 1000),
                           turns: turns, line: line, shape: leg.shape, main: r.trip.summary.has_toll ?? false, ferry: r.trip.summary.has_ferry ?? false,
                           gapA: line.first.map { kmBetween(a.latitude, a.longitude, $0.latitude, $0.longitude) } ?? 0,
                           gapB: line.last.map { kmBetween(b.latitude, b.longitude, $0.latitude, $0.longitude) } ?? 0)
    }

    /// 路線經過的道路編號，回報問題時用
    func ways(_ r: RouteResult) -> String {
        let rq: [String: Any] = ["encoded_polyline": r.shape, "shape_match": "edge_walk", "costing": "motorcycle", "costing_options": Self.options,
                                 "filters": ["attributes": ["edge.way_id"], "action": "include"]]
        guard let s = try? engine().traceAttributes(rawRequest: try json(rq)),
              let j = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any], let es = j["edges"] as? [[String: Any]] else { return "讀不到" }
        var o: [Int] = []
        for e in es { if let w = (e["way_id"] as? NSNumber)?.intValue, o.last != w { o.append(w) } }
        return o.prefix(400).map(String.init).joined(separator: ",")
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
