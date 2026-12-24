// 只在模擬器編譯：在 GitHub 上自動下載圖檔、跑搜尋和路線，結果印在紀錄
#if targetEnvironment(simulator)
import Foundation
import UIKit
import CoreLocation
import Combine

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

    // MARK: 第 3 步：畫圖、跟路線、假儀表
    static var feeding = false
    static func save(_ n: String, _ d: Data) { try? d.write(to: URL(fileURLWithPath: (env["NT_DIR"] ?? "/tmp") + "/out_\(n).jpg")) }
    static func track(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Track? {
        (try? Router.shared.route(.init(latitude: a, longitude: b), .init(latitude: c, longitude: d))).map(Track.init)
    }

    /// 把很多種彎和全螢幕頁畫在一張大圖上看，順便量速度和大小
    @MainActor static func pictures() async {
        let l = [track(25.0149, 121.5343, 25.0631, 121.5519), track(22.9971, 120.2126, 22.9920, 120.2030), track(24.1370, 120.6868, 24.1530, 120.6660), track(22.6390, 120.3020, 22.6200, 120.3120), track(25.0422, 121.5080, 25.0555, 121.5103)].compactMap { $0 }
        var all: [(Data, Bool)] = [], ms: [Double] = [], kb: [Int] = []
        for (n, t) in l.enumerated() { for i in t.turns.indices.prefix(5) { for g in [1, 2] {
            let a = Date(), night = (n + i) % 3 == 2, d = Painter.turn(t, i, stage: g, night: night)
            ms.append(-a.timeIntervalSinceNow * 1000); kb.append(d.count / 1024); all.append((d, night))
        } } }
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
            cards.append((Painter.straight(t, night: night), night)); bars.append((Painter.top(t.word, then: i % 2 == 1 ? 15 : nil, night: night), night))
            bars.append((Painter.low(["8:39", "19:51"][i % 2], ["525 公里", "2.7 公里", "300 公尺"][i % 3], night: night), night))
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
            for i in t.turns.indices { for g in [1, 2] { autoreleasepool {
                let night = i % 2 == 1, d = Painter.turn(t, i, stage: g, night: night)
                turns += 1; small = max(small, d.count)
                if d.count > 26_000, dense.count < 12 { dense.append((d, night)) }
            } } }
        }
        save("worst", worst)
        save("dense", sheet(dense, 265, 6))
        let kb1 = { (x: Int) -> String in String(format: "%.1f KB", Double(x) / 1024) }, top = Painter.limit
        say("\(most > top ? "✗" : "◯") 整頁圖 \(n) 張，平均 \(kb1(sum / max(1, n)))、最大 \(kb1(most))，上限 \(kb1(top))，兩張最慢 \(Int(slow * 1000)) 毫秒，結構 \(Meter.marks(worst))")
        say("\(small > Painter.small ? "✗" : "◯") 轉彎圖 \(turns) 張，最大 \(kb1(small))，上限 \(kb1(Painter.small))")
        let c = CLLocationCoordinate2D(latitude: 25.04, longitude: 121.56), f = ISO8601DateFormatter()
        say("天黑：" + ["2026-12-23T16:50:00+08:00", "2026-12-23T17:40:00+08:00", "2026-12-24T06:00:00+08:00", "2026-12-24T07:00:00+08:00", "2026-06-21T18:40:00+08:00", "2026-06-21T19:10:00+08:00"].map { Sun.night(c, f.date(from: $0)!) ? "晚" : "日" }.joined() + "（應該是 日晚晚日日晚）")
    }

    private struct Rnd { var s: UInt64 = 88172645463325252; mutating func next() -> Double { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Double(s % 1_000_000) / 1e6 }
        mutating func gauss(_ g: Double) -> Double { g * sqrt(-2 * log(max(1e-9, next()))) * cos(2 * .pi * next()) } }
    /// 用真的路線加上定位誤差，看會不會誤判走錯、漏轉多久發現
    @MainActor static func follow() {
        let rows = ((try? String(contentsOfFile: (env["NT_DIR"] ?? "") + "/routes.tsv", encoding: .utf8)) ?? "").split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.components(separatedBy: "\t") }
        var r = Rnd(), err: [Double] = [], off = 0, n = 0, dist = 0.0, late: [Double] = [], miss = 0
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
            for (i, u) in t.turns.enumerated() where [10, 11, 14, 15].contains(u.type) && u.s > 150 && i < 12 {   // 該轉沒轉，直直往前
                var s = max(0, u.s - 300), k = 0.0, hit: Double?, f = Follower(t, at: s)
                let h = t.heading(u.s - 25, u.s - 2), o = t.point(u.s)
                for _ in 0..<60 {
                    s += 11; k += 1
                    var p = t.point(s), c = t.heading(s - 4, s + 1)
                    if s >= u.s { c = h; p = .init(latitude: o.latitude + (s - u.s) * cos(h * .pi / 180) / 110570, longitude: o.longitude + (s - u.s) * sin(h * .pi / 180) / 101000) }
                    if f.feed(Fix(at: p, acc: 8, speed: 11, course: c + r.gauss(5), time: k)) == .off { hit = (s - u.s) / 11; break }
                }
                if let hit { late.append(hit) } else { miss += 1 }
            }
        }
        err.sort(); late.sort()
        say(String(format: "跟路線：%d 條 %.0f 公里，位置誤差中位 %.0f、95%% %.0f 公尺，誤判走錯 %d 次；漏轉 %d 次，中位 %.1f 秒、最慢 %.1f 秒發現，沒發現 %d 次", n, dist, err[err.count / 2], err[err.count * 95 / 100], off, late.count, late[late.count / 2], late.last ?? 0, miss))
        if off > 1 || err[err.count * 95 / 100] > 25 || late[late.count / 2] > 4 { say("✗ 跟路線的結果不合格") }
    }

    @MainActor private static func until(_ s: Double, _ what: String, _ f: () -> Bool) async -> Bool {
        let t = Date()
        while -t.timeIntervalSinceNow < s { if f() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
        say("✗ 等不到：\(what)")
        return false
    }
    private static func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    @MainActor private static func both(_ n: String) async { await shot(n); FakeMeter.shared.face = true; await nap(1); await shot(n + "m"); FakeMeter.shared.face = false; await nap(0.5) }

    /// 模擬行駛走完整趟：不同意、沒按、熄火再發動、斷線重連、到達
    @MainActor static func drive(_ v: Navigator) async {
        let m = FakeMeter.shared, a = CLLocationCoordinate2D(latitude: 25.0149, longitude: 121.5343), b = Place(name: "松山機場", detail: "", lat: 25.0631, lon: 121.5519)
        m.meter = v.meter
        guard let r = try? Router.shared.route(a, b.at) else { say("✗ 測試路線算不出來"); return }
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
        _ = await until(15, "熄火中連回來") { v.meter.phase == .keyOff }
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
        guard await until(20, "開始", { k.phase == .running }) else { return }
        v.rate = 4
        _ = await until(60, "過彎") { v.place.pos > begin + 5 }
        let t1 = Date()
        _ = await until(20, "一過彎就傳下一個彎的圖") { k.has.contains { $0.hasSuffix("彎\(i)-1") } && k.has.contains { $0.hasSuffix("彎\(i)-2") } }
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
    @MainActor static func viaRide(_ v: Navigator) async {
        let m = FakeMeter.shared, k = v.meter
        func check(_ ok: Bool, _ s: String) { say("\(ok ? "◯" : "✗") \(s)") }
        let two = [Place(name: "大安森林公園", detail: "", lat: 25.0297, lon: 121.5363), Place(name: "忠孝復興", detail: "", lat: 25.0416, lon: 121.5438)], z = Place(name: "松山文創園區", detail: "", lat: 25.0437, lon: 121.5606)
        guard let r = try? Router.shared.route(.init(latitude: 25.0149, longitude: 121.5343), z.at, via: two) else { say("✗ 中繼點測試路線算不出來"); return }
        m.answers = []; m.key = true
        v.start(r, z, sim: true)
        v.paused = true
        guard await until(20, "開始", { k.phase == .running && m.infoPic != nil && m.wholePic != nil }) else { return }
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
        _ = await until(20, "收尾") { m.clean && k.phase == .idle }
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
        _ = await until(10, "儀表導航中") { v.meter.phase == .running }
        m.drive(true)
        let from = v.meter.book.lines.count
        while s < min(way.total - 30, 1200), !v.done { s += 11; feed(way.point(s), 11); await nap(1) }
        let l = v.meter.book.lines.dropFirst(from)
        func num(_ key: String, _ after: String) -> [Int] { l.filter { $0.contains(key) }.compactMap { x in x.range(of: after).flatMap { Int(x[$0.upperBound...].prefix { $0.isNumber }) } } }
        let off = num("↩️", "偏離路線 "), first = num("✅ 新路線", "第一個彎 ")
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

    /// 真的導航（餵假定位）：第一個彎沒轉，看重新規劃，再走到底
    @MainActor static func miss(_ v: Navigator) async {
        let m = FakeMeter.shared
        guard await until(10, "開始導航", { v.on && v.road != nil }), var t = v.road else { return }
        let here = t.point(0)
        say(String(format: "從目前位置出發：離模擬定位 %.0f 公尺", Router.km(here, .init(latitude: 25.0478, longitude: 121.5170)) * 1000))
        var r = Rnd(), s = 0.0, re = 0, wrong = -1.0, h = 0.0, o = here, stop = 0.0
        v.trace = { _ in re += 1 }
        let u = t.turns.first { $0.s > 120 && !$0.end }?.s ?? 1e9
        func feed(_ p: CLLocationCoordinate2D, _ sp: Double, _ c: Double) {
            v.got(Fix(at: .init(latitude: p.latitude + r.gauss(2) / 110570, longitude: p.longitude + r.gauss(2) / 101000), acc: 6, speed: sp, course: sp > 1 ? c : nil, time: Date().timeIntervalSinceReferenceDate))
        }
        for _ in 0..<6 { feed(here, 0, 0); await nap(1) }
        _ = await until(10, "儀表導航中") { v.meter.phase == .running }
        m.drive(true)
        let t0 = Date()
        while !v.done, v.on, -t0.timeIntervalSinceNow < 450 {
            if wrong >= 0 {   // 直直騎，直到換了新路線
                wrong += 13
                feed(.init(latitude: o.latitude + wrong * cos(h * .pi / 180) / 110570, longitude: o.longitude + wrong * sin(h * .pi / 180) / 101000), 13, h)
                if let n = v.road, n !== t {
                    say(String(format: "漏轉後 %.0f 公尺換好新路線：%.1f 公里，重新規劃 %d 次", wrong, n.total / 1000, re))
                    t = n; s = v.place.pos; wrong = -1
                }
            } else {
                if s > t.total * 0.6, stop == 0 { stop = 8; m.drive(false); m.flip(2) }
                if stop > 1 { stop -= 1; feed(t.point(s), 0, 0); if stop <= 1 { m.drive(true) } } else {
                    s += 13; feed(t.point(s), 13, t.heading(s - 4, s + 1))
                    if re == 0, s >= u { h = t.heading(u - 25, u - 2); o = t.point(u); wrong = s - u }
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
#endif
