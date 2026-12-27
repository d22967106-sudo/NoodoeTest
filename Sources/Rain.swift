// 前面有沒有雨：RainViewer 的雷達圖（個人用途免費、不用金鑰，要標出處）。每 10 分鐘一張，只有現在的、沒有預測。
// 用時間提醒：照車主的平均速度（含停等）約 10 分鐘前說。兩張圖都有雨才算，太舊的不用
import UIKit
import CoreLocation

@MainActor final class Rain: ObservableObject {
    static let shared = Rain()
    /// 一張雷達圖：台灣附近 2×2 格，每點約 560 公尺；true＝明顯的雨（18 dBZ 以上，毛毛雨不算）
    struct Frame: Sendable { let at: Double; let wet: [Bool] }
    nonisolated static let side = 1024
    private nonisolated static let x0 = 106, y0 = 54, zoom = 7
    @Published private(set) var frames: [Frame] = []       // 新的在前，最多兩張
    private(set) var fail = "", tried = Date.distantPast
    var log: ((String) -> Void)?
    private var job: Task<Void, Never>?, said = ""
    static var on: Bool { !UserDefaults.standard.bool(forKey: "rainOff") }
    /// 最新一張不超過 20 分鐘才用
    var fresh: Bool { frames.first.map { Date().timeIntervalSince1970 - $0.at < 1200 } ?? false }
    #if targetEnvironment(simulator)
    static var stub: (@Sendable () async -> [Frame]?)?      // 測試：不上網，改用畫出來的雨
    func forget() { frames = []; fail = ""; tried = .distantPast; said = "" }
    #endif

