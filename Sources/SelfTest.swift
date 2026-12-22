// 只在模擬器編譯：在 GitHub 上自動下載圖檔、跑搜尋和路線，結果印在紀錄
#if targetEnvironment(simulator)
import Foundation
import CoreLocation
import Combine

enum SelfTest {
    static let env = ProcessInfo.processInfo.environment
    static func say(_ s: String) { print("T| " + s); fflush(stdout) }

    static var offline = false
    static var query: String?
    /// 通知外面拍截圖，等拍完再繼續
    static func shot(_ n: String) async {
        say("SHOT \(n)")
        let f = (env["NT_DIR"] ?? "") + "/nt_\(n).ok"
        for _ in 0..<120 { if FileManager.default.fileExists(atPath: f) { return }; try? await Task.sleep(nanoseconds: 500_000_000) }
    }
    static func sinceStart() -> Double {
        var k = kinfo_proc(), n = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&mib, 4, &k, &n, nil, 0)
        let t = k.kp_proc.p_un.__p_starttime
        return Date().timeIntervalSince1970 - Double(t.tv_sec) - Double(t.tv_usec) / 1e6
    }

    static func mem() -> Int {
        var i = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let k = withUnsafeMutablePointer(to: &i) { q in
            q.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        return k == KERN_SUCCESS ? Int(i.phys_footprint / 1_000_000) : -1
    }

    @MainActor static func run(_ d: MapData) async {
        guard let dir = env["NT_DIR"] else { return }
        func rows(_ f: String) -> [[String]] {
            let t = (try? String(contentsOfFile: dir + "/" + f, encoding: .utf8)) ?? ""
            return t.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.components(separatedBy: "\t") }
        }
        say("開始，圖檔狀態 \(d.state)，記憶體 \(mem()) MB")
        var steps: [String] = [], t0 = Date()
        let watch = d.$state.sink { s in
            if case .working(let a, let v) = s { let x = "\(a)\(Int(v * 10) * 10)%"; if steps.last != x { steps.append(x) } }
        }
        let dl = Task { await d.download() }
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        if case .working = d.state { await shot("01down") }
        await dl.value
        watch.cancel()
        say("下載：\(steps.joined(separator: " → "))")
        say("結果 \(d.state)，花 \(Int(-t0.timeIntervalSinceNow)) 秒，記憶體 \(mem()) MB")
        guard d.ready, let s = OfflineSearch.shared else { say("✗ 圖檔沒準備好"); exit(1) }

        var ok = 0, n = 0, worst = 0.0, sum = 0.0
        for r in rows("search.tsv") {
            guard let la = Double(r[1]), let lo = Double(r[2]), let tol = Double(r[3]) else { continue }
            let near = r.count > 4 && r[4] == "附近"
            t0 = Date()
            let x = s.find(r[0], near ? la : 23.9, near ? lo : 120.7)
            let ms = -t0.timeIntervalSinceNow * 1000
            sum += ms; worst = max(worst, ms); n += 1
            if let f = x.first, kmBetween(la, lo, f.lat, f.lon) <= tol { ok += 1 } else { say("✗ 搜尋 \(r[0]) → \(x.first.map { $0.name + "｜" + $0.detail } ?? "沒有")") }
        }
        say(String(format: "搜尋 %d/%d，平均 %.0f 毫秒、最慢 %.0f 毫秒，記憶體 %d MB", ok, n, sum / Double(max(1, n)), worst, mem()))

        var bad = 0, all = 0, last: RouteResult?
        for r in rows("routes.tsv") {
            guard r.count > 6, let a = Double(r[2]), let b = Double(r[3]), let c = Double(r[5]), let e = Double(r[6]) else { continue }
            let A = CLLocationCoordinate2D(latitude: a, longitude: b), B = CLLocationCoordinate2D(latitude: c, longitude: e)
            var pair = [(A, B, r[1] + "→" + r[4])]
            if r[0] == "橋" { pair.append((B, A, r[4] + "→" + r[1])) }
            for (x, y, name) in pair {
                all += 1
                do {
                    let z = try Router.shared.route(x, y)
                    if last == nil { last = z }
                    say("路 \(name) \(String(format: "%.1f", z.km))km \(z.minutes)分 彎\(z.turns.count - 2) \(z.ms)ms 迴轉\(z.turns.filter { $0.type == 12 || $0.type == 13 }.count) 兩段\(z.turns.filter(\.hook).count)\(z.main ? " 主線" : "")")
                } catch { bad += 1; say("✗ 路 \(name)：\(error.localizedDescription)") }
            }
        }
        say("路線 \(all) 條，失敗 \(bad) 條，記憶體 \(mem()) MB")
        let tp = CLLocationCoordinate2D(latitude: 25.0478, longitude: 121.5170)
        for (name, la, lo) in [("墾丁", 21.9450, 120.7970), ("同一個點", 25.0478, 121.5170), ("海上", 25.5, 120.6), ("綠島", 22.6620, 121.4900), ("馬祖", 26.1600, 119.9500)] {
            do { let z = try Router.shared.route(tp, .init(latitude: la, longitude: lo)); say("特例 \(name) \(kmText(z.km)) \(z.ms)ms 渡輪\(z.ferry) 點數\(z.line.count) 離終點 \(kmText(z.gapB))") } catch { say("特例 \(name)：\(error.localizedDescription)") }
        }
        for (name, la, lo) in [("台北101", 25.0338, 121.5645), ("士林夜市", 25.0880, 121.5241), ("板橋車站", 25.0143, 121.4637), ("新莊廟街", 25.0360, 121.4520), ("南港展覽館", 25.0556, 121.6175)] {
            if let z = try? Router.shared.route(tp, .init(latitude: la, longitude: lo)) {
                say("主線 \(name) \(kmText(z.km)) \(z.minutes)分：" + z.turns.filter(\.main).map { "\($0.text) \($0.road) \(kmText($0.km))" }.joined(separator: "｜"))
            }
        }
        if let z = last {
            say("清單：" + z.turns.map { "\($0.text) \($0.road) \(kmText($0.km))" }.joined(separator: "｜"))
            say("道路編號：" + Router.shared.ways(z).prefix(200))
        }
        say("最近地點：\(s.nearest(25.0338, 121.5645) ?? "沒有")；記憶體 \(mem()) MB")
    }
}
#endif
