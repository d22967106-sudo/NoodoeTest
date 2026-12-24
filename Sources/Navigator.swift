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
        if d[k] == nil { d[k] = y; order.append(k); if order.count > 40 { d[order.removeFirst()] = nil } }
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
    private let album = Album()
    private var track: Track?, f: Follower?, to: Place?, drive: Drive?
    private var no = 0                             // 第幾條路線，圖的名字用
    private var loop: Task<Void, Never>?, ending: Task<Void, Never>?
    private var began = Date(), passed = 0.0
    private var lastFix: Fix?, fixes = 0
    private var rerouting = false, nextReroute = 0.0, tries = 0
    /// 停車時的三個全螢幕頁：同一次停車用同一組圖
    private struct Stop { let key: String, at: Double, pos: Double, whole: Lens, near: Lens }
    private var stopNo = 0, halt: Stop?, stillAt: Double?
    private var night = false, nightAt = 0.0, noteAt = 0.0
    private var picKey = "", painting = false
    private var ran = false, parkAt: Double?       // 儀表曾經在導航；什麼時候熄火或斷線
    @Published private(set) var todo: [Place] = []  // 還沒到的中繼點
    private var passedAt = 0.0, passedName = ""
    private var rest = 0.0, tickAt = 0.0           // 休息了多久，估到達時間時要扣掉
    #if targetEnvironment(simulator)
    var forceNight: Bool?
    func lookNight() { nightAt = 0 }
    var trace: ((String) -> Void)?
    var road: Track? { track }
    var place: (pos: Double, gap: Double) { (f?.pos ?? 0, f?.gap ?? 0) }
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
    func start(_ r: RouteResult, _ to: Place, sim: Bool) {
        guard !on else { return }
        self.to = to; self.sim = sim
        paused = false; rate = 1; done = false; picture = nil; picKey = ""
        lastFix = nil; fixes = 0; rerouting = false; nextReroute = 0; tries = 0; halt = nil; stillAt = nil; nightAt = 0; ran = false; parkAt = nil
        began = Date(); passed = 0; rest = 0; tickAt = 0
        todo = r.vias.map(\.place); passedAt = 0
        use(Track(r))
        drive = sim ? Drive(track!) : nil
        meter.log("▶️ \(sim ? "模擬行駛" : "開始導航")：\(kmText(r.km))、\(r.turnCount) 個轉彎、中繼點 \(r.vias.count) 個、路線圖 \(Int(Self.early)) 公尺前顯示、畫圖資料 \(DrawData.shared.ready ? "有" : "沒有")")
        // 模擬時也開定位，鎖螢幕 App 才會繼續跑（0.8.2 實測）
        lm.desiredAccuracy = kCLLocationAccuracyBest
        if lm.authorizationStatus == .authorizedWhenInUse || lm.authorizationStatus == .authorizedAlways {
            lm.allowsBackgroundLocationUpdates = true
            lm.showsBackgroundLocationIndicator = true
        } else { meter.log("⚠️ 沒有定位權限") }
        lm.startUpdatingLocation()
        UIApplication.shared.isIdleTimerDisabled = true
        on = true
        meter.hurry = true
        let old = ending
        loop = Task {
            await old?.value               // 上一趟還在收尾就等它
            if on { meter.begin() }
            while on, !done {
                let t = clock()
                tick()
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, 1 - (clock() - t)) * 1e9))
            }
        }
    }

    private func use(_ t: Track) { track = t; f = Follower(t); no += 1 }

    /// 不去下一個中繼點了，直接從現在的位置重算
    func skip() {
        guard on, !done, let p = todo.first, let x = lastFix else { return }
        todo.removeFirst()
        meter.log("⏭ 跳過中繼點「\(p.name)」，還有 \(todo.count) 個")
        nextReroute = 0
        reroute(x)
    }

    /// 到中繼點了沒：騎過那個位置、離它 60 公尺內，或在 150 公尺內停了半分鐘
    private func passVia(_ track: Track, _ pos: Double, _ now: Double) {
        guard let p = todo.first else { return }
        let s = track.vias.first { $0.place == p }?.s, m = lastFix.map { $0.acc < 50 ? Router.km($0.at, p.at) * 1000 : 1e9 } ?? 1e9
        guard s.map({ pos > $0 - 15 }) ?? false || m < 60 || m < 150 && now - (stillAt ?? now) > 30 else { return }
        todo.removeFirst(); passedAt = now; passedName = p.name
        meter.log("📌 到中繼點「\(p.name)」，還有 \(todo.count) 個")
    }

    /// 使用者按結束
    func stop() {
        guard on else { return }
        meter.log("⏹ 結束導航")
        quiet()
        on = false
        ending = Task { await meter.finish([(104, 1)]) }
    }
    /// 到達後按完成
    func close() { on = false; done = false }

    private func quiet() {
        loop?.cancel()
        lm.stopUpdatingLocation()
        lm.allowsBackgroundLocationUpdates = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func arrive() {
        meter.log("🏁 到達")
        done = true
        show = Show(symbol: "flag.checkered", dist: "到了", text: to?.name ?? "目的地")
        UIApplication.shared.isIdleTimerDisabled = false
        ending = Task {
            await meter.finish([(106, 8), (104, 1)])
            if done || !on { lm.stopUpdatingLocation(); lm.allowsBackgroundLocationUpdates = false }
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

    func got(_ x: Fix) {
        guard on, !done, f != nil, clock() - x.time < 10 else { return }
        lastFix = x; fixes += 1
        if f!.feed(x) == .off { reroute(x) }
    }

    /// 走錯路：從現在的位置、順著車頭方向重算
    private func reroute(_ x: Fix) {
        let now = clock()
        guard !rerouting, now >= nextReroute, parkAt == nil || now - parkAt! < 180, let to else { return }
        rerouting = true; tries += 1
        nextReroute = now + [8, 12, 20, 30][min(tries - 1, 3)]      // 一直接不上時，慢慢拉長間隔
        meter.log(String(format: "↩️ 偏離路線 %.0f 公尺，重新規劃", f?.gap ?? 0))
        meter.reload(101)
        #if targetEnvironment(simulator)
        trace?("reroute")
        #endif
        let h = x.speed > 2.5 ? x.course : nil, via = todo
        Task {
            let t = Date()
            let r = await Task.detached(priority: .userInitiated) { Result { Track(try Router.shared.route(x.at, to.at, heading: h, via: via)) } }.value
            guard on, !done else { rerouting = false; return }
            try? await Task.sleep(nanoseconds: UInt64(max(0, 0.6 + t.timeIntervalSinceNow) * 1e9))
            switch r {
            case .success(let n):
                let v = lastFix ?? x
                if var g = f { passed += g.now(clock()); g = Follower(n); _ = g.feed(v); f = g }
                track = n; no += 1; picKey = ""; halt = nil
                if drive != nil { drive = Drive(n) }
                meter.log(String(format: "✅ 新路線 %@，%.2f 秒", kmText(n.total / 1000), -t.timeIntervalSinceNow))
                meter.reload(105)
                try? await Task.sleep(nanoseconds: 500_000_000)
            case .failure(let e):
                meter.log("❌ 重新規劃失敗：\(e.localizedDescription)，先照原路線")
            }
            rerouting = false
            if case .success(let n) = r, n.vias.map { $0.place } != todo, let v = lastFix { nextReroute = 0; reroute(v) }   // 算到一半又跳過或到了中繼點
        }
    }

    // MARK: 每秒一次
    private func tick() {
        let now = clock()
        var still = false
        if var d = drive {
            // 等按「同意」、熄火時先停著；剛接上儀表也停幾秒，看得到開始的畫面
            let p = meter.phase, hold = p == .linking || p == .asking || p == .keyOff || (p == .running && meter.navCount < 5)
            still = paused || hold
            if still { got(Fix(at: d.t.point(d.s), acc: 5, speed: 0, course: nil, time: now)) } else { let x = d.step(now, rate); drive = d; got(x) }
        }
        // 熄火或斷線超過 3 分鐘：定位調粗省電；超過 3 小時就結束
        if meter.phase == .running { ran = true }
        if meter.phase == .keyOff || (meter.phase == .noMeter && ran) {
            if parkAt == nil { parkAt = now }
            if now - parkAt! > 180, lm.desiredAccuracy != kCLLocationAccuracyHundredMeters { lm.desiredAccuracy = kCLLocationAccuracyHundredMeters; meter.log("💤 停車超過 3 分鐘，定位調粗省電") }
            if now - parkAt! > 10800 { stop(); return }
        } else if parkAt != nil {
            parkAt = nil
            if lm.desiredAccuracy != kCLLocationAccuracyBest { lm.desiredAccuracy = kCLLocationAccuracyBest; meter.log("定位調回最準") }
        }
        if tickAt > 0, parkAt != nil || now - (stillAt ?? now) > 120 { rest += parkAt != nil ? now - tickAt : min(5, now - tickAt) }
        tickAt = now
        guard on, !done, let track, let f else { return }
        let pos = f.now(now), i = track.next(pos - 4), t = track.turns[i], d = max(0, t.s - pos), left = max(0, track.total - pos)
        if f.gap < 25, tries > 0, now > nextReroute + 20 { tries = 0 }

        let move = drive.map { $0.moving && !still } ?? meter.moving ?? (f.speed > 1)
        if move || f.speed > 1.5 { stillAt = nil } else if stillAt == nil { stillAt = now }
        meter.still = !move
        passVia(track, pos, now)
        if left < 22 || (left < 60 && now - (stillAt ?? now) > 6) { arrive(); return }
        if now >= nightAt {
            nightAt = now + 60
            night = Sun.night(track.point(pos), Date())
            #if targetEnvironment(simulator)
            if let x = forceNight { night = x }
            #endif
            meter.night = night
        }
        let late = f.time.map { now - $0 } ?? 99, lost = late > 5
        text(track, pos, t, d, left, now, lost)
        guard !rerouting else { return }

        // 要放在儀表裡的圖。照官方：一過彎就把後面幾個彎的圖先傳好，不管還有多遠，騎長直路時圖早就在儀表裡
        let far = Self.early, key = "\(no)\(night ? "夜" : "日")", v = max(f.speed, 5), nt = night, book = album
        func pic(_ i: Int, _ stage: Int) -> Meter.Pic {
            let k = "\(key)-彎\(i)-\(stage)"
            return Meter.Pic(key: k) { book.get(k) { autoreleasepool { Painter.turn(track, i, stage: stage, night: nt) } } }
        }
        var want: [Meter.Pic] = [], fr = Frame()
        fr.dist = Int(d.rounded())
        fr.icon = d > 1000 ? 34 : d > 500 ? t.icon.0 : t.icon.1
        let stage = d <= 150 ? 2 : 1, soon = d <= far + v * 8
        if soon { want.append(pic(i, stage)) }                                             // 快到的彎最急，其他的排在停車頁後面
        if d <= far { fr.pics = [want[0].key, "\(key)-彎\(i)-\(3 - stage)"] }
        if move, meter.page < 2 { halt = nil } else {   // 停車（或儀表正停在第 2 頁以後）：全螢幕圖；停很久每分鐘更新、走遠了也更新
            if halt == nil || now - halt!.at > 60 || abs(pos - halt!.pos) > 80 || !halt!.key.hasPrefix(key) {
                stopNo += 1
                halt = Stop(key: "\(key)-停\(stopNo)", at: now, pos: pos, whole: Painter.wholeLens(track, pos), near: Painter.nearLens(track, pos))
            }
            let k = halt!.key, p = halt!.pos, w = halt!.whole, n = halt!.near, s = show, name = to?.name ?? "目的地", bat = UIDevice.current.batteryLevel, me = track.point(pos)
            want.append(Meter.Pic(key: k + "附近") { book.get(k + "附近") { autoreleasepool { Painter.near(track, p, n, night: nt) } } })
            want.append(Meter.Pic(key: k + "全程") { book.get(k + "全程") { autoreleasepool { Painter.whole(track, p, w, night: nt) } } })
            want.append(Meter.Pic(key: k + "資訊") { book.get(k + "資訊") { Painter.info(name, eta: s.eta, left: s.left, km: s.km, battery: bat < 0 ? -1 : Int((bat * 100).rounded()), via: s.via, night: nt) } })
            fr.near = k + "附近"; fr.nearAt = n.px(me); fr.all = k + "全程"; fr.allAt = w.px(me); fr.info = k + "資訊"
        }
        if !soon { want.append(pic(i, stage)) }
        if stage == 1 { want.append(pic(i, 2)) }
        for j in i + 1 ..< max(i + 1, min(i + 3, track.turns.count)) {   // 後面兩個彎；離前一個彎不到 150 公尺的只會用到近的那張
            if track.turns[j].s - track.turns[j - 1].s > 150 { want.append(pic(j, 1)) }
            want.append(pic(j, 2))
        }
        meter.want = want
        meter.show(fr)
        paint(track, pos, d <= far ? pic(i, stage) : nil, key)

        if now - noteAt > 15 {
            noteAt = now
            meter.log(String(format: "📍 %.0f/%.0f 公尺，%.0f km/h，離路線 %.0f，誤差 %.0f，%@ %d 公尺，定位 %d 筆%@", pos, track.total, f.speed * 3.6, f.gap, lastFix?.acc ?? -1, t.text, fr.dist, fixes, lost ? "，沒訊號 \(Int(late)) 秒" : ""))
        }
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
        if let p = todo.first, let q = track.vias.first(where: { $0.place == p }) { s.via = "中繼點 \(p.name) \(kmText(max(0, q.s - pos) / 1000))" }
        show = s
    }

    /// 手機上那張圖：和儀表同一張；還沒到要顯示轉彎圖的距離時，畫附近地圖
    private func paint(_ track: Track, _ pos: Double, _ p: Meter.Pic?, _ key: String) {
        guard !painting, UIApplication.shared.applicationState != .background else { return }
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