    /// 找新的圖。gap＝離上次至少幾秒；最多等 most 秒，沒等到也會在背景抓完
    func load(most: Double, gap: Double) async {
        guard Self.on else { return }
        if job == nil {
            guard -tried.timeIntervalSinceNow > gap else { return }
            tried = Date()
            job = Task { await fetch(); job = nil }
        }
        let t = Date()
        while job != nil, -t.timeIntervalSinceNow < most { try? await Task.sleep(nanoseconds: 100_000_000) }
    }
    private func fetch() async {
        let have = frames, t = Date()
        #if targetEnvironment(simulator)
        if let f = Self.stub {
            if let l = await f() { take(.success(l), t) } else { take(.failure(Err("測試：沒有資料")), t) }
            return
        }
        #endif
        take(await Task.detached(priority: .utility) { await Self.get(have) }.value, t)
    }
    private func take(_ r: Result<[Frame], Err>, _ t: Date) {
        switch r {
        case .success(let l):
            frames = l; fail = ""
            if let a = l.first, said != "ok" { said = "ok"; log?(String(format: "🌧 雷達圖 %d 張、%.1f 秒，最新的是 %.0f 分鐘前", l.count, -t.timeIntervalSinceNow, (Date().timeIntervalSince1970 - a.at) / 60)) }
        case .failure(let e):
            fail = e.s
            if said != e.s { said = e.s; log?("⚠️ 沒抓到雷達圖：\(e.s)") }
        }
    }
    private nonisolated static func get(_ have: [Frame]) async -> Result<[Frame], Err> {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8; c.timeoutIntervalForResource = 20
        let s = URLSession(configuration: c)
        defer { s.finishTasksAndInvalidate() }
        do {
            let (d, r) = try await s.data(from: URL(string: "https://api.rainviewer.com/public/weather-maps.json")!)
            guard (r as? HTTPURLResponse)?.statusCode == 200, let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let host = j["host"] as? String,
                  let past = (j["radar"] as? [String: Any])?["past"] as? [[String: Any]], !past.isEmpty else { return .failure(Err("雷達圖清單看不懂")) }
            var out: [Frame] = []
            for x in past.suffix(2).reversed() {
                guard let t = (x["time"] as? NSNumber)?.doubleValue, let p = x["path"] as? String else { continue }
                if let old = have.first(where: { $0.at == t }) { out.append(old); continue }
                var wet = [Bool](repeating: false, count: side * side)
                for i in 0..<4 {
                    guard let u = URL(string: "\(host)\(p)/512/\(zoom)/\(x0 + i % 2)/\(y0 + i / 2)/2/0_0.png") else { continue }
                    let (d, r) = try await s.data(from: u)
                    guard (r as? HTTPURLResponse)?.statusCode == 200, let q = tile(d) else { return .failure(Err("雷達圖打不開")) }
                    for y in 0..<512 { for x in 0..<512 where q[y * 512 + x] { wet[(i / 2 * 512 + y) * side + i % 2 * 512 + x] = true } }
                }
                out.append(Frame(at: t, wet: wet))
            }
            return out.isEmpty ? .failure(Err("沒有雷達圖")) : .success(out)
        } catch { return .failure(Err(error.localizedDescription)) }
    }
    /// 一格圖（512×512）哪裡有雨。配色 2：18–34 dBZ 是深淺藍、35 以上黃橘紅，55 以上粉紅和白；淡的和半透明的是毛毛雨
    nonisolated static func tile(_ d: Data) -> [Bool]? {
        guard let i = UIImage(data: d)?.cgImage, i.width == 512, i.height == 512 else { return nil }
        var b = [UInt8](repeating: 0, count: 512 * 512 * 4)
        let ok = b.withUnsafeMutableBytes { q -> Bool in
            guard let c = CGContext(data: q.baseAddress, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 2048, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.draw(i, in: CGRect(x: 0, y: 0, width: 512, height: 512))
            return true
        }
        guard ok else { return nil }
        return (0..<(512 * 512)).map { k -> Bool in
            let r = b[k * 4], z = b[k * 4 + 2]
            return b[k * 4 + 3] >= 200 && (r < 60 || z < 60 || r > 190)
        }
    }

    /// 這個位置有沒有雨；near＝周圍幾點內有也算
    nonisolated static func wet(_ p: CLLocationCoordinate2D, _ f: Frame, near: Int = 0) -> Bool {
        let n = Double(512 << zoom), a = sin(p.latitude * .pi / 180), up: Double = Foundation.log((1 + a) / (1 - a)) / (4 * Double.pi)
        let x = Int((p.longitude + 180) / 360 * n) - x0 * 512, y = Int((0.5 - up) * n) - y0 * 512
        for j in (y - near)...(y + near) where j >= 0 && j < side { for i in (x - near)...(x + near) where i >= 0 && i < side && f.wet[j * side + i] { return true } }
        return false
    }

    /// 沿路線往前看。inside＝現在就在雨裡，這時 s 是再多少公尺離開雨區；不然 s 是多少公尺後遇到雨。看不到（沒雨、或一路都是雨）回 nil
    nonisolated static func ahead(_ t: Track, _ pos: Double, _ reach: Double, _ f: [Frame]) -> (inside: Bool, s: Double)? {
        guard let new = f.first else { return nil }
        let step = 250.0, n = Int(max(0, min(reach, t.total - pos)) / step) + 1
        guard n > 2 else { return nil }
        var w = (0..<n).map { wet(t.point(pos + Double($0) * step), new) }
        // 雨中間不到 1 公里的空隙補起來；路上碰到不到 1 公里的一小點不算（一點就有 560 公尺，可能是雜訊）
        var i = 0
        while i < n {
            var j = i
            while j < n, w[j] == w[i] { j += 1 }
            if !w[i], i > 0, j < n, j - i < 4 { for k in i..<j { w[k] = true } }
            i = j
        }
        i = 0
        while i < n {
            var j = i
            while j < n, w[j] == w[i] { j += 1 }
            if w[i], j - i < 4, j < n { for k in i..<j { w[k] = false } }
            i = j
        }
        guard let a = w.firstIndex(of: true) else { return nil }
        // 前一張在附近也有雨才算（雨 10 分鐘會移動幾公里，所以看周圍）
        if f.count > 1, !(a..<min(n, a + 12)).contains(where: { w[$0] && wet(t.point(pos + Double($0) * step), f[1], near: 10) }) { return nil }
        if a > 0 { return (false, Double(a) * step) }
        guard let b = w.firstIndex(of: false) else { return nil }
        return (true, Double(b) * step)
    }
}
