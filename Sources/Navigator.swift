// 導航引擎：定位 → 走到路線哪裡 → 每秒告訴儀表箭頭、距離、圖；走錯就重算
import SwiftUI
import UIKit
import CoreLocation

/// 畫好的圖留著，手機和儀表共用
final class Album: @unchecked Sendable {
    private var d: [String: Data] = [:], order: [String] = []
    private let lock = NSLock()
    func get(_ k: String, _ make: () -> Data) -> Data {
        lock.lock(); let x = d[k]; lock.unlock()
        if let x { return x }
        let y = make()
        lock.lock(); defer { lock.unlock() }
        if d[k] == nil { d[k] = y; order.append(k); if order.count > 60 { d[order.removeFirst()] = nil } }
        return y
    }
}

@MainActor
final class Navigator: NSObject, ObservableObject, CLLocationManagerDelegate {
    struct Show {                          // 手機畫面上的字
        var symbol = "location.fill", dist = "", text = "", road = "", hook = false
        var eta = "", left = "", km = "", note = "", via = ""
        var speed = 0
    }
    @Published private(set) var on = false
    @Published private(set) var done = false
    @Published private(set) var show = Show()
    @Published private(set) var picture: UIImage?
    @Published private(set) var here = false       // picture 是附近地圖，要標目前位置
    @Published private(set) var sim = false
    @Published var paused = false
    @Published var rate = 1.0
    let meter: Meter
    /// 路線圖從幾公尺前開始顯示
    static var early: Double { let v = UserDefaults.standard.double(forKey: "early"); return v > 0 ? v : 500 }

    private let lm = CLLocationManager()
    private var stay: CLBackgroundActivitySession?      // 告訴系統導航還在進行：沒有這個，有些手機鎖螢幕幾分鐘後就不給定位
    private var poked = 0.0                             // 上次重新請系統給定位的時間
    private let album = Album()
    private var track: Track?, f: Follower?, to: Place?, drive: Drive?
    private var loop: Task<Void, Never>?, ending: Task<Void, Never>?
    private var began = Date(), passed = 0.0
    private var lastFix: Fix?, fixes = 0
    private var rerouting = false, nextReroute = 0.0, rerouteAt = 0.0, fails = 0
    private var strays = 0                         // 連續幾次沒照走：越多次越順著車主
    /// 先算好「下一個彎沒轉的話怎麼走」，第一張圖也先傳進儀表：真的沒轉就馬上換，不用等
    private struct Spare { let of: Int, turn: Int, track: Track, h: Double }
    private var spare: Spare?, spareFor = "", sparing = false
    /// 停車時的三個全螢幕頁：同一次停車用同一組圖
    private struct Stop { let key: String, at: Double, pos: Double, whole: Lens, near: Lens }
    private var stopNo = 0, halt: Stop?, stillAt: Double?
    private var night = false, nightAt = 0.0, noteAt = 0.0
    private var lit = false, sky = false, skyAt = 0.0, turning = false     // sky＝現在該用白天還是晚上；turning＝快換了，先傳另一套圖
    private var base: (at: CLLocationCoordinate2D, time: Double)?, awake = 0.0, goneAt: Double?      // 斷線時判斷是停車還是在騎
    private var picKey = "", painting = false
    private var low = (eta: "", left: ""), lowAt = 0.0     // 儀表下條的字
    private var ran = false, parkAt: Double?, off = false      // 儀表曾經在導航；什麼時候熄火或斷線；是不是熄火
    #if targetEnvironment(simulator)
    static var parkWait = 45.0
    #else
    private static let parkWait = 45.0
    #endif
    @Published private(set) var todo: [Place] = []  // 還沒到的中繼點，包括只經過的
    private var stopsAll = 0
    private var before: Int { stopsAll - todo.filter(\.stop).count }       // 已經過了幾個中繼點
    private var passedAt = 0.0, passedName = "", beside = false, redo = false   // beside＝到過旁邊；redo＝中繼點變了，要重算
    private var rest = 0.0, tickAt = 0.0           // 休息了多久，估到達時間時要扣掉
    #if targetEnvironment(simulator)
    var forceNight: Bool?
    func lookNight() { nightAt = 0 }
    var trace: ((String) -> Void)?
    var road: Track? { track }
    var ready: Bool { spare != nil && spare?.of == track?.no }
    var fine: Bool { lm.desiredAccuracy == kCLLocationAccuracyBest }
    var held: Bool { stay != nil }
    var place: (pos: Double, gap: Double) { (f?.pos ?? 0, f?.gap ?? 0) }
    var guess: Double { f?.now(clock()) ?? 0 }
    #endif

