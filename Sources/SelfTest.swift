// 只在模擬器編譯：在 GitHub 上自動下載圖檔、跑搜尋和路線，結果印在紀錄
#if targetEnvironment(simulator)
import Foundation
import UIKit
import CoreLocation
import Combine
import SwiftUI

enum SelfTest {
    static let env = ProcessInfo.processInfo.environment
    static func say(_ s: String) { print("T| " + s); fflush(stdout) }
    /// 測試中途不見時，印出是誰叫它結束、當下跑到哪一行
    static func watchEnd() {
        let n = 1 << 17
        var st = stack_t(ss_sp: malloc(n), ss_size: n, ss_flags: 0)
        sigaltstack(&st, nil)
        for s in [SIGILL, SIGTRAP, SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGSYS, SIGTERM, SIGHUP, SIGPIPE, SIGINT, SIGXCPU] {
            var a = sigaction()
            a.__sigaction_u.__sa_handler = { n in SelfTest.trace("✗ 收到訊號 \(n)"); signal(n, SIG_DFL); raise(n) }
            a.sa_flags = Int32(SA_ONSTACK)
            sigaction(s, &a, nil)
        }
        atexit { SelfTest.trace("結束（exit）") }
        signal(SIGUSR1) { _ in      // 訊號裡不能配置記憶體，不然剛好卡在配置時會整個停住
            let c = backtrace(SelfTest.spot, 48)
            write(1, SelfTest.mark, 7)
            backtrace_symbols_fd(SelfTest.spot, c, 1)
        }
        let front = pthread_self()
        _ = (spot, mark)
        Thread.detachNewThread {      // 畫面卡住多久：背景同時數秒，才分得出是 App 卡住還是整台模擬器停住
            while true {
                Thread.sleep(forTimeInterval: 1)
                let t = Date(), s = DispatchSemaphore(value: 0)
                var n = 0
                DispatchQueue.main.async { s.signal() }
                while s.wait(timeout: .now() + 1) == .timedOut { n += 1; if n == 4 || n == 10 { pthread_kill(front, SIGUSR1) } }      // 卡住 4 秒、10 秒時各印一次卡在哪一行
                let d = -t.timeIntervalSinceNow
                if d > 4 { say(String(format: "%@ %.0f 秒沒反應，背景同時數了 %d 下", n > 3 && Double(n) > d * 0.5 ? "⚠️ 畫面卡住" : "模擬器整台停住", d, n)) }
            }
        }
        NSSetUncaughtExceptionHandler { e in SelfTest.trace("✗ 例外 \(e.name.rawValue)：\(e.reason ?? "")"); print(e.callStackSymbols.joined(separator: "\n")); fflush(stdout) }
    }
    static let spot = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 48)
    static let mark = strdup("T| 卡\n")!      // 7 bytes
    static func trace(_ s: String) {
        var b = [UnsafeMutableRawPointer?](repeating: nil, count: 48)
        let c = backtrace(&b, 48)
        let m = "T| \(s)，主執行緒 \(pthread_main_np())\n"
        _ = m.withCString { write(1, $0, strlen($0)) }
        backtrace_symbols_fd(&b, c, 1)
        usleep(400_000)
    }

    static var offline = false
    /// 手機卡頓：主執行緒停住幾秒
    static func stall(_ s: Double) { let t = Date(); while -t.timeIntervalSinceNow < s { usleep(50_000) } }
    /// 長時間測試不需要畫面：把視窗藏起來。Intel 模擬器的畫面服務會當掉，App 就整個停住（12/25 遇過）
    @MainActor static func dark(_ on: Bool) {
        noMap = on || calm
        for s in UIApplication.shared.connectedScenes { (s as? UIWindowScene)?.windows.forEach { $0.isHidden = on } }
    }
    static var query: String?
    /// 通知外面拍截圖，等拍完再繼續
    static func shot(_ n: String) async {
        say("SHOT \(n)")
        let f = (env["NT_DIR"] ?? "") + "/nt_\(n).ok"
        for _ in 0..<120 { if FileManager.default.fileExists(atPath: f) { return }; try? await Task.sleep(nanoseconds: 500_000_000) }
    }
    /// 請外面印出 App 裡哪些東西各佔多少記憶體，印完再繼續
    static func heap(_ n: String) async {
        say("HEAP \(n)")
        let f = (env["NT_DIR"] ?? "") + "/nt_\(n).ok"
        for _ in 0..<240 { if FileManager.default.fileExists(atPath: f) { break }; try? await Task.sleep(nanoseconds: 500_000_000) }
        say("印完 \(n)，記憶體 \(mem()) MB")
    }
    static func sinceStart() -> Double {
        var k = kinfo_proc(), n = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&mib, 4, &k, &n, nil, 0)
        let t = k.kp_proc.p_un.__p_starttime
        return Date().timeIntervalSince1970 - Double(t.tv_sec) - Double(t.tv_usec) / 1e6
    }

    static func mem() -> Int { Navigator.mem() }
    static func tee(_ s: String, _ path: String) {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        guard let h = FileHandle(forWritingAtPath: path) else { return }
        h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); try? h.close()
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

    // MARK: 第 3 步：畫圖、跟路線、假儀表
    static var feeding = false, calm = env["NT_FLAT"] != nil, noMap = env["NT_FAKE"] != nil || env["NT_FLAT"] != nil
    static func save(_ n: String, _ d: Data) { try? d.write(to: URL(fileURLWithPath: (env["NT_DIR"] ?? "/tmp") + "/out_\(n).jpg")) }
    static func track(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Track? {
        (try? Router.shared.route(.init(latitude: a, longitude: b), .init(latitude: c, longitude: d))).map { Track($0) }
    }

    /// 把很多種彎和全螢幕頁畫在一張大圖上看，順便量速度和大小
    @MainActor static func pictures() async {
        let l = [track(25.0149, 121.5343, 25.0631, 121.5519), track(22.9971, 120.2126, 22.9920, 120.2030), track(24.1370, 120.6868, 24.1530, 120.6660), track(22.6390, 120.3020, 22.6200, 120.3120), track(25.0422, 121.5080, 25.0555, 121.5103)].compactMap { $0 }
        var all: [(Data, Bool)] = [], ms: [Double] = [], kb: [Int] = []
        for (n, t) in l.enumerated() { for i in t.turns.indices.prefix(8) {
            let a = Date(), night = (n + i) % 3 == 2, d = Painter.turn(t, i, night: night)
            ms.append(-a.timeIntervalSinceNow * 1000); kb.append(d.count / 1024); all.append((d, night))
        } }
        say(String(format: "轉彎圖 %d 張，平均 %.0f 毫秒、最慢 %.0f 毫秒，平均 %d KB、最大 %d KB", ms.count, ms.reduce(0, +) / Double(max(1, ms.count)), ms.max() ?? 0, kb.reduce(0, +) / max(1, kb.count), kb.max() ?? 0))
        func sheet(_ v: [(Data, Bool)], _ w: CGFloat, _ cols: Int) -> Data {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1
            let rows = (v.count + cols - 1) / cols
            return UIGraphicsImageRenderer(size: CGSize(width: CGFloat(cols) * w, height: CGFloat(rows) * w), format: f).jpegData(withCompressionQuality: 0.75) { x in
                for (i, e) in v.enumerated() {
                    let r = CGRect(x: CGFloat(i % cols) * w, y: CGFloat(i / cols) * w, width: w, height: w)
                    (e.1 ? UIColor.black : .white).setFill(); x.cgContext.fill(r)
                    UIImage(data: e.0)?.draw(in: r.insetBy(dx: 4, dy: 4))
                }
            }
        }
        save("turns", sheet(Array(all.prefix(40)), 200, 8))
        // 直走、換路線、到了、上下兩條：每種畫一次，看大小
        var cards: [(Data, Bool)] = [], bars: [(Data, Bool)] = [], bad = 0
        for (i, y) in [15, 10, 9, 14, 13, 26, 24, 4, Turn.via].enumerated() {
            let night = i % 3 == 2, t = NavTurn(s: 0, type: y, text: y == 26 ? "進圓環，第 2 個出口出去" : "", road: "", symbol: "", hook: i == 0)
            cards.append((Painter.straight(t, night: night), night)); bars.append((Painter.top(t.word, then: i % 2 == 1 ? 15 : nil, now: ["8:05", "18:31", "23:28"][i % 3], night: night), night))
            bars.append((Painter.low(["8:39", "19:51"][i % 2], ["525 公里", "2.7 公里", "300 公尺"][i % 3], night: night), night))
            if i < 4 { bars.append((Painter.low(["8:39", "19:51"][i % 2], ["7 分", "12 分"][i / 2], sky: i / 2, night: i % 2 == 1), i % 2 == 1)) }
        }
        for night in [false, true] { cards += [(Painter.card(done: false, night: night), night), (Painter.card(done: true, night: night), night)] }
        for d in cards + bars where d.0.count > Painter.small { bad += 1 }
        say("\(bad == 0 ? "◯" : "✗") 直走等卡片最大 \((cards.map { $0.0.count }.max() ?? 0) / 1024) KB，上下條最大 \((bars.map { $0.0.count }.max() ?? 0) / 1024) KB")
        save("cards", sheet(cards + bars, 200, 8))
        var big: [(Data, Bool)] = []
        for (t, pos, night) in [(l[0], 1200.0, false), (track(25.0478, 121.5170, 25.1680, 121.4400) ?? l[0], 0, true), (track(25.0478, 121.5170, 21.9450, 120.7970) ?? l[0], 0, false), (track(24.9500, 121.2050, 25.1300, 121.7400) ?? l[0], 0, true)] {
            let a = Date(), v = Painter.wholeLens(t, pos), w = Painter.whole(t, pos, v, night: night), b = Date(), n = Painter.nearLens(t, t.total * 0.55), x = Painter.near(t, t.total * 0.55, n, night: night), c = Date()
            let i = Painter.info("松山機場第一航廈停車場", eta: "10:56", left: "1 時 12 分", km: "36.3 公里", battery: 95, night: night)
            say(String(format: "全程圖 %.0f 公里 %.0f 毫秒 %d KB，附近圖 %.0f 毫秒 %d KB，資訊頁 %d KB，記憶體 %d MB", t.total / 1000, b.timeIntervalSince(a) * 1000, w.count / 1024, c.timeIntervalSince(b) * 1000, x.count / 1024, i.count / 1024, mem()))
            big += [(w, night), (x, night), (i, night)]
        }
        save("pages", sheet(big, 300, 6))
        // 市區道路最密的地方，圖會不會比官方在車上傳過的還大
        let far = [track(25.0478, 121.5170, 25.0330, 121.5645), track(25.0140, 121.4640, 25.0478, 121.5170), track(24.1370, 120.6868, 24.1790, 120.6460)].compactMap { $0 }
        var most = 0, sum = 0, n = 0, worst = Data(), slow = 0.0, small = 0, turns = 0, dense: [(Data, Bool)] = []
        for t in l + far {
            for (i, f) in [0.02, 0.3, 0.6, 0.9].enumerated() {
                autoreleasepool {
                    let a = Date(), pos = t.total * f, night = i % 2 == 1
                    let two = [Painter.whole(t, pos, Painter.wholeLens(t, pos), night: night), Painter.near(t, pos, Painter.nearLens(t, pos), night: night)]
                    slow = max(slow, -a.timeIntervalSinceNow)
                    for d in two { n += 1; sum += d.count; if d.count > most { most = d.count; worst = d } }
                }
            }
            for i in t.turns.indices { autoreleasepool {
                let night = i % 2 == 1, d = Painter.turn(t, i, night: night)
                turns += 1; small = max(small, d.count)
                if d.count > 26_000, dense.count < 12 { dense.append((d, night)) }
            } }
        }
        save("worst", worst)
        save("dense", sheet(dense, 265, 6))
        let kb1 = { (x: Int) -> String in String(format: "%.1f KB", Double(x) / 1024) }, top = Painter.limit
        say("\(most > top ? "✗" : "◯") 整頁圖 \(n) 張，平均 \(kb1(sum / max(1, n)))、最大 \(kb1(most))，上限 \(kb1(top))，兩張最慢 \(Int(slow * 1000)) 毫秒，結構 \(Meter.marks(worst))")
        say("\(small > Painter.small ? "✗" : "◯") 轉彎圖 \(turns) 張，最大 \(kb1(small))，上限 \(kb1(Painter.small))")
        let c = CLLocationCoordinate2D(latitude: 25.04, longitude: 121.56), f = ISO8601DateFormatter()
        say("天黑：" + ["2026-12-23T16:50:00+08:00", "2026-12-23T17:40:00+08:00", "2026-12-24T06:00:00+08:00", "2026-12-24T07:00:00+08:00", "2026-06-21T18:40:00+08:00", "2026-06-21T19:10:00+08:00"].map { Sun.night(c, f.date(from: $0)!) ? "晚" : "日" }.joined() + "（應該是 日晚晚日日晚）")
    }

    struct Rnd { var s: UInt64 = 88172645463325252; mutating func next() -> Double { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Double(s % 1_000_000) / 1e6 }
        mutating func gauss(_ g: Double) -> Double { g * sqrt(-2 * log(max(1e-9, next()))) * cos(2 * .pi * next()) } }
    /// 該轉卻直直騎會騎上哪條路：從路口前方 15 公尺算起；前面沒有機車能走的路就是 nil，現實中不會這樣走錯
    static func ahead(_ t: Track, _ i: Int) -> Track? {
        let h = t.bends[i].from, a = Router.move(t.point(t.turns[i].s), h, 15)
        func same(_ x: CLLocationCoordinate2D, _ y: CLLocationCoordinate2D) -> Bool { abs(Router.diff(Router.bearing(x, y), h)) < 40 }
        guard let r = try? Router.shared.route(a, Router.move(a, h, 600), heading: h, via: []), r.line.count > 2, r.km < 1.4, Router.km(a, r.line[0]) < 0.012, same(r.line[0], Router.along(r.line, 0, 1)) else { return nil }
        let w = Track(r)
        return w.total > 200 && same(w.point(0), w.point(60)) ? w : nil      // 開頭 60 公尺都要往前，不能馬上又轉回原路線
    }
    /// 走錯後騎了 d 公尺的位置和方向
    static func astray(_ w: Track, _ o: CLLocationCoordinate2D, _ h: Double, _ d: Double) -> (CLLocationCoordinate2D, Double) {
        let q = min(w.total, d - 15)
        return q < 0 ? (Router.move(o, h, d), h) : (w.point(q), w.heading(max(0, q - 4), min(w.total, q + 4)))
    }

    /// 用真的路線加上定位誤差，看會不會誤判走錯、漏轉多久發現
    @MainActor static func follow() {
        let rows = ((try? String(contentsOfFile: (env["NT_DIR"] ?? "") + "/routes.tsv", encoding: .utf8)) ?? "").split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.components(separatedBy: "\t") }
        var r = Rnd(), err: [Double] = [], off = 0, n = 0, dist = 0.0, late: [Double] = [], bare: [Double] = [], miss = 0, slow: [String] = []
        for x in rows where x.count > 6 {
            guard let a = Double(x[2]), let b = Double(x[3]), let c = Double(x[5]), let d = Double(x[6]), let t = track(a, b, c, d), t.total < 40000 else { continue }
            n += 1; dist += t.total / 1000
            var f = Follower(t), g = Drive(t), ex = 0.0, ey = 0.0, now = 0.0
            while g.s < t.total - 1, now < 9000 {
                now += 1
                var q = g.step(now, 1)
                ex = ex * 0.97 + r.gauss(1.1); ey = ey * 0.97 + r.gauss(1.1)
                q.at.latitude += (ey + r.gauss(1)) / 110570; q.at.longitude += (ex + r.gauss(1)) / 101000
                q.acc = 4 + 8 * r.next()
                q.course = q.course.map { $0 + r.gauss(6) }
                if f.feed(q) == .off { off += 1; say("誤判走錯 \(x[1])→\(x[4]) \(Int(g.s)) 公尺") }
                err.append(abs(f.now(now) - g.s))
            }
            for (i, u) in t.turns.enumerated() where [10, 11, 14, 15].contains(u.type) && t.bends[i].by >= 50 && u.s > 150 && t.total - u.s > 300 && i < 12 {   // 該轉沒轉，直直往前
                let w = ahead(t, i), h = t.bends[i].from, o = t.point(u.s)      // 沒有路：地圖漏畫、或騎上機車不能走的車道，就一直直走
                var s = max(0, u.s - 300), k = 0.0, hit: Double?, f = Follower(t, at: s)
                if let z = Navigator.beyond(Router.move(o, h, 30), t.point(t.total), h, 11, 1, [], [], 0) { f.beyond(i, z) }      // 導航中也會先算好
                var ex = r.gauss(4), ey = r.gauss(4)
                for _ in 0..<60 {
                    s += 11; k += 1
                    var p = t.point(s), c = t.heading(s - 4, s + 1)
                    if s >= u.s { if let w { (p, c) = astray(w, o, h, s - u.s) } else { (p, c) = (Router.move(o, h, s - u.s), h) } }
                    ex = ex * 0.97 + r.gauss(1.1); ey = ey * 0.97 + r.gauss(1.1)
                    p.latitude += (ey + r.gauss(1)) / 110570; p.longitude += (ex + r.gauss(1)) / 101000
                    if f.feed(Fix(at: p, acc: 8, speed: 11, course: c + r.gauss(5), time: k)) == .off { hit = (s - u.s) / 11; break }
                }
                if let hit { if w == nil { bare.append(hit) } else { late.append(hit) } } else { miss += 1 }
                if (hit ?? 99) > 10 { slow.append(String(format: "%@→%@ 第 %d 個彎 %@（%.5f,%.5f）%.0f 秒，前面%@路", x[1], x[4], i + 1, u.type == 10 || u.type == 11 ? "右轉" : "左轉", o.latitude, o.longitude, hit ?? 99, w == nil ? "沒有" : "有")) }
            }
        }
        err.sort(); late.sort(); bare.sort()
        say(String(format: "跟路線：%d 條 %.0f 公里，位置誤差中位 %.0f、95%% %.0f 公尺，誤判走錯 %d 次；漏轉 %d 次，中位 %.1f 秒、最慢 %.1f 秒發現，沒發現 %d 次；騎上地圖沒有的路 %d 次，中位 %.1f 秒、最慢 %.1f 秒", n, dist, err[err.count / 2], err[err.count * 95 / 100], off, late.count, late[late.count / 2], late.last ?? 0, miss, bare.count, bare.isEmpty ? 0 : bare[bare.count / 2], bare.last ?? 0))
        for x in slow { say("⚠️ 超過 10 秒才發現：\(x)") }
        if off > 1 || err[err.count * 95 / 100] > 25 || late[late.count / 2] > 4 { say("✗ 跟路線的結果不合格") }
    }

    @MainActor private static func until(_ s: Double, _ what: String, _ f: () -> Bool) async -> Bool {
        let t = Date()
        while -t.timeIntervalSinceNow < s { if f() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
        say("✗ 等不到：\(what)")
        return false
    }
    static func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    @MainActor private static func both(_ n: String) async { await shot(n); FakeMeter.shared.face = true; await nap(1); await shot(n + "m"); FakeMeter.shared.face = false; await nap(0.5) }

    /// 模擬行駛走完整趟：不同意、沒按、熄火再發動、斷線重連、到達
    @MainActor static func drive(_ v: Navigator) async {
        let m = FakeMeter.shared, a = CLLocationCoordinate2D(latitude: 25.0149, longitude: 121.5343), b = Place(name: "松山機場", detail: "", lat: 25.0631, lon: 121.5519)
        m.meter = v.meter
        guard let r = try? Router.shared.route(a, b.at) else { say("✗ 測試路線算不出來"); return }
        m.clear()      // 前面幾段問過的次數不算進來
        m.answers = [15, 10, 0]
        v.forceNight = false
        say("導航前記憶體 \(mem()) MB")
        v.start(r, b, sim: true)
        v.paused = true
        await nap(2); await shot("20ask")
        _ = await until(10, "不同意") { v.meter.phase == .refused }
        await nap(5)
        if m.asks != 1 { say("✗ 按了不同意還自動再問（\(m.asks) 次）") }
        await shot("21refused")
        v.meter.askAgain()
        guard await until(20, "再問一次後同意", { v.meter.phase == .running }) else { return }
        say("詢問 \(m.asks) 次後開始（應該 3 次：不同意、沒按、同意）")
        _ = await until(12, "開始時的三個全螢幕頁") { m.wholePic != nil && m.infoPic != nil && m.nearPic != nil }
        await both("22start"); v.paused = false
        guard let t = v.road else { return }
        _ = await until(40, "第一個彎的近圖") { m.turnPic != nil && m.dist < 100 && m.dist > 0 }
        v.paused = true; await both("23turn"); v.paused = false
        v.rate = 4
        m.refuse = 1   // 有一段圖故意不收：要取消、再傳一次
        _ = await until(200, "走到三成停車") { v.place.pos > t.total * 0.3 - 5 && m.wholePic != nil && m.infoPic != nil && m.nearPic != nil }
        await both("24stop")
        say("\(m.refuse == 0 && m.cancels == 1 ? "◯" : "✗") 有一段沒傳好：取消 \(m.cancels) 張，重傳後三張都有")
        _ = await until(120, "走到四成") { v.place.pos > t.total * 0.42 }
        m.cut = true; v.paused = true   // 停車、三張整頁圖正在傳，傳到一半就熄火
        _ = await until(20, "傳到一半熄火") { !m.cut }
        _ = await until(5, "熄火") { v.meter.phase == .keyOff && m.clean }
        say("\(m.cancels == 2 && m.clean ? "◯" : "✗") 圖傳到一半熄火：取消 \(m.cancels) 張，儀表裡剩 \(m.stored) 張"); v.paused = false
        let p = v.place.pos
        await nap(4)
        if v.place.pos > p + 60 { say("✗ 熄火時還在走") }
        await shot("25off")
        m.turnKey(true)
        _ = await until(10, "發動後接回") { v.meter.phase == .running }
        v.forceNight = true; v.lookNight()
        let ti = t.turns.firstIndex { $0.hook } ?? 2
        _ = await until(150, "兩段式左轉的彎") { t.turns[ti].s - v.place.pos < 140 }
        v.paused = true; await nap(2); await both("26hook"); v.paused = false
        let ask0 = m.asks
        say("斷線（儀表還記著舊的導航）"); m.sticky = true; m.key = false; m.plug(false)
        _ = await until(5, "斷線") { v.meter.phase == .noMeter }
        await nap(3); m.plug(true)
        _ = await until(20, "熄火中連回來") { v.meter.phase == .keyOff }
        await nap(3); m.turnKey(true)
        _ = await until(15, "重連後接回") { v.meter.phase == .running }
        say("\(m.asks == ask0 + 2 && !m.sticky ? "◯" : "✗") 儀表不讓新的進來：結束舊的再問，共問 \(m.asks - ask0) 次")
        _ = await until(200, "到達") { v.done }
        await nap(2); await both("27arrive")
        _ = await until(15, "收尾") { m.clean && v.meter.phase == .idle }
        if Array(m.icons.suffix(2)) != [2, 104] { say("✗ 結尾圖示 \(m.icons.suffix(3))") }
        m.report("模擬行駛")
        say("記憶體 \(mem()) MB；App 紀錄開頭：" + v.meter.book.lines.prefix(46).joined(separator: "⏎"))
        say("App 紀錄裡的警告：" + v.meter.book.lines.filter { $0.contains("⚠️") || $0.contains("❌") }.suffix(20).joined(separator: "⏎"))
        v.close(); v.forceNight = nil
        await nap(2)
    }

    /// 長程：長直路提早傳圖和補傳、儀表忘了導航、斷線後儀表先回 5 又沒按同意、編號用完重用、527 公里的路線
    @MainActor static func long(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        m.meter = k; m.answers = []; m.key = true; m.drive(false)
        guard let far = try? Router.shared.route(.init(latitude: 25.0478, longitude: 121.5170), .init(latitude: 21.9450, longitude: 120.7970)) else { say("✗ 長路線算不出來"); return }
        let t0 = Date(), all = Track(far), made = -t0.timeIntervalSinceNow
        let gaps = zip(all.turns, all.turns.dropFirst()).map { (a: $0.s, len: $1.s - $0.s) }
        say(String(format: "台北→墾丁 %.0f 公里、%d 個彎（整理 %.2f 秒）；兩個彎之間最長 %.1f 公里，超過 1.5 公里的 %d 段", all.total / 1000, all.turns.count, made, (gaps.map { $0.len }.max() ?? 0) / 1000, gaps.filter { $0.len > 1500 }.count))
        // 1. 一段 5 到 9 公里沒有彎的路，前後各多騎一點
        var pick: (r: RouteResult, t: Track, i: Int)?
        for g in gaps where g.len > 5000 && g.len < 9000 {
            guard let r = try? Router.shared.route(all.point(g.a - 300), all.point(min(all.total, g.a + g.len + 500))) else { continue }
            let t = Track(r)
            if let i = t.turns.indices.dropFirst().first(where: { t.turns[$0].s - t.turns[$0 - 1].s > 4500 }), t.total < 11000 { pick = (r, t, i); break }
        }
        guard let p = pick else { say("✗ 找不到夠長的直路"); return }
        let i = p.i, begin = p.t.turns[i - 1].s, end = p.t.turns[i].s
        say(String(format: "長直路測試：全長 %.1f 公里，第 %.0f 到 %.0f 公尺沒有彎", p.t.total / 1000, begin, end))
        let goal = Place(name: "長程終點", detail: "", lat: p.r.line.last!.latitude, lon: p.r.line.last!.longitude)
        Meter.top = 24; k.number(from: 20)      // 編號很快就用完，看重用有沒有問題
        v.start(p.r, goal, sim: true)
        guard await until(200, "開始", { k.phase == .running }) else { await quit(v); return }
        v.rate = 4
        _ = await until(60, "過彎") { v.place.pos > begin + 5 }
        let t1 = Date()
        _ = await until(20, "一過彎就傳下一個彎的圖") { k.has.contains { $0.hasSuffix("彎\(i)") } }
        check(end - v.place.pos > 3000, String(format: "過彎後 %.1f 秒，下一個彎的兩張圖都在儀表裡，那時離彎還有 %.0f 公尺", -t1.timeIntervalSinceNow, end - v.place.pos))
        // 2. 騎到一半儀表忘了導航 → 停車時自動重新詢問，圖接回來
        _ = await until(60, "往前騎一點") { v.place.pos > p.t.total * 0.2 }
        let a1 = m.asks; m.forgetNow()
        _ = await until(90, "停車後重新詢問") { m.asks == a1 + 1 && k.phase == .running }
        _ = await until(15, "圖接回來") { m.wholePic != nil && m.infoPic != nil && m.nearPic != nil }
        check(m.asks == a1 + 1 && k.counts.lost == 1, String(format: "儀表忘了導航：停車時重新詢問 1 次就接回，位置 %.0f%%", v.place.pos / p.t.total * 100))
        // 3. 藍牙斷線再連回來：先回 5 四次，再來沒按同意 → 騎一段停下來自動再問，不用碰手機
        _ = await until(60, "離開停車點") { v.place.pos > p.t.total * 0.36 }
        let a2 = m.asks; m.plug(false)
        _ = await until(5, "斷線") { k.phase == .noMeter }
        m.answers = [5, 5, 5, 5, 10]; await nap(1); m.plug(true)
        _ = await until(60, "沒按同意") { if case .failed = k.phase { return true }; return false }
        check(m.asks == a2 + 5, "剛接上時儀表先回 5：每 3 秒再問，共問 \(m.asks - a2) 次（最後一次沒按同意）")
        _ = await until(120, "下次停車自動再問") { k.phase == .running }
        check(m.asks == a2 + 6, "下次停車自動再問 \(m.asks - a2 - 5) 次就接回")
        // 4. 慢慢騎一分多鐘，沒有新的圖要傳：每 30 秒補傳一張；其中兩個編號儀表說已經有了
        _ = await until(30, "離開第二個停車點") { v.place.pos > p.t.total * 0.66 }
        let c = k.counts; m.ghosts = 2; v.rate = 0.5
        await nap(85)
        check(k.counts.ok > c.ok + 1 && m.ghosts == 0, "慢慢騎 85 秒：傳 \(k.counts.ok - c.ok) 張，其中補傳 \(k.counts.again - c.again) 張；編號重複時自動換號")
        Meter.quiet = 3; await nap(40); Meter.quiet = 30      // 補傳得很勤，讓編號繞好幾圈
        v.rate = 4
        _ = await until(200, "到達") { v.done }
        _ = await until(20, "收尾") { m.clean && k.phase == .idle }
        check(m.forgot == 1 && m.idleMax < 36, String(format: "整趟最久 %.0f 秒沒傳圖，除了故意的那次，儀表沒有忘記導航", m.idleMax))
        check(m.reuse > 0 && m.topNo <= 24, "編號 1 到 24 輪流用，重用 \(m.reuse) 次沒有撞號")
        m.report("長直路", forgot: 1)
        say("App 紀錄裡的統計和警告：" + k.book.lines.filter { $0.contains("📊") || $0.contains("⚠️") || $0.contains("❌") || $0.contains("🔁") }.suffix(24).joined(separator: "⏎"))
        v.close(); await nap(2)
        Meter.top = 250; k.number(from: 0)
        // 5. 527 公里的路線：開始、停車頁、跑一下，畫面會不會卡。順便假裝儀表只放得下 8 張
        m.room = 8
        v.start(far, Place(name: "墾丁", detail: "", lat: 21.9450, lon: 120.7970), sim: true)
        v.paused = true
        _ = await until(20, "長路線開始") { k.phase == .running && m.wholePic != nil && m.infoPic != nil && m.nearPic != nil }
        await both("28long"); v.paused = false; v.rate = 4
        var slow = 0.0
        for _ in 0..<200 { let t = Date(); await nap(0.1); slow = max(slow, -t.timeIntervalSinceNow - 0.1) }
        check(slow < 4 && m.navs > 15, String(format: "527 公里導航 20 秒：畫面最多卡 %.2f 秒，更新 %d 次，記憶體 %d MB，剩 %@、%@ 到", slow, m.navs, mem(), v.show.left, v.show.eta))
        check(m.full > 0 && m.full < 3 && m.most <= 8 && k.counts.bad <= m.full, "儀表只放得下 8 張：撞到 \(m.full) 次以後都先刪再傳，停車頁都在")
        v.stop()
        _ = await until(20, "長路線收尾") { m.clean && k.phase == .idle }
        m.room = 99
        m.report("527 公里")
        let fake = (0..<4000).map { "12:00:00.000 " + ($0 % 5 == 0 ? "📍 \($0)" : $0 % 97 == 0 ? "⚠️ 測試 \($0)" : "🖼 圖 \($0)") }.joined(separator: "\n"), short = LogBook.brief(fake)
        check(short.split(separator: "\n").count < 600 && short.components(separatedBy: "⚠️").count == fake.components(separatedBy: "⚠️").count, "4,000 行的紀錄複製時縮成 \(short.split(separator: "\n").count) 行，警告都還在")
        await nap(1)
    }

    /// 中繼點的路線：照順序經過、距離對得起來、接縫沒有斷
    @MainActor static func viaRoutes() {
        func at(_ x: (Double, Double)) -> CLLocationCoordinate2D { .init(latitude: x.0, longitude: x.1) }
        func spot(_ n: String, _ la: Double, _ lo: Double) -> Place { Place(name: n, detail: "", lat: la, lon: lo) }
        let a = at((25.0478, 121.5170)), z = at((24.8016, 120.9717)), ban = spot("板橋車站", 25.0143, 121.4637), v = [ban, spot("桃園車站", 24.9893, 121.3133), spot("中壢車站", 24.9537, 121.2257)]
        guard let r = try? Router.shared.route(a, z, via: v) else { say("✗ 中繼點路線算不出來"); return }
        var sum = 0.0, p = a
        for q in v.map(\.at) + [z] { sum += (try? Router.shared.route(p, q))?.km ?? 1e6; p = q }
        let names = r.turns.filter { $0.type == Turn.via }.map(\.road), t = Track(r)
        var order = true
        for i in r.turns.indices.dropFirst() where r.turns[i].b < r.turns[i - 1].b { order = false }
        let far = r.vias.map { Router.km(r.line[$0.b], $0.place.at) * 1000 }.max() ?? 1e6, steps = r.turns.reduce(0.0) { $0 + $1.km }
        let jump = r.vias.map { v -> Double in v.b + 1 < r.line.count ? Router.km(r.line[v.b], r.line[v.b + 1]) : 0 }.max() ?? 1e6
        var ok = names == v.map(\.name) && order && t.vias.count == 3
        if far > 120 || jump > 0.6 || abs(steps - r.km) > 0.5 || r.km > sum + 4 || abs(t.total / 1000 - r.km) > 1 { ok = false }
        say(String(format: "%@ 三個中繼點 %@：%.1f 公里（一段一段算 %.1f），各步相加 %.1f，離中繼點最遠 %.0f 公尺，%d 毫秒", ok ? "◯" : "✗", names.joined(separator: "、"), r.km, sum, steps, far, r.ms))
        say("中繼點前後：" + r.turns.enumerated().filter { i, x in x.type == Turn.via || (i > 0 && r.turns[i - 1].type == Turn.via) }.map { "\($1.text) \($1.road) \(kmText($1.km))" }.joined(separator: "｜"))
        do { _ = try Router.shared.route(a, z, via: [spot("綠島", 22.6620, 121.4900)]); say("✗ 到不了的中繼點沒有說") } catch { say("◯ 到不了的中繼點：\(error.localizedDescription)") }
        // 同一個地方連選兩次、去回都選、和目的地一樣
        for (n, w) in [("連選兩次", [ban, ban]), ("去回都選", [ban, v[1], ban]), ("和目的地一樣", [spot("新竹車站", z.latitude, z.longitude)])] {
            let q = try? Router.shared.route(a, z, via: w), c = q.map { Track($0).vias.count } ?? 0
            say("\(c == w.count ? "◯" : "✗") 中繼點\(n)：\(q.map { kmText($0.km) } ?? "算不出來")，\(c) 個")
        }
        // 到中繼點再原路折返：來回同一條路，位置不能認錯
        var rnd = Rnd()
        for (n, a, m, z) in [("福隆→三貂角燈塔→頭城", (25.0160, 121.9447), (25.0076, 122.0018), (24.8590, 121.8227)), ("士林→擎天崗→淡水", (25.0935, 121.5262), (25.1667, 121.5740), (25.1678, 121.4456))] {
            guard let r = try? Router.shared.route(at(a), at(z), via: [spot("折返點", m.0, m.1)]) else { say("✗ \(n) 算不出來"); continue }
            let t = Track(r), s = t.vias[0].s
            var same = 0.0
            while same < 3000, Router.km(t.point(s - same - 20), t.point(s + same + 20)) < 0.015 { same += 20 }
            var f = Follower(t), g = Drive(t), now = 0.0, worst = 0.0, off = 0
            while g.s < t.total - 1, now < 9000 {
                now += 1
                var q = g.step(now, 1)
                q.at.latitude += rnd.gauss(4) / 110570; q.at.longitude += rnd.gauss(4) / 101000
                q.acc = 4 + 8 * rnd.next(); q.course = q.course.map { $0 + rnd.gauss(6) }
                if f.feed(q) == .off { off += 1 }
                if abs(g.s - s) < max(600, same) { worst = max(worst, abs(f.now(now) - g.s)) }
            }
            say(String(format: "%@ %@：%.1f 公里，折返後同一條路 %.0f 公尺，附近位置最多差 %.0f 公尺，誤判走錯 %d 次，%@", off == 0 && worst < 100 ? "◯" : "✗", n, r.km, same, worst, off, r.turns.first { $0.type == Turn.via }?.text ?? ""))
        }
    }

    /// 停在中繼點旁邊：停紅燈不算到，熄火才算，並從那裡算下一段
    @MainActor static func parked(_ v: Navigator) async {
        let m = FakeMeter.shared
        guard await until(20, "開始導航", { v.on && v.todo.count == 2 }), let t = v.road, let q = t.vias.first else { return }
        for i in 0..<10 { say("停車測試 \(i)：\(v.meter.phase.text)，\(v.show.dist) \(v.show.text)，圖 \(v.picture != nil)"); await nap(0.3) }
        var s = 0.0
        func feed(_ sp: Double) { v.got(Fix(at: t.point(s), acc: 8, speed: sp, course: sp > 1 ? t.heading(s - 4, s + 1) : nil, time: Date().timeIntervalSinceReferenceDate)) }
        func stay(_ n: Int) async { for _ in 0..<n { feed(0); await nap(1) } }
        _ = await until(15, "儀表導航中") { v.meter.phase == .running }
        while s < q.s - 160 { s += 20; feed(20); await nap(1) }
        await stay(30)
        let red = v.todo.count
        Navigator.parkWait = 6; m.turnKey(false); await stay(12); Navigator.parkWait = 45
        say("\(red == 2 && v.todo.count == 1 && v.road?.vias.count == 1 ? "◯" : "✗") 離中繼點約 110 到 160 公尺：停紅燈 30 秒還剩 \(red) 個，熄火後剩 \(v.todo.count) 個，新路線的中繼點 \(v.road?.vias.count ?? -1) 個")
        m.turnKey(true); await stay(8)
        say("\(v.meter.phase == .running ? "◯" : "✗") 再發動：儀表 \(v.meter.phase.text)")
    }

    /// 模擬騎一趟有兩個中繼點的：第一個經過後自動接下一段，第二個跳過
    /// 機器卡太久、沒開始成：收乾淨再換下一段，不要害後面的測試跟著錯
    @MainActor static func quit(_ v: Navigator) async { v.paused = false; v.stop(); _ = await until(60, "收尾") { v.meter.phase == .idle }; v.close(); await nap(2) }
    @MainActor static func viaRide(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let two = [Place(name: "大安森林公園", detail: "", lat: 25.0297, lon: 121.5363), Place(name: "忠孝復興", detail: "", lat: 25.0416, lon: 121.5438)], z = Place(name: "松山文創園區", detail: "", lat: 25.0437, lon: 121.5606)
        guard let r = try? Router.shared.route(.init(latitude: 25.0149, longitude: 121.5343), z.at, via: two) else { say("✗ 中繼點測試路線算不出來"); return }
        m.answers = []; m.key = true
        v.start(r, z, sim: true)
        v.paused = true
        guard await until(200, "開始", { k.phase == .running && m.infoPic != nil && m.wholePic != nil }) else { await quit(v); return }
        await both("29via"); v.paused = false; v.rate = 4
        _ = await until(120, "快到第一個中繼點") { (v.road?.vias.first?.s ?? 0) - v.place.pos < 140 && m.turnPic != nil }
        v.paused = true; await nap(1.5); await both("30viapin")
        check(m.icon == 2, "快到中繼點：儀表圖示 \(m.icon)（2＝目的地近），還有 \(m.dist) 公尺")
        v.paused = false
        _ = await until(60, "過第一個中繼點") { v.todo.count == 1 && v.place.pos > (v.road?.vias.first?.s ?? 1e9) + 10 }
        await nap(2)
        check(k.phase == .running && !v.done && ![104, 106].contains(m.icon), "過了第一個中繼點，儀表直接接下一段，圖示 \(m.icon)")
        let old = v.road
        v.skip()
        _ = await until(20, "跳過後換新路線") { v.road !== old }
        check(v.todo.isEmpty && v.road?.vias.isEmpty == true, "跳過第二個中繼點：新路線不再繞過去，剩 \(v.show.km)")
        _ = await until(240, "到達") { v.done }
        let e0 = m.errors
        await nap(2); m.turnKey(false); await nap(9)      // 還在顯示「到了」就熄火：任務收掉以後不能再送（12/30 亂數騎車抓到）
        _ = await until(20, "收尾") { m.clean && k.phase == .idle }
        check(m.errors == e0, "剛到就熄火：收掉以後沒有再送畫面")
        m.turnKey(true)
        m.report("中繼點")
        say("App 紀錄：" + k.book.lines.filter { $0.contains("📌") || $0.contains("⏭") || $0.contains("新路線") || $0.contains("⚠️") }.suffix(8).joined(separator: "⏎"))
        v.close(); await nap(2)
    }

    /// 照使用者 12/24 的實車情形：目的地在對面，一路直走都不照轉。看多久發現、會不會叫人來不及轉；最後停在附近熄火要算到
    @MainActor static func ignore(_ v: Navigator) async {
        let m = FakeMeter.shared, a = CLLocationCoordinate2D(latitude: 25.0415, longitude: 121.5510), goal = Place(name: "對面的店", detail: "", lat: 25.0585, lon: 121.5440)
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        guard let way = track(a.latitude, a.longitude, 25.0449, 121.5230), let r = try? Router.shared.route(a, goal.at) else { say("✗ 不照轉的測試路線算不出來"); return }
        var z = Rnd(), s = 0.0
        func feed(_ p: CLLocationCoordinate2D, _ sp: Double) {
            v.got(Fix(at: .init(latitude: p.latitude + z.gauss(3) / 110570, longitude: p.longitude + z.gauss(3) / 101000), acc: 6, speed: sp, course: sp > 1 ? way.heading(s - 4, s + 4) : nil, time: Date().timeIntervalSinceReferenceDate))
        }
        m.answers = []; m.key = true; m.meter = v.meter
        v.start(r, goal, sim: false)
        for _ in 0..<6 { feed(way.point(0), 0); await nap(1) }
        _ = await until(45, "儀表導航中") { v.meter.phase == .running }
        m.drive(true)
        let from = v.meter.book.lines.count
        while s < min(way.total - 30, 1200), !v.done { s += 11; feed(way.point(s), 11); await nap(1) }
        let l = v.meter.book.lines.dropFirst(from)
        func num(_ key: String, _ after: String) -> [Int] { l.filter { $0.contains(key) }.compactMap { x in x.range(of: after).flatMap { Int(x[$0.upperBound...].prefix { $0.isNumber }) } } }
        let off = l.filter { $0.contains("↩️") }.map { x in x.contains("沒照轉") ? 40 : num("↩️", "偏離路線 ").max() ?? 0 }, first = num("第一個彎", "第一個彎 ")      // 沒照轉＝換成先算好的路線
        check(!off.isEmpty && off.count < 9 && (off.max() ?? 999) <= 60, "直走 \(Int(s)) 公尺都不照轉：重算 \(off.count) 次，發現時離路線 \(off) 公尺")
        check(first.filter { $0 < 40 }.count <= 1, "新路線的第一個彎在 \(first) 公尺後")
        let p = Router.move(goal.at, 200, 120)
        m.drive(false)
        for _ in 0..<4 { feed(p, 0); await nap(1) }
        Navigator.parkWait = 6; m.turnKey(false)
        for _ in 0..<12 where !v.done { feed(p, 0); await nap(1) }
        Navigator.parkWait = 45
        check(v.done, "停在離目的地 120 公尺的地方熄火：\(v.done ? "算到了" : "沒有算到")")
        _ = await until(20, "收尾") { m.clean && v.meter.phase == .idle }
        m.turnKey(true)
        m.report("不照轉")
        v.close(); await nap(1)
    }

    /// 儲存行程、只經過的點、很多中繼點
    @MainActor static func plans(_ p: Planner) async {
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let home = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45)
        func pl(_ n: String, _ a: Double, _ b: Double, _ pass: Bool = false) -> Place { Place(name: n, detail: "", lat: a, lon: b, pass: pass ? true : nil) }
        // 只經過：路線要經過那裡，但不叫人停
        let z = pl("淡水", 25.1696, 121.4430), q = pl("八里", 25.1580, 121.4080, true)
        if let r = try? Router.shared.route(home, z.at, via: [q]), let r0 = try? Router.shared.route(home, z.at) {
            let t = Track(r), near = r.line.map { Router.km($0, q.at) }.min() ?? 9
            check(near < 0.1 && r.vias.count == 1 && !t.turns.contains(where: \.via), String(format: "只經過「八里」：路線離它 %.0f 公尺，沒有叫人停；%.1f 公里（直接去 %.1f 公里）", near * 1000, r.km, r0.km))
        } else { check(false, "只經過的路線算不出來") }
        // 50 個中繼點，再走錯一次
        let rows = ((try? String(contentsOfFile: (env["NT_DIR"] ?? "") + "/routes.tsv", encoding: .utf8)) ?? "").split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.components(separatedBy: "\t") }
        var all: [Place] = []
        for x in rows where x.count > 6 { for k in [1, 4] { if let a = Double(x[k + 1]), let b = Double(x[k + 2]), !all.contains(where: { $0.name == x[k] }) { all.append(pl(x[k], a, b)) } } }
        all = all.filter { $0.lon > 120.02 && !($0.lat < 22.75 && $0.lon > 121.2) && (try? Router.shared.route(home, $0.at)) != nil }      // 離島機車騎不到
        all.sort { $0.lat > $1.lat }
        var many = Array(all.prefix(50)); while many.count < 50, let x = all.randomElement() { many.append(pl(x.name + "\(many.count)", x.lat + 0.004, x.lon)) }
        var t0 = Date()
        do { _ = try Router.shared.route(home, many[49].at, via: Array(many.dropLast())) } catch { say("　算不出來：\(error.localizedDescription)") }
        Router.shared.close(); t0 = Date()
        if let r = try? Router.shared.route(home, many[49].at, via: Array(many.dropLast())) {
            let first = -t0.timeIntervalSinceNow, t = Track(r), s = min(400, t.total / 3), at = Router.move(t.point(s), t.heading(s - 5, s + 5) + 90, 60)
            t0 = Date()
            let w = try? Router.shared.again(at, many[49].at, heading: t.heading(s - 5, s + 5), speed: 11, strays: 1, via: Array(many.dropLast())), again = -t0.timeIntervalSinceNow
            check(r.vias.count == 49 && w?.vias.count == 49 && again < max(0.4, first / 2), String(format: "49 個中繼點＋目的地：%.0f 公里，第一次算 %.2f 秒，走錯重算 %.2f 秒", r.km, first, again))
        } else { check(false, "50 個點算不出來") }
        // 存、選、從第 3 站接著走、騎到一半記住
        p.trips = []
        p.via = [pl("林口", 25.0777, 121.3917), pl("八里", 25.1580, 121.4080, true), pl("淡水老街", 25.1705, 121.4400), pl("三芝", 25.2577, 121.5003)]
        p.to = pl("石門", 25.2905, 121.5680); p.save("北海岸")
        p.clear()
        let had = p.trips.count == 1 && p.to == nil, saved = UserDefaults.standard.data(forKey: "trips").flatMap { try? JSONDecoder().decode([Trip].self, from: $0) }?.first
        check(had && saved?.stops.count == 5 && saved?.stops[1].stop == false, "存成行程：\(saved?.name ?? "沒有")，\(saved?.stops.count ?? 0) 個點，只經過的有記住")
        if let t = p.trips.first {
            p.load(t, from: 2)
            check(p.via.map(\.name) == ["淡水老街", "三芝"] && p.to?.name == "石門", "從第 3 站接著走：\(p.via.map(\.name).joined(separator: "、"))、\(p.to?.name ?? "")")
            p.mark([pl("三芝", 25.2577, 121.5003), pl("石門", 25.2905, 121.5680)])
            check(p.trips.first?.at == 3, "過了淡水老街以後，下次從第 \((p.trips.first?.at ?? -1) + 1) 站接著走")
        }
    }

    /// 現實條件的騎士：每呼叫一次過一秒，回傳手機會收到的定位（沒訊號回 nil）。數值參考 12/24 實車紀錄
    @MainActor private final class Rider {
        var z: Rnd, w: Track, q = 0.0, v = 0.0, own = false, why = "", n = 0, total = 0.0
        var wait = 0, tag = "", box: CLLocationCoordinate2D?, side = 0.0, react: Int?, shops = 0
        private var bx = 0.0, by = 0.0, sx = 0.0, sy = 0.0, off = 4.0, offAt = 600.0, env = 0, envAt = 0.0, redAt = 0.0, detAt = 0.0, plan: [Int: Int] = [:], drop = 0
        private var cruise = 13.0
        static let envs: [(name: String, err: Double, lo: Double, hi: Double)] = [("空曠", 3, 3, 7), ("市區", 8, 6, 15), ("高架下", 15, 12, 35)]
        var place: String { Self.envs[env].name }
        private(set) var err = 0.0
        init(_ w: Track, _ z: Rnd) {
            self.w = w; self.z = z
            let a = u(0, 2 * .pi), m = u(10, 45)       // 剛出發定位偏 10 到 45 公尺，慢慢變準
            sx = m * sin(a); sy = m * cos(a); cruise = u(10, 15.5); redAt = u(150, 500); detAt = u(700, 2500)
        }
        func u(_ a: Double, _ b: Double) -> Double { a + (b - a) * z.next() }
        func head(_ s: Double) -> Double { w.heading(max(0, s - 4), min(w.total, s + 4)) }
        func at(_ s: Double) -> CLLocationCoordinate2D { box ?? Router.move(w.point(s), head(s) + 90, off + side) }
        static func near(_ t: Track, _ p: CLLocationCoordinate2D, _ a: Double = 0, _ b: Double = 1e9) -> (s: Double, d: Double) {
            let kx = 111320 * cos(p.latitude * .pi / 180), ky = 110570.0
            var best = (s: 0.0, d: 1e9), i = t.index(max(0, a))
            while i < t.line.count - 1, t.s[i] <= b {
                let x = (t.line[i].longitude - p.longitude) * kx, y = (t.line[i].latitude - p.latitude) * ky
                let dx = (t.line[i + 1].longitude - t.line[i].longitude) * kx, dy = (t.line[i + 1].latitude - t.line[i].latitude) * ky, c = dx * dx + dy * dy
                if c > 0 {
                    let k = min(1, max(0, -(x * dx + y * dy) / c)), d = hypot(x + k * dx, y + k * dy)
                    if d < best.d { best = (t.s[i] + k * (t.s[i + 1] - t.s[i]), d) }
                }
                i += 1
            }
            return best
        }
        /// 不照 App 的路線，自己走
        func go(_ to: CLLocationCoordinate2D, _ reason: String) -> Bool {
            let p = w.point(q)
            guard let r = try? Router.shared.route(p, to, heading: head(q), via: []), r.line.count > 2, Router.km(p, r.line[0]) < 0.025 else { return false }
            let t = Track(r)
            guard t.total > 60, t.total < 1500 else { return false }
            w = t; q = 0; own = true; why = reason; react = nil; plan = [:]
            return true
        }
        func follow(_ t: Track, _ s: Double) { w = t; q = s; own = false; plan = [:]; react = nil }
        func step() -> Fix? {
            n += 1
            if total > envAt { let x = z.next(); env = x < 0.45 ? 0 : x < 0.83 ? 1 : 2; envAt = total + u(200, 900) }
            if total > offAt { off = [2.0, 4, 7, 10][Int(z.next() * 3.99)]; offAt = total + u(400, 1000) }
            let i = w.next(q + 0.5), t = w.turns[i], gap = t.s - q
            if wait > 0 {
                wait -= 1; v = 0
                if wait == 0, tag == "臨停" { side = 0 }
                if wait == 0, tag == "待轉" { box = nil; q = min(w.total, t.s + u(8, 16)); v = 2.5 }
            } else {
                tag = ""
                if !own, plan[i] == nil, gap < 50, !t.end {
                    let by = w.bends[i].by, x = z.next()
                    plan[i] = by >= 45 && !t.via && x < 0.07 ? 1 : t.left && by >= 60 && x < 0.55 ? 2 : 0
                }
                let p = own ? 0 : (plan[i] ?? 0), base: Double = p == 0 ? 30 : p == 1 ? 90 : 45
                let top = min(cruise, sqrt(base + 3.2 * max(0, gap - 4)))
                v = top > v ? min(top, v + u(1.2, 2.4)) : max(top, v - 3.5)
                if !own, gap > 25, total > redAt {
                    wait = Int(u(8, 60)); tag = "紅燈"; redAt = total + u(200, 700); v = 0
                } else if !own, gap > 120, w.total - q > 500, total > detAt {
                    detAt = total + u(900, 3000)
                    if z.next() < 0.4 { wait = Int(u(40, 100)); tag = "臨停"; side = u(12, 38); v = 0; shops += 1 } else {
                        _ = go(Router.move(w.point(q), head(q) + (z.next() < 0.5 ? -1 : 1) * u(40, 130), u(200, 450)), "抄小路")
                    }
                } else if p == 1, v >= gap {
                    if let x = SelfTest.ahead(w, i) {
                        w = x; q = 0; own = true; why = "沒照轉"; react = nil; plan = [:]
                    } else { plan[i] = 0 }
                } else if p == 2, v >= gap - 1 {
                    let h = w.bends[i].from
                    box = Router.move(Router.move(w.point(t.s), h, u(13, 24)), h + 90, u(3, 9)); wait = Int(u(12, 45)); tag = "待轉"; v = 3; plan[i] = 0
                }
                if wait == 0 { q = min(w.total, q + v); total += v }
            }
            let e = Self.envs[env], r = exp(-1 / (v > 0.5 ? 40.0 : 150)), g = e.err * sqrt(1 - r * r)
            bx = bx * r + z.gauss(g); by = by * r + z.gauss(g)
            let f = exp(-Double(n) / 50), p = at(max(0, q - 0.7 * v)), x = bx + sx * f + z.gauss(1.2), y = by + sy * f + z.gauss(1.2)
            err = hypot(x, y)
            if drop > 0 { drop -= 1; return nil }
            if z.next() < 1 / 240.0 { drop = Int(u(3, 12)) }
            let sp = max(0, v + z.gauss(0.3))
            let c = sp > 1 && box == nil ? (head(max(0, q - v)) + z.gauss(3 + 22 / max(1, v)) + 720).truncatingRemainder(dividingBy: 360) : nil
            return Fix(at: .init(latitude: p.latitude + y / 110570, longitude: p.longitude + x / (111320 * cos(p.latitude * .pi / 180))), acc: max(u(e.lo, e.hi), 14 * f), speed: sp, course: c, time: Date().timeIntervalSinceReferenceDate)
        }
    }

    /// 照現實條件亂數騎很多趟。每一趟：儀表剛開機一直斷、沒按到同意、定位飄、兩段式左轉、紅燈、沒照轉、抄小路、臨停熄火、藍牙斷掉、停在目的地附近就熄火
    @MainActor static func real(_ v: Navigator, _ hours: Double, _ seed: Int) async {
        let m = FakeMeter.shared, k = v.meter, t0 = Date()
        var z = Rnd(s: 88172645463325252 ^ (UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15))
        for _ in 0..<30 { _ = z.next() }
        func u(_ a: Double, _ b: Double) -> Double { a + (b - a) * z.next() }
        let C: [(String, Double, Double)] = [("新莊", 25.036, 121.45), ("新莊", 25.036, 121.45), ("新莊", 25.036, 121.45), ("板橋", 25.012, 121.462), ("三重", 25.062, 121.488), ("台北", 25.045, 121.525), ("內湖", 25.078, 121.575), ("桃園", 24.99, 121.31), ("台中", 24.15, 120.67), ("虎尾", 23.708, 120.432), ("台南", 22.995, 120.205), ("高雄", 22.63, 120.31)]
        var trips = 0, good = 0, km = 0.0, wrong = 0, late: [Double] = [], gapS: [Double] = [], back: [Double] = [], cuts = 0, bare = 0, base = 0, errs = 0
        m.meter = k; feeding = true; dark(true)
        let calm = Rain.stub; Rain.stub = { storm() }; Rain.shared.forget()      // 會移動的雨：下條一直換也不能影響導航
        var did: [String: Int] = [:], stood: [Double] = [], state = ""
        while -t0.timeIntervalSinceNow < hours * 3600 {
            let c = C[Int(z.next() * Double(C.count) * 0.999)], a = Router.move(.init(latitude: c.1, longitude: c.2), u(0, 360), u(100, 2500)), b = Router.move(a, u(0, 360), u(1200, 4000))
            guard let r = try? Router.shared.route(a, b, via: []), r.km > 1, r.km < 9 else { continue }
            trips += 1
            let goal = Place(name: "\(c.0) \(trips)", detail: "", lat: b.latitude, lon: b.longitude), y = Rider(Track(r), z)
            for _ in 0..<7 { _ = z.next() }
            // 儀表
            m.answers = z.next() < 0.2 ? [10, 0] : []; m.delay = u(1.5, 8); m.key = true; m.rate = [60000, 60000, 30000, 18000][min(3, Int(z.next() * 4))]      // 傳圖有時比較慢
            if (env["NT_ONLY"] ?? "").contains("slow") { m.rate = 18000 }      // 整趟都是車上最慢的那種（12/26、12/27 的紀錄：中位 37 KB，最慢的 5% 是 15 到 18）
            let foe = z.next()
            m.boot = foe < 0.15 ? [2.2, 1.9, 1.5].map { $0 * u(0.7, 1.3) } : []
            m.rival = foe > 0.45; m.wake = u(0.1, 0.8); m.front = z.next() < 0.6      // 官方 App 也在背景；轉 ON 時我們的 App 在畫面上，同意後幾秒才鎖手機
            var lockAt = -1, stolen = m.stolen
            if m.rival { did["官方 App 也開著", default: 0] += 1 }
            m.plugged = false
            v.start(r, goal, sim: false)
            guard var cur = v.road else { say("✗ 第 \(trips) 趟開不起來"); break }
            y.follow(cur, 0)
            let plugAt = Int(u(2, 15)), end = u(5, 110), inside = z.next() < 0.5      // inside＝停在室內，iPhone 不給速度
            var eatAt = z.next() < 0.4 ? Int(u(90, 400)) : -1
            var n = 0, dev: Int?, cutAt = Int(u(100, 420)), downAt: Int?, upAt: Int?, slowAt: Date?, key = true, keyAt: Int?, over = false, going = false, tagged = "", lastPos = 0.0, lines = k.book.lines.count, stallAt = u(60, 200)
            while !v.done, n < 2400 {
                n += 1
                if n == plugAt { m.plug(true); slowAt = Date() }
                if m.front, k.phase == .running { if lockAt < 0 { lockAt = n + Int(u(2, 12)) } else if n >= lockAt { m.front = false } }
                if m.stolen > stolen { stolen = m.stolen; did["通道被官方 App 搶走", default: 0] += 1; slowAt = Date() }
                if let f = y.step() { v.got(f) }
                await nap(1)
                guard let app = v.road else { break }
                let me = y.at(y.q)
                if y.own, y.n > 1, y.react == nil, y.q <= y.v + 0.1 { did[y.why, default: 0] += 1 }
                if y.wait > 0, y.v == 0, y.tag != tagged { did[y.tag, default: 0] += 1 }; tagged = y.tag
                if app !== cur {
                    let l = k.book.lines.dropFirst(lines), soft = l.contains { $0.contains("🔀") || $0.contains("↪️") }
                    if y.own { late.append(Double(y.n - (dev ?? y.n))); y.react = y.n + Int(y.u(2, 5)) } else {
                        let g = Rider.near(cur, me, max(0, y.q - 80), y.q + 80)
                        if !soft, g.d < 25, abs(lastPos - y.q) < 60 {
                            wrong += 1
                            say(String(format: "　誤判：第 %d 趟 %@，騎到 %.0f，%@ %@，定位偏 %.0f，離下個彎 %.0f", trips, c.0, y.q, y.place, y.tag, y.err, cur.turns[cur.next(y.q)].s - y.q))
                            for x in l.suffix(3) { say("　　" + x.prefix(110)) }
                        }
                        let h = Rider.near(app, me, 0, 500)
                        y.follow(app, h.s)
                        if h.d > 80 { y.box = nil }
                    }
                    cur = app; dev = nil
                }
                lines = k.book.lines.count; lastPos = v.place.pos
                if y.own {
                    let g = Rider.near(app, me, max(0, lastPos - 60), lastPos + 250), last = y.q >= y.w.total - 3
                    if g.d > 16 { dev = dev ?? y.n } else { dev = nil }
                    if g.d < 30, last || (y.react.map { y.n >= $0 } ?? false) { y.follow(app, g.s) } else if last, !y.go(Router.move(y.w.point(y.q), y.head(y.q), 500), "繼續直走") { break }
                } else if y.v > 3 { gapS.append(abs(lastPos - y.q)) }
                // 藍牙斷線：多半幾秒，偶爾很久；四分之一沒有通知
                if Double(n) > stallAt { stallAt = Double(n) + u(120, 400); did["手機卡頓", default: 0] += 1; stall(u(1.5, 5)) }
                if n == cutAt, m.plugged, key {
                    cuts += 1; downAt = n; cutAt = n + Int(u(150, 500))
                    let x = z.next()
                    if x < 0.12 { m.freeze(); upAt = nil; slowAt = Date() } else if x < 0.25 { m.swapLink(); upAt = nil; slowAt = Date() } else { m.plug(false); upAt = n + Int([2.0, 4, 8, 20, 70][Int(z.next() * 4.99)]) }
                }
                if n == upAt { m.plug(true); upAt = nil; slowAt = Date() }
                if let s = slowAt, k.phase == .running, m.plugged, n > (downAt ?? 0) + 2 { back.append(-s.timeIntervalSinceNow); slowAt = nil }
                // 騎進地下停車場熄火吃飯：iPhone 不給速度、定位變少，1 分鐘後藍牙斷線，4 分半後回來
                if eatAt > 0, n >= eatAt, key, m.plugged, upAt == nil, y.v > 3, !y.own {
                    eatAt = -1; m.drive(false); going = false; m.speed = 0
                    for i in 0..<270 {
                        if i == 5 { m.turnKey(false) }
                        if i == 67 { m.plug(false) }
                        y.wait = 9; y.tag = "地下停車場吃飯"
                        if var f = y.step(), i % 4 == 0 { f.speed = -1; f.course = nil; f.acc = 30; v.got(f) }
                        if i == 262 {      // 停在目的地 250 公尺內會直接當作到了，定位整個關掉，不用進省電
                            let ok = v.done ? !v.held : !v.fine
                            did[v.done ? (ok ? "吃飯時已在目的地旁，當作到了" : "✗ 到了還開著定位") : ok ? "吃飯有進省電" : "✗ 吃飯沒進省電", default: 0] += 1
                            say("　第 \(trips) 趟吃飯：\(v.done ? "當作到了" : v.fine ? "沒進省電" : "進省電")，定位\(v.held ? "開著" : "關掉")，\(k.phase.text)")
                            for x in k.book.lines.suffix(ok ? 3 : 16) { say("　　" + x.prefix(110)) }
                        }
                        await nap(1)
                    }
                    y.wait = 0; m.key = true; keyAt = nil; m.plug(true); slowAt = Date(); did["地下停車場吃飯", default: 0] += 1
                }
                // 臨停一半會熄火
                if y.tag == "臨停", key, y.wait == 30, y.shops % 2 == 1, m.plugged { m.turnKey(false); key = false; keyAt = n + 24 }
                if n == keyAt { m.turnKey(true); key = true; slowAt = Date() }
                m.speed = y.v
                if key, m.plugged, (y.v > 0.5) != going { going = y.v > 0.5; m.drive(going) }
                // 快到了：停在附近、熄火
                if !y.own, app.total - y.q < end, y.box == nil {
                    m.drive(false); y.side = y.u(5, 45); y.v = 0
                    let from = k.phase.text
                    for i in 0..<240 where !v.done { if i == 6 { m.turnKey(false) }; stood.append(Double(i)); if i > 0 { stood.remove(at: stood.count - 2) }; y.wait = 9; y.tag = "到了"; if var f = y.step() { if inside { f.speed = -1; f.course = nil; f.acc = max(f.acc, 30) }; if !inside || i % 4 == 0 { v.got(f) } }; await nap(1) }
                    over = true; state = "停下時\(from)，現在\(k.phase.text)"; break
                }
            }
            km += y.total / 1000
            if v.done { good += 1 }
            say("\(v.done ? "◯" : "✗") 第 \(trips) 趟 \(c.0) \(String(format: "%.1f", y.total / 1000)) 公里、\(n / 60) 分、傳圖每秒 \(Int(m.rate / 1000)) KB：\(v.done ? "有到" : "沒到（\(over ? "停在 \(Int(end)) 公尺前，目的地離路 \(Int(Router.km(goal.at, cur.point(cur.total)) * 1000)) 公尺，\(state)" : "騎到 \(Int(y.q))/\(Int(cur.total))，\(k.phase.text)")）")，誤判累計 \(wrong)、記憶體 \(mem()) MB")
            bare = m.bare; base = m.mixed
            if !v.done { v.stop() }
            _ = await until(40, "收尾") { k.phase == .idle }
            errs = m.errors
            v.close(); await nap(2)
            m.plugged = true; m.boot = []; m.answers = []; m.rival = false; m.front = false; m.plug(false); await nap(1)
        }
        late.sort(); gapS.sort(); back.sort(); stood.sort()
        func pc(_ l: [Double], _ p: Double) -> Double { l.isEmpty ? 0 : l[min(l.count - 1, Int(Double(l.count) * p))] }
        say(String(format: "%@ 現實條件（種子 %d）：%d 趟 %.0f 公里，到達 %d；誤判走錯 %d 次（每 100 公里 %.1f）", good == trips && Double(wrong) < km / 40 + 1 ? "◯" : "✗", seed, trips, km, good, wrong, Double(wrong) / max(1, km) * 100))
        say(String(format: "　真的走錯 %d 次，發現 中位 %.0f、九成 %.0f、最慢 %.0f 秒；位置差 中位 %.0f、95%% %.0f 公尺", late.count, pc(late, 0.5), pc(late, 0.9), late.last ?? 0, pc(gapS, 0.5), pc(gapS, 0.95)))
        say(String(format: "　斷線 %d 次；接上到儀表導航中 %d 次：中位 %.0f、九成 %.0f、最慢 %.0f 秒", cuts, back.count, pc(back, 0.5), pc(back, 0.9), back.last ?? 0))
        say("\(bare == 0 ? "◯" : "✗") 原廠畫面 \(bare) 次；\(base == 0 ? "◯" : "✗") 日夜混圖 \(base) 次；\(errs == 0 ? "◯" : "✗") 封包錯誤 \(errs) 次")
        say("　停好到判定「到了」：中位 \(Int(stood.isEmpty ? 0 : stood[stood.count / 2]))、最慢 \(Int(stood.last ?? 0)) 秒")
        say("　做過的事：\(did.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: "、"))")
        say("　下雨提醒出現 \(k.book.lines.filter { $0.contains("🌧 前面有雨") }.count) 次、在雨裡 \(k.book.lines.filter { $0.contains("🌧 在雨裡") }.count) 次")
        m.plugged = true; m.delay = 1; m.rate = 60000; feeding = false; dark(false); Rain.stub = calm; Rain.shared.forget()
    }

    /// 最差的情況湊在一起：傳圖用車上最慢的速度，換路線、過路口、剛接上的時候 App 又剛好卡住 5 秒。中間的圖不能不見（儀表會改畫原廠箭頭）
    @MainActor static func rough(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.452)
        let goals = [Place(name: "板橋車站", detail: "", lat: 25.0143, lon: 121.4637), Place(name: "三重", detail: "", lat: 25.0620, lon: 121.4880)]
        guard let r = try? Router.shared.route(a, goals[0].at, via: []) else { say("✗ 算不出路線"); return }
        let rate = m.rate
        m.meter = k; m.answers = []; m.delay = 1; m.key = true; m.plugged = true; m.rival = false; m.rate = 18000; feeding = true; v.forceNight = false
        v.start(r, goals[0], sim: false)
        guard var t = v.road else { say("✗ 開不起來"); return }
        var s = 0.0, to = 0
        /// 騎 1 秒
        func ride(_ sp: Double = 9) async {
            if let n = v.road, n !== t { t = n; s = v.place.pos }
            s = min(t.total - 150, s + sp)
            v.got(Fix(at: t.point(s), acc: 6, speed: sp, course: sp > 1 ? t.heading(max(0, s - 4), s + 1) : nil, time: Date().timeIntervalSinceReferenceDate))
            await nap(1)
        }
        /// 換目的地，等到換好路線（最多 8 秒）
        func swap() async {
            let was = v.road, t0 = Date()
            to = 1 - to; v.change(goals[to], [], skipped: 0, avoid: [])
            while v.road === was, -t0.timeIntervalSinceNow < 8 { await nap(0.05) }
        }
        func enough() async { if t.total - s < 500 { await swap(); for _ in 0..<12 { await ride() } } }      // 快到了就換一個，才不會騎完
        _ = await until(90, "儀表導航中") { k.phase == .running }
        m.drive(true)
        for i in 0..<5 {
            for _ in 0..<12 { await ride() }
            let b = m.bare
            await swap()
            for _ in 0..<i { await ride() }
            stall(5)
            for _ in 0..<9 { await ride() }
            check(m.bare == b, "換路線後 \(i) 秒，App 卡住 5 秒：原廠箭頭 \(m.bare - b) 次")
        }
        for _ in 0..<3 {
            for _ in 0..<12 { await ride() }
            let b = m.bare
            m.refuse = 1; await swap()
            for _ in 0..<9 { await ride() }
            check(m.refuse == 0 && m.bare == b, "換路線後有一張圖沒傳好：原廠箭頭 \(m.bare - b) 次")
        }
        var n = 0, t1 = Date()
        while n < 4, -t1.timeIntervalSinceNow < 400 {
            await enough()
            let was = t, i = t.shown(v.place.pos - 4), b = m.bare
            await ride()
            guard v.road === was, t.shown(v.place.pos - 4) != i else { continue }
            n += 1; stall(5)
            for _ in 0..<8 { await ride() }
            check(m.bare == b, "剛過路口，App 卡住 5 秒：原廠箭頭 \(m.bare - b) 次")
        }
        // 停在路口前斷線再接上，第一張圖一到就騎過去；一半是接上馬上換路線
        for q in 0..<6 {
            await enough()
            t1 = Date()
            if q % 2 == 0 {
                let i = t.shown(s + 30), at = t.turns[i].s - 25, was = t
                while t === was, s < at, -t1.timeIntervalSinceNow < 200 { await ride(min(9, max(1, at - s))) }
            } else { for _ in 0..<6 { await ride() } }
            m.drive(false); m.plug(false)
            for _ in 0..<4 { await ride(0) }
            m.plug(true)
            t1 = Date()
            while !(k.phase == .running && m.turnPic != nil), -t1.timeIntervalSinceNow < 40 { await ride(0) }
            let b = m.bare
            m.drive(true)
            if q % 2 == 1 { await swap() }
            for _ in 0..<9 { await ride() }
            // 剛接上 2 秒就換路線、傳圖又最慢：連「換路線中」的卡片都還沒傳，新的圖差一點點才到，會閃一下（已知，最多 2 次更新）
            check(m.bare - b <= (q % 2 == 0 ? 0 : 2), "停紅燈時重新接上，第一張圖一到就\(q % 2 == 0 ? "過路口" : "換路線")：原廠箭頭 \(m.bare - b) 次")
        }
        m.rate = rate; v.forceNight = nil; feeding = false; m.drive(false)
        await quit(v)
        m.clear()
    }

    /// 連線不正常：剛轉 ON 一直斷、開了通道沒資料、悄悄斷線、重連沒通知、沒按同意
    @MainActor static func link(_ v: Navigator) async {
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45), goal = Place(name: "林口", detail: "", lat: 25.0777, lon: 121.3917)
        guard let r = try? Router.shared.route(a, goal.at, via: []) else { say("✗ 算不出路線"); return }
        let m = FakeMeter.shared, k = v.meter, t = Track(r)
        m.meter = k; m.answers = []; m.key = true; feeding = true; dark(true)
        var s = 0.0
        /// 一邊騎一邊等，回幾秒做到；沒做到回 nil
        func ride(_ most: Double, _ ok: () -> Bool) async -> Double? {
            let t0 = Date()
            while -t0.timeIntervalSinceNow < most {
                if ok() { return -t0.timeIntervalSinceNow }
                s = min(t.total - 200, s + 9)
                v.got(Fix(at: t.point(s), acc: 6, speed: 9, course: t.heading(s - 4, s + 4), time: Date().timeIntervalSinceReferenceDate)); await nap(1)
            }
            return nil
        }
        func say2(_ n: String, _ x: Double?, _ most: Double, _ more: String = "") { say("\((x ?? 999) <= most ? "◯" : "✗") \(n)：\(x.map { String(format: "%.0f 秒接上", $0) } ?? "沒接上，\(k.phase.text)")\(more)") }
        // 12/25 手機實測：室內 iPhone 不給速度，車速不能停在進去以前的數字
        var fo = Follower(t), off = 0, zz = Rnd()
        for i in 0..<20 { _ = fo.feed(Fix(at: t.point(Double(i) * 8), acc: 5, speed: 8, course: t.heading(Double(i) * 8, Double(i) * 8 + 4), time: Double(i))) }
        let p0 = t.point(160), v0 = fo.speed
        for i in 0..<40 where fo.feed(Fix(at: .init(latitude: p0.latitude + zz.gauss(4) / 110570, longitude: p0.longitude + zz.gauss(4) / 101000), acc: 20, speed: -1, course: nil, time: 20 + Double(i) * 4)) == .off { off += 1 }
        say(String(format: "%@ 室內沒有速度：車速從 %.1f 變成 %.1f，誤判 %d 次", fo.speed < 1.5 && off == 0 ? "◯" : "✗", v0, fo.speed, off))
        // 正在等「同意」時通道被關掉，重連以後才收到剛才那次的「同意」
        m.plug(false); m.boot = [3.4]; m.delay = 3
        v.start(r, goal, sim: false); _ = await ride(3) { false }; m.plug(true)
        let e0 = m.errors
        say2("等同意時斷線，同意晚到", await ride(60) { k.phase == .running }, 32, "，封包錯誤 \(m.errors - e0) 次")
        _ = await ride(6) { false }
        v.stop(); _ = await until(30, "收尾") { k.phase == .idle && m.clean }; v.close(); await nap(2); m.plug(false); s = 0
        // 連上以後通道開了又被關 3 次（12/24 實車那 8 次，後來查出是官方 App 在搶，見 rival）
        m.plugged = false; m.boot = [2.2, 1.9, 1.5]; m.delay = 2.2
        v.start(r, goal, sim: false)
        _ = await ride(5) { false }
        m.plug(true); let n0 = m.asks
        say2("剛轉 ON 通道斷 3 次", await ride(90) { k.phase == .running }, 45, "，詢問 \(m.asks - n0) 次")
        _ = await ride(12) { false }
        let o = m.opens; m.freeze()
        _ = await ride(3) { false }
        say2("悄悄斷線，系統沒通知", await ride(120) { m.opens > o && k.phase == .running }, 75)
        _ = await ride(25) { false }
        let o2 = m.opens; m.swapLink()
        say2("悄悄斷線又連上，只有編號換了", await ride(120) { m.opens > o2 && k.phase == .running }, 40)
        _ = await ride(12) { false }
        m.deaf = 3; m.plug(false); _ = await ride(4) { false }; m.plug(true)
        say2("重連後開了通道卻收不到資料 3 次", await ride(120) { k.phase == .running }, 60)
        _ = await ride(12) { false }
        m.answers = [10, 10, 0]; m.plug(false); _ = await ride(4) { false }; m.plug(true)
        say2("騎車中重連，前兩次沒按到同意", await ride(150) { k.phase == .running }, 60)
        // 熄火很久，藍牙斷了，發動再接回
        _ = await ride(12) { false }
        m.turnKey(false); await nap(6); m.plug(false); await nap(20); m.boot = [1.5, 1.0, 0.6]; m.key = true; m.plug(true)
        say2("熄火、斷線、再發動（通道又斷 3 次）", await ride(90) { k.phase == .running }, 50)
        // 午休：熄火、斷線，發動後系統沒通知、清單也沒更新
        _ = await ride(12) { false }
        m.turnKey(false); await nap(4); m.plug(false); await nap(70); m.key = true; m.hidden = true; m.plugged = true
        let r0 = m.refreshes
        say2("午休後發動，系統沒說儀表連上了", await ride(90) { k.phase == .running }, 45, "，重新要了 \(m.refreshes - r0) 次清單")
        // 系統突然不給定位
        _ = await ride(12) { false }
        await nap(36)
        say("\(k.book.lines.contains { $0.contains("重新請系統給") } ? "◯" : "✗") 騎車中 30 秒沒有定位，會重新請系統給；背景定位\(v.held ? "" : "沒")開著")
        _ = await ride(40) { false }
        say("\(k.phase == .running ? "◯" : "✗") 之後 40 秒都沒有亂斷：\(k.phase.text)；一共開通道 \(m.opens) 次、詢問 \(m.asks) 次")
        m.report("連線")
        v.stop(); _ = await until(30, "收尾") { k.phase == .idle && m.clean }
        say("\(v.held ? "✗" : "◯") 結束以後不再佔用背景定位")
        // 儀表一直沒按同意，就熄火走人：定位也要調粗，不能一直用最準的耗電
        v.close(); await nap(2); m.plug(false)
        m.answers = [10, 10, 10, 10, 10, 10]; m.delay = 1; m.boot = []; m.key = true
        v.start(r, goal, sim: false); m.plug(true)
        _ = await until(60, "沒人按同意") { if case .failed = k.phase { return true }; return false }
        m.turnKey(false); await nap(5); m.plug(false)
        let z0 = Date()
        while v.fine, -z0.timeIntervalSinceNow < 240 { v.got(Fix(at: t.point(0), acc: 20, speed: -1, course: nil, time: Date().timeIntervalSinceReferenceDate)); await nap(4) }
        say("\(v.fine ? "✗" : "◯") 沒按同意就熄火離開：\(v.fine ? "一直沒" : String(format: "斷線 %.0f 秒後", -z0.timeIntervalSinceNow))進省電")
        // 回來發動、這次有按同意：定位要調回最準
        m.answers = []; m.key = true; m.plug(true)
        _ = await until(60, "回來再接上") { k.phase == .running }; await nap(2)
        say("\(v.fine ? "◯" : "✗") 回來發動：定位\(v.fine ? "調回最準" : "還是粗的")，\(k.phase.text)")
        v.stop(); _ = await until(30, "收尾") { k.phase == .idle && m.clean }
        let d = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rot"), n = d.appendingPathComponent("n"), o3 = d.appendingPathComponent("o")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        func put(_ a: String?, _ b: String?) -> String {
            for (u, x) in [(n, a), (o3, b)] { try? FileManager.default.removeItem(at: u); if let x { try? x.write(to: u, atomically: true, encoding: .utf8) } }
            LogBook.turn(n, o3)
            return ((try? String(contentsOf: o3, encoding: .utf8)) ?? "無") + (FileManager.default.fileExists(atPath: n.path) ? "+" : "")
        }
        let ro = "▶️ 開始導航 A", rn = "▶️ 開始導航 B", got = [put(nil, nil), put("看看", nil), put("看看", ro), put(rn, ro), put(rn, "看看")]
        say("\(got == ["無", "看看", ro, rn, rn] ? "◯" : "✗") 上一次的紀錄不會被只是打開看看蓋掉：\(got)")
        say("App 紀錄：" + k.book.lines.filter { $0.contains("關閉通道") || $0.contains("⚠️") }.suffix(24).map { String($0.dropFirst(0).prefix(70)) }.joined(separator: "⏎"))
        v.close(); await nap(2); m.delay = 1; feeding = false; dark(false)
    }

    /// 沙灘時鐘頁：第一次裝、換里程、儀表不讓裝、斷線、熄火、導航結束自動換
    @MainActor static func clock(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter, c = k.clock, iso = ISO8601DateFormatter()
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)"); if !ok { for l in k.book.lines.suffix(24) { say("　　" + l.prefix(140)) } } }
        m.meter = k; m.answers = []; m.boot = []; m.key = true; m.delay = 1; m.odo = 24049; m.pageJump = true; m.pageSlow = 1.5; m.pageOffSay = nil
        c.auto = true; c.dayFirst = false; c.gone()
        // 預覽：不同里程、天空、日期
        var pics: [UIImage] = [], slow = 0.0, most = 0
        for (i, x) in [(24049, "2026-12-26T21:36:00+08:00", false), (24187, "2027-01-04T07:58:00+08:00", false), (25310, "2027-02-11T14:20:00+08:00", true), (101_234, "2027-10-30T18:45:00+08:00", false), (7, "2027-05-05T11:11:00+08:00", true), (999_999, "2027-08-28T00:00:00+08:00", false)].enumerated() {
            let t = Date()
            if let u = ClockPage.preview(x.0, i * 2 % 12, iso.date(from: x.1)!, dayFirst: x.2) { pics.append(u) }
            slow = max(slow, -t.timeIntervalSinceNow)
        }
        for i in 0..<(ClockPage.info?.skies ?? 0) { most = max(most, ClockPage.background(888_888, i).map { ClockPage.jpeg($0).count } ?? 999_999) }
        check(pics.count == 6 && most <= ClockPage.limit, String(format: "時鐘頁預覽 %d 張，最慢 %.0f 毫秒；底圖最大 %.1f KB（上限 %.1f）", pics.count, slow * 1000, Double(most) / 1024, Double(ClockPage.limit) / 1024))
        func sheet(_ v: [UIImage], _ cols: Int) -> Data {
            let f = UIGraphicsImageRendererFormat(); f.scale = 1
            return UIGraphicsImageRenderer(size: CGSize(width: cols * 490, height: (v.count + cols - 1) / cols * 490), format: f).jpegData(withCompressionQuality: 0.8) { x in
                UIColor.black.setFill(); x.cgContext.fill(CGRect(x: 0, y: 0, width: 5000, height: 5000))
                for (i, u) in v.enumerated() {
                    let r = CGRect(x: i % cols * 490 + 5, y: i / cols * 490 + 5, width: 480, height: 480)
                    x.cgContext.saveGState(); x.cgContext.addEllipse(in: r); x.cgContext.clip(); u.draw(in: r); x.cgContext.restoreGState()
                }
            }
        }
        // 還沒連線就按「裝進儀表」；第一次就被拒絕：不能把原本的時鐘頁刪掉
        m.plug(false); await nap(1); m.screen = 0; m.page = 0; m.plug(true); await nap(1)
        var e0 = m.errors, n0 = m.pageNew, h0 = m.pageHad, t0 = Date()
        func reset() { e0 = m.errors; n0 = m.pageNew; h0 = m.pageHad; t0 = Date() }
        let z0 = m.pageGone; m.pageSay = [3]
        var ok = await k.installClock("測試")
        check(!ok && m.pageGone == z0 && !c.on && !c.half && c.bad.contains("不支援"), "第一次就被拒絕：說「\(c.bad)」，沒有動原本的時鐘頁")
        reset(); ok = await k.installClock("測試")
        check(ok && m.errors == e0 && m.pageNew - n0 == 42 && m.clockFiles.count == 42 && c.on && !c.half && c.km == 24049 && c.jump == 1, "第一次裝：\(String(format: "%.0f", -t0.timeIntervalSinceNow)) 秒，傳 \(m.pageNew - n0) 個檔、\(m.clockFiles.values.reduce(0) { $0 + $1.count } / 1024) KB，里程 \(c.km)，自己跳到時鐘頁 \(c.jump == 1)")
        let first = ["2026-12-26T21:36:00+08:00", "2027-02-05T10:09:00+08:00"].compactMap { m.clockPicture(iso.date(from: $0)!) }
        // 換里程：只要傳底圖和設定檔
        m.odo = 24187; m.pageJump = false; m.screen = 0; m.flip(0); await nap(0.5); reset()
        ok = await k.installClock("測試")
        check(ok && m.errors == e0 && m.pageNew - n0 == 2 && m.pageHad - h0 == 40 && c.km == 24187 && c.jump == 2, "換里程：\(String(format: "%.0f", -t0.timeIntervalSinceNow)) 秒，只傳 \(m.pageNew - n0) 個檔，其他 \(m.pageHad - h0) 個儀表說有了；這次儀表沒有自己跳頁，記成 \(c.jump)")
        m.pageJump = true
        if let u = m.clockPicture(iso.date(from: "2026-12-27T08:24:00+08:00")!) { save("clock", sheet(first + [u] + pics, 3)) }
        // 同一張再裝：儀表說已經有了
        c.force = c.sky; reset(); ok = await k.installClock("測試"); c.force = nil
        check(ok && m.errors == e0 && m.pageNew == n0, "同一張再裝一次：儀表說有了，不用傳")
        // 日期換成 26 Dec
        c.dayFirst = true; reset(); ok = await k.installClock("測試")
        check(ok && m.errors == e0 && m.pageNew - n0 == 14, "日期改成 26 Dec：傳 \(m.pageNew - n0) 個檔"); c.dayFirst = false
        // 儀表還在忙、放不下、車在動、一段沒收到
        reset(); m.pageSay = [5, 13]; ok = await k.installClock("測試")
        check(ok && m.errors == e0 && m.pageGone == 0, "儀表先回 5、13：等一下再問就裝好，沒有亂刪")
        reset(); m.pageSay = [1]; ok = await k.installClock("測試")
        check(ok && m.errors == e0 && m.pageGone == 2 && m.pageNew - n0 == 42, "儀表說放不下：先拿掉舊的，重裝 \(m.pageNew - n0) 個檔")
        m.drive(true); await nap(0.5); reset(); let a0 = m.pageTries; ok = await k.installClock("測試")
        check(!ok && m.errors == e0 && m.pageTries == a0 && c.bad.contains("停著") && c.on, "車在動：不裝，說「\(c.bad)」"); m.drive(false); await nap(0.5)
        reset(); m.pageBad = 1; ok = await k.installClock("測試")
        check(ok && m.errors == e0 && !c.half, "底圖有一段儀表說不行：收掉、拿掉舊的、重裝成功")
        // 儀表 4 秒就自己收掉任務（別人的儀表 10 到 15 秒）：接著裝，已經進去的不用重傳
        await k.removeClock(); reset(); m.pageWindow = 4; m.rate = 20_000; let d0 = m.pageDrops; ok = await k.installClock("測試"); m.pageWindow = 999; m.rate = 60_000
        check(ok && m.errors == e0 && m.pageDrops > d0 && !m.broken, "儀表 4 秒就收掉任務：接著裝 \(m.pageDrops - d0) 次才裝完，共 \(String(format: "%.0f", -t0.timeIntervalSinceNow)) 秒、傳 \(m.pageNew - n0) 個檔")
        // 一直說不行：最後把沒裝完的拿掉，不要留一頁壞的
        reset(); m.pageSay = [2, 2, 2]; ok = await k.installClock("測試")
        check(!ok && m.errors == e0 && c.bad.contains("不讓裝"), "一直不讓裝：說「\(c.bad)」"); m.pageSay = []
        // 傳到一半斷線：接回來從斷的地方接著傳
        c.force = 4; reset(); m.pageCut = 1; ok = await k.installClock("測試")
        let half = !ok && c.half && m.broken
        await nap(1); m.plug(true); await nap(1); await k.sync(); await k.refreshClock("校時"); c.force = nil
        check(half && c.on && !c.half && m.errors == e0 && !m.broken && k.book.lines.suffix(80).contains { $0.contains("接著上次的") }, "傳到一半斷線：記成沒裝完，連上按校時就自動補裝，從斷的地方接著傳")
        // 裝到一半熄火：儀表還醒著，繼續傳完
        reset(); m.pageOff = 1; ok = await k.installClock("測試")
        check(ok && m.errors == e0 && k.key == false, "裝到一半鑰匙轉 OFF：儀表還有回應就把它裝完"); m.turnKey(true); await nap(1)
        // 里程沒變，按校時不用重裝
        reset(); let a1 = m.pageTries; await k.sync(); await k.refreshClock("校時")
        check(m.pageTries == a1, "里程沒變，按校時不會重裝")
        // 導航結束自動換；結束後馬上又開始，等換完再導航
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45), goal = Place(name: "林口", detail: "", lat: 25.0777, lon: 121.3917)
        guard let r = try? Router.shared.route(a, goal.at, via: []) else { say("✗ 算不出路線"); return }
        let t = Track(r)
        feeding = true
        func ride(_ most: Double, _ f: () -> Bool) async -> Bool {
            let t0 = Date()
            while -t0.timeIntervalSinceNow < most {
                if f() { return true }
                v.got(Fix(at: t.point(20), acc: 6, speed: 0, course: nil, time: Date().timeIntervalSinceReferenceDate)); await nap(0.5)
            }
            return false
        }
        c.jump = 0; reset(); v.start(r, goal, sim: false)
        ok = await ride(40) { k.phase == .running && k.navCount > 5 }
        m.odo = 24190; t0 = Date(); v.stop()
        let up = await until(40, "導航結束換里程") { c.km == 24190 && !k.paging }
        check(ok && up && m.errors == e0 && m.pageNew - n0 == 2 && m.screen == 16 && c.jump == 1, "導航結束自動換里程：\(String(format: "%.0f", -t0.timeIntervalSinceNow)) 秒後好了，儀表在時鐘頁")
        v.close(); await nap(1); reset()
        v.start(r, goal, sim: false); ok = await ride(40) { k.phase == .running && k.navCount > 5 }
        m.odo = 24195; v.stop(); let on = await until(15, "開始換里程") { k.paging }
        v.close(); await nap(0.3); v.start(r, goal, sim: false)
        let go = await ride(60) { k.phase == .running && k.navCount > 5 }
        check(ok && on && go && m.errors == e0 && c.km == 24195 && !c.half, "換到一半又開始導航：先換完，再接著導航")
        // 熄火以後才結束：儀表收的話照換；不收（回 5）或不理人，就維持舊的，不能把頁面弄壞
        m.turnKey(false); await nap(2); m.odo = 24200; let o1 = m.pageOffs, g1 = m.pageGone; v.stop(); _ = await until(40, "收尾") { k.phase == .idle && !k.paging && c.km == 24200 }
        check(m.pageOffs == o1 + 1 && c.km == 24200 && m.pageGone == g1 && m.errors == e0, "熄火以後才結束，儀表收的話：照換成 \(c.km)")
        v.close(); m.turnKey(true); await nap(1)
        for (say1, n) in [(5, "回 5"), (-1, "不理人")] {
            v.start(r, goal, sim: false); _ = await ride(40) { k.phase == .running && k.navCount > 3 }
            m.turnKey(false); await nap(2); m.odo += 5; m.pageOffSay = say1; let id = m.clockID, was = c.km, g2 = m.pageGone; t0 = Date()
            v.stop(); await nap(2); _ = await until(40, "收尾") { k.phase == .idle && !k.paging }
            check(m.clockID == id && c.km == was && m.pageGone == g2 && !c.half && c.bad.isEmpty && m.errors == e0, "熄火以後儀表\(n)：\(Int(-t0.timeIntervalSinceNow)) 秒後放棄，原本那一頁還在，畫面上不跳錯誤")
            v.close(); m.pageOffSay = nil; m.turnKey(true); await nap(1)
        }
        await k.sync(); await k.refreshClock("校時")
        check(c.km == m.odo && m.errors == e0, "發動後按校時：補換成 \(c.km)")
        // 騎到一半熄火幾秒：先換好；換到一半又發動，換完馬上問同意；之後結束導航不用再換一次
        Meter.offWait = 3; m.pageSlow = 4; m.odo += 7
        v.start(r, goal, sim: false); _ = await ride(40) { k.phase == .running && k.navCount > 3 }
        let a4 = m.asks, o4 = m.pageOffs; m.turnKey(false)
        let began = await until(12, "熄火後開始換") { k.paging }; await nap(1.5); m.turnKey(true); t0 = Date()
        let back = await ride(40) { k.phase == .running && k.navCount > 3 }
        check(began && back && m.pageOffs == o4 + 1 && c.km == m.odo && !c.half && m.asks == a4 + 1 && m.errors == e0, "騎到一半熄火：先換好里程 \(c.km)，換到一半又發動，\(Int(-t0.timeIntervalSinceNow)) 秒後接回導航")
        Meter.offWait = 15; m.pageSlow = 1.5; let a5 = m.pageTries
        v.stop(); _ = await until(20, "收尾") { k.phase == .idle }; await nap(1); v.close()
        check(m.pageTries == a5, "里程沒再變，結束導航就不用再換一次")
        // 剛轉 ON 的頭幾秒里程是 0：等到有數字，不能畫成 0
        m.plug(false); await nap(1); m.odo += 3; m.odoLate = 4; m.plug(true); await nap(1); ok = await k.installClock("手動")
        check(ok && c.km == m.odo && m.errors == e0, "剛轉 ON 儀表先回 0 公里：等到有數字才換成 \(c.km)")
        // 換到一半起步：不要整頁拿掉，停下來自己接著裝
        m.odo += 4; m.pageRoll = 2; let g5 = m.pageGone; reset(); ok = await k.installClock("測試")
        let kept = !ok && c.half && m.pageGone == g5 && c.bad.contains("停下來"); await nap(6); let calmly = m.pageGone == g5 && c.half; m.drive(false)
        _ = await until(40, "停下來接著裝") { !c.half && !k.paging }
        check(kept && calmly && c.km == m.odo && m.pageGone == g5 && m.errors == e0, "換到一半起步：說「車子動了」，沒有拿掉；停下來自己接著裝好 \(c.km)")
        // 到了以後按「結束導航」：只關畫面，不要再收尾、再換一次
        m.odo += 6; v.start(r, goal, sim: false); _ = await ride(40) { k.phase == .running && k.navCount > 3 }
        let z = t.total
        for _ in 0..<12 where !v.done { v.got(Fix(at: t.point(z), acc: 6, speed: 0, course: nil, time: Date().timeIntervalSinceReferenceDate)); await nap(1) }
        if v.done { _ = await until(40, "到達後換好") { c.km == m.odo && !k.paging && k.phase == .idle }; let a6 = m.pageTries; v.stop(); await nap(3); check(m.pageTries == a6 && !v.on, "到達以後再按結束：只關畫面，沒有再換一次") } else { say("（這段沒有走到到達，跳過）"); v.stop(); _ = await until(40, "收尾") { k.phase == .idle && !k.paging } }
        v.close(); await nap(1)
        // 關掉自動；裝到一半按開始導航
        c.auto = false; m.odo = 24310; v.start(r, goal, sim: false); _ = await ride(40) { k.phase == .running && k.navCount > 3 }; let a3 = m.pageTries
        v.stop(); _ = await until(20, "收尾") { k.phase == .idle }; await nap(1); v.close()
        check(m.pageTries == a3, "關掉自動更新：導航結束不換"); c.auto = true
        reset(); Task { await k.installClock("測試") }; _ = await until(10, "開始裝") { k.paging }; await nap(0.5)
        v.start(r, goal, sim: false); let seen = await ride(20) { k.phase == .page }, run = await ride(60) { k.phase == .running && k.navCount > 3 }
        check(seen && run && c.km == 24310 && m.errors == e0, "裝到一半按開始導航：先說「\(Meter.Phase.page.text)」，裝完才導航")
        v.stop(); _ = await until(40, "收尾") { k.phase == .idle && !k.paging }; v.close(); await nap(1)
        // 畫面
        if let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first {
            for (n, x) in [("33meter", AnyView(MeterTab(m: k))), ("34clock", AnyView(ClockSheet(m: k, c: c)))] {
                let h = UIHostingController(rootView: x); h.modalPresentationStyle = .overFullScreen      // 用 fullScreen 的話，後面的首頁會重新出現、又跑一次測試
                root.present(h, animated: false); await nap(2.5); await shot(n)
                if n == "34clock" { m.pageSlow = 6; Task { await k.installClock("測試") }; await nap(2.2); await shot("35busy"); _ = await until(40, "裝完") { !k.paging }; m.pageSlow = 1.5; m.turnKey(false); await nap(1); _ = await k.installClock("手動"); await nap(1); await shot("36bad"); m.turnKey(true); await nap(1) }
                h.dismiss(animated: false); await nap(1)
            }
        }
        reset(); let g0 = m.pageGone; await k.removeClock()
        check(!c.on && !c.half && m.clockID == nil && m.pageGone == g0 + 1 && m.errors == e0, "從儀表拿掉")
        say("時鐘頁的紀錄：" + k.book.lines.filter { $0.contains("🕰") || $0.contains("時鐘頁") }.suffix(14).joined(separator: "⏎"))
        m.report("時鐘頁"); m.odo = 24049; c.jump = 0; feeding = false
    }

    // MARK: 封閉、下雨、改路線
    /// 會移動的雨：十幾團，半徑 3 到 12 公里，每 10 分鐘一張
    static func storm(_ now: Double = Date().timeIntervalSince1970) -> [Rain.Frame] {
        let t = (now / 600).rounded(.down) * 600 - 120
        return [t, t - 600].map { x -> Rain.Frame in
            var z = Rnd(s: 0x5DEECE66D ^ UInt64(now / 86400)), w = [Bool](repeating: false, count: Rain.side * Rain.side)
            for _ in 0..<20 { _ = z.next() }
            for _ in 0..<16 {
                let la = 22.3 + 2.9 * z.next(), lo = 120.1 + 1.6 * z.next(), r = 3 + 9 * z.next(), h = (x.truncatingRemainder(dividingBy: 86400)) / 3600
                blob(&w, la + 0.12 * sin(h + r), lo + 0.10 * h.truncatingRemainder(dividingBy: 4) - 0.2, r)
            }
            return Rain.Frame(at: x, wet: w)
        }
    }
    /// 在雷達圖上畫一團雨，r 公里
    static func blob(_ w: inout [Bool], _ la: Double, _ lo: Double, _ r: Double) {
        let n = 65536.0, a = sin(la * .pi / 180), up: Double = Foundation.log((1 + a) / (1 - a)) / (4 * Double.pi)
        let x: Double = (lo + 180) / 360 * n - 54272, y: Double = (0.5 - up) * n - 27648, k: Double = r / (0.611 * cos(la * .pi / 180))
        for j in Int(y - k)...Int(y + k) where j >= 0 && j < Rain.side { for i in Int(x - k)...Int(x + k) where i >= 0 && i < Rain.side && hypot(Double(i) - x, Double(j) - y) <= k { w[j * Rain.side + i] = true } }
    }
    /// 沒有雨的雷達圖
    static func dry() -> [Rain.Frame] { [Rain.Frame(at: Date().timeIntervalSince1970 - 60, wet: [Bool](repeating: false, count: Rain.side * Rain.side))] }
    /// 一個點離路線幾公尺
    static func gap(_ l: [CLLocationCoordinate2D], _ p: CLLocationCoordinate2D) -> Double {
        let kx = 111320 * cos(p.latitude * .pi / 180), ky = 110570.0
        var best = 1e9
        for (a, b) in zip(l, l.dropFirst()) {
            let ax = (a.longitude - p.longitude) * kx, ay = (a.latitude - p.latitude) * ky, dx = (b.longitude - a.longitude) * kx, dy = (b.latitude - a.latitude) * ky, q = dx * dx + dy * dy
            let t = q == 0 ? 0 : max(0, min(1, -(ax * dx + ay * dy) / q))
            best = min(best, hypot(ax + t * dx, ay + t * dy))
        }
        return best
    }
    static func file(_ n: String) -> Data? { try? Data(contentsOf: URL(fileURLWithPath: (env["NT_DIR"] ?? "") + "/" + n)) }
    static func sample2() -> Data? { file("control.kml") }
    static func at(_ s: String) -> Date { ISO8601DateFormatter().date(from: s + ":00+08:00") ?? Date() }
    static func sample() -> Data? { try? Data(contentsOf: URL(fileURLWithPath: (env["NT_DIR"] ?? "") + "/pbs.json")) }

    /// 警廣的真實內容（12/28 凌晨抓的）判斷得對不對；真的網站連不連得到
    @MainActor static func roads() async {
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        guard let d = sample(), let now = ISO8601DateFormatter().date(from: "2026-12-28T01:20:00+08:00"), let l = Shut.parse(d, now: now) else { say("✗ 沒有路況樣本"); return }
        let got = l.filter { $0.level == 2 }.map { "\($0.road) \($0.kind)" }.sorted(), slow = l.filter { $0.level == 1 }.map { "\($0.road) \(Int($0.a ?? 0))" }.sorted()
        let ok = got.count == 7 && ["3 全線封閉", "8 夜間封閉", "7 夜間封閉", "17 全線封閉", "1甲 夜間封閉", "20 部分日子不開放"].allSatisfy { got.contains($0) } && got.contains { $0.hasPrefix("14甲") } && slow == ["20 160", "21 132", "7 49", "7 92", "8 141"]
        check(ok, "30 筆真實路況：封閉 \(got.joined(separator: "、"))；要等放行 \(slow.joined(separator: "、"))；其他（過期、只封車道、快速公路、市區）都不列")
        if let x = l.first(where: { $0.road == "3" && $0.level == 2 }) { check(x.title == "台3線 98.9 公里處全線封閉" && (x.end == "到 2027 年 6 月 29 日" || x.end == "到 6 月 29 日"), "寫成「\(x.title)」「\(x.end)」「\(x.text.prefix(30))…」") }
        check(Shut.parse(Data("<html>維護中</html>".utf8)) == nil && Shut.parse(Data("{\"result\":[]}".utf8))?.isEmpty == true, "網站回別的東西、或空的，都不會出錯")
        await shuts2(check)
        // 路線比對：離封閉點多遠、避開多走多少、避開以後有沒有真的繞過去
        func at(_ a: Double, _ b: Double) -> CLLocationCoordinate2D { .init(latitude: a, longitude: b) }
        // 圖上真正的位置：員林一橋在警廣座標的北邊 820 公尺。照座標避開的話，會在錯的地方繞一下又騎回那座橋
        let one = at(24.64079, 120.95562), south = at(23.44789, 120.17013)
        let list: [(String, CLLocationCoordinate2D, CLLocationCoordinate2D, String, CLLocationCoordinate2D?)] = [("北埔→獅潭", at(24.6985, 121.0560), at(24.5410, 120.9180), "3", one), ("新莊→獅潭（長途）", at(25.0360, 121.4500), at(24.5410, 120.9180), "3", one), ("東石→布袋", at(23.4590, 120.1530), at(23.3780, 120.1660), "17", south), ("迴龍→桃園", at(25.0215, 121.4115), at(24.9890, 121.3140), "1甲", nil), ("天祥→太魯閣", at(24.1820, 121.4950), at(24.1590, 121.6220), "8", nil)]
        for (n, a, b, road, real) in list {
            guard let r = try? Router.shared.route(a, b) else { say("✗ \(n) 算不出來"); continue }
            let t = Date(), h = Router.shared.hits(r, l.filter { $0.level == 2 }), ms = -t.timeIntervalSinceNow * 1000
            guard let x = h.first(where: { $0.shut.road == road }) else { check(false, "\(n)：沒比對到台\(road)線的封閉"); continue }
            let t1 = Date()
            var no = x.cut, z = try? Router.shared.route(a, b, avoid: no), rounds = 1      // 跟 Planner.around 一樣：避了還碰得到就再加，最多 5 次
            while rounds < 5, let y = z, case let more = Router.shared.hits(y, [x.shut]), !more.isEmpty { no += more.flatMap(\.cut); z = try? Router.shared.route(a, b, avoid: no); rounds += 1 }
            let m1 = -t1.timeIntervalSinceNow * 1000, still = z.map { Router.shared.hits($0, [x.shut]).count } ?? -1
            let was = real.map { gap(r.line, $0) } ?? 0, now = real.flatMap { q in z.map { gap($0.line, q) } } ?? 99, more = z.map { $0.km - r.km } ?? 999
            check(road == "8" ? still != 0 : still == 0 && x.exact == (real != nil) && was < 8 && now > 8 && more < 3, String(format: "%@：在第 %.1f 公里碰到%@（%@，%d 段，比對 %.0f 毫秒）；避開後 %@", n, x.s / 1000, x.shut.title, x.exact ? "知道是哪座橋" : x.sure ? "照里程牌" : "可能", x.cut.count, ms, z == nil ? "沒有路" : String(format: "多 %.1f 公里、%.0f 秒，離那座橋 %.0f 公尺，還碰到 %d 處，算了 %.0f 毫秒", more, z!.seconds - r.seconds, now, still, m1)))
        }
        // 避開時一定挑最短的：和電腦版 plan.near() 同一個答案
        let shy: [(String, CLLocationCoordinate2D, CLLocationCoordinate2D, CLLocationCoordinate2D, Double)] = [("新莊→台北車站", at(25.0360, 121.4500), at(25.0478, 121.5170), at(25.051626, 121.484546), 9.231), ("板橋→港墘", at(25.0143, 121.4637), at(25.0800, 121.5752), at(25.064284, 121.508812), 16.467),
                                                                                                                       ("桃園→新竹", at(24.9890, 121.3130), at(24.8016, 120.9717), at(24.902521, 121.124836), 47.765), ("台中→豐原", at(24.1369, 120.6869), at(24.2543, 120.7236), at(24.193002, 120.702549), 14.895)]
        for (n, a, b, no, want) in shy {
            let z = try? Router.shared.route(a, b, avoid: [no])
            check(abs((z?.km ?? 999) - want) < 0.02, String(format: "避開後最短 %@：%.3f 公里（電腦版 %.3f），算了 %d 毫秒", n, z?.km ?? 0, want, z?.ms ?? 0))
        }
        // 長途：1.0.7 的設定在中段不看小一點的路，宜蘭到台東會繞武嶺和西部
        let far: [(String, CLLocationCoordinate2D, CLLocationCoordinate2D, Double)] = [("宜蘭→台東", at(24.7543, 121.7583), at(22.7930, 121.1230), 330.0), ("新莊→虎尾", at(25.0360, 121.4500), at(23.7080, 120.4320), 240), ("新竹→高雄", at(24.8018, 120.9716), at(22.6394, 120.3022), 330), ("台南→高雄", at(22.9971, 120.2126), at(22.6394, 120.3022), 47)]
        for (n, a, b, most) in far {
            let r = try? Router.shared.route(a, b)
            check((r?.km ?? 999) < most, "\(n)：\(r.map { "\(kmText($0.km))、\(minText($0.minutes))、\($0.turnCount) 個彎，算了 \($0.ms) 毫秒" } ?? "算不出來")")
        }
        // 1.0.11 起「彎少和距離取平衡」：和電腦版 plan.best() 同一個答案（公共地點，跟 Google 機車模式比過的那 13 條）
        let even: [(String, Double, Double, Double, Double, Double)] = [("新莊→台北車站", 25.036, 121.45, 25.0478, 121.517, 8.843), ("板橋→港墘", 25.0137, 121.4637, 25.08, 121.575, 17.349), ("新莊→淡水老街", 25.036, 121.45, 25.1697, 121.4395, 18.533), ("新莊→桃園車站", 25.036, 121.45, 24.9893, 121.3135, 15.923), ("板橋→三峽老街", 25.0137, 121.4637, 24.9335, 121.3705, 15.556), ("台北車站→基隆廟口", 25.0478, 121.517, 25.1286, 121.7437, 28.556), ("新莊→九份", 25.036, 121.45, 25.1097, 121.8452, 49.730), ("新莊→大溪老街", 25.036, 121.45, 24.8846, 121.2878, 28.574), ("桃園→新竹", 24.9893, 121.3135, 24.8016, 120.9717, 46.183), ("台中→豐原", 24.1369, 120.685, 24.2544, 120.7232, 14.177), ("台中→日月潭", 24.1369, 120.685, 23.865, 120.911, 63.088), ("新莊→宜蘭", 25.036, 121.45, 24.7547, 121.7583, 85.017), ("台南→高雄", 22.9971, 120.2127, 22.6394, 120.3021, 44.785)]
        for (n, a, b, c, d, want) in even {
            let r = try? Router.shared.route(at(a, b), at(c, d))
            check(abs((r?.km ?? 999) - want) < 0.02, String(format: "平衡 %@：%.1f 公里（電腦版 %.1f）、%d 個彎，算了 %d 毫秒", n, r?.km ?? 0, want, r?.turnCount ?? 0, r?.ms ?? 0))
        }
        // 旁邊有機慢車道的橋和大路要走機慢車道；中山四路主線機車不能走（12/30 車主和 Google 都確認）
        let lane: [(String, CLLocationCoordinate2D, CLLocationCoordinate2D, Double)] = [("中山四路（小港→三多）", at(22.5642, 120.3527), at(22.6140, 120.3050), 8.959), ("台北大橋（三重→大同）", at(25.0625, 121.4870), at(25.0630, 121.5130), 3.115), ("華江橋（板橋→萬華）", at(25.0290, 121.4720), at(25.0350, 121.5000), 3.878), ("東門陸橋（台南）", at(22.9880, 120.2330), at(22.9860, 120.2050), 4.341)]
        for (n, a, b, want) in lane {
            let r = try? Router.shared.route(a, b), m = r.map { Router.shared.mains($0) } ?? 99
            check(abs((r?.km ?? 999) - want) < 0.02 && m < 0.05, String(format: "走慢車道 %@：%.2f 公里（電腦版 %.2f），騎上主線 %.2f 公里", n, r?.km ?? 0, want, m))
        }
        // 1.0.10 起選幾乎最短的：上限在新舊之間（1.0.9 分別是 6.5、18.0、60.5、73.7 公里），沒生效就會超過
        let near: [(String, CLLocationCoordinate2D, CLLocationCoordinate2D, Double)] = [("港墘→松山車站", at(25.0800, 121.5752), at(25.0493, 121.5780), 5.5), ("台中車站→豐原車站", at(24.1369, 120.6869), at(24.2543, 120.7236), 16.5), ("桃園機場→新竹車站", at(25.0777, 121.2328), at(24.8016, 120.9717), 56), ("台南車站→關子嶺", at(22.9971, 120.2127), at(23.3360, 120.5030), 66)]
        for (n, a, b, most) in near {
            let r = try? Router.shared.route(a, b)
            check((r?.km ?? 999) < most, "幾乎最短 \(n)：\(r.map { "\(kmText($0.km))、\(minText($0.minutes))、\($0.turnCount) 個彎，算了 \($0.ms) 毫秒" } ?? "算不出來")")
        }
        // 算路線會不會突然吃很多記憶體：很多中繼點、到不了的地方、騎車中隨便一個方向重算（12/28 有一版瞬間多吃 300 MB）
        var z = Rnd(), high = mem()
        let spots: [(Double, Double)] = [(25.0777, 121.3917), (25.0640, 121.1960), (24.9890, 121.0130), (24.8770, 121.0540), (24.8045, 120.9655), (24.7640, 120.9110), (24.6125, 120.7865), (24.4890, 120.6780), (24.3455, 120.6235), (24.2690, 120.5600), (24.0785, 120.5490), (24.0570, 120.4320)]
        let m0 = high, t9 = Date(), stops = spots.map { Place(name: "點", detail: "", lat: $0.0, lon: $0.1) }
        let watch = Task.detached { () -> Int in      // 每 5 毫秒看一次，抓得到瞬間的高點
            var top = 0
            while !Task.isCancelled { top = max(top, mem()); usleep(5000) }
            return top
        }
        for i in 0..<3 { _ = try? Router.shared.route(at(25.036, 121.45 + Double(i) * 0.002), at(23.7080, 120.4320), via: stops) }
        _ = try? Router.shared.route(at(25.0478, 121.5170), at(22.6600, 121.4900))
        var took: [Double] = []      // 騎車中重算一次要多久：影響沒照轉以後多久換好
        for i in 0..<60 {
            let a = at(24.95 + 0.15 * z.next(), 121.35 + 0.25 * z.next()), b = i % 3 == 0 ? at(24.80 + 0.2 * z.next(), 121.0 + 0.3 * z.next()) : at(24.95 + 0.15 * z.next(), 121.35 + 0.25 * z.next())
            let t = Date()
            _ = try? Router.shared.again(a, b, heading: 360 * z.next(), speed: 12, strays: i % 4, via: [])
            took.append(-t.timeIntervalSinceNow * 1000)
        }
        took.sort()
        say(String(format: "騎車中重算 60 次：中位 %.0f、九成 %.0f、最慢 %.0f 毫秒", took[30], took[54], took[59]))
        watch.cancel(); high = max(high, await watch.value)
        check(high - m0 < 170 && mem() - m0 < 90, String(format: "算 3 次 12 個中繼點、1 次到不了、60 次隨機方向重算：記憶體 %d MB，瞬間最高 %d，算完 %d，共 %.1f 秒", m0, high, mem(), -t9.timeIntervalSinceNow))
        // 真的上網抓一次（GitHub 的機器在國外，連不到不算錯）
        let old = Roads.stub, wet = Rain.stub
        let old2 = Roads.stub2; Roads.stub2 = nil
        Roads.stub = nil; Rain.stub = nil; Roads.shared.forget(); Rain.shared.forget()
        await Roads.shared.load(most: 25); await Rain.shared.load(most: 20, gap: 0)
        say("真的網站：警廣 \(Roads.shared.fail.isEmpty ? "抓到 \(Roads.shared.list.count) 處" : "沒抓到（\(Roads.shared.fail)）")；雷達圖 \(Rain.shared.fail.isEmpty ? "\(Rain.shared.frames.count) 張，有雨的點 \(Rain.shared.frames.map { f in f.wet.filter { $0 }.count })" : "沒抓到（\(Rain.shared.fail)）")")
        say("真的網站：公路局 \(Roads.shared.control ? "抓到" : "沒抓到")"); Roads.stub2 = old2
        Roads.stub = old; Rain.stub = wet; Roads.shared.forget(); Rain.shared.forget()
    }

    /// 1.0.11：封閉看時段、看方向、公路局的管制清單（12/29 晚上的真實內容，見 map/shut.py）
    @MainActor static func shuts2(_ check: (Bool, String) -> Void) async {
        guard let d = file("pbs2.json"), let c = sample2(), let l = Shut.parse(d, now: at("2026-12-29T22:15")), let k = Shut.control(c) else { check(false, "沒有 12/29 的樣本"); return }
        func show(_ x: Shut) -> String { "\(x.road)@\(Int(x.a ?? 0)) \(x.clock.isEmpty ? "整天" : x.clock) \(x.way)" }
        let got = l.filter { $0.level == 2 }.map(show).sorted()
        let want = ["1丁@7 每天 9:00 到 17:00 0", "1甲@16 每天 22:00 到隔天 6:00 0", "20@105 每週二、四整天，每天 14:00 到隔天 7:00 0", "28@7 每天 8:00 到 17:00 1", "3@98 整天 0", "7@49 每天 18:00 到隔天 8:00 0", "8@114 每天 16:30 到隔天 6:30 0", "8@150 整天 0", "8@167 每天 18:00 到隔天 6:30 0", "9@426 整天 -1"].sorted()
        check(got == want, "12/29 警廣 17 筆：該列的 10 筆都對，封一邊借對向走的不列" + (got == want ? "" : "；拿到 \(got)"))
        let dig = l.filter { $0.level == 0 }.map { "\($0.road)@\(Int($0.a ?? 0)) \($0.kind)" }.sorted()
        let w0 = ["11丙@0 封一邊，借對向車道走", "11@8 只封北上，借對向車道走", "2乙@15 封一邊，借對向車道走", "9@117 只封南下，借對向車道走", "9@225 封部分車道"].sorted()
        check(dig == w0, "過得去的施工：\(dig.joined(separator: "、"))" + (dig == w0 ? "" : "；應該是 \(w0)"))
        let g2 = k.map(show).sorted(), w2 = ["16臨29@0 每天 17:30 到隔天 7:00 0", "20臨105@0 每週二、三、四整天，每天 14:00 到隔天 7:00 0", "20臨105@36 每週二、三、四整天，每天 14:00 到隔天 7:00 0", "21@110 每天 17:30 到隔天 7:00 0", "7@47 每天 18:00 到隔天 8:00 0", "7@49 整天 0", "8臨37@0 整天 0"].sorted()
        check(g2 == w2, "公路局管制 8 筆：列 7 筆，引導慢行過得去的不列" + (g2 == w2 ? "" : "；拿到 \(g2)"))
        let m = Shut.merge(l, k), add = m.dropFirst(l.count).map { "\($0.road)@\(Int($0.a ?? 0))" }.sorted()
        check(add == ["16臨29@0", "21@110", "7@49", "8臨37@0"], "兩份合起來：重複的只留一份，多出 \(add.joined(separator: "、"))")
        check(Shut.control(Data("<html>".utf8)) == nil, "公路局網站回別的東西：不會出錯")
        if let x = l.first(where: { $0.road == "1甲" && $0.level == 2 }) {
            let ok = [("2026-12-29T15:00", false), ("2026-12-29T21:50", false), ("2026-12-29T23:00", true), ("2026-12-30T03:00", true), ("2026-12-30T23:00", false)].allSatisfy { x.busy(at($0.0), at($0.0)) == $0.1 }
            check(ok, "台1甲 12/6–12/29 每晚 10 點到 6 點：白天不算、最後一晚過半夜還算、隔天晚上就不算")
        }
        if let x = l.first(where: { $0.road == "20" && $0.level == 2 }) { check(x.busy(at("2026-12-29T10:00"), at("2026-12-29T10:00")) && !x.busy(at("2026-12-30T10:00"), at("2026-12-30T10:00")), "台20 週二整天封、週三上午可以走") }
        // 真的路線
        func p(_ a: Double, _ b: Double) -> CLLocationCoordinate2D { .init(latitude: a, longitude: b) }
        let keep = Roads.fake
        defer { Roads.fake = keep }
        if let r = try? Router.shared.route(p(23.5930, 120.8830), p(23.4870, 120.8850)) {
            Roads.fake = at("2026-12-30T10:00"); let a = Router.shared.hits(r, m).first { $0.shut.road == "21" }
            Roads.fake = at("2026-12-30T18:00"); let b = Router.shared.hits(r, m).first { $0.shut.road == "21" }
            Roads.fake = at("2026-12-30T16:50"); let c = Router.shared.hits(r, m).first { $0.shut.road == "21" }
            check(a?.clear == true && b?.stop == true && c?.stop == true, "新中橫 \(kmText(r.km))：早上 10 點走過得去，傍晚 6 點會問，4 點 50 分來不及也會問")
            // 臨時便道：圖上沒有編號，只能照公路局附的線比
            let dots = stride(from: r.line.count / 3, to: r.line.count / 2, by: 1).map { [r.line[$0].latitude, r.line[$0].longitude] }
            let t = Shut(road: "99臨1", a: 0, b: 5, lat: dots[0][0], lon: dots[0][1], level: 2, kind: "坍方封閉", until: nil, text: "測試", mod: "", dots: dots)
            let h = Router.shared.hits(r, [t])
            check(h.count == 1 && h[0].cut.count >= 3 && h[0].stop, "便道照公路局的線比對：碰到 \(h.first?.cut.count ?? 0) 點")
        } else { check(false, "新中橫算不出路線") }
        // 只封往東：往西不問
        if let x = l.first(where: { $0.road == "28" && $0.level == 2 }), let e = try? Router.shared.route(p(22.87911, 120.28695), p(22.87862, 120.31089)), let w = try? Router.shared.route(p(22.87862, 120.31089), p(22.87911, 120.28695)) {
            Roads.fake = at("2026-12-30T10:00")
            let a = Router.shared.hits(e, [x]), b = Router.shared.hits(w, [x])
            check(a.first?.stop == true && b.count == 1 && b[0].note && !b[0].stop, "台28 只封往東：往東會問、往西只通知")
            Roads.fake = at("2026-12-30T20:00"); check(!Router.shared.hits(w, [x]).contains(where: \.note), "晚上 8 點經過，沒在施工：不通知")
        } else { check(false, "台28 算不出路線") }
    }

    /// 儀表提醒施工：1 公里前開始、經過時、過了換回來。台1線後龍 111.7–112.3 公里，12/28 白天只封北上
    @MainActor static func dig(_ v: Navigator) async {
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let keep = (Roads.stub, Roads.stub2, Roads.fake, Rain.stub)
        Roads.stub = { sample() }; Roads.stub2 = { sample2() }; Roads.fake = at("2026-12-28T10:00"); Rain.stub = { dry() }; Roads.shared.forget(); Rain.shared.forget()
        await Roads.shared.load(most: 10)
        defer { (Roads.stub, Roads.stub2, Roads.fake, Rain.stub) = keep; Roads.shared.forget(); Rain.shared.forget() }
        guard let r = try? Router.shared.route(.init(latitude: 24.5849, longitude: 120.76784), .init(latitude: 24.62111, longitude: 120.80826)) else { say("✗ 算不出路線"); return }
        let hit = Router.shared.hits(r, Roads.shared.list).first { $0.shut.road == "1" }
        check(hit?.core != nil && hit!.core!.b - hit!.core!.a > 300 && hit!.core!.b - hit!.core!.a < 1000 && hit!.core!.a >= hit!.s, String(format: "公告 0.6 公里，路線上對到第 %.0f 到 %.0f 公尺（多抓的是 %.0f 到 %.0f）", hit?.core?.a ?? 0, hit?.core?.b ?? 0, hit?.s ?? 0, hit?.end ?? 0))
        let m = FakeMeter.shared, k = v.meter
        m.meter = k; m.answers = []; m.key = true; m.plugged = true; m.delay = 1
        v.start(r, Place(name: "後龍", detail: "", lat: 24.62111, lon: 120.80826), sim: true); v.rate = 2
        guard await until(200, "開始", { k.phase == .running && m.lowPic != nil }) else { await quit(v); return }
        check(v.show.dig.isEmpty && k.has.contains { $0.hasPrefix("下-") && !$0.contains("施工") }, "離施工還遠：照常寫幾點到")
        var seen: [String] = [], strips = Set<String>(), blank = 0, shot = false
        let t0 = Date()
        while -t0.timeIntervalSinceNow < 420, v.on, !v.done, seen.isEmpty || !v.show.dig.isEmpty {
            if !v.show.dig.isEmpty, seen.last != v.show.dig { seen.append(v.show.dig) }
            for x in k.has where x.hasPrefix("下-施工") { strips.insert(String(x.dropFirst(4).prefix { $0 != "-" })) }
            if m.lowPic == nil { blank += 1 }
            if !shot, v.show.dig == "800 公尺", strips.contains("800 公尺") { shot = true; v.paused = true; await nap(2); await both("38dig"); v.paused = false }
            await nap(0.1)
        }
        check(seen == ["1 公里", "800 公尺", "600 公尺", "400 公尺", "200 公尺", "施工中"], "一路顯示：\(seen.joined(separator: " → "))")
        check(strips.count >= 4 && strips.contains("施工中") && blank < 5, "儀表下條真的有換：\(strips.sorted().joined(separator: "、"))，空著 \(blank) 次")
        await nap(8)
        check(v.show.dig.isEmpty && !v.show.eta.isEmpty && k.has.contains { $0.hasPrefix("下-\(v.show.eta)") || $0.hasPrefix("下-") && !$0.contains("施工") }, "過了以後換回幾點到（\(v.show.eta)）")
        v.stop(); _ = await until(30, "收尾") { m.clean && k.phase == .idle }
        check(k.book.lines.contains { $0.contains("🔋 結束") }, "結束時有記電量")
        m.report("施工提醒"); v.close(); await nap(1)
        // 每一種字、和雨一起出現也要放得下：拼成一張給人看
        let l = ["1 公里", "800 公尺", "施工中", "等放行"], w = UIGraphicsImageRenderer(size: CGSize(width: 1040, height: 260)).jpegData(withCompressionQuality: 0.9) { c in
            UIColor.gray.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1040, height: 260))
            for (i, x) in l.enumerated() { for j in 0..<3 { UIImage(data: Painter.low("18:20", j == 1 ? "12 分" : "12.5 公里", sky: j == 1 ? 0 : nil, dig: x, night: j == 2))?.draw(at: CGPoint(x: 5 + 260 * i, y: 5 + 85 * j)) } }
        }
        save("dig", w)
    }

    /// 前面有沒有雨：判斷、顯示、消失
    @MainActor static func rain(_ v: Navigator) async {
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        // 配色：雷達圖的顏色對不對
        let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = false; f.preferredRange = .standard
        let cols: [(UInt32, CGFloat, Bool)] = [(0x88DDEE, 1, false), (0x36BAE5, 1, true), (0x005588, 1, true), (0xFFEE00, 1, true), (0xFF4400, 1, true), (0xC10000, 1, true), (0xFFAAFF, 1, true), (0xCEC087, 0.59, false)]
        let pic = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512), format: f).pngData { c in for (i, x) in cols.enumerated() { UIColor(hex: x.0).withAlphaComponent(x.1).setFill(); c.cgContext.fill(CGRect(x: 0, y: i * 50, width: 512, height: 50)) } }
        let q = Rain.tile(pic) ?? [], read = cols.indices.map { q.count == 512 * 512 && q[($0 * 50 + 25) * 512 + 100] }
        check(read == cols.map { $0.2 } && q.last == false, "雷達圖的顏色：淺藍和半透明是毛毛雨不算，藍、黃、紅、粉紅都算")
        // 一條 20 多公里的路，雨在中間
        guard let r = try? Router.shared.route(.init(latitude: 25.036, longitude: 121.45), .init(latitude: 24.8045, longitude: 120.9655)) else { say("✗ 算不出路線"); return }
        let t = Track(r), now = Date().timeIntervalSince1970
        func frame(_ l: [(Double, Double)], _ ago: Double = 120) -> Rain.Frame { var w = [Bool](repeating: false, count: Rain.side * Rain.side); for x in l { let p = t.point(x.0); blob(&w, p.latitude, p.longitude, x.1) }; return Rain.Frame(at: now - ago, wet: w) }
        let one = [frame([(20_000, 3)]), frame([(20_500, 3)], 720)], a = Rain.ahead(t, 5000, 30_000, one), b = Rain.ahead(t, 20_000, 30_000, one)
        check(a?.inside == false && abs((a?.s ?? 0) - 12_000) < 2600, String(format: "雨在 20 公里處（半徑 3 公里），人在第 5 公里：前面 %.1f 公里有雨", (a?.s ?? 0) / 1000))
        check(b?.inside == true && (b?.s ?? 0) > 1500 && (b?.s ?? 0) < 9000, String(format: "人在雨裡：再 %.1f 公里離開", (b?.s ?? 0) / 1000))
        check(Rain.ahead(t, 5000, 30_000, [frame([(20_000, 3)]), frame([], 720)]) == nil, "只有一張圖有雨：當作雜訊，不提醒")
        check(Rain.ahead(t, 5000, 9000, one) == nil && Rain.ahead(t, 5000, 30_000, [frame([(20_000, 0.3)]), frame([(20_000, 3)], 720)]) == nil, "還太遠、或只有一小點：不提醒")
        // 導航中：下條換成雨和幾分鐘，雨沒了換回來
        let m = FakeMeter.shared, k = v.meter, goal = Place(name: "新竹", detail: "", lat: 24.8045, lon: 120.9655)
        m.meter = k; m.answers = []; m.key = true; m.plugged = true; m.delay = 1
        let keep = Rain.stub
        Rain.stub = { one }; Rain.shared.forget()
        v.start(r, goal, sim: true); v.rate = 4
        guard await until(200, "開始", { k.phase == .running && m.lowPic != nil }) else { await quit(v); return }
        check(v.show.sky == nil, "離雨還很遠：照常顯示剩幾公里（\(v.show.km)）")
        let hit = await until(420, "快到雨區") { v.show.sky == 0 }, min0 = v.show.rain, far = v.show.rainFar
        await nap(8); let strip = k.has.contains { $0.hasPrefix("下-") && $0.contains("-0-") }
        check(hit && strip && (Int(min0.prefix { $0.isNumber }) ?? 99) <= 10, "約 10 分鐘前開始提醒：手機「\(min0)鐘後有雨」「\(far)」，儀表下條有換")
        v.paused = true; await nap(1.5); await both("37rain")
        Rain.stub = { dry() }; Rain.shared.forget()
        _ = await until(20, "雨沒了換回來") { v.show.sky == nil }; await nap(8)
        check(v.show.sky == nil && m.lowPic != nil, "新的雷達圖沒有雨：換回剩幾公里（\(v.show.km)）")
        Rain.stub = { nil }; Rain.shared.forget(); await nap(8)
        check(v.show.sky == nil && k.phase == .running, "抓不到雷達圖：導航照常")
        // 換分鐘的時候上條不能空一下
        v.paused = false; v.rate = 1
        var blank = 0, all = 0; let s0 = Date()
        while -s0.timeIntervalSinceNow < 75 { await nap(0.1); all += 1; if m.turnPic != nil, m.topPic == nil { blank += 1 } }
        check(blank < 30 && k.has.contains { $0.contains(Navigator.hm(Date())) }, "騎 75 秒、跨過整分鐘：上條的時間有換，\(all) 次裡空著 \(blank) 次")
        v.stop(); _ = await until(30, "收尾") { m.clean && k.phase == .idle }
        m.report("下雨"); v.close(); await nap(1); Rain.stub = keep; Rain.shared.forget()
    }

    /// 官方 Noodoe App 也開著、在背景搶通道（12/26 實車：按同意以後一鎖手機，儀表就跳回原始頁）；騎車中不要一直跳出詢問
    @MainActor static func rival(_ v: Navigator) async {
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45), goal = Place(name: "林口", detail: "", lat: 25.0777, lon: 121.3917)
        guard let r = try? Router.shared.route(a, goal.at, via: []) else { say("✗ 算不出路線"); return }
        let m = FakeMeter.shared, k = v.meter, t = Track(r)
        m.meter = k; m.answers = []; m.boot = []; m.key = true; m.delay = 2.5; feeding = true; dark(true)
        var s = 0.0
        func ride(_ most: Double, _ speed: Double = 0, _ ok: () -> Bool) async -> Double? {
            let t0 = Date()
            while -t0.timeIntervalSinceNow < most {
                if ok() { return -t0.timeIntervalSinceNow }
                s = min(t.total - 200, s + speed)
                v.got(Fix(at: t.point(s), acc: 6, speed: speed, course: speed > 0 ? t.heading(s - 4, s + 4) : nil, time: Date().timeIntervalSinceReferenceDate)); await nap(1)
            }
            return nil
        }
        func end() async { v.stop(); _ = await until(70, "收尾") { k.phase == .idle && m.clean }; v.close(); await nap(2); m.rival = false; m.plug(false); m.answers = []; s = 0 }
        /// front＝轉 ON 時我們的 App 在畫面上；lock＝同意後幾秒鎖手機；wake＝官方 App 幾秒才醒；most＝最多可以被搶走幾次
        func once(_ n: String, front: Bool, lock: Double, wake: Double, most: Int) async {
            m.plug(false); m.rival = true; m.wake = wake; m.front = front
            v.start(r, goal, sim: false); _ = await ride(2) { false }
            let n0 = m.stolen, a0 = m.asks, e0 = m.errors
            m.plug(true)
            let x = await ride(60) { k.phase == .running }
            _ = await ride(lock) { false }
            m.front = false
            var down = 0
            for _ in 0..<45 { _ = await ride(1.2, 9) { false }; if k.phase != .running { down += 1 } }
            let ok = (x ?? 999) < 20 && m.stolen - n0 <= most && k.phase == .running && m.errors == e0
            say("\(ok ? "◯" : "✗") \(n)：\(x.map { String(format: "%.0f 秒導航中", $0) } ?? "沒接上，\(k.phase.text)")，鎖手機以後被搶走 \(m.stolen - n0) 次、停了約 \(Int(Double(down) * 1.2)) 秒，現在\(k.phase.text)；一共詢問 \(m.asks - a0) 次、封包錯誤 \(m.errors - e0) 次")
            if !ok { for l in k.book.lines.suffix(30) { say("　　" + l.prefix(100)) } }
            if k.robbed > 0 { dark(false); await nap(3); await shot("32rival"); dark(true) }      // 被搶過：導航頁要看得到「把官方 App 往上滑掉」
            await end()
        }
        await once("官方 App 也開著，手機鎖著轉 ON", front: false, lock: 1, wake: 0.1, most: 0)
        await once("官方 App 也開著，App 在畫面上轉 ON、同意 2 秒後鎖手機", front: true, lock: 2, wake: 0.3, most: 0)
        await once("官方 App 晚 4 秒才醒，同意 2 秒後鎖手機", front: true, lock: 2, wake: 4, most: 1)
        // 騎車中沒空按同意：不要一直跳出來，停下來馬上再問
        m.plug(false); m.answers = [10, 0]; v.start(r, goal, sim: false); _ = await ride(2) { false }
        let a0 = m.asks; m.plug(true)
        _ = await ride(30) { m.asks > a0 }; m.drive(true)
        _ = await ride(45, 9) { false }
        let during = m.asks - a0; m.drive(false)
        let x = await ride(20) { k.phase == .running }
        say("\(during == 1 && (x ?? 99) < 12 ? "◯" : "✗") 騎車中沒按同意：騎的 45 秒內問了 \(during) 次，停下來 \(x.map { String(format: "%.0f 秒接上", $0) } ?? "沒接上，\(k.phase.text)")")
        await end()
        m.plug(true); m.delay = 1; feeding = false; dark(false)
    }

    /// 導航頁開得起來、結束後關得掉，關掉以後回到首頁
    @MainActor static func cover(_ v: Navigator) async {
        func shown() -> Bool { UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController?.presentedViewController }.first != nil }
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45), goal = Place(name: "林口", detail: "", lat: 25.0777, lon: 121.3917)
        guard let r = try? Router.shared.route(a, goal.at, via: []) else { say("✗ 算不出路線"); return }
        let m = FakeMeter.shared
        m.meter = v.meter; m.answers = []; m.key = true; m.plugged = true; feeding = true
        for n in 1...3 {
            let before = shown()
            v.start(r, goal, sim: false)
            _ = await until(30, "儀表導航中") { v.meter.phase == .running }
            await nap(3)
            let open = shown()
            v.stop()
            _ = await until(30, "收尾") { v.meter.phase == .idle }
            v.close(); await nap(4)
            let left = shown()
            say("\(!before && open && !left ? "◯" : "✗") 第 \(n) 次：開始前\(before ? "已經有" : "沒有")導航頁、導航中\(open ? "有" : "沒有")、結束後\(left ? "還在" : "關掉了")")
        }
        await shot("31closed")
        feeding = false
    }

    /// 同一件事做很多次，看記憶體會不會一直變多
    @MainActor static func grow(_ v: Navigator) async {
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45), goal = Place(name: "虎尾", detail: "", lat: 23.7080, lon: 120.4320)
        let via = [("後龍", 24.6125, 120.7865), ("大甲", 24.3455, 120.6235)].map { Place(name: $0.0, detail: "", lat: $0.1, lon: $0.2) }
        guard let r = try? Router.shared.route(a, goal.at, via: via) else { say("✗ 算不出路線"); return }
        let t = Track(r)
        func loop(_ name: String, _ n: Int, _ f: @MainActor (Int) async -> Void) async {
            for i in 0..<30 { await f(i) }
            await nap(2)
            let m0 = mem(), t0 = Date()
            for i in 30..<(30 + n) { await f(i) }
            let sec = -t0.timeIntervalSinceNow
            await nap(3)
            let m1 = mem()
            say(String(format: "變多：%@ %d 次，%.0f 秒：%d → %d MB，每 1000 次 %.1f MB", name, n, sec, m0, m1, Double(m1 - m0) * 1000 / Double(n)))
        }
        func near(_ d: Double) async -> Data { await Task.detached(priority: .userInitiated) { Painter.near(t, d, Painter.nearLens(t, d), night: false) }.value }
        await heap("g0")
        await loop("附近圖，同一段路", 2000) { i in _ = await near(Double(i % 40) * 15) }
        await heap("g1")
        await loop("附近圖，一路往前", 2000) { i in _ = await near(Double(i) * 15) }
        await loop("轉彎圖和上下條", 600) { i in
            _ = await Task.detached { (Painter.turn(t, i % t.turns.count, night: false), Painter.top("右轉", then: nil, now: "\(i % 24):\(10 + i % 50)", night: false), Painter.low("18:20", "12 公里", night: false)) }.value
        }
        await loop("重算路線", 200) { i in
            let d = Double(i) * 900, p = t.point(d), h = t.heading(d, d + 20)
            _ = await Task.detached { (try? Router.shared.again(p, goal.at, heading: h, speed: 12, strays: 1, via: [])).map { Track($0) } }.value
        }
        await heap("g2")
        let m = FakeMeter.shared
        m.meter = v.meter; m.answers = []; m.key = true; m.plugged = true; feeding = true
        v.start(r, goal, sim: false)
        _ = await until(20, "儀表導航中") { v.meter.phase == .running }
        await nap(5)
        var pics: [Data] = []
        for i in 0..<40 { pics.append(await near(Double(i) * 300)) }
        await loop("手機畫面換圖", 2000) { i in v.put(pics[i % 40]); await nap(0.03) }
        await heap("g3")
        await loop("什麼都不做（每次 0.1 秒）", 1200) { _ in await nap(0.1) }
        v.stop()
        _ = await until(30, "收尾") { v.meter.phase == .idle }
        v.close(); await nap(1)
    }

    /// 濃縮長測：不等時間，直接做好幾小時才會累積的事。九種巧合刻意湊在一起、一趟接一趟不重開 App，最後快速重複相當於好幾小時的次數
    @MainActor static func dense(_ v: Navigator, _ seed: Int, only: Int? = nil) async {
        let m = FakeMeter.shared, k = v.meter, t0 = Date()
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        var z = Rnd(s: 88172645463325252 ^ (UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15))
        for _ in 0..<30 { _ = z.next() }
        func u(_ a: Double, _ b: Double) -> Double { a + (b - a) * z.next() }
        m.meter = k; m.answers = []; m.key = true; m.plugged = true; m.delay = 1; feeding = true; v.forceNight = false
        let calm = Rain.stub; Rain.stub = { storm() }; Rain.shared.forget()
        for i in 0..<4900 { k.log("填滿紀錄 \(i)") }      // 紀錄滿 5000 行會刪舊的，讓它在導航中發生
        let C = [(25.036, 121.45), (25.012, 121.462), (25.062, 121.488), (24.99, 121.31), (24.80, 120.97), (24.147, 120.67), (23.0, 120.2), (22.64, 120.31)]
        func trip(_ straight: Bool) -> RouteResult? {
            for _ in 0..<400 {
                let c = C[min(C.count - 1, Int(z.next() * Double(C.count)))], a = Router.move(.init(latitude: c.0, longitude: c.1), u(0, 360), u(100, 2500)), b = Router.move(a, u(0, 360), u(4000, 9000))
                guard let r = try? Router.shared.route(a, b, via: []), r.km > 3, r.km < 16 else { continue }
                let q = Track(r)
                if !straight { if q.turns.count > 4, q.turns[0].s > 350, q.turns.indices.contains(where: { q.turns[$0].s > 800 && q.turns[$0].s < 3000 && q.bends[$0].by >= 50 && !q.turns[$0].end && ahead(q, $0) != nil }) { return r }; continue }
                guard let i = q.turns.indices.dropLast().first(where: { q.turns[$0 + 1].s - q.turns[$0].s > 2300 }) else { continue }
                let d = q.turns[i].s + 60
                if let n = try? Router.shared.route(q.point(d), b, heading: q.heading(d, d + 20), via: []), Track(n).turns[0].s > 2000 { return n }
            }
            return nil
        }
        var t: Track!, s = 0.0, sp = 0.0, age = 0, odd = 0, went = 0.0, wide = 0.0
        func send(_ p: CLLocationCoordinate2D, _ h: Double) {      // 剛出發定位偏 45 公尺，慢慢變準；之後很準
            let q = Router.move(p, h + 90, 45 * exp(-Double(age) / 50) * wide); age += 1
            v.got(Fix(at: .init(latitude: q.latitude + z.gauss(1.5) / 110570, longitude: q.longitude + z.gauss(1.5) / 101000), acc: 8, speed: sp, course: sp > 1 ? h : nil, time: Date().timeIntervalSinceReferenceDate))
        }
        /// 照路線騎幾秒；top＝最快多快，gps＝有沒有定位
        func ride(_ sec: Int, _ top: Double = 15, gps: Bool = true) async {
            for _ in 0..<sec {
                if let q = v.road, q !== t { odd += 1; say(String(format: "　沒走錯卻換了路線：騎到 %.0f，App 以為 %.0f，離路線 %.0f", s, v.place.pos, v.place.gap)); for l in k.book.lines.suffix(4) { say("　　" + l.prefix(140)) }; t = q; s = v.place.pos }
                let go = min(top, sqrt(30 + 3.2 * max(0, t.turns[t.next(s + 1)].s - s - 4))), was = sp
                sp = go > sp ? min(go, sp + 2) : max(go, sp - 5)
                s = min(t.total - 5, s + sp); went += sp; m.speed = sp
                if (sp > 0.5) != (was > 0.5) { m.drive(sp > 0.5) }
                if gps { send(t.point(s), t.heading(s - 4, s + 4)) }
                await nap(1)
            }
        }
        /// 騎到下一個大彎，沒轉、騎上前面真的有的路；mid＝過路口 2 秒後做的事
        func miss(_ mid: () async -> Void) async {
            var hit: (i: Int, w: Track)?
            for i in t.turns.indices where hit == nil && t.turns[i].s > s + 40 && t.bends[i].by >= 50 && !t.turns[i].end { if let w = ahead(t, i) { hit = (i, w) } }
            guard let (i, w) = hit else { say("✗ 沒有彎可以走錯"); return }
            for _ in 0..<400 where t.turns[i].s - s > sp + 1 { await ride(1) }
            let o = t.point(t.turns[i].s), h = t.bends[i].from, was = t!; var d = 0.0, n = 0, took: Int?
            while n < 90 {
                sp = min(12, sp + 2); d += sp; went += sp; m.speed = sp; n += 1
                let (p, c) = astray(w, o, h, d)
                send(p, c)
                if n == 2 { await mid() }
                await nap(1)
                guard let q = v.road, q !== was else { continue }
                if took == nil { took = n }
                let g = Rider.near(q, p, 0, 600)      // 新路線從車子這裡開始才接著騎，還沒接上就繼續往前
                if g.d < 25 { t = q; s = g.s; break }
            }
            check(took != nil && t !== was, "　走錯後 \(took.map { "\($0)" } ?? "一直沒有") 秒換新路線，\(n) 秒接上")
            if let k = took, k > 10 { say(String(format: "　⚠️ 超過 10 秒才發現：路口 %.5f,%.5f 方向 %.0f", o.latitude, o.longitude, h)) }
            if t === was, let q = v.road { t = q; s = v.place.pos }
        }
        let jobs: [(String, Bool, () async -> Void)] = [
            ("隧道裡斷線，出來剛好停紅燈", true, {      // 慢慢騎進去、裡面加速、停著出來：車速和里程都幫不上忙
                await ride(8, 3); m.plug(false); await ride(40, 16, gps: false); await ride(6, 0, gps: false); await ride(25, 0); await ride(12); m.plug(true)
            }),
            ("隧道裡塞車，出來剛好停紅燈", true, { await ride(15, gps: false); await ride(15, 0, gps: false); await ride(15, gps: false); await ride(6, 0, gps: false); await ride(25, 0) }),
            ("走錯的同時斷線", false, { await miss { m.plug(false) }; await ride(10); m.plug(true) }),
            ("走錯的同時熄火", false, { await miss { sp = 0; m.speed = 0; m.drive(false); m.turnKey(false); await nap(25); m.turnKey(true); _ = await until(60, "發動後接回") { k.phase == .running }; m.drive(true) } }),
            ("熄火的同時日夜切換", false, { await ride(3, 0); v.forceNight?.toggle(); m.turnKey(false); await nap(20); v.forceNight?.toggle(); m.turnKey(true) }),
            ("App 卡住 5 秒的同時斷線", false, { m.plug(false); stall(5); await ride(4); m.plug(true) }),
            ("傳圖最慢的時候走錯又日夜切換", false, { m.rate = 18000; await miss { v.forceNight?.toggle() }; await ride(15); m.rate = 60000 }),
            ("大圖傳到一半熄火", false, { m.cut = true; await ride(5); m.cut = false; await ride(8, 0); m.key = true; m.turnKey(true); await miss {}; await ride(15) }),
            ("斷線的時候結束，馬上開始下一趟", false, { m.plug(false); await ride(3); v.stop() })
        ]
        var order = only.map { [$0] } ?? Array(jobs.indices)      // only＝只跑其中一種，驗證測試本身用
        for i in order.indices.reversed() { order.swapAt(i, min(i, Int(z.next() * Double(i + 1)))) }
        var hot = false      // 上一趟才剛按結束，沒等它收尾
        for (n, j) in order.enumerated() {
            let (name, straight, act) = jobs[j]
            guard let r = trip(straight) else { say("✗ 找不到合適的路線：\(name)"); continue }
            t = nil; s = 0; sp = 0; age = 0; wide = n % 2 == 0 ? 1 : -1; let odd0 = odd
            v.start(r, Place(name: "第 \(n + 1) 趟", detail: "", lat: r.line.last!.latitude, lon: r.line.last!.longitude), sim: false)
            guard let q = v.road else { check(false, "第 \(n + 1) 趟開不起來（\(name)）"); await quit(v); continue }
            t = q
            if hot { m.plug(true); hot = false }
            await ride(2, 0); await ride(20)
            check(await until(90, "儀表導航中") { k.phase == .running } && odd == odd0, "第 \(n + 1) 趟出發：儀表\(k.phase.text)，誤判走錯 \(odd - odd0) 次")
            await ride(straight ? 6 : 25)
            let odd1 = odd      // 出發時的誤判另外算，不要混在一起
            await act()
            if j == jobs.count - 1 { hot = true; say("　\(name)"); continue }
            // 照常騎：儀表要接回來、位置要對、不能亂換路線
            var back = 0
            while k.phase != .running, back < 60 { await ride(1); back += 1 }
            await ride(15)
            check(k.phase == .running && odd == odd1 && abs(v.place.pos - s) < 80, String(format: "%@：儀表%@（等 %d 秒），位置差 %.0f 公尺，誤判走錯 %d 次", name, k.phase.text, back, abs(v.place.pos - s), odd - odd1))
            m.drive(false); v.stop(); _ = await until(60, "收尾") { k.phase == .idle }
            if z.next() < 0.5 { v.close(); await nap(1) }
        }
        if hot { m.plug(true) }
        await quit(v)
        check(m.errors == 0, "封包和圖片錯誤 \(m.errors) 次；紀錄 \(k.book.lines.count) 行"); m.report("濃縮")
        say(String(format: "濃縮：%d 趟、騎 %.0f 公里，%.0f 分鐘，記憶體 %d MB", order.count, went / 1000, -t0.timeIntervalSinceNow / 60, mem()))

        if only != nil { feeding = false; v.forceNight = nil; Rain.stub = calm; Rain.shared.forget(); return }
        // 快速重複：推算騎 3 小時會多多少
        let a = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45), goal = Place(name: "虎尾", detail: "", lat: 23.7080, lon: 120.4320)
        guard let r = try? Router.shared.route(a, goal.at, via: []) else { say("✗ 算不出長路線"); return }
        let w = Track(r)
        func loop(_ name: String, _ n: Int, in3h: Double, _ f: @MainActor (Int) async -> Void) async {
            for i in 0..<min(300, n) { await f(i) }
            await nap(2); let m0 = mem(), t1 = Date()
            for i in 0..<n { await f(i) }
            await nap(3); let m1 = mem(), big = Double(m1 - m0) * max(1, in3h / Double(n))
            check(big < 60, String(format: "重複「%@」%d 次（%.0f 秒）：%d → %d MB，騎 3 小時約多 %.0f MB", name, n, -t1.timeIntervalSinceNow, m0, m1, big))
        }
        func near(_ d: Double) async -> Data { await Task.detached(priority: .userInitiated) { Painter.near(w, d, Painter.nearLens(w, d), night: false) }.value }
        await loop("畫附近圖", 3000, in3h: 15400) { i in _ = await near(Double(i) * 15) }
        await loop("畫轉彎圖和上下條", 500, in3h: 1500) { i in
            _ = await Task.detached { (Painter.turn(w, i % w.turns.count, night: false), Painter.top("右轉", then: nil, now: "\(i % 24):\(10 + i % 50)", night: false), Painter.low("18:20", "12 公里", dig: i % 2 == 0 ? "800 公尺" : "", night: false)) }.value
        }
        await loop("走錯重算", 100, in3h: 60) { i in
            let d = Double(i % 100) * 900, p = w.point(d), h = w.heading(d, d + 20)
            _ = await Task.detached { (try? Router.shared.again(p, goal.at, heading: h, speed: 12, strays: 1, via: [])).map { Track($0) } }.value
        }
        v.start(r, goal, sim: false)
        _ = await until(60, "儀表導航中") { k.phase == .running }
        await nap(5)
        var pics: [Data] = []
        for i in 0..<40 { pics.append(await near(Double(i) * 300)) }
        for i in 0..<300 { v.put(pics[i % 40]); await nap(0.03) }
        await heap("d0")
        await loop("畫面更新", 6000, in3h: 15400) { i in v.put(pics[i % 40]); await nap(0.03) }
        await heap("d1")
        await quit(v)
        feeding = false; v.forceNight = nil; Rain.stub = calm; Rain.shared.forget()
        say(String(format: "濃縮長測（種子 %d）全部 %.0f 分鐘", seed, -t0.timeIntervalSinceNow / 60))
    }

    /// 照實際時間連續騎好幾小時：走錯、熄火休息、藍牙斷線、隧道、日夜切換輪流來
    @MainActor static func marathon(_ v: Navigator, _ hours: Double) async {
        let m = FakeMeter.shared, k = v.meter, x = hours / 3
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let home = CLLocationCoordinate2D(latitude: 25.036, longitude: 121.45)
        let list: [(String, Double, Double, Bool)] = [("林口", 25.0777, 121.3917, false), ("大園", 25.0640, 121.1960, false), ("永安漁港", 24.9890, 121.0130, false), ("湖口老街", 24.8770, 121.0540, false), ("新竹城隍廟", 24.8045, 120.9655, false),
            ("香山", 24.7640, 120.9110, true), ("後龍", 24.6125, 120.7865, false), ("通霄", 24.4890, 120.6780, false), ("大甲鎮瀾宮", 24.3455, 120.6235, false), ("清水", 24.2690, 120.5600, true), ("彰化大佛", 24.0785, 120.5490, false), ("鹿港老街", 24.0570, 120.4320, false)]
        let via = list.map { Place(name: $0.0, detail: "", lat: $0.1, lon: $0.2, pass: $0.3 ? true : nil) }, goal = Place(name: "虎尾", detail: "", lat: 23.7080, lon: 120.4320)
        guard let r = try? Router.shared.route(home, goal.at, via: via) else { say("✗ 長程路線算不出來"); return }
        m.meter = k; m.answers = []; m.key = true; m.plugged = true; feeding = true; v.forceNight = false
        Rain.stub = { storm() }; Rain.shared.forget()
        v.start(r, goal, sim: false)
        guard await until(200, "開始", { v.on && v.road != nil }), var t = v.road else { await quit(v); return }
        say(String(format: "長程開始：%.0f 公里、%d 個彎、%d 個中繼點，預計騎 %.1f 小時", t.total / 1000, t.turns.count, via.count, hours))
        var z = Rnd(), s = 0.0, sp = 0.0, went = 0.0, re = 0, plan = 0, false1 = 0, slow: [Double] = [], mem0 = 0, noteAt = 15.0 * x
        v.trace = { _ in re += 1 }
        let dump = (env["NT_ONLY"] ?? "").contains("heap")      // 找記憶體變多的原因：開頭、中間、最後各印一次；中間以後手機畫面不換圖
        var half = false
        func times(_ a: [Double]) -> [Double] { a.map { $0 * x } }
        var rests = times([20, 65, 110, 155]), cuts = times([35, 92, 140]), tubes = times([50, 122, 168]), flips = times([28, 58, 88, 118, 148, 172]), errs = stride(from: 6.0, to: 178, by: 8).map { $0 * x }
        var tunnel: [Double] = [], rolling = true
        var rest: Double?, cut: Double?, tube: Double?, want = false, wantAt = 0.0, red: Double?, redAt = 150.0, reds = 0
        var wrong: (o: CLLocationCoordinate2D, h: Double, d: Double, from: Double, w: Track)?
        let t0 = Date(); var last = 0.0, n = 0
        func feed(_ p: CLLocationCoordinate2D, _ v1: Double, _ c: Double, _ acc: Double = 6) {
            v.got(Fix(at: .init(latitude: p.latitude + z.gauss(3) / 110570, longitude: p.longitude + z.gauss(3) / 101000), acc: acc, speed: v1, course: v1 > 1 ? c : nil, time: Date().timeIntervalSinceReferenceDate))
        }
        for _ in 0..<4 { feed(t.point(0), 0, 0); await nap(1) }
        _ = await until(20, "儀表導航中") { k.phase == .running }
        m.drive(true)
        while !v.done, v.on, -t0.timeIntervalSinceNow < hours * 3600 {
            n += 1
            await nap(max(0.02, Double(n) + t0.timeIntervalSinceNow))
            let now = -t0.timeIntervalSinceNow, dt = min(5, now - last), e = now / 60; last = now
            if Double(n) < now - 2 { n = Int(now) }
            // 事件
            if let f = flips.first, e >= f { flips.removeFirst(); v.forceNight?.toggle() }
            if let f = errs.first, e >= f { errs.removeFirst(); want = true; wantAt = now }
            if want, now - wantAt > 240 { want = false }
            if let f = rests.first, e >= f, wrong == nil, cut == nil, tube == nil { rests.removeFirst(); rest = now + max(75, 240 * x); m.turnKey(false) }
            if let f = cuts.first, e >= f, wrong == nil, rest == nil, tube == nil { cuts.removeFirst(); cut = now + max(120, 300 * x); m.plug(false); want = true; wantAt = now; say(String(format: "　%.0f 分：藍牙斷線，繼續騎", e)) }
            let i = t.next(s + 1), gapTo = t.turns[i].s - s
            if let f = tubes.first, e >= f, wrong == nil, rest == nil, cut == nil, red == nil, sp > 8, gapTo > 1500 { tubes.removeFirst(); tube = now + 60; say(String(format: "　%.0f 分：進隧道，沒有定位", e)) }
            if let c = cut, now > c, wrong == nil {
                check(v.fine, "斷線 \(Int(max(120, 300 * x))) 秒還在騎：定位維持最準，儀表 \(k.phase.text)")
                cut = nil; m.plug(true)
                _ = await until(40, "接回儀表") { k.phase == .running }
                m.drive(true)
            }
            if let c = rest {
                if now > c { rest = nil; m.turnKey(true); _ = await until(30, "休息後接回") { k.phase == .running }; m.drive(true) } else if n % 5 == 0 { feed(t.point(s), 0, 0, 80) }
                continue
            }
            if let c = tube, now > c { tube = nil; tunnel.append(abs(v.guess - s)); say(String(format: "　　出隧道：推算的位置差 %.0f 公尺", v.guess - s)); if !rolling { m.drive(true) } }
            if let c = red {   // 停紅燈：儀表送停車、App 傳三張整頁圖
                if now > c { red = nil; m.drive(true) } else { feed(t.point(s), 0, 0) }
                continue
            }
            if now > redAt, wrong == nil, tube == nil, cut == nil, gapTo > 60 { redAt = now + 150 + 120 * z.next(); red = now + 12 + 40 * z.next(); reds += 1; sp = 0; m.drive(false); continue }
            if var w = wrong {   // 直直騎，直到換了新路線
                sp = min(14, sp + 2 * dt); w.d += sp * dt; went += sp * dt; wrong = w
                let (p, c) = astray(w.w, w.o, w.h, w.d)
                feed(p, sp, c)
                if let q = v.road, q !== t { slow.append(now - w.from); t = q; s = v.place.pos; wrong = nil; plan += 1 } else if w.d > 600 { say("✗ 走錯 600 公尺還沒換路線"); t = v.road ?? t; s = v.place.pos; wrong = nil }
                continue
            }
            if let q = v.road, q !== t { false1 += 1; say(String(format: "　%.0f 分：沒走錯卻換了路線（位置 %.0f，離路線 %.0f）", e, s, v.place.gap)); for l in k.book.lines.suffix(6) { say("　　" + l) }; t = q; s = v.place.pos }
            let jam = tube.map { $0 - now > 18 && $0 - now < 33 } ?? false      // 隧道中間塞住停 15 秒
            let top = jam ? 0 : min(19, sqrt(30 + 3.2 * max(0, gapTo - 4)))
            sp = top > sp ? min(top, sp + 1.8 * dt) : max(top, sp - 4 * dt)
            let u = t.turns[i].s
            if want, gapTo < sp * dt + 1, t.bends[i].by >= 50, v.ready, !t.turns[i].end, !t.turns[i].via, let w = ahead(t, i) { want = false; wrong = (t.point(u), t.bends[i].from, s + sp * dt - u, now, w) }
            s = min(t.total, s + sp * dt); went += sp * dt; m.speed = sp
            if tube != nil, (sp > 0.5) != rolling { rolling = sp > 0.5; m.drive(rolling) } else if tube == nil { rolling = true }
            if tube == nil, wrong == nil { feed(t.point(s), sp, t.heading(s - 4, s + 4)) }
            if e >= 18 * x, mem0 == 0 { if dump { await heap("m0") }; mem0 = mem() }
            if dump, !half, e >= hours * 30 { half = true; await heap("m1") }
            if e >= noteAt { noteAt += 15 * x; say(String(format: "　%.0f 分：騎了 %.0f 公里，剩 %.0f，傳圖 %d 張，記憶體 %d MB，重算 %d 次（故意 %d），還有 %d 個點，儀表 %@", e, went / 1000, (t.total - s) / 1000, m.images, mem(), re, plan, v.todo.count, k.phase.text)) }
        }
        v.trace = nil
        if dump { await heap("m2") }
        let mem1 = mem(), run = k.phase == .running || v.done, over = v.done
        slow.sort()
        if !tunnel.isEmpty { check((tunnel.max() ?? 0) < 90, "隧道 \(tunnel.count) 次（中間停 15 秒），出來時推算的位置差 \(tunnel.map { Int($0) }) 公尺") }
        check(went > hours * 3600 * 7 || over, String(format: "長程：連續 %.2f 小時、%.0f 公里，%@", -t0.timeIntervalSinceNow / 3600, went / 1000, over ? "騎到目的地" : "時間到"))
        check(plan > 0 && slow.count == plan, String(format: "故意走錯 %d 次都換了新路線，過路口後中位 %.1f 秒、最慢 %.1f 秒", plan, slow.isEmpty ? 0.0 : slow[slow.count / 2], slow.last ?? 0.0))
        check(false1 <= Int(hours) + 1 && re - plan <= Int(hours) * 2 + 2, "沒走錯卻換路線 \(false1) 次，總共重算 \(re) 次")
        check(mem1 - mem0 < 60, "記憶體：開始 \(mem0) MB，最後 \(mem1) MB")
        check(run, "停紅燈 \(reds) 次；最後儀表 \(k.phase.text)")
        check(m.errors == 0, "封包和圖片錯誤 \(m.errors) 次")
        m.report("長程")      // 先看結果再結束：Intel 模擬器一次把地圖畫回來要卡 20 秒，會被當成忘記導航
        if !over { v.stop() }
        _ = await until(60, "收尾") { m.clean && k.phase == .idle }
        let bad = k.book.lines.filter { ($0.contains("⚠️") || $0.contains("❌")) && !$0.contains("通道對方結束") }
        say("App 紀錄 \(k.book.lines.count) 行；警告 \(bad.count) 行：" + bad.suffix(25).joined(separator: "⏎"))
        v.close(); v.forceNight = nil; await nap(1)
    }

    /// 真的導航（餵假定位）：第一個彎沒轉，看重新規劃，再走到底
    @MainActor static func miss(_ v: Navigator) async {
        let m = FakeMeter.shared
        guard await until(60, "開始導航", { v.on && v.road != nil }), var t = v.road else { return }
        let here = t.point(0)
        say(String(format: "從目前位置出發：離模擬定位 %.0f 公尺", Router.km(here, .init(latitude: 25.0478, longitude: 121.5170)) * 1000))
        var r = Rnd(), s = 0.0, re = 0, wrong = -1.0, h = 0.0, o = here, stop = 0.0
        v.trace = { _ in re += 1 }
        var hit: (s: Double, h: Double, w: Track)?
        for i in t.turns.indices where hit == nil && t.turns[i].s > 120 && !t.turns[i].end && !t.turns[i].via && t.bends[i].by >= 50 { if let w = ahead(t, i) { hit = (t.turns[i].s, t.bends[i].from, w) } }
        guard let x = hit else { say("✗ 沒有彎可以走錯"); return }
        let u = x.s
        func feed(_ p: CLLocationCoordinate2D, _ sp: Double, _ c: Double) {
            v.got(Fix(at: .init(latitude: p.latitude + r.gauss(2) / 110570, longitude: p.longitude + r.gauss(2) / 101000), acc: 6, speed: sp, course: sp > 1 ? c : nil, time: Date().timeIntervalSinceReferenceDate))
        }
        for _ in 0..<6 { feed(here, 0, 0); await nap(1) }
        _ = await until(45, "儀表導航中") { v.meter.phase == .running }
        m.drive(true)
        let t0 = Date()
        while !v.done, v.on, -t0.timeIntervalSinceNow < 450 {
            if wrong >= 0 {   // 直直騎，直到換了新路線
                wrong += 13
                let (p, c) = astray(x.w, o, h, wrong)
                feed(p, 13, c)
                if let n = v.road, n !== t {
                    say(String(format: "漏轉後 %.0f 公尺換好新路線：%.1f 公里，重新規劃 %d 次", wrong, n.total / 1000, re))
                    t = n; s = v.place.pos; wrong = -1
                }
            } else {
                if s > t.total * 0.6, stop == 0 { stop = 8; m.drive(false); m.flip(2) }
                if stop > 1 { stop -= 1; feed(t.point(s), 0, 0); if stop <= 1 { m.drive(true) } } else {
                    s += 13; feed(t.point(s), 13, t.heading(s - 4, s + 1))
                    if re == 0, s >= u { h = x.h; o = t.point(u); wrong = s - u }
                }
            }
            await nap(1)
        }
        if re != 1 { say("✗ 重新規劃 \(re) 次，應該 1 次") }
        say("\(v.todo.isEmpty && v.meter.book.lines.contains { $0.contains("📌 到中繼點「西門」") } ? "◯" : "✗") 走錯路重新規劃後，仍然經過中繼點")
        if !v.done { say("✗ 沒有走到底，位置 \(v.place)") }
        _ = await until(15, "收尾") { m.clean && v.meter.phase == .idle }
        m.report("真的導航")
        say("App 紀錄裡的警告：" + v.meter.book.lines.filter { $0.contains("⚠️") || $0.contains("❌") }.suffix(20).joined(separator: "⏎"))
        say("App 紀錄行數 \(v.meter.book.lines.count)，記憶體 \(mem()) MB")
        v.close()
        await nap(1)
        say("儀表分頁校時"); await v.meter.sync(); await nap(1)
    }
}
// MARK: 1.0.12：路名、走錯路的新判斷、開關
extension SelfTest {
    private struct Paper: Decodable {
        struct Ride: Decodable { let kind: String, why: String, at: Double, drift: Double, fix: [[Double]], off: Int }
        struct Edge: Decodable {
            let a: Int, b: Int, n: [String]
            init(from d: Decoder) throws { var c = try d.unkeyedContainer(); a = try c.decode(Int.self); b = try c.decode(Int.self); n = try c.decode([String].self) }
        }
        struct Spot: Decodable {
            let s: Double, n: String
            init(from d: Decoder) throws { var c = try d.unkeyedContainer(); s = try c.decode(Double.self); n = try c.decode(String.self) }
        }
        let line: [Int], turns: [[Int]], edges: [Edge], signs: [String], road: [Spot], rides: [Ride]
    }
    /// 跟電腦版對答案：同一批定位一筆一筆餵進去，走錯要在同一秒發現；路名每個彎、每一段都要一樣（map/test_rides.json，電腦版分開寫的）
    @MainActor static func same() {
        guard let d = file("test_rides.json"), let l = try? JSONDecoder().decode([Paper].self, from: d) else { say("✗ 讀不到題目 test_rides.json"); return }
        var all = 0, hit = 0, near = 0, bad: [String] = [], turns = 0, wrong = 0, spots = 0, ms = 0.0
        for (n, x) in l.enumerated() {
            let line = stride(from: 0, to: x.line.count - 1, by: 2).map { CLLocationCoordinate2D(latitude: Double(x.line[$0]) / 1e6, longitude: Double(x.line[$0 + 1]) / 1e6) }
            let t = Track(RouteResult(km: 1, minutes: 1, seconds: 60, ms: 0, turns: x.turns.enumerated().map { Turn(id: $0, type: $1[1], b: $1[0], text: "", road: "", symbol: "", km: 0, at: line[$1[0]], main: false, hook: false) }, line: line, shapes: [], vias: [], main: false, ferry: false, gapA: 0, gapB: 0))
            let s = Signs(t, x.edges.map { ($0.a, $0.b, $0.n) })
            for (i, w) in x.signs.enumerated() { turns += 1; if s.turns[i] != w { wrong += 1; if wrong < 6 { say("　路名不同：第 \(n) 條第 \(i) 個彎，電腦「\(w)」手機「\(s.turns[i])」") } } }
            spots += x.road.count
            if s.road.count != x.road.count || zip(s.road, x.road).contains(where: { $0.name != $1.n || abs($0.s - $1.s) > 1 }) { wrong += 1; say("　路段不同：第 \(n) 條，電腦 \(x.road.map { "\(Int($0.s))\($0.n)" }) 手機 \(s.road.map { "\(Int($0.s))\($0.name)" })") }
            for r in x.rides {
                var f = Follower(t, at: r.at, drift: r.drift), off = -1
                let t0 = Date()
                for v in r.fix where f.feed(Fix(at: .init(latitude: v[1] / 1e6, longitude: v[2] / 1e6), acc: v[3], speed: v[4], course: v[5] < 0 ? nil : v[5], time: v[0]), parked: v[6] > 0) == .off { off = Int(v[0]); break }
                ms = max(ms, -t0.timeIntervalSinceNow * 1000 / Double(max(1, r.fix.count)))
                all += 1
                if off == r.off { hit += 1 } else if off > 0, r.off > 0, abs(off - r.off) <= 2 { near += 1 } else { bad.append("第 \(n) 條 \(r.kind)（\(r.why)）：電腦 \(r.off) 秒、手機 \(off) 秒") }
            }
        }
        for b in bad.prefix(12) { say("　" + b) }
        say("\(Double(bad.count) <= Double(all) * 0.02 ? "◯" : "✗") 走錯判斷跟電腦版對：\(all) 趟，同一秒 \(hit)、差 2 秒內 \(near)、不同 \(bad.count)；一筆定位最慢 \(String(format: "%.1f", ms)) 毫秒")
        say("\(wrong == 0 && turns > 200 ? "◯" : "✗") 路名跟電腦版對：\(turns) 個彎、\(spots) 段，不同 \(wrong)")
    }
    /// 路名寫成什麼字、上條畫得出來、放不放得下
    @MainActor static func letters() {
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let want = ["中華路三段": "中華路三段", "大觀路二段174巷173弄": "174巷173弄", "三民路二段正隆巷": "正隆巷", "民生路（北坑產業道路）": "民生路", "中正路 97 巷": "97巷", "基隆路車行地下道": "基隆路車行地下道", "台灣大道七段": "台灣大道七段", "中山路跨越臺一線高架橋": "中山路跨越臺一線高架橋"]
        check(want.allSatisfy { Signs.text($0) == $1 }, "縮寫：\(want.keys.sorted().map { Signs.text($0) }.joined(separator: "、"))")
        let p: [(n: [String], s: String)] = [(["3", "中山四路機慢車道"], "機慢車道"), (["機車專用道"], "機慢車道"), (["過港隧道(機車專用道)"], "機慢車道"), (["14甲"], ""), (["台1線"], ""), (["116"], ""), (["台3線", "中豐公路"], "中豐公路"), (["台灣大道七段"], "台灣大道七段"), (["民族陸橋機車地下道"], "民族陸橋機車地下道"), ([], "")]
        check(p.allSatisfy { Signs.pick($0.n) == $0.s }, "挑名字：\(p.map { "\($0.n)→\(Signs.pick($0.n))" }.joined(separator: " "))")
        let n = ["新莊路", "中華路三段", "新北大道四段", "基隆路車行地下道", "中山路跨越臺一線高架橋", "174巷173弄", "機慢車道", "左轉"]
        for x in n { say("　\(x)：" + (Signs.lines(x).map { $0.map { "「\($0.text)」\(Int($0.size))" }.joined(separator: "＋") } ?? "放不下")) }
        check(n.allSatisfy { let l = Signs.lines($0); return l != nil && (l!.count == 1) == ($0.count <= 8) && l!.allSatisfy { Double(($0.text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: $0.size, weight: .bold)]).width) <= Signs.wide + 1 } }, "8 個字以內一行、超過兩行，都放得下")
        check(Signs.text("台灣第一自來水場淡水水道大屯山湧泉取水源頭") == "", "真的放不下的不寫（照舊寫左轉、右轉）")
        // 放大兩倍排成一張圖看
        let f = UIGraphicsImageRendererFormat(); f.scale = 1
        let pic = UIGraphicsImageRenderer(size: CGSize(width: 1120, height: 4 * 200), format: f).jpegData(withCompressionQuality: 0.85) { c in
            for (i, x) in n.enumerated() {
                let night = i % 4 > 1, r = CGRect(x: CGFloat(i % 2) * 560, y: CGFloat(i / 2) * 200, width: 560, height: 200)
                (night ? UIColor.black : .white).setFill(); c.cgContext.fill(r)
                UIImage(data: Painter.top(x, then: [15, nil, 10, 16, 20, 12, 11, nil][i], now: ["23:05", "8:18", "10:28"][i % 3], night: night))?.draw(in: CGRect(x: r.minX + 15, y: r.minY + 8, width: 530, height: 184))
            }
        }
        save("strips", pic)
    }
    /// 導航時上條寫的對不對：跟路線上真正的路名比；正常、儀表只放得下 14 張、傳圖很慢各騎一次
    @MainActor static func names(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter, a = CLLocationCoordinate2D(latitude: 22.99259, longitude: 120.17852), b = Place(name: "文化中心", detail: "", lat: 22.97742, lon: 120.21629)
        m.meter = k; m.answers = []; m.key = true; m.delay = 1; m.drive(false); m.clear(); v.forceNight = false
        guard let r = try? Router.shared.route(a, b.at) else { say("✗ 測試路線算不出來"); return }
        for (n, room, rate) in [("正常", 99, 60000.0), ("儀表只放得下 14 張", 14, 60000), ("傳圖很慢", 99, 18000)] {
            m.room = room; m.rate = rate
            v.start(r, b, sim: true)
            guard await until(30, "開始導航", { k.phase == .running }) else { await quit(v); return }
            v.rate = 2
            var seen: [String] = [], good = 0, off: [String] = [], none = 0, all = 0, shots = 0
            let t0 = Date()
            while !v.done, -t0.timeIntervalSinceNow < 420 {
                await nap(0.5)
                guard let t = v.road, k.phase == .running, v.place.pos > 20 else { continue }
                let p = v.guess, i = t.shown(p - 4), u = t.turns[i], d = u.s - p
                guard abs(d - 500) > 25, d > 25 || u.end else { continue }      // 剛好在切換的那一下不比
                all += 1
                guard let s = k.onTop else { none += 1; continue }
                let w = s.components(separatedBy: "-").dropFirst().dropLast(2).joined(separator: "-")
                if seen.last != w { seen.append(w) }
                let sign = Signs.text(t.signs.turns[i]), road = Signs.text(t.signs.name(p)), act = [u.word, "直走"]
                let was = [-40.0, 40].map { Signs.text(t.signs.name(p + $0)) }      // 換名字的前後 40 公尺都算對
                if d < 500 ? (w == sign || w == act[0]) : (w == road || was.contains(w) || w == act[1]) { good += 1 } else { off.append("\(Int(p)) 公尺（離彎 \(Int(d))）寫「\(w)」，應該「\(d < 500 ? sign : road)」") }
                if n == "正常", shots < 2, shots == 0 ? d > 700 && w != "直走" : d < 300 && d > 60 && w == sign { shots += 1; v.paused = true; await nap(1.5); await both("4\(shots)names"); v.paused = false }
            }
            for x in off.prefix(5) { say("　" + x) }
            say("\(v.done && off.count <= all / 50 && none <= all / 15 && seen.count > 4 ? "◯" : "✗") 路名（\(n)）：看了 \(all) 次，對 \(good)、不對 \(off.count)、空的 \(none)；順序 \(seen.joined(separator: "→"))")
            _ = await until(20, "收尾") { m.clean && k.phase == .idle }
            m.report("路名（\(n)）"); v.close(); await nap(2)
        }
        m.room = 99; m.rate = 60000; v.forceNight = nil
    }
    /// 「手機裡還有官方 Noodoe App」關掉以後早多少；關著卻被搶，也要接得回來
    @MainActor static func quick(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter, a = CLLocationCoordinate2D(latitude: 22.99259, longitude: 120.17852), b = Place(name: "文化中心", detail: "", lat: 22.97742, lon: 120.21629)
        guard let r = try? Router.shared.route(a, b.at) else { say("✗ 測試路線算不出來"); return }
        m.meter = k; m.answers = []; m.boot = []; m.key = true; m.delay = 1; feeding = true
        func once(_ off: Bool, rival: Bool) async -> (Double, Int)? {
            UserDefaults.standard.set(off, forKey: "rivalOff"); m.plug(false); m.rival = rival; m.wake = 3; m.front = !rival
            v.start(r, b, sim: false); await nap(2)
            let n = m.stolen, t = Date(); m.plug(true)
            func here() { v.got(Fix(at: r.line[0], acc: 6, speed: 0, course: nil, time: Date().timeIntervalSinceReferenceDate)) }
            var x: Double?
            while -t.timeIntervalSinceNow < 60 { here(); if k.phase == .running { x = -t.timeIntervalSinceNow; break }; await nap(0.1) }
            let s = m.stolen - n
            v.stop(); _ = await until(70, "收尾") { k.phase == .idle && m.clean }; v.close(); m.rival = false; await nap(2)
            return x.map { ($0, s) }
        }
        let on = await once(false, rival: false), off = await once(true, rival: false), robbed = await once(true, rival: true)
        UserDefaults.standard.removeObject(forKey: "rivalOff"); m.plug(true); feeding = false
        guard let on, let off else { say("✗ 沒有接上 \(String(describing: on)) \(String(describing: off))"); return }
        say(String(format: "%@ 官方 App 的開關：開著 %.1f 秒接上，關掉 %.1f 秒，早 %.1f 秒", on.0 - off.0 > 2.8 && on.0 - off.0 < 4.5 ? "◯" : "✗", on.0, off.0, on.0 - off.0))
        say("\(robbed != nil ? "◯" : "✗") 關掉了官方 App 卻還在：被搶 \(robbed?.1 ?? -1) 次，\(robbed.map { String(format: "%.0f 秒", $0.0) } ?? "沒有")接上")
    }
}
#endif