    init(_ port: MeterPort) {
        meter = Meter(port)
        super.init()
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyBest
        lm.activityType = .otherNavigation
        lm.pausesLocationUpdatesAutomatically = false
        UIDevice.current.isBatteryMonitoringEnabled = true
    }

    private func clock() -> Double { Date().timeIntervalSinceReferenceDate }

    // MARK: 開始、結束
    /// skipped：從行程中間開始時，前面跳過了幾站，編號接著算
    func start(_ r: RouteResult, _ to: Place, sim: Bool, skipped: Int = 0) {
        guard !on else { return }
        self.to = to; self.sim = sim
        paused = false; rate = 1; done = false; picture = nil; picKey = ""
        lastFix = nil; fixes = 0; rerouting = false; nextReroute = 0; fails = 0; strays = 0; lowAt = 0; halt = nil; stillAt = nil; nightAt = 0; ran = false; parkAt = nil; off = false
        began = Date(); passed = 0; rest = 0; tickAt = 0; poked = clock()
        todo = r.vias.map(\.place); stopsAll = skipped + todo.filter(\.stop).count; passedAt = 0; beside = false; redo = false
        spare = nil; spareFor = ""; lit = false; skyAt = 0; turning = false; base = nil; awake = 0; goneAt = nil
        f = nil      // 每趟重新開始：剛出發定位常偏幾十公尺，不能沿用上一趟學到的「很準」
        use(Track(r, before: skipped))
        #if targetEnvironment(simulator)
        if !sim, let o = SelfTest.env["NT_OUT"] { try? r.line.map { "\($0.latitude),\($0.longitude)" }.joined(separator: "\n").appending("\n").write(toFile: o + "/line.txt", atomically: true, encoding: .utf8) }
        #endif
        drive = sim ? Drive(track!) : nil
        meter.log("▶️ \(sim ? "模擬行駛" : "開始導航")：\(kmText(r.km))、\(r.turnCount) 個轉彎、中繼點 \(r.vias.count) 個、路線圖 \(Int(Self.early)) 公尺前顯示、畫圖資料 \(DrawData.shared.ready ? "有" : "沒有")")
        // 模擬時也開定位，鎖螢幕 App 才會繼續跑（0.8.2 實測）
        lm.desiredAccuracy = kCLLocationAccuracyBest
        if lm.authorizationStatus == .authorizedWhenInUse || lm.authorizationStatus == .authorizedAlways {
            stay?.invalidate(); stay = CLBackgroundActivitySession()      // 要在畫面開著的時候、開始定位以前建立
            lm.allowsBackgroundLocationUpdates = true
            lm.showsBackgroundLocationIndicator = true
        } else { meter.log("⚠️ 沒有定位權限") }
        lm.startUpdatingLocation()
        meter.log(Signed.phone)
        UIApplication.shared.isIdleTimerDisabled = true
        on = true
        keep(true)
        meter.hurry = true
        let old = ending
        loop = Task {
            await old?.value               // 上一趟還在收尾就等它
            if on { meter.begin() }
            while on, !done {      // 每 0.7 秒更新一次（和官方一樣），兩次定位之間用車速推算
                if clock() - tickAt > 0.65 { tick() }
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, min(0.7, tickAt + 0.7 - clock())) * 1e9))
            }
        }
    }

    private func use(_ t: Track) { track = t; f = Follower(t, drift: f?.drift ?? 25) }

    // MARK: 中繼點
    /// 不去下一個中繼點了，直接從現在的位置重算
    func skip() {
        guard on, !done, let x = lastFix, let i = todo.firstIndex(where: \.stop) else { return }
        let p = todo.remove(at: i)
        beside = false; redo = true; nextReroute = 0; spare = nil; spareFor = ""
        meter.log("⏭ 跳過中繼點「\(p.name)」，還有 \(todo.count) 個")
        keep(true)
        reroute(x)
    }
    /// 下一個中繼點。路線算好以後 todo 只會從前面減少，所以從後面數
    private func nextVia(_ t: Track) -> (place: Place, s: Double)? { todo.isEmpty || todo.count > t.vias.count ? nil : t.vias[t.vias.count - todo.count] }
    /// 下一個要停的中繼點
    private func nextStop(_ t: Track) -> (place: Place, s: Double)? { redo || todo.count > t.vias.count ? nil : t.vias.suffix(todo.count).first { $0.place.stop } }
    /// 離下一個中繼點幾公尺（直線）
    private var viaGap: Double {
        guard let p = todo.first, let x = lastFix, x.acc < 65 else { return 1e9 }
        return Router.km(x.at, p.at) * 1000
    }
    private func reached(_ how: String) {
        let p = todo.removeFirst()
        beside = false; spare = nil; spareFor = ""
        if p.stop { passedAt = clock(); passedName = p.name }
        meter.log(p.stop ? "📌 到中繼點「\(p.name)」\(how)，還有 \(todo.count) 個" : "➰ 經過「\(p.name)」\(how)，還有 \(todo.count) 個")
        keep(true)
    }
    /// 到中繼點了沒：沿路線騎過去；或在 200 公尺內熄火一陣子、停了 3 分鐘（紅燈沒這麼久），離開時從停的地方算下一段。還沒出發不算
    private func passVia(_ track: Track, _ pos: Double, _ now: Double) {
        guard !redo, let n = nextVia(track) else { return }
        let m = viaGap
        if m < 60 { beside = true }
        if pos > n.s - 15 { reached("") } else if min(m, away(track, n.s)) < 200, passed + pos > 100, parked(now) || now - (stillAt ?? now) > 180 { redo = true; reached("附近") }
    }
    /// 離路線上 s 公尺那一點多遠（直線）。湖、公園、大學這種地方，中心離馬路很遠，要用路線帶到的那一點算
    private func away(_ t: Track, _ s: Double) -> Double {
        guard let x = lastFix, x.acc < 65 else { return 1e9 }
        return Router.km(x.at, t.point(s)) * 1000
    }
    /// 真的停下來了：熄火 45 秒以上（等紅燈熄火一下不算），或藍牙斷了而且沒在動
    private func parked(_ now: Double) -> Bool {
        guard let p = parkAt, now - p > Self.parkWait else { return false }
        return off || (f?.speed ?? 0) < 1.5
    }
    /// 沒走完的行程先記著：App 被關掉後再打開，目的地和剩下的中繼點都還在
    private func keep(_ go: Bool) {
        guard !sim, let to else { return }
        let d = try? JSONEncoder().encode([to] + todo)
        UserDefaults.standard.set(go ? d : nil, forKey: "trip")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "tripAt")
    }

    /// 使用者按結束
    func stop() {
        guard on else { return }
        meter.log("⏹ 結束導航")
        keep(false)
        quiet()
        on = false
        ending = Task { await meter.finish([(104, 1)]) }
    }
    /// 到達後按完成
    func close() { on = false; done = false }

    private func quiet() {
        loop?.cancel()
        rests()
        UIApplication.shared.isIdleTimerDisabled = false
    }
    private func rests() {
        lm.stopUpdatingLocation()
        lm.allowsBackgroundLocationUpdates = false
        stay?.invalidate(); stay = nil
    }

    private func arrive() {
        meter.log("🏁 到達")
        keep(false)
        done = true
        show = Show(symbol: "flag.checkered", dist: "到了", text: to?.name ?? "目的地")
        UIApplication.shared.isIdleTimerDisabled = false
        ending = Task {
            await meter.finish([(2, 8), (104, 1)])
            if done || !on { rests() }
        }
    }

    // MARK: 定位
    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) {
        let v = l.map { Fix(at: $0.coordinate, acc: $0.horizontalAccuracy, speed: $0.speed, course: $0.course >= 0 ? $0.course : nil, time: $0.timestamp.timeIntervalSinceReferenceDate) }
        Task { @MainActor in
            #if targetEnvironment(simulator)
            if SelfTest.feeding { return }
            #endif
            if self.drive == nil { v.forEach(self.got) }
        }
    }
    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError e: Error) {
        let s = e.localizedDescription
        Task { @MainActor in if self.on { self.meter.log("⚠️ 定位：\(s)") } }
    }

    func got(_ raw: Fix) {
        guard on, !done, f != nil, clock() - raw.time < 10 else { return }
        var x = raw
        if x.speed < 0, drive == nil {      // iPhone 沒給速度：儀表有接著就用儀表的
            if let w = meter.wheel, clock() - w.at < 12 { x.speed = w.v } else if meter.phase == .keyOff || meter.moving == false { x.speed = 0 }
        }
        wake(x)
        lastFix = x; fixes += 1
        let lost = f!.feed(x) == .off
        if lost, beside, viaGap < 150 { reached("旁邊") }      // 到過旁邊才離開路線，就當作去過了
        if lost, !redo, takeSpare(x) { tick(); return }
        if lost || redo { reroute(x) }
        if drive == nil, clock() - tickAt > 0.5 { tick() }
    }

    /// 斷線停車時定位很粗、沒有車速：看多久離開停車的地方，知道是不是又騎走了（走路沒這麼快）
    private func wake(_ x: Fix) {
        guard parkAt != nil else { base = nil; return }
        guard x.acc >= 0, x.acc < 500 else { return }
        if x.speed > 5 { awake = clock() + 90 }
        guard let b = base else { base = (x.at, x.time); return }
        let d = Router.km(b.at, x.at) * 1000
        if d < 100 + x.acc { base = (b.at, x.time) } else if d > 250 + x.acc, x.time - b.time < 150 { awake = clock() + 90 }
    }

    /// 換上新路線
    private func adopt(_ n: Track, _ x: Fix) {
        if let g = f { passed += g.now(clock()) }
        var g = Follower(n, drift: f?.drift ?? 25)
        _ = g.feed(x)
        f = g; track = n; picKey = ""; halt = nil; fails = 0; spare = nil; spareFor = ""
        if drive != nil { drive = Drive(n) }
        redo = n.vias.count != todo.count      // 算到一半又到了或跳過一個
        if redo { nextReroute = 0 }
    }

    /// 快到彎的時候，先算好直直騎過去的話怎麼走
    private func prepare(_ track: Track, _ i: Int, _ d: Double, _ v: Double) {
        let t = track.turns[i], mark = "\(track.no)-\(i)"
        guard drive == nil, !sparing, spareFor != mark, parkAt == nil, !redo, d < max(500, v * 30), !t.end, !t.via, track.bends[i].by >= 35, let to else { return }
        spareFor = mark; spare = nil; sparing = true
        let h = track.bends[i].from, q = Router.move(track.point(t.s), h, 30), via = todo, k = strays + 1, n = track.no, b = before, speed = max(8, v)
        Task {
            let r = await Task.detached(priority: .utility) { () -> Track? in
                guard let r = try? Router.shared.again(q, to.at, heading: h, speed: speed, strays: k, via: via), r.line.count > 1, Router.km(r.line[0], q) < 0.035,
                      abs(Router.diff(Router.bearing(r.line[0], Router.along(r.line, 0, 1)), h)) < 50 else { return nil }      // 前面沒有路（丁字路口）就不用
                return Track(r, before: b)
            }.value
            sparing = false
            if let r, self.track?.no == n, spareFor == mark { spare = Spare(of: n, turn: i, track: r, h: h) }
        }
    }
    /// 真的沒轉、直直騎過去了：馬上換成先算好的
    private func takeSpare(_ x: Fix) -> Bool {
        guard let s = spare, let track, s.of == track.no, parkAt == nil, !rerouting, clock() >= nextReroute, let c = x.course, abs(Router.diff(c, s.h)) < 40 else { return false }
        let p = track.point(track.turns[s.turn].s), far = Router.km(p, x.at) * 1000
        guard far < 130, far < 15 || abs(Router.diff(Router.bearing(p, x.at), s.h)) < 45 else { return false }
        var g = Follower(s.track, drift: f?.drift ?? 25)
        guard g.feed(x) != .off, g.gap < 30 else { return false }
        strays += 1; rerouteAt = clock(); nextReroute = clock() + 3
        #if targetEnvironment(simulator)
        trace?("reroute")
        #endif
        adopt(s.track, x)
        meter.log(String(format: "↩️ 沒照轉（連續第 %d 次），✅ 換成先算好的路線 %@，第一個彎 %.0f 公尺後", strays, kmText(s.track.total / 1000), s.track.turns[0].s))
        return true
    }

    /// 走錯路：從現在的位置、順著車頭方向重算。算一次不到 1 秒，所以沒照走就馬上算，不拉長間隔；算不出來才慢慢試
    private func reroute(_ x: Fix) {
        let now = clock()
        guard !rerouting, now >= nextReroute, redo || parkAt == nil, let to else { return }
        let h = x.speed > 2.5 ? x.course : nil
        while let p = todo.first, !p.stop, let h, abs(Router.diff(h, Router.bearing(x.at, p.at))) > 100, Router.km(x.at, p.at) < 2 {
            todo.removeFirst(); beside = false; keep(true)
            meter.log("➰ 「\(p.name)」已經在後面了，不繞回去")
        }
        rerouting = true; rerouteAt = now
        nextReroute = now + (fails > 0 ? [5, 10, 20, 30][min(fails - 1, 3)] : 3)
        if !redo { strays += 1 }
        meter.log(redo ? "↪️ 中繼點變了，重新規劃" : String(format: "↩️ 偏離路線 %.0f 公尺，重新規劃（連續第 %d 次）", f?.gap ?? 0.0, strays))
        #if targetEnvironment(simulator)
        trace?("reroute")
        #endif
        let via = todo, n = redo ? 0 : strays, b = before
        Task {
            let t = Date()
            let r = await Task.detached(priority: .userInitiated) { Result { Track(try Router.shared.again(x.at, to.at, heading: h, speed: x.speed, strays: n, via: via), before: b) } }.value
            guard on, !done else { rerouting = false; return }
            switch r {
            case .success(let r):
                adopt(r, lastFix ?? x)
                meter.log(String(format: "✅ 新路線 %@，%.2f 秒，第一個彎 %.0f 公尺後", kmText(r.total / 1000), -t.timeIntervalSinceNow, r.turns[0].s))
                if n > 1, via.isEmpty, Router.km(x.at, to.at) < 1.5 { closer(n) }
            case .failure(let e):
                fails += 1
                meter.log("❌ 重新規劃失敗：\(e.localizedDescription)，先照原路線")
            }
            rerouting = false
            tick()      // 馬上換畫面
        }
    }
    /// 已經換上最快算好的，再慢慢試目的地的其他側；比較快到、而且還沒騎到下一個彎才換
    private func closer(_ k: Int) {
        guard let to, let t = track, let x = lastFix else { return }
        let h = x.speed > 2.5 ? x.course : nil
        Task {
            let r = await Task.detached(priority: .utility) { Router.shared.closer(x.at, to.at, heading: h, speed: x.speed, strays: k).map { Track($0) } }.value
            guard on, !done, !rerouting, let r, let y = lastFix, let g = f, track === t, t.turns[0].s - g.pos > 40 else { return }
            var q = Follower(r, drift: g.drift)
            guard q.feed(y) != .off, q.gap < 25 else { return }
            meter.log("🔀 目的地的另一側比較快到，換過去")
            adopt(r, y); tick()
        }
    }

    // MARK: 每秒一次
    private var rolled = 0.0           // 用過的儀表車速是什麼時候的
    private func tick() {
        let now = clock()
        var still = false
        if var d = drive {
            // 等按「同意」、熄火時先停著；剛接上儀表也停幾秒，看得到開始的畫面
            let p = meter.phase, hold = p == .linking || p == .asking || p == .keyOff || (p == .running && meter.navCount < 5)
            still = paused || hold
            if still { got(Fix(at: d.t.point(d.s), acc: 5, speed: 0, course: nil, time: now)) } else { let x = d.step(now, rate); drive = d; got(x) }
        }
        // 隧道、地下道：超過 3 秒沒有定位，改用儀表回報的車速推算位置
        if drive == nil, let t0 = f?.time {
            let dark = now - t0 > 3 && meter.phase == .running
            if meter.blind != dark { meter.blind = dark }
            if dark, let w = meter.wheel, w.at > t0, w.at > rolled { rolled = w.at; f?.roll(w.v, w.at) }
        }
        // 在騎卻 30 秒沒有定位：可能是系統停掉了，重新請它給，之後每分鐘一次。隧道裡也會這樣，沒有影響
        if drive == nil, parkAt == nil, meter.moving != false, now - (lastFix?.time ?? 0) > 30, now - poked > (lastFix.map { poked > $0.time } ?? true ? 60 : 30) {
            poked = now
            lm.stopUpdatingLocation(); lm.startUpdatingLocation()
            meter.log("⚠️ 超過 30 秒沒有定位，重新請系統給")
        }
        // 熄火或斷線超過 3 分鐘：定位調粗省電；超過 3 小時就結束
        // 斷線但還在騎：手機照常導航、照常重算；停下來（熄火，或站著超過 1 分鐘）才算停車
        let link = meter.phase, gone = link == .noMeter && (ran || off), fast = (f?.speed ?? 0) > 2 && now - (f?.time ?? 0) < 10
        if link == .running { ran = true; off = false } else if link == .keyOff { off = true } else if meter.key == true { off = false }      // 沒按同意就熄火離開，也算停車
        if !gone { goneAt = nil } else if goneAt == nil { goneAt = now }
        let ride = fast || (now < awake && now - (goneAt ?? now) < 2700), stood = stillAt.map { now - $0 > 60 } ?? false
        if link == .keyOff || (gone && !ride && (off || stood || parkAt != nil)) {
            if parkAt == nil { parkAt = now }
            if now - parkAt! > 180, lm.desiredAccuracy != kCLLocationAccuracyHundredMeters { lm.desiredAccuracy = kCLLocationAccuracyHundredMeters; meter.log("💤 停車超過 3 分鐘，定位調粗省電") }
            if now - parkAt! > 10800 { stop(); keep(true); return }      // 過夜：隔天打開還是同一趟
        } else if parkAt != nil {
            parkAt = nil
            if lm.desiredAccuracy != kCLLocationAccuracyBest { lm.desiredAccuracy = kCLLocationAccuracyBest; meter.log("定位調回最準") }
        }
        if tickAt > 0, parkAt != nil || now - (stillAt ?? now) > 120 { rest += parkAt != nil ? now - tickAt : min(5, now - tickAt) }
        tickAt = now
        guard on, !done, let track, let f, let to else { return }
        let pos = f.now(now), i = track.next(pos - 4), t = track.turns[i], d = max(0, t.s - pos), left = max(0, track.total - pos)
        if strays > 0, i > 0 || pos > 400 { strays = 0 }      // 照走了

        let move = drive.map { $0.moving && !still } ?? meter.moving ?? (f.speed > 1)
        if move || f.speed > 1.5 { stillAt = nil } else if stillAt == nil { stillAt = now }
        meter.still = !move
        passVia(track, pos, now)
        if left < 22 || (left < 60 && now - (stillAt ?? now) > 6) { arrive(); return }
        // 目的地在對面、停車場在旁邊：在附近熄火（或停了 3 分鐘）就算到了
        let goal = min(lastFix.map { $0.acc < 65 ? Router.km($0.at, to.at) * 1000 : 1e9 } ?? 1e9, away(track, track.total))
        if todo.isEmpty, drive == nil, passed + pos > 100, goal < 250 && parked(now) || goal < 150 && now - (stillAt ?? now) > 180 {
            meter.log(String(format: "🅿️ 停在離目的地（或路線終點）直線 %.0f 公尺的地方，當作到了", goal)); arrive(); return
        }
        if now >= nightAt {
            nightAt = now + 20
            let p = track.point(pos)
            var a = Sun.night(p, Date()), b = Sun.night(p, Date().addingTimeInterval(45))
            #if targetEnvironment(simulator)
            if let x = forceNight { a = x; b = x }
            #endif
            if !lit { lit = true; night = a; meter.night = a }
            if a != sky || skyAt == 0 { sky = a; skyAt = now }
            turning = b != night
        }
        let late = f.time.map { now - $0 } ?? 99, lost = late > 5
        text(track, pos, t, d, left, now, lost)
        guard !rerouting else { if now - rerouteAt > 1 { meter.busyRoute() }; return }

        // 要放在儀表裡的圖，最急的排前面。照官方：一過彎就把後面的圖先傳好，不管還有多遠，要換畫面時圖早就在儀表裡
        let far = Self.early, v = max(f.speed, 5), book = album, stage = d <= 150 ? 2 : 1, near = d <= far, soon = d <= far + v * 8
        func tone(_ n: Bool) -> String { n ? "夜" : "日" }
        func img(_ k: String, _ make: @escaping @Sendable () -> Data) -> Meter.Pic { Meter.Pic(key: k) { book.get(k) { autoreleasepool { make() } } } }
        func turn(_ t: Track, _ i: Int, _ stage: Int, _ n: Bool) -> Meter.Pic { img("\(t.no)\(tone(n))-彎\(i)-\(stage)") { Painter.turn(t, i, stage: stage, night: n) } }
        func ahead(_ t: Track, _ i: Int, _ n: Bool) -> Meter.Pic { let x = t.turns[i]; return img("直走-\(x.type)\(tone(n))") { Painter.straight(x, night: n) } }
        func bar(_ s: String, _ then: Int?, _ n: Bool) -> Meter.Pic { img("上-\(s)-\(then ?? 0)\(tone(n))") { Painter.top(s, then: then, night: n) } }
        func word(_ t: Track, _ i: Int, _ n: Bool) -> Meter.Pic {      // 150 公尺內馬上又有彎，上條多畫一個小箭頭
            let a = t.turns[i], b = i + 1 < t.turns.count ? t.turns[i + 1] : nil
            return bar(a.word, b.flatMap { !a.end && !a.via && !$0.end && !$0.via && $0.s - a.s < 150 ? $0.type : nil }, n)
        }
        /// 第 1 頁中間的圖和上條
        func face(_ t: Track, _ i: Int, _ d: Double, _ n: Bool) -> [Meter.Pic] { d <= far ? [turn(t, i, d <= 150 ? 2 : 1, n), word(t, i, n)] : [ahead(t, i, n), bar("直走", nil, n)] }
        let eta = show.eta, rest = Self.short(left)      // 下條：字變了才換，最快 6 秒換一次
        if low != (eta, rest), now - lowAt > 6 { low = (eta, rest); lowAt = now }
        let l = low
        func under(_ n: Bool) -> Meter.Pic { img("下-\(l.eta)-\(l.left)\(tone(n))") { Painter.low(l.eta, l.left, night: n) } }

        // 換日夜：另一套圖先傳好，再一次換掉；快到路口時不換
        var other: [Meter.Pic] = []
        if turning || sky != night {
            other = face(track, i, d, !night) + [under(!night)]
            if sky != night, link != .running || now - skyAt > 240 || ((d > 150 || !move) && other.allSatisfy { meter.have($0.key) }) {
                night = sky; meter.night = night; turning = false; other = []
                meter.log(night ? "🌙 換成晚上的圖" : "☀️ 換成白天的圖")
            }
        }
        let nt = night, key = "\(track.no)\(tone(nt))"
        var want = face(track, i, d, nt), fr = Frame()
        fr.dist = Int(d.rounded())
        fr.icon = d > 1000 ? 34 : d > 500 ? t.icon.0 : t.icon.1
        fr.pics = near ? [want[0].key, "\(key)-彎\(i)-\(3 - stage)"] : [want[0].key]
        fr.id = near ? "\(key)-彎\(i)" : "\(key)-直\(i)"; fr.top = want[1].key
        if soon, !near { want += [turn(track, i, stage, nt), word(track, i, nt)] }
        want.append(under(nt))
        fr.low = meter.newest([want[want.count - 1].key], like: "下-", end: tone(nt))
        want += other
        if move, meter.page < 2 { halt = nil } else {   // 停車（或儀表正停在第 2 頁以後）：全螢幕圖；停很久每分鐘更新、走遠了也更新
            if halt == nil || now - halt!.at > 60 || abs(pos - halt!.pos) > 80 || !halt!.key.hasPrefix(key) {
                stopNo += 1
                halt = Stop(key: "\(key)-停\(stopNo)", at: now, pos: pos, whole: Painter.wholeLens(track, pos), near: Painter.nearLens(track, pos))
            }
            let k = halt!.key, p = halt!.pos, w = halt!.whole, n = halt!.near, s = show, name = to.name, bat = UIDevice.current.batteryLevel, me = track.point(pos)
            want.append(img(k + "附近") { Painter.near(track, p, n, night: nt) })
            want.append(img(k + "全程") { Painter.whole(track, p, w, night: nt) })
            want.append(img(k + "資訊") { Painter.info(name, eta: s.eta, left: s.left, km: s.km, battery: bat < 0 ? -1 : Int((bat * 100).rounded()), via: s.via, night: nt) })
            fr.near = k + "附近"; fr.nearAt = n.px(me); fr.all = k + "全程"; fr.allAt = w.px(me); fr.info = k + "資訊"
        }
        if !soon { want += [turn(track, i, stage, nt), word(track, i, nt)] }
        if stage == 1 { want.append(turn(track, i, 2, nt)) }
        if let s = spare, s.of == track.no, s.turn == i, d < max(300, v * 20) { let j = s.track.next(3); want += face(s.track, j, s.track.turns[j].s, nt) }
        want.append(img(Meter.swap(nt)) { Painter.card(done: false, night: nt) })
        for j in i + 1 ..< max(i + 1, min(i + 3, track.turns.count)) where j == i + 1 || track.turns[j].s - t.s < 600 {   // 後面兩個彎
            let g = track.turns[j].s - track.turns[j - 1].s
            if g > far { want += [ahead(track, j, nt), bar("直走", nil, nt)] }
            if g > 150, j == i + 1 { want.append(turn(track, j, 1, nt)) }      // 離前一個彎不到 150 公尺的只會用到近的那張
            want += [turn(track, j, 2, nt), word(track, j, nt)]
        }
        if left < 1500 { want.append(img(Meter.done(nt)) { Painter.card(done: true, night: nt) }) }
        var seen = Set<String>()
        want = want.filter { seen.insert($0.key).inserted }
        meter.want = want
        meter.show(fr)
        paint(track, pos, near ? turn(track, i, stage, nt) : nil, key)
        prepare(track, i, d, f.speed)

        if now - noteAt > (parkAt == nil ? 15 : 300) {
            noteAt = now
            meter.log(String(format: "📍 %.0f/%.0f 公尺，%.0f km/h，離路線 %.0f，誤差 %.0f，%@ %d 公尺，離目的地直線 %.0f，定位 %d 筆，記憶體 %d MB%@", pos, track.total, f.speed * 3.6, f.gap, lastFix?.acc ?? -1.0, t.text, fr.dist, min(goal, 999_999), fixes, Self.mem(), lost ? "，沒訊號 \(Int(late)) 秒" : "") + (meter.wheel.map { now - $0.at < 12 ? "，儀表車速 \(Int(($0.v * 3.6).rounded()))" : "" } ?? "") + (ProcessInfo.processInfo.thermalState.rawValue > 1 ? "，手機過熱" : ""))
        }
    }

    /// App 現在用了多少記憶體（MB）
    nonisolated static func mem() -> Int {
        var i = task_vm_info_data_t()
        var n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let k = withUnsafeMutablePointer(to: &i) { q in
            q.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) }
        }
        return k == KERN_SUCCESS ? Int(i.phys_footprint / 1_000_000) : -1
    }

    /// 下條用的剩餘距離：遠的時候粗一點，才不用一直換圖
    private static func short(_ m: Double) -> String {
        let k = m / 1000
        if k >= 9.75 { return "\(Int(k.rounded())) 公里" }
        if k >= 3 { return String(format: "%.1f 公里", (k * 2).rounded() / 2) }
        return k >= 0.95 ? String(format: "%.1f 公里", k) : "\(max(1, Int((k * 10).rounded())) * 100) 公尺"
    }

    private func text(_ track: Track, _ pos: Double, _ t: NavTurn, _ d: Double, _ left: Double, _ now: Double, _ lost: Bool) {
        // 時間：原本估的不含紅燈，先多抓三成，再照這趟實際快慢調整
        let plan = track.seconds * left / max(1, track.total), gone = max(0, Date().timeIntervalSince(began) - rest), did = track.seconds * (passed + pos) / max(1, track.total)
        let k = sim ? 1.3 : min(2.2, max(1, (gone + 390) / (did + 300))), sec = plan * k, m = max(1, Int((sec / 60).rounded(.up)))
        var s = Show()
        s.symbol = t.symbol; s.text = t.text; s.road = t.road; s.hook = t.hook
        s.dist = d >= 995 ? String(format: "%.1f 公里", d / 1000) : "\(Int((d / 10).rounded()) * 10) 公尺"
        s.left = m < 60 ? "\(m) 分" : "\(m / 60) 時 \(m % 60) 分"
        s.km = left >= 995 ? String(format: left < 99_500 ? "%.1f 公里" : "%.0f 公里", left / 1000) : "\(Int((left / 10).rounded()) * 10) 公尺"
        let c = Calendar(identifier: .gregorian).dateComponents([.hour, .minute], from: Date().addingTimeInterval(sec))
        s.eta = String(format: "%d:%02d", c.hour ?? 0, c.minute ?? 0)
        s.speed = Int((max(0, f?.speed ?? 0) * 3.6).rounded())
        if rerouting { s.note = "重新規劃中" }
        else if !sim, lm.accuracyAuthorization == .reducedAccuracy { s.note = "請到 設定 → NoodoeTest → 位置，打開「精確位置」" }
        else if fixes == 0 { s.note = "等定位中" }
        else if lost { s.note = "定位訊號弱，先用車速推算" }
        else if meter.forgotten { s.note = "儀表暫時不收圖，停車時會再請你按「同意」" }
        else if now - passedAt < 20 { s.note = "到中繼點「\(passedName)」了，接著往下一站" }
        else if !sim, ProcessInfo.processInfo.isLowPowerModeEnabled { s.note = "低耗電模式開著，定位可能變慢，建議先關掉" }
        if let n = nextStop(track) { s.via = "中繼點 \(kmText(max(0, n.s - pos) / 1000))・\(n.place.name)" }
        show = s
    }

    #if targetEnvironment(simulator)
    var still = false      // 測試：手機畫面不換圖
    func put(_ d: Data) { if let x = UIImage(data: d) { picture = x; here = true } }
    #endif
    /// 手機上那張圖：和儀表同一張；還沒到要顯示轉彎圖的距離時，畫附近地圖
    private func paint(_ track: Track, _ pos: Double, _ p: Meter.Pic?, _ key: String) {
        guard !painting, UIApplication.shared.applicationState != .background else { return }
        #if targetEnvironment(simulator)
        if still { return }
        #endif
        let k = p?.key ?? "\(key)-近\(Int(pos / 15))", nt = night
        guard k != picKey else { return }
        picKey = k; painting = true
        let v = Painter.nearLens(track, pos), near = p == nil
        Task {
            let d = await Task.detached(priority: .userInitiated) { p?.make() ?? Painter.near(track, pos, v, night: nt) }.value
            if let x = UIImage(data: d) { picture = x; here = near }
            painting = false
        }
    }
}
