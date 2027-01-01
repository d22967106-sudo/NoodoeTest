// 儀表連線：配件通道、A5 5A 封包、握手校時、導航任務、傳圖。做法照 0.8.2 在實車測成功的版本
import UIKit
import ExternalAccessory

extension Data {
    mutating func le<T: FixedWidthInteger>(_ v: T) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }
    var hex: String { map { String(format: "%02x", $0) }.joined(separator: " ") }
    /// 第 i 個 byte 起的 16 位元數字
    func u16(_ i: Int) -> Int { i + 1 < count ? Int(self[startIndex + i]) | Int(self[startIndex + i + 1]) << 8 : -1 }
}

/// 儀表的一條通道。實車是配件連線，模擬器用假儀表代替
struct Pipe { let input: InputStream, output: OutputStream, owner: AnyObject? }
@MainActor protocol MeterPort: AnyObject {
    var info: String? { get }              // 連著的儀表；沒連上是 nil
    var link: Int? { get }                 // 這次連線的編號，斷線再連上會換一個
    func open(_ proto: String) -> Pipe?
    func refresh()                         // 重新向系統要配件清單
}

@MainActor final class RealPort: MeterPort {
    private func find(_ p: String) -> EAAccessory? { EAAccessoryManager.shared().connectedAccessories.first { $0.protocolStrings.contains(p) } }
    var info: String? { find("sunray.control").map { "\($0.name)／\($0.modelNumber)／韌體 \($0.firmwareRevision)" } }
    var link: Int? { find("sunray.control")?.connectionID }
    func open(_ proto: String) -> Pipe? {
        guard let a = find(proto), let s = EASession(accessory: a, forProtocol: proto), let i = s.inputStream, let o = s.outputStream else { return nil }
        return Pipe(input: i, output: o, owner: s)
    }
    /// 有人遇過 App 在背景時配件重新連上，系統沒通知、清單也沒更新：重新登記一次，系統會再給一次清單
    func refresh() {
        let m = EAAccessoryManager.shared()
        m.unregisterForLocalNotifications(); m.registerForLocalNotifications()
    }
}

/// 紀錄：畫面看得到，也存成檔案，App 被系統關掉也不會不見
@MainActor final class LogBook: ObservableObject {
    private(set) var lines: [String] = []
    private let fmt = DateFormatter()
    private var file: FileHandle?
    private static let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    private static let now = dir.appendingPathComponent("log.txt"), old = dir.appendingPathComponent("log_old.txt")
    init() {
        fmt.dateFormat = "HH:mm:ss.SSS"
        Self.turn(Self.now, Self.old)
        FileManager.default.createFile(atPath: Self.now.path, contents: nil)
        file = try? FileHandle(forWritingTo: Self.now)
    }
    /// 打開 App 時，上次的紀錄換到「上一次」。上次只是打開看看、沒有真的導航，就不蓋掉騎車那次的
    nonisolated static func turn(_ now: URL, _ old: URL) {
        let fm = FileManager.default
        func rode(_ u: URL) -> Bool { ((try? String(contentsOf: u, encoding: .utf8)) ?? "").contains("▶️ 開始導航") }
        if rode(old), !rode(now) { try? fm.removeItem(at: now); return }
        try? fm.removeItem(at: old)
        try? fm.moveItem(at: now, to: old)
    }
    func add(_ s: String) {
        let l = fmt.string(from: Date()) + " " + s
        if UIApplication.shared.applicationState != .background { objectWillChange.send() }      // 背景時不重畫：畫面一直更新會拖慢定位，iOS 就把 App 停掉
        lines.append(l)
        if lines.count > 5000 { lines.removeFirst(1000) }
        try? file?.write(contentsOf: Data((l + "\n").utf8))
        #if targetEnvironment(simulator)
        if let o = SelfTest.env["NT_OUT"] { SelfTest.tee(l, o + "/app.txt") }
        #endif
    }
    var text: String { Self.brief((try? String(contentsOf: Self.now, encoding: .utf8)) ?? lines.joined(separator: "\n")) }
    var last: String { Self.brief((try? String(contentsOf: Self.old, encoding: .utf8)) ?? "") }
    /// 騎好幾個小時的紀錄很長：頭尾各留 200 行，中間去掉一切正常的，定位每 5 分鐘留一筆
    nonisolated static func brief(_ s: String) -> String {
        let l = s.split(separator: "\n", omittingEmptySubsequences: false)
        guard l.count > 1200 else { return s }
        var n = 0
        let mid = l[200..<(l.count - 200)].filter { x in
            if x.contains("📍") { n += 1; return n % 20 == 1 }
            return !["🖼", "🛵", "🛑", "📺"].contains { x.contains($0) } || x.contains("❌") || x.contains("⚠️")
        }
        var out = Array(l.prefix(200))
        out += mid
        out += l.suffix(200)
        return "（紀錄共 \(l.count) 行，中間只留重點）\n" + out.joined(separator: "\n")
    }
}

/// 一次導航更新。圖用名字指定，還沒傳好的就先不帶
struct Frame {
    var dist = 0
    var icon: UInt8 = 34
    var pics: [String] = []                                  // 轉彎圖：用第一張已經傳好的
    var top: String?, low: String?                           // 第 1 頁上下兩條
    var id = ""                                              // 同一個畫面（同一個彎）用同一個名字
    var info: String?, all: String?, near: String?           // 停車時的三個全螢幕頁
    var allAt = CGPoint.zero, nearAt = CGPoint.zero          // 目前位置在圖上的點
    func has(_ k: String) -> Bool { pics.contains(k) || [top, low, info, all, near].contains(k) }
}

@MainActor
final class Meter: NSObject, ObservableObject, StreamDelegate {
    enum Phase: Equatable {
        case idle, noMeter, linking, keyOff, asking, running, refused, page, failed(String)
        var text: String {
            switch self {
            case .idle: return "沒有在導航"
            case .noMeter: return "找不到儀表。鑰匙轉 ON、手機藍牙打開、官方 Noodoe App 關掉"
            case .linking: return "連線中"
            case .keyOff: return "鑰匙 OFF，轉 ON 會自動接回"
            case .asking: return "請按儀表上的「同意」"
            case .running: return "儀表導航中"
            case .refused: return "儀表上按了不同意"
            case .page: return "正在換時鐘頁，好了就開始導航"
            case .failed(let s): return s
            }
        }
    }
    struct Pic { let key: String; let make: @Sendable () -> Data }

    @Published private(set) var phase: Phase = .idle { didSet { if phase != oldValue { log("◆ \(phase.text)") } } }
    @Published private(set) var linked = false
    @Published private(set) var busy = false                 // 手動按鈕在忙
    let book = LogBook()
    private(set) var key: Bool?                              // 鑰匙；nil＝還不知道
    private(set) var moving: Bool? { didSet { if moving == false, oldValue != false { wheel = (0, Date().timeIntervalSinceReferenceDate) } } }   // 儀表說車子有沒有在動（194）
    /// 儀表回報的車速（公尺／秒）和時間。讀騎乘狀態的最後一個 byte；12/16 官方側錄和導航距離對得上，錶速比實際快約一成
    private(set) var wheel: (v: Double, at: Double)?
    var blind = false                                        // 沒有定位（隧道、地下道）：騎乘狀態改成每 5 秒讀一次，用車速推算位置
    private(set) var screen = -1, page = 0                   // 儀表現在的畫面、導航畫面第幾頁（193）
    let clock = ClockState()                                 // 沙灘時鐘頁
    @Published private(set) var paging = false               // 正在裝時鐘頁
    private var pages = Set<Int>()                           // 裝時鐘頁用過的任務編號：太晚才到的回覆，分得出不是導航的「同意」
    private var odo: Int?                                    // 這次連線讀到的里程
    var want: [Pic] = [] { didSet { pump() } }               // 要放在儀表裡的圖，前面的先傳

    private let port: MeterPort
    private var ctl: Pipe? { didSet { if linked != (ctl != nil) { linked = ctl != nil } } }
    private var dat: Pipe?
    private var outC = Data(), outD = Data()
    private var inbox: [ObjectIdentifier: Data] = [:]
    private var waiters: [UInt8: (id: Int, ok: (Data) -> Bool, done: (Data?) -> Void)] = [:]
    private var seq = 0, rx = 0, offs = 0, blocked = 0
    private var linkID: Int?, deaf = 0                       // 開通道時的連線編號；連續幾次開了通道卻收不到資料
    private var shaken = false                               // 這條通道握過手了
    private var ghost = false                                // 是我們自己關掉的，儀表可能還留著舊任務：接回後先請它結束
    /// 官方 Noodoe App 也在背景時會互搶通道。照 12/24、12/26 兩趟實車紀錄：它一連上就開，3 秒後還開著才停手，不然每 3.6 秒再搶一次；
    /// 我們在畫面上時它搶不走，但也不會停，一鎖手機就被搶走，儀表跳回原始頁。所以先讓它連完，到這個時間再接手，它就不會再搶
    private var calm = Date.distantPast
    @Published private(set) var robbed = 0                   // 這趟被搶走幾次
    private var alone: Date?, looked = Date.distantPast, eager = false      // 什麼時候開始找不到儀表、上次重新要配件清單的時間、不用等
    private var asked = 0, answered = 0                      // 讀騎乘狀態：連續幾次沒有任何回應、這次連線回過幾次
    var night = false                                        // 儀表用夜間顏色
    private var beat: Timer?
    private var wanted = false, again = false, loop: Task<Void, Never>?
    var hurry = false                                        // 收尾畫面不用等
    private var task: UInt16 = 0, taskOpen = false, closing = false
    /// 儀表還沒收到「結束」的導航任務，0＝沒有。存起來，斷線或 App 被關掉以後才有辦法請儀表結束它
    private var left: Int {
        get { UserDefaults.standard.integer(forKey: "task") }
        set { UserDefaults.standard.set(newValue, forKey: "task") }
    }
    private var ft: UInt16 = 13, fileNo: UInt16 = 0
    private var store: [String: (file: UInt16, ft: UInt16, used: Date, size: Int)] = [:]
    private var taken = Set<UInt16>()                        // 儀表裡還有的圖的編號，包括沒刪成功的
    /// 圖的編號 1 到 250 輪流用（官方 Android 也是刪掉再重用；有人在 AK550 上用到 250）
    /// quiet：這麼多秒沒傳圖就補傳一張。儀表太久沒收到圖可能會忘記這趟導航：有人讀儀表的程式推算是 40 到 60 秒
    #if targetEnvironment(simulator)
    static var top: UInt16 = 250, quiet = 30.0
    func number(from n: UInt16) { fileNo = n }
    var has: [String] { store.keys.sorted() }
    var onTop: String? { last?.top.flatMap { store[$0] == nil ? nil : $0 } }      // 上條現在顯示哪一張
    var counts: (ok: Int, bad: Int, again: Int, lost: Int, idle: Double) { (tally.ok, tally.bad, tally.again, tally.lost, tally.idle) }
    #else
    static let top: UInt16 = 250, quiet = 30.0
    #endif
    private var lastFile = Date()                            // 最後一次傳圖的動作
    private var refused = 0                                  // 連續幾張圖一開始就傳不進去
    private static let most = 20                             // 官方在這台車上同時放過 21 張
    private static let heap = 392_000                        // 同時放的圖加起來不超過這麼多 bytes：官方在這台車上放過 393 KB（十進位）
    private static func guess(_ k: String) -> Int { k.hasPrefix("上-") || k.hasPrefix("下-") ? 14_000 : 38_830 }   // 還沒畫的圖先當最大的算
    private var cap = most                                   // 最多放幾張；儀表說放不下就改少，只留 want 前面的
    /// 儀表不收圖了，可能忘了這趟導航。等停車再重新開始，因為要再按一次「同意」
    var forgotten: Bool { refused > 1 && phase == .running }
    var still = false                                        // 車子停著，由導航每秒更新
    private var reopened = Date.distantPast
    private struct Tally { var ok = 0, bad = 0, again = 0, idle = 0.0, asks = 0, lost = 0, navs = 0, dead = 0 }
    private var tally = Tally()                              // 整趟的統計，結束時寫進紀錄
    private var bad: [String: (n: Int, until: Date)] = [:]
    private var sending = false, told = false
    private var last: Frame?, hold: (f: Frame, at: Date, n: Int)?    // 儀表現在的畫面；圖還沒到、等著換上去的畫面，等了幾次更新
    private var lastNav = Date.distantPast, lastRide = Date.distantPast, dataRetry = Date.distantPast
    private(set) var navCount = 0
    private var seen: [String: Int] = [:]

    init(_ port: MeterPort) {
        self.port = port
        super.init()
        log("NoodoeTest \(appVersion) 啟動，iOS \(UIDevice.current.systemVersion)")
        EAAccessoryManager.shared().registerForLocalNotifications()
        let nc = NotificationCenter.default
        func on(_ n: Notification.Name, _ f: @escaping @MainActor (Meter, Bool) -> Void) {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] x in
                let ours = (x.userInfo?[EAAccessoryKey] as? EAAccessory).map { $0.protocolStrings.contains("sunray.control") } ?? true
                MainActor.assumeIsolated { if let self { f(self, ours) } }
            }
        }
        on(.EAAccessoryDidConnect) { if $1 { $0.plugged(true) } }
        on(.EAAccessoryDidDisconnect) { if $1 { $0.plugged(false) } }
        on(UIApplication.didEnterBackgroundNotification) { m, _ in
            m.log("📱 App 進入背景")
            if !m.wanted, !m.paging, !m.later, m.ctl != nil { m.close("沒有在導航，讓出儀表") }   // 不佔著，官方 App 才能用
        }
        on(UIApplication.willEnterForegroundNotification) { m, _ in
            m.log("📱 App 回到前景")
            m.alone = nil; m.looked = .distantPast; m.eager = true      // 還沒接上的話，馬上重新要一次清單
        }
        on(UIApplication.willTerminateNotification) { m, _ in m.log("📱 App 被關閉") }
    }

    func log(_ s: String) { book.add(s) }
    private func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    private func wait(_ most: Double = .infinity, _ until: () -> Bool) async {
        let t = Date()
        while !until(), -t.timeIntervalSinceNow < most { await nap(0.1) }
    }

    /// 手機裡還有官方 Noodoe App：它也會搶著連，剛連上先讓它 5 秒。卸載了就在設定關掉，早 3.5 秒接上（使用者 1/1 要的）
    static var rival: Bool { !UserDefaults.standard.bool(forKey: "rivalOff") }

    // MARK: 連線
    func plugged(_ on: Bool) {
        log(on ? "🔌 儀表連上手機" : "🔌 儀表斷線")
        if on { calm = Date(timeIntervalSinceNow: Self.rival ? 5 : 0) }
        if !on, ctl != nil { close("配件斷線") } else { stale() }
    }
    /// App 在背景時系統偶爾漏掉斷線通知，通道看起來還開著，其實已經沒用了：連線編號換了，或讀騎乘狀態一直沒回應，就關掉重連
    private func stale() {
        guard ctl != nil else { return }
        let why: String? = if let n = port.link, let o = linkID, n != o { "儀表重新連過，換新的通道" }
            else if asked >= 2, port.info == nil { "儀表不見了，系統沒通知" }
            else if asked >= 4, answered >= 2 { "連續 \(asked) 次沒有回應" } else { nil }
        if let why { tally.dead += 1; ghost = left > 0; close(why) }
    }

    private func attach(_ p: Pipe) {
        for s in [p.input as Stream, p.output as Stream] { s.delegate = self; s.schedule(in: .main, forMode: .common); s.open() }
    }
    private func detach(_ p: Pipe) {
        p.input.delegate = nil; p.output.delegate = nil
        for s in [p.input as Stream, p.output as Stream] { s.close(); s.remove(from: .main, forMode: .common) }
        inbox[ObjectIdentifier(p.input)] = nil
    }

    private func connect() async -> Bool {
        if ctl != nil { return true }
        guard let i = port.info else { return false }
        guard let p = port.open("sunray.control") else {
            blocked += 1
            if blocked <= 2 { log("❌ 開不了通道（官方 Noodoe App 可能正在用）") }
            return false
        }
        blocked = 0
        ctl = p; outC = Data(); linkID = port.link; asked = 0; answered = 0; shaken = false
        attach(p)
        await wait(3) { p.output.streamStatus == .open && p.output.hasSpaceAvailable }
        log("✅ 開啟通道：\(i)")
        await nap(0.5)
        return ctl != nil
    }

    private func close(_ why: String) {
        log("關閉通道：\(why)")
        let a = dat, b = ctl
        ctl = nil; dat = nil
        if let a { detach(a) }
        if let b { detach(b) }
        outC = Data(); outD = Data(); inbox = [:]
        beat?.invalidate(); beat = nil
        key = nil; moving = nil; wheel = nil; screen = -1; page = 0; offs = 0; odo = nil
        taskOpen = false; store = [:]; bad = [:]; taken = []; refused = 0
        let w = waiters
        waiters = [:]
        for x in w.values { x.done(nil) }
    }

    /// 照官方，傳圖的通道只在導航任務期間開著
    private func openData() {
        guard dat == nil else { return }
        guard let p = port.open("sunray.data") else { log("⚠️ 傳圖通道開不起來"); return }
        dat = p; outD = Data()
        attach(p)
    }
    private func closeData() {
        guard let p = dat else { return }
        dat = nil; outD = Data()
        detach(p)
    }

    // MARK: 送收
    private func pack(_ cmd: UInt8, _ attr: UInt8, _ d: Data) -> Data {
        var f = Data([0xA5, 0x5A, cmd, attr, 0, 0])
        f.le(UInt32(d.count))
        return f + d
    }
    private func send(_ cmd: UInt8, _ attr: UInt8, _ d: Data = Data(), data: Bool = false) {
        if data {
            if taskOpen { tally.idle = max(tally.idle, -lastFile.timeIntervalSinceNow) }
            lastFile = Date()
            outD.append(pack(cmd, attr, d)); flushD()
        } else { outC.append(pack(cmd, attr, d)); flushC() }
    }
    /// 能寫多少先寫多少，剩下的等通道有空再寫
    private func write(_ q: Data, _ o: OutputStream?) -> Data {
        guard let o else { return Data() }
        var q = q
        while o.hasSpaceAvailable, !q.isEmpty {
            let n = q.withUnsafeBytes { o.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: $0.count) }
            if n <= 0 { log("⚠️ 寫出失敗 \(n)"); break }
            q = Data(q.dropFirst(n))
        }
        return q
    }
    private func flushC() { outC = write(outC, ctl?.output) }
    private func flushD() { outD = write(outD, dat?.output) }

    nonisolated func stream(_ s: Stream, handle e: Stream.Event) { MainActor.assumeIsolated { event(s, e) } }
    private func event(_ s: Stream, _ e: Stream.Event) {
        switch e {
        case .hasSpaceAvailable:
            if s === ctl?.output { flushC() } else if s === dat?.output { flushD() }
        case .hasBytesAvailable:
            guard let i = s as? InputStream else { return }
            let id = ObjectIdentifier(i)
            var b = [UInt8](repeating: 0, count: 4096)
            while i.hasBytesAvailable {
                let n = i.read(&b, maxLength: b.count)
                if n <= 0 { break }
                inbox[id, default: Data()].append(b, count: n)
                rx += n; asked = 0
            }
            parse(id)
        case .errorOccurred, .endEncountered:
            let why = e == .errorOccurred ? "錯誤 \(s.streamError?.localizedDescription ?? "")" : "對方結束"
            if s === dat?.input || s === dat?.output { log("⚠️ 傳圖通道\(why)"); closeData() } else if s === ctl?.input || s === ctl?.output {
                calm = Date(timeIntervalSinceNow: 4.6)
                close(why)
                if port.info != nil {      // 儀表還連著，通道卻被關掉：是別的 App 開了同一條
                    robbed += 1
                    if robbed == 1 { log("🤝 通道被別的 App 搶走，多半是官方 Noodoe App。先讓它連完再接手；把它往上滑掉就不會搶") }
                }
            }
        default: break
        }
    }

    private func parse(_ id: ObjectIdentifier) {
        while let d = inbox[id] {
            let b = [UInt8](d)
            guard let i = (0..<max(0, b.count - 1)).first(where: { b[$0] == 0xA5 && b[$0 + 1] == 0x5A }) else {
                inbox[id] = b.last == 0xA5 ? Data([0xA5]) : nil
                return
            }
            let r = b[i...]
            if r.count < 10 { inbox[id] = Data(r); return }
            let n = Int(b[i + 6]) | Int(b[i + 7]) << 8 | Int(b[i + 8]) << 16 | Int(b[i + 9]) << 24
            if n < 0 || n > 20000 { inbox[id] = Data(r.dropFirst(2)); continue }
            if r.count < 10 + n { inbox[id] = Data(r); return }
            inbox[id] = Data(r.dropFirst(10 + n))
            handle(b[i + 2], b[i + 3], Data(b[(i + 10)..<(i + 10 + n)]))
        }
    }

    private func handle(_ cmd: UInt8, _ attr: UInt8, _ p: Data) {
        switch cmd {
        case 193 where p.count >= 4:   // 儀表換畫面
            let s = p.u16(0) | p.u16(2) << 16, g = p.count > 42 ? Int(p[42]) : 0
            if s != screen || g != page { log("📺 儀表畫面：\(Self.view(s, g))") }
            screen = s; page = g
        case 194 where p.count >= 1:   // 起步、停車
            moving = p[0] != 0
            log(moving! ? "🛵 起步" : "🛑 停車")
            if moving!, blind { lastRide = .distantPast }     // 隧道裡又開始走，馬上讀車速
        case 195 where p.count >= 1:   // 鑰匙
            key = p[0] != 0; offs = 0
            log(key! ? "🔑 鑰匙 ON" : "🔑 鑰匙 OFF")
            if key! { send(12, 1); send(2, 2, phone()) }     // 照官方：鑰匙 ON 就校時
        case 10 where p.count >= 5 && p.u16(0) == 0 && p[4] == 1 && waiters[10]?.ok(p) != true:   // 取消以後才按「同意」：把它結束掉
            let id = p.u16(2)
            if pages.contains(id) {      // 裝時鐘頁的「開始」太晚才回：把它結束掉
                log("⚠️ 時鐘頁的任務 \(id) 太晚才回，結束它")
                if shaken { send(10, 2, pageDeal(3, id, 0, Data(count: 16))) }
                break
            }
            if taskOpen, id == Int(task) { log("儀表又回了一次同意，不理它"); break }
            log("⚠️ 儀表太晚才同意，結束任務 \(id)")
            if shaken { send(10, 2, deal(3, id)) } else { left = id; ghost = true }      // 剛重連、還沒握手：握完手再請它結束
        case 12 where p.count >= 3 && p.u16(0) == 0:
            answered += 1
            if p.count >= 11 { wheel = (Double(p[p.startIndex + 10]) / 3.6 * 0.9, Date().timeIntervalSinceReferenceDate) }
            if p.count >= 7 { let k = p.u16(3) | p.u16(5) << 16; if k > 0 { odo = k; if clock.odo != k { clock.odo = k } } }      // 剛轉 ON 的頭幾秒、熄火才連上時會回 0（12/16 官方側錄），不能當真
            if p[2] != 0 { key = true; offs = 0 } else { offs += 1; if offs >= 2 || key == nil { key = false } }
        default:
            if attr & 8 == 0 {
                let k = "\(cmd)/\(attr)", n = seen[k, default: 0] + 1
                seen[k] = n
                if n <= 5 { log("收到沒看過的 指令\(cmd) 屬性\(attr)：\(p.prefix(80).hex)") }
            } else if p.u16(0) != 0, waiters[cmd] == nil, !(cmd == 14 && p.u16(0) == 5) { log("⚠️ 指令\(cmd) 回狀態 \(Self.name(p.u16(0)))") }   // 14 在鑰匙 ON 時固定回 5，沒影響
        }
        if attr & 8 != 0, let w = waiters[cmd], w.ok(p) { waiters[cmd] = nil; w.done(p) }
    }

    /// 送出並等回覆；沒等到回 nil
    private func request(_ cmd: UInt8, _ attr: UInt8, _ d: Data = Data(), timeout: Double = 3, data: Bool = false, ok: @escaping (Data) -> Bool = { _ in true }) async -> Data? {
        guard (data ? dat : ctl) != nil else { return nil }
        return await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            seq += 1
            let id = seq
            waiters.removeValue(forKey: cmd)?.done(nil)
            waiters[cmd] = (id, ok, { c.resume(returning: $0) })
            send(cmd, attr, d, data: data)
            expire(cmd, id, timeout, timeout)
        }
    }
    private func expire(_ cmd: UInt8, _ id: Int, _ s: Double, _ timeout: Double) {
        let due = Date(timeIntervalSinceNow: s)
        DispatchQueue.main.asyncAfter(deadline: .now() + s) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let w = self.waiters[cmd], w.id == id else { return }
                if -due.timeIntervalSinceNow > 0.3 { self.expire(cmd, id, 1, timeout); return }      // App 剛剛卡住了：回覆可能早就到了，只是還沒讀，再等 1 秒
                self.waiters[cmd] = nil
                self.log("⏱ 指令\(cmd) 等了 \(Int(timeout)) 秒沒有回覆")
                w.done(nil)
            }
        }
    }

    /// 儀表回報的畫面。低位元組是前面的、高位元組是背景的（12/27 車上：1040＝時鐘頁在前、導航在後面）；導航的頁碼是 1、2、4、8
    static func view(_ s: Int, _ g: Int) -> String {
        let n = [0: "原始頁", 4: "導航", 16: "時鐘頁"], a = s & 255, b = s >> 8 & 255
        return (n[a] ?? "代號 \(a)") + (a == 4 ? "第 \([1: 1, 2: 2, 4: 3, 8: 4][g] ?? g) 頁" : "") + (b == 0 ? "" : "，後面是\(n[b] ?? "代號 \(b)")")
    }
    static func name(_ s: Int) -> String {
        let n = [0: "成功", 1: "記憶體不足", 2: "找不到", 3: "不支援", 4: "參數錯誤", 5: "狀態不對", 6: "長度錯誤", 7: "旗標錯誤", 8: "資料錯誤", 9: "大小錯誤", 10: "逾時", 13: "忙碌", 14: "裝置錯誤", 15: "按了不同意", 16: "已取消", 21: "已存在", 23: "編號錯誤", 24: "資料損毀", 25: "車在移動"][s]
        return "\(s)" + (n.map { "（\($0)）" } ?? "")
    }

    // MARK: 握手、校時
    private func phone(gps: UInt8 = 0xff) -> Data {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: Date())
        return Data([UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!), UInt8(c.minute!), UInt8(c.second!), UInt8((c.weekday! + 5) % 7 + 1), 3, 3, gps, 0xff, 1])
    }

    /// 照官方：先探詢，再一次連發 5 個指令，每次連線只做一次
    private func handshake() async {
        var n = rx
        outC.append(Data([5, 0, 0, 0, 0])); flushC()
        await wait(2) { rx > n || ctl == nil }
        if rx == n { log("⚠️ 探詢沒有回覆，仍繼續") }
        n = rx
        let name = Data([0, 0, 0, 0, 0x32, 0, 2, 1, 0x0a]) + Data("My Scooter".utf8) + Data([0])
        outC.append(pack(5, 1, Data()) + pack(2, 2, phone()) + pack(4, 2, name) + pack(14, 2, Data([0])))
        let r = await request(12, 1)
        log(rx > n ? "✅ 握手、校時完成，鑰匙 \(r == nil ? "沒有回覆" : key == true ? "ON" : "OFF")" : "❌ 儀表沒有回覆")
        beat?.invalidate()
        beat = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.ctl != nil, !self.wanted { self.send(2, 2, self.phone()) } }   // 導航中照官方不送
        }
        await nap(1.5)
        shaken = ctl != nil
    }

    /// 手動：連線並校時
    func sync() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if ctl != nil { send(2, 2, phone()); log("✅ 已送出校時"); await nap(1); return }
        if wanted { return }   // 導航中會自己連
        guard port.info != nil else { log("❌ 找不到儀表：鑰匙轉 ON、手機藍牙打開、官方 Noodoe App 關掉"); return }
        for _ in 0..<3 {
            let n = rx
            guard await connect() else { return }
            await handshake()
            if rx > n || ctl == nil { return }
            close("開了通道但收不到資料，重開一次"); await nap(1)
        }
    }

    /// 手動：重新連線；導航中會自動接回
    func reconnect() async {
        guard !busy else { return }
        busy = true
        log("🔄 手動重新連線")
        await endTask()
        if ctl != nil { close("手動重新連線") }
        await nap(1)
        busy = false
        if !wanted { await sync() }
    }

    // MARK: 導航任務
    func begin() {
        guard !wanted else { return }
        wanted = true; again = false; hurry = false; still = false; robbed = 0; tally = Tally(); parked = nil
        let old = loop
        if paging { phase = .page }
        loop = Task {
            await old?.value
            if paging { phase = .page; await wait { !paging || !wanted } }      // 裝到一半不要打斷，不然時鐘頁會壞
            await run()
        }
    }
    func askAgain() { again = true }

    /// 結束：依序顯示圖示幾秒（到達 106、結束 104），再刪圖、結束任務
    func finish(_ icons: [(UInt8, Double)]) async {
        if phase == .running, taskOpen {
            hurry = false; hold = nil
            for (i, s) in icons where running {      // 顯示到一半熄火：任務已經收掉，後面的不送
                var f = Frame()
                if i < 100, let p = last { f = p }           // 到了：用自己的圖，不跳原廠畫面
                if i < 100 { f.pics = [Self.done(night)]; f.top = nil; f.low = nil }
                nav(0, i, f); await wait(s) { hurry || !running }
            }
        }
        wanted = false
        if phase == .asking { waiters.removeValue(forKey: 10)?.done(nil) }   // 還沒按同意就取消
        await endTask()
        await loop?.value
        want = []
        if tally.asks > 0 { log(String(format: "📊 這趟：詢問 %d 次、更新 %d 次、傳圖 %d 張（沒傳成 %d）、最久 %.0f 秒沒傳圖（補傳 %d 次）、儀表不收圖 %d 次", tally.asks, tally.navs, tally.ok, tally.bad, tally.idle, tally.again, tally.lost) + (robbed > 0 ? "、通道被別的 App 搶走 \(robbed) 次" : "")) }
        phase = .idle
        if !hurry, tally.navs > 0 { await refreshClock("導航結束") }
        if ctl != nil, !later, UIApplication.shared.applicationState == .background { close("導航結束，讓出儀表") }   // 鎖著螢幕到達時，進背景那次還在導航，沒關到
    }

    private func run() async {
        var tries = 0
        while wanted {
            if ctl == nil {
                guard port.info != nil else {
                    phase = .noMeter
                    let since = alone ?? Date()
                    alone = since
                    await wait(eager ? 3 : 1) { !wanted || port.info != nil }
                    // 找不到超過 1 分鐘（或剛回到前景）：每 20 秒重新要一次清單
                    if wanted, port.info == nil, eager || -since.timeIntervalSinceNow > 60, -looked.timeIntervalSinceNow > 20 {
                        looked = Date(); eager = false
                        port.refresh(); await nap(0.5)
                        if port.info != nil { log("🔎 重新要配件清單以後才看到儀表") }
                    }
                    continue
                }
                alone = nil; eager = false
                phase = blocked > 1 ? .failed("儀表被占用，請把官方 Noodoe App 關掉（往上滑掉）") : .linking
                await nap(1.5)   // 剛連上時會斷線又重連，等穩定
                await wait { !wanted || port.info == nil || Date() >= calm }
                let n = rx
                guard wanted, port.info != nil, await connect() else { await nap(2); continue }
                await handshake()
                tries = 0
                // 通道開了卻完全收不到資料（iOS 27 有 App 遇到，重開通道就好）：關掉重開
                if rx == n, ctl != nil, wanted { deaf += 1; close("開了通道但收不到資料，第 \(deaf) 次重開"); if deaf > 3 { await nap(3) } } else { deaf = 0 }
                continue
            }
            if key != true, await keyState() == false {
                guard wanted, ctl != nil else { continue }
                phase = .keyOff
                await wait(Self.offWait) { key == true || ctl == nil || !wanted }
                if key != true, ctl != nil, wanted { await parkClock() }
                while wanted, ctl != nil, key != true {   // 主要等儀表通知；怕漏掉，偶爾也問一下
                    await wait(120) { key == true || ctl == nil || !wanted }
                    if key != true, ctl != nil, wanted { asked += 1; send(12, 1); await nap(2); stale() }
                }
                if key == true {
                    await nap(1)
                    if clock.half, clock.auto, moving != true, ctl != nil, wanted { phase = .page; await change("接著裝") }      // 熄火時換到一半沒換完：先補完，不要留一頁壞的
                }
                again = false; tries = 0
                continue
            }
            guard wanted, ctl != nil else { continue }
            phase = .asking
            if ghost { ghost = false; await endOld() }
            let st = await ask()
            guard wanted else { break }
            if st == 0 {
                tries = 0
                phase = .running
                await wait { key == false || !taskOpen || !wanted || (forgotten && still && -reopened.timeIntervalSinceNow > 120) }
                if forgotten, still, wanted, taskOpen, key != false { reopened = Date(); log("🔁 儀表不收圖了，趁停車重新開始，請再按一次同意") }
                if key == false { phase = .keyOff }
                if wanted { await endTask() }
                continue
            }
            if ctl == nil || key == false { continue }
            if st == 15 { phase = .refused } else {
                tries += 1
                if tries < (st == 5 || st == 13 ? 10 : 3) {      // 剛接上時儀表可能先回 5，要等它準備好（AK550 車主實測）
                    await endOld(); log("3 秒後再問一次"); await nap(3)
                    if st == 10, moving == true {      // 騎車中沒空按，一直跳出來還會擋畫面
                        log("騎車中，停下來再問")
                        phase = .failed("騎車中沒按到「同意」，停下來會再問一次")      // 手機上才看得到「再問一次」
                        await wait(120) { moving != true || again || ctl == nil || key == false || !wanted }
                        again = false
                    }
                    continue
                }
                phase = .failed(st == 10 || st < 0 ? "儀表等不到「同意」" : "儀表回狀態 \(Self.name(st))")
            }
            tries = 0
            let at = Date(), auto = st != 15
            var rode = false
            await wait {   // 按了「不同意」就不再自動問；其他的，騎一段再停下來時自動再問一次，不用拿手機出來按
                if !still { rode = true }
                return again || ctl == nil || key == false || !wanted || (auto && rode && still && -at.timeIntervalSinceNow > 10)
            }
            again = false
        }
    }

    /// 讀鑰匙；讀到 OFF 隔 1 秒再確認
    private func keyState() async -> Bool? {
        for i in 0..<3 {
            guard key != false || i > 0 || offs > 0, let r = await request(12, 1), r.count >= 3 else { return key }
            if r[2] != 0 { return true }
            if i < 2 { await nap(1) }
        }
        return false
    }

    /// 問儀表能不能開始導航；使用者按「同意」回 0，按「不同意」回 15，沒按回 10，沒回覆回 -1
    private func ask() async -> Int {
        send(2, 2, phone(gps: 0x19))
        for i in 0..<3 where dat == nil && ctl != nil { if i > 0 { await nap(1) }; openData() }      // 傳圖通道要先開好才問，偶爾開不起來就再試
        task = task >= 30000 ? 1 : task + 1
        tally.asks += 1
        let id = Int(task), t = Date()
        let r = await request(10, 2, deal(1), timeout: 30, ok: { $0.count < 4 || $0.u16(2) == id })
        let st = r?.u16(0) ?? -1
        log("詢問 \(id) → \(st < 0 ? "沒有回覆" : Self.name(st))，\(String(format: "%.1f", -t.timeIntervalSinceNow)) 秒")
        if st == 0 {
            store = [:]; bad = [:]; taken = []; refused = 0; cap = Self.most; lastFile = Date(); taskOpen = true; navCount = 0; left = id; last = nil; hold = nil
            nav(-1, 105, Frame())          // 載入中
            lastNav = Date(timeIntervalSinceNow: 0.5); lastRide = Date()
        } else { closeData() }
        return st
    }
    /// 任務編號｜資料類型 1｜位置 0x0100 導航｜大小 -1｜1 開始、3 結束｜16 個 0
    private func deal(_ a: UInt8, _ id: Int? = nil) -> Data {
        var d = Data()
        d.le(id.map { UInt16(truncatingIfNeeded: $0) } ?? task)
        return d + Data([1, 0, 0, 1, 0xff, 0xff, 0xff, 0xff, a]) + Data(count: 16)
    }
    /// 請儀表結束任務，等它回覆
    private func finishTask(_ id: Int) async -> Data? {
        await request(10, 2, deal(3, id), ok: { $0.count < 5 || ($0.u16(2) == id && $0[$0.startIndex + 4] == 3) })
    }
    /// 上次斷線或 App 被關掉，來不及結束的任務：儀表可能還留著，擋住新的，先把它結束掉
    private func endOld() async {
        let id = left
        guard id > 0, ctl != nil else { return }
        left = 0
        let r = await finishTask(id)
        log("結束上次沒收尾的導航任務 \(id)：\(r.map { Self.name($0.u16(0)) } ?? "沒有回覆")")
    }

    private func endTask() async {
        guard taskOpen, !closing else { return }
        closing = true
        await wait(3) { !sending }      // 正在傳的那張會自己收尾（傳完或取消）
        if refused < 2 { for (_, v) in store.sorted(by: { $0.value.file < $1.value.file }) where ctl != nil { await drop(v.file, v.ft) } }
        store = [:]
        if ctl != nil {
            let r = await finishTask(Int(task))
            if r != nil { left = 0 }
            log("結束導航任務 \(task)：\(r.map { Self.name($0.u16(0)) } ?? "沒有回覆")，共送 \(navCount) 次更新")
        }
        taskOpen = false
        closeData()
        closing = false
    }

    // MARK: 導航更新
    var running: Bool { phase == .running && taskOpen && !closing }

    /// 換到新的彎或新路線、圖還沒進儀表：先停在上一個畫面，圖一到就換，最多等 1.5 秒，而且至少等 3 次更新（手機卡頓一下時，光看時鐘會來不及傳）。
    /// 剛換路線的話，再來先放「換路線中」，最多到 6 秒（而且至少到第 7 次更新）。都不行才讓儀表自己畫原廠的圖
    func show(_ f: Frame) {
        guard running, Date() >= lastNav else { return }
        var g: Frame? = f
        if f.id != last?.id, !f.pics.isEmpty, !f.pics.contains(where: { store[$0] != nil }) {
            let h = hold.flatMap { $0.f.id == f.id ? $0 : nil }, t = h?.at ?? Date(), n = (h?.n ?? 0) + 1, late = -t.timeIntervalSinceNow
            hold = (f, t, n)
            if late < 1.5 || n < 4 { g = last } else if late < 6 || n < 8, let l = last, Self.route(l.id) != Self.route(f.id), store[Self.swap(night)] != nil {
                var c = f
                c.pics = [Self.swap(night)]; c.top = nil; c.id = "換路線"
                g = c; last = c
            } else { log("⚠️ \(f.id) 的圖等超過 1.5 秒，先用原廠箭頭"); hold = nil; last = f }
        } else { hold = nil; last = f }
        defer { pump() }
        guard let g else { return }
        if navCount > 3, -lastNav.timeIntervalSinceNow > 2.5 { log(String(format: "⚠️ 更新空了 %.1f 秒", -lastNav.timeIntervalSinceNow)) }
        nav(g.dist, g.icon, g)
        lastNav = Date()
        if -lastRide.timeIntervalSinceNow > (blind ? 5 : 10) { lastRide = Date(); stale(); asked += 1; send(12, 1) }   // 照官方，每 10 秒讀一次騎乘狀態
    }
    /// 想用的圖還沒到就用同一類裡最近用過的，才不會閃一下空白
    func have(_ k: String) -> Bool { store[k] != nil }
    var roomy: Bool { cap > 12 }      // 儀表放得下一般要用的那些圖（放不下時會回「記憶體不足」，cap 就變小）
    func newest(_ k: [String], like p: String, end: String) -> String? {
        k.first { store[$0] != nil } ?? store.filter { $0.key.hasPrefix(p) && $0.key.hasSuffix(end) }.max { $0.value.used < $1.value.used }?.key
    }
    /// 畫面名字最前面的數字是第幾條路線，例如「2日-直0」；「換路線」沒有數字，和哪一條都不同
    private static func route(_ id: String) -> String { String(id.prefix { $0.isNumber }) }
    static func done(_ night: Bool) -> String { night ? "到了夜" : "到了日" }
    static func swap(_ night: Bool) -> String { night ? "換路線夜" : "換路線日" }
    /// 算路線超過 1 秒：換成「換路線中」
    func busyRoute() {
        guard running, store[Self.swap(night)] != nil, var f = last, f.pics != [Self.swap(night)] else { return }
        f.pics = [Self.swap(night)]; f.top = nil; f.id = "換路線"
        hold = nil; last = f
        nav(f.dist, f.icon, f); lastNav = Date()
    }

    private func file(_ k: String?) -> UInt16 {
        guard let k, let v = store[k] else { return 0 }
        store[k]!.used = Date()
        return v.file
    }
    private func nav(_ dist: Int, _ icon: UInt8, _ f: Frame) {
        let pic = f.pics.first { store[$0] != nil }, a = file(f.all), n = file(f.near), ff = UInt16(0xffff)
        func xy(_ d: inout Data, _ id: UInt16, _ p: CGPoint) {
            for v in [p.x, p.y] { d.le(id == 0 ? ff : UInt16(min(479, max(0, v.rounded())))) }
        }
        var d = Data()
        // 第二個是儀表右側的數字（官方：轉彎前還有幾個路口）。使用者不看它：固定送 -1，儀表就畫一條短橫線（1/2 讀官方 5.16 儀表程式確認；送其他數字，離彎 500 公尺內會照畫）；結束那些畫面照官方送 0
        d.le(Int32(dist)); d.le(Int16(dist >= 0 && icon >= 100 ? 0 : -1)); d.append(icon)
        d.le(file(pic)); d.le(file(f.low)); d.le(file(f.top))        // 中間的圖、下條（目前路名）、上條（下一路名）
        d.le(file(f.info)); d.le(a); xy(&d, a, f.allAt)              // 到達資訊、全程圖
        d.le(n); xy(&d, n, f.nearAt); d.le(ff); d.le(ff)         // 附近地圖；轉彎圖位置由儀表決定
        d.append(contentsOf: [1, night ? 1 : 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff])   // 靠左、夜間、速限、單位、測速、測速距離、角度、轉彎後圖示
        navCount += 1; tally.navs += 1
        send(8, 16, d)
    }

    // MARK: 傳圖
    /// 一次傳一張；都傳好了就把用不到的刪掉；太久沒傳就補傳一張
    private func pump() {
        guard running, !sending else { return }
        let now = Date()
        if forgotten, now.timeIntervalSince(lastFile) < Self.quiet { return }   // 儀表不收圖時，每 30 秒試一張就好
        let held = store.values.reduce(0) { $0 + $1.size }
        var sum = 0
        let need = want.prefix(cap).prefix { sum += store[$0.key]?.size ?? Self.guess($0.key); return sum <= Self.heap }      // 前面的最急，總量放不下的先不放
        let next = need.first { store[$0.key] == nil && (bad[$0.key]?.until ?? now) <= now }
        let full = store.count >= cap || held + Self.guess(next?.key ?? "") > Self.heap      // 儀表放滿了，先刪再傳
        func ready() -> Bool {
            if dat == nil {
                guard now >= dataRetry else { return false }
                dataRetry = now.addingTimeInterval(5)
                openData()
            }
            return true
        }
        if !full, let p = next {
            guard ready() else { return }
            sending = true
            Task {
                let img = await Task.detached(priority: .userInitiated) { p.make() }.value
                let ok = running ? await upload(p.key, img) : true
                if !ok {      // 沒傳好：畫面正在等的那張馬上再傳，其他的晚一點
                    let n = (bad[p.key]?.n ?? 0) + 1, s = want.first?.key == p.key ? [0.0, 2, 2] : [2.0]
                    bad[p.key] = (n, Date(timeIntervalSinceNow: n > s.count ? 30 : s[n - 1])); tally.bad += 1
                }
                sending = false
                pump()
            }
        } else if let (k, v) = store.first(where: { k, v in now.timeIntervalSince(v.used) > (full ? 1.5 : 3) && !need.contains { $0.key == k } && last?.has(k) != true }) {      // 還在顯示的不刪（卡住幾秒時會誤以為沒在用）
            sending = true
            store[k] = nil
            Task { await drop(v.file, v.ft); sending = false; pump() }
        } else if now.timeIntervalSince(lastFile) > Self.quiet, !forgotten, let p = need.last(where: { store[$0.key] != nil }), let v = store[p.key], ready() {
            // 排最後的是最遠的彎，沒有在顯示：換個編號再傳一次，儀表改用新的以後再刪舊的
            sending = true
            if full { store[p.key] = nil; Task { await drop(v.file, v.ft); sending = false; pump() }; return }   // 沒空位就先刪，接著會重傳
            Task {
                let img = await Task.detached(priority: .userInitiated) { p.make() }.value
                if running, await upload(p.key, img) {
                    tally.again += 1
                    await wait(1.5) { !running }   // 等儀表改用新的；這時熄火就不等了
                    if taskOpen, dat != nil { await drop(v.file, v.ft) }
                }
                sending = false
                pump()
            }
        }
    }

    /// 下一個沒在用的編號
    private func number() -> UInt16 {
        if taken.count > Int(Self.top) * 4 / 5 { taken = Set(store.values.map(\.file)) }
        for _ in 0..<Int(Self.top) { if fileNo >= Self.top { log("🔁 圖片編號用完一輪，從 1 重新用") }; fileNo = fileNo >= Self.top ? 1 : fileNo + 1; if !taken.contains(fileNo) { break } }
        return fileNo
    }

    /// 控制 11 開始 → 資料 13（每段 16384 bytes）→ 控制 11 完成。開始以後不是完成就是取消，和官方一樣不留半張在儀表裡
    private func upload(_ k: String, _ img: Data) async -> Bool {
        guard !img.isEmpty else { log("❌ 圖 \(Self.plain(k)) 是空的"); return false }
        ft = ft >= 30000 ? 14 : ft + 1
        var id = ft, no = number()
        let my = task, crc = Self.crc(img), t = Date()
        func mine() -> (Data) -> Bool { let i = Int(id); return { $0.count < 6 || $0.u16(4) == i } }   // 這張圖的回覆
        func ctrl(_ op: UInt16) -> Data {
            var d = Data()
            d.le(my); d.le(op); d.le(id); d.le(no); d.append(Data(count: 14)); d.le(crc); d.le(Int32(img.count)); d.le(UInt16(0))
            return d
        }
        func step(_ c: UInt8, _ d: Data, _ what: String) async -> Bool {
            let r = await request(c, 2, d, timeout: 5, data: true, ok: mine())
            if r?.u16(0) == 0 { return true }
            log("❌ 傳圖 \(Self.plain(k)) \(what)：\(r.map { Self.name($0.u16(0)) } ?? "沒有回覆")")
            return false
        }
        func cancel(_ why: String) async -> Bool {
            let r = await request(11, 2, ctrl(4), timeout: 3, data: true, ok: mine())
            log("🖼 \(Self.plain(k)) 取消（\(why)）：\(r.map { Self.name($0.u16(0)) } ?? "沒有回覆")")
            if r?.u16(0) == 0 { taken.remove(no) }
            return false
        }
        for n in 1...4 {
            let s = await request(11, 2, ctrl(1), timeout: 5, data: true, ok: mine())?.u16(0)
            if s == 0 { refused = 0; taken.insert(no); break }
            guard running, my == task else { return false }
            log("❌ 傳圖 \(Self.plain(k)) 開始：\(s.map { Self.name($0) } ?? "沒有回覆")")
            if s == 21, n < 4 {   // 這個編號儀表裡還有：換下一個
                taken.insert(no)
                ft = ft >= 30000 ? 14 : ft + 1
                id = ft; no = number()
                continue
            }
            if s == 1, store.count < cap { cap = max(2, store.count); log("⚠️ 儀表放不下更多圖，之後最多放 \(cap) 張，先放最急的") }
            if s != 1, s != 13, s != 21 {   // 記憶體不足、忙碌以外的
                refused += 1
                if refused == 2 { tally.lost += 1; log("⚠️ 儀表連續不收圖，可能忘了這趟導航；箭頭和距離照送，停車時再重新開始") }
            }
            return false
        }
        var off = 0, n: UInt16 = 1
        while off < img.count {
            guard running, my == task else { return await cancel("導航停了") }
            let e = min(img.count, off + 16384)
            var d = Data()
            d.le(my); d.le(id); d.le(n); d.append(img.subdata(in: (img.startIndex + off)..<(img.startIndex + e)))
            guard await step(13, d, "第 \(n) 段") else { return await cancel("沒傳好") }
            off = e; n += 1
        }
        guard await step(11, ctrl(2), "完成") else { return await cancel("沒傳好") }
        guard my == task, taskOpen else { return false }
        store[k] = (no, id, Date(), img.count); tally.ok += 1
        if let h = hold, h.f.pics.contains(k) { show(h.f) }      // 就等這張
        log(String(format: "🖼 %@ %.1f KB %.2f 秒，儀表裡 %d 張 %d KB", Self.plain(k), Double(img.count) / 1024, -t.timeIntervalSinceNow, store.count, store.values.reduce(0) { $0 + $1.size } / 1024))
        if img.first == 0xff, !told { told = true; log("整頁圖的結構 \(Self.marks(img))（官方是 E0 E1 ED C0 C4 C4 C4 C4 DB DB DD DA）") }
        return true
    }

    /// 紀錄裡不寫路名，只寫幾個字：車主會把紀錄貼給別人看
    private static let acts: Set<String> = ["直走", "右轉", "左轉", "靠右", "靠左", "靠右前", "靠左前", "右後轉", "左後轉", "迴轉", "兩段左轉", "圓環", "中繼點", "目的地", "機慢車道"]
    private static func plain(_ k: String) -> String {
        let p = k.components(separatedBy: "-")
        guard p.count > 3, p[0] == "上" else { return k }
        let w = p[1..<(p.count - 2)].joined(separator: "-")
        return acts.contains(w) || w.hasPrefix("圓環第") ? k : "上-路名\(w.count)字-" + p.suffix(2).joined(separator: "-")
    }
    private func drop(_ no: UInt16, _ id: UInt16) async {
        guard dat != nil else { return }
        var d = Data()
        d.le(task); d.le(UInt16(3)); d.le(id); d.le(no); d.append(Data(count: 24))
        let r = await request(11, 2, d, timeout: 3, data: true, ok: { $0.count < 6 || $0.u16(4) == Int(id) })
        if r?.u16(0) == 0 { taken.remove(no) } else { log("⚠️ 刪圖 \(no)：\(r.map { Self.name($0.u16(0)) } ?? "沒有回覆")") }
    }

    // MARK: 時鐘頁
    /// 任務編號｜資料類型 2（檔案）｜位置 0x0200 時鐘｜全部幾個 byte｜1 開始、2 還在傳、3 完成、4 拿掉｜設定檔的 MD5。只碰時鐘這個位置
    private func pageDeal(_ a: UInt8, _ id: Int, _ size: Int, _ who: Data) -> Data {
        var d = Data()
        d.le(UInt16(id)); d.le(UInt16(2)); d.le(UInt16(0x0200)); d.le(UInt32(size)); d.append(a)
        return d + who
    }
    private func pageAsk(_ a: UInt8, _ id: Int, _ size: Int, _ who: Data, _ most: Double) async -> Int? {
        pages.insert(id)
        return await request(10, 2, pageDeal(a, id, size, who), timeout: most, ok: { $0.count < 5 || ($0.u16(2) == id && $0[$0.startIndex + 4] == a) })?.u16(0)
    }
    private func pageID() -> Int { task = task >= 30000 ? 1 : task + 1; return Int(task) }
    private static func say(_ s: Int?) -> String { s.map { name($0) } ?? "沒有回覆" }

    /// 裝過而且開著自動更新，才會換新里程。導航結束每次都換（天空也換一張）；校時的時候，里程有變才換。
    /// 熄火以後只要還連著也換：官方 App 換時鐘不看鑰匙，12/27 車上換到一半熄火也有換完。熄火以後「才開始」換還沒在車上試過，不收就維持舊的
    func refreshClock(_ why: String) async {
        guard clock.on || clock.half, clock.auto, !wanted, !paging, ctl != nil else { return }
        if why == "校時", !clock.half, odo == nil || odo == clock.km { return }
        if why == "導航結束", !clock.half, let k = parked, k == odo { log("🕰 熄火的時候換過了，不用再換"); return }
        if moving == true {
            log("🕰 還在騎，停下來再換時鐘頁的里程")
            await wait(90) { moving != true || hurry || wanted || ctl == nil }
        }
        guard moving != true, !hurry, !wanted, ctl != nil else { return }
        await installClock(why)
    }
    /// 騎到一半熄火，過這麼久還沒發動，就趁手機還在車邊先換（換一次約 14 秒；紀錄裡熄火後 41 到 62 秒才斷線）
    #if targetEnvironment(simulator)
    static var offWait = 15.0
    #else
    private static let offWait = 15.0
    #endif
    private var parked: Int?                                 // 這趟熄火時換過的里程
    private func parkClock() async {
        guard clock.on || clock.half, clock.auto, !paging else { return }
        _ = await request(12, 1)
        guard let k = odo, clock.half || k != clock.km, ctl != nil, wanted, key != true else { return }
        if await change("熄火") { parked = k }
    }

    /// 把沙灘時鐘頁裝進儀表：和官方 App 裝時鐘同一個位置、同一套流程
    @discardableResult func installClock(_ why: String) async -> Bool {
        guard !wanted, !paging else { return false }
        return await change(why)
    }
    @discardableResult private func change(_ why: String) async -> Bool {
        paging = true; later = false; clock.part = 0; clock.step = "連線中"; clock.bad = ""
        UIApplication.shared.isIdleTimerDisabled = true      // 裝的時候手機不要自己鎖
        more = UIApplication.shared.beginBackgroundTask(withName: "clock") { [weak self] in MainActor.assumeIsolated { self?.rest() } }      // 鎖手機也把它裝完
        let bad = await putClock(why)
        if let bad {
            if key == false, why != "手動" { log("🕰 熄火後沒換成：\(bad)。儀表維持原本的，下次再換") } else { clock.bad = bad; log("❌ 時鐘頁沒裝好：\(bad)") }
        }
        paging = false; clock.step = ""
        if !wanted, !hurry { UIApplication.shared.isIdleTimerDisabled = false }
        if ctl != nil, !wanted, !later, UIApplication.shared.applicationState == .background { close("時鐘頁換好了，讓出儀表") }
        rest()
        if later { resume() }
        return bad == nil
    }
    private var more = UIBackgroundTaskIdentifier.invalid
    private func rest() { if more != .invalid { UIApplication.shared.endBackgroundTask(more); more = .invalid } }

    /// 換到一半起步：停下來 3 秒再接著裝，最多等 30 分鐘。中間開始導航的話，熄火或導航結束時會補
    private var later = false
    private func resume() {
        Task {
            let t = Date()
            var n = 0
            while later, ctl != nil, !wanted, -t.timeIntervalSinceNow < 1800, n < 3 { await nap(1); n = moving == true ? 0 : n + 1 }
            guard later, n >= 3, ctl != nil, !wanted, !paging, clock.half else { later = false; return }
            await installClock("接著裝")
        }
    }

    /// 回 nil＝裝好了，不然是原因
    private func putClock(_ why: String) async -> String? {
        if ctl == nil { await sync() }
        await wait(6) { shaken || ctl == nil }
        guard ctl != nil else { return "連不上儀表。鑰匙轉 ON、手機藍牙打開、官方 Noodoe App 往上滑掉，再試一次" }
        _ = await request(12, 1)
        guard key != false || why != "手動" else { return "鑰匙要先轉 ON" }
        for _ in 0..<6 where odo == nil && ctl != nil && key != false { clock.step = "等儀表回報里程"; await nap(1.5); _ = await request(12, 1) }
        guard let km = odo else { return "讀不到儀表的里程，再試一次" }
        guard moving != true else { return "車子要停著才能裝" }
        clock.step = "準備圖"
        let sky = clock.next, first = clock.dayFirst, was = screen
        clock.tried = sky
        var r: (bad: String?, again: Bool, sent: Int) = (nil, false, 0), wiped = false
        for n in 0..<6 {
            guard let b = await Task.detached(priority: .userInitiated, operation: { ClockPage.bundle(km: km, sky: sky, dayFirst: first, nudge: n) }).value else { return "圖準備不出來" }
            if n == 0 { log("🕰 換時鐘頁（\(why)\(key == false ? "，鑰匙 OFF" : "")）：里程 \(km)、第 \(sky + 1) 種天空、\(b.files.count) 個檔 \(b.bytes / 1024) KB，底圖 \(b.files[0].data.count / 1024) KB，結構 \(Self.marks(b.files[0].data))") }
            r = await sendClock(b)
            guard let x = r.bad, r.again, ctl != nil, moving != true, key != false || r.sent > 0 else { break }
            if r.sent > 0 {      // 有人的儀表 10 秒就收掉任務：已經進去的不用重傳，換個編號接著裝
                log("🕰 \(x)。已經進去的不用重傳，接著裝"); await nap(2)
            } else {
                if wiped { break }
                log("🕰 \(x)。先拿掉舊的再裝一次")
                wiped = true; await wipe(b.id)
            }
        }
        if let x = r.bad {
            if ctl == nil { return clock.half ? "裝到一半斷線了。連上以後再裝一次就好" : "連線斷了，再試一次" }
            if clock.half, moving == true || x.contains("車在移動") || x.contains("停著") { later = true; return "車子動了，先停在這裡。停下來會自動接著裝" }      // 已經進去的圖都還在，不要整頁拿掉
            if clock.half, key != false { await wipe(Data(count: 16)); return x + "。先把沒裝完的拿掉了" }      // 壞掉的那一頁會跳「未知錯誤」，不要留著
            return x
        }
        clock.done(km, sky)
        // 裝好以後儀表會不會自己跳到時鐘頁
        if was & 255 != 16, key != false {
            clock.step = "看儀表有沒有換頁"
            let t = Date()
            await wait(6) { screen & 255 == 16 || ctl == nil || wanted }
            if screen & 255 == 16 { clock.jump = 1; log(String(format: "🕰 裝好 %.1f 秒後，儀表換到時鐘頁", -t.timeIntervalSinceNow)) } else if ctl != nil, !wanted, key != false { clock.jump = 2; log("🕰 裝好了，儀表沒有自己換到時鐘頁（現在是\(Self.view(screen, page))）") }
        }
        return nil
    }

    /// 拿掉儀表上的時鐘頁：先拿掉這個編號的，再拿掉現在那一頁。儀表收到以後還要一點時間清，馬上重裝會停在第 4、5 個檔（別人遇過）
    @discardableResult private func wipe(_ who: Data) async -> Int? {
        var x: Int?
        let none = Data(count: 16), all = who == none ? [none] : [who, none]
        for w in all where ctl != nil {
            clock.step = "拿掉舊的"
            x = await pageAsk(4, pageID(), 0, w, 20)
            log("🕰 拿掉舊的時鐘頁：\(Self.say(x))")
            if x == 0 { clock.half = true }
            await nap(2.5)
        }
        return x
    }

    /// 一次任務：開始 → 一個檔一個檔傳 → 完成。again＝再試可能有用；sent＝這次有幾張圖傳進去
    private func sendClock(_ b: PageBundle) async -> (bad: String?, again: Bool, sent: Int) {
        for i in 0..<3 where dat == nil && ctl != nil { if i > 0 { await nap(1) }; openData() }
        guard dat != nil else { return ("傳圖通道開不起來", false, 0) }
        defer { closeData() }
        // 上次斷線、來不及收掉的任務，儀表可能還留著：先結束它（導航在這台車上遇過）
        let mem = UserDefaults.standard
        if let o = mem.array(forKey: "clockTask"), o.count == 3, let i = o[0] as? Int, let n = o[1] as? Int, let w = o[2] as? Data {
            let x = await pageAsk(3, i, n, w, 12)
            log("🕰 結束上次沒收尾的時鐘頁任務 \(i)：\(Self.say(x))")
            if x != nil { mem.removeObject(forKey: "clockTask") }
        }
        let id = pageID(), size = b.bytes, t = Date()
        var st: Int?
        for n in 1...4 {      // 剛連上或剛結束導航，儀表可能還在忙：等一下再問
            st = await pageAsk(1, id, size, b.id, key == false ? 8 : 22)      // 熄火時儀表可能不理人，別讓車主發動以後還在等
            guard st == 5 || st == 13, n < 4, ctl != nil, key != false else { break }
            log("時鐘頁：儀表回 \(Self.say(st))，3 秒後再問"); await nap(3)
        }
        if st == 21, clock.half { return ("儀表留著沒裝完的同一張", true, 0) }
        if st == 21 { log("🕰 同一張已經在儀表裡"); return (nil, false, 0) }
        if st == 25 { return ("車子要停著才能裝", false, 0) }
        // 放不下，或裡面本來就是我們的，才拿掉重裝；第一次裝就被拒絕的話，不要把他原本的時鐘頁刪掉
        guard st == 0 else { return (st == nil ? "儀表沒有回應" : "儀表不讓裝：\(Self.say(st))", st == 1 || (st != nil && (clock.on || clock.half)), 0) }
        clock.half = true
        mem.set([id, size, b.id] as [Any], forKey: "clockTask")
        // 照官方，每 10 秒說一聲還在傳
        let beat = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self { self.send(10, 2, self.pageDeal(2, id, size, b.id)) } }
        }
        RunLoop.main.add(beat, forMode: .common)
        let t1 = Date()
        var bad: String?, had = 0, sent = 0, slow = (0.0, "")
        for (i, f) in b.files.enumerated() {
            clock.step = "傳第 \(i + 1)／\(b.files.count) 個檔"; clock.part = Double(i) / Double(b.files.count + 3)
            let a = Date(), r = await sendFile(f, i + 1, id), s = -a.timeIntervalSinceNow
            if s > slow.0 { slow = (s, "第 \(i + 1) 個 \(f.data.count / 1024) KB") }
            if let x = r.bad { bad = "第 \(i + 1) 個檔\(x)"; break }
            if r.had { had += 1 } else { sent += 1 }
        }
        beat.invalidate()
        guard ctl != nil else { return ("斷線了", false, sent) }
        clock.step = "儀表整理中"
        let t2 = Date(), end = await pageAsk(3, id, size, b.id, 30)      // 沒傳成也照官方送「完成」，把任務收掉
        if end != nil { mem.removeObject(forKey: "clockTask") }
        log(String(format: "🕰 傳了 %d 個、原本就有 %d 個；開始 %.1f 秒、傳檔 %.1f 秒（最慢 %@ %.1f 秒）、完成 %.1f 秒，回 %@", sent, had, t1.timeIntervalSince(t), t2.timeIntervalSince(t1), slow.1, slow.0, -t2.timeIntervalSinceNow, Self.say(end)))
        if let bad { return (bad, true, sent) }
        guard end == 0 else { return (end == nil ? "傳完了，儀表沒有回應" : "傳完了，儀表說不行：\(Self.say(end))", end != nil, 0) }
        return (nil, false, sent)
    }

    /// 一個檔：開始 → 資料 → 完成。儀表說已經有了就跳過；上次傳到一半的，從斷的地方接著傳
    private func sendFile(_ f: PageFile, _ no: Int, _ id: Int) async -> (bad: String?, had: Bool) {
        let n = Data(f.name.utf8), all = f.data.count
        let mine: (Data) -> Bool = { $0.count < 6 || ($0.u16(2) == id && $0.u16(4) == no) }
        func ctrl(_ op: UInt16) -> Data {
            var d = Data()
            d.le(UInt16(id)); d.le(op); d.le(UInt16(no)); d.append(f.md5); d.le(Self.crc(f.data)); d.le(UInt32(all)); d.le(UInt16(n.count)); d.append(n)
            return d
        }
        let got = await request(11, 2, ctrl(1), timeout: 15, data: true, ok: mine), st = got?.u16(0)
        if st == 21 { return (nil, true) }
        guard let r = got, st == 0 else { return ("開始：\(Self.say(st))", false) }
        var off = r.count >= 10 ? r.u16(6) | r.u16(8) << 16 : 0
        if off >= all { return (nil, true) }
        if off > 0 { log("🕰 第 \(no) 個檔接著上次的 \(off) bytes 傳") }
        while off < all {      // 每段 11,816 bytes、序號固定 1：官方 Android 和 AK550 車主裝時鐘都這樣
            let e = min(all, off + 11_816)
            var d = Data()
            d.le(UInt16(id)); d.le(UInt16(no)); d.le(UInt16(1)); d.append(f.data.subdata(in: off..<e))
            let s = await request(13, 2, d, timeout: 15, data: true, ok: mine)?.u16(0)
            guard s == 0 else { return ("傳到 \(off)／\(all)：\(Self.say(s))", false) }
            off = e
        }
        let z = await request(11, 2, ctrl(2), timeout: 20, data: true, ok: mine)?.u16(0)
        return z == 0 || z == 21 ? (nil, false) : ("完成：\(Self.say(z))", false)
    }

    /// 從儀表拿掉
    func removeClock() async {
        guard !wanted, !paging else { return }
        paging = true; clock.part = 0; clock.step = "從儀表拿掉"; clock.bad = ""
        defer { paging = false; clock.step = "" }
        if ctl == nil { await sync() }
        await wait(6) { shaken || ctl == nil }
        guard ctl != nil else { clock.bad = "連不上儀表。鑰匙轉 ON、官方 Noodoe App 往上滑掉，再試一次"; return }
        let st = await wipe(Data(count: 16))
        if st == 0 || st == 2 { clock.gone() } else { clock.bad = "沒拿掉，儀表回：\(Self.say(st))" }
    }

    /// JPEG 裡各段的代號，儀表不收或顯示怪怪的時候拿來和官方比
    nonisolated static func marks(_ d: Data) -> String {
        let b = [UInt8](d.prefix(4000))
        var i = 2, s: [String] = []
        while i + 3 < b.count, b[i] == 0xff {
            s.append(String(format: "%02X", b[i + 1]))
            if b[i + 1] == 0xda { break }
            i += 2 + (Int(b[i + 2]) << 8) + Int(b[i + 3])
        }
        return s.joined(separator: " ")
    }

    /// 官方的檢查碼：檔案補 0 到 4 的倍數後算 CRC32
    nonisolated private static let table: [UInt32] = (0..<256).map { i in (0..<8).reduce(UInt32(i)) { c, _ in c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 } }
    nonisolated static func crc(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xffffffff
        for b in d { c = table[Int((c ^ UInt32(b)) & 255)] ^ (c >> 8) }
        for _ in 0..<((4 - d.count % 4) % 4) { c = table[Int(c & 255)] ^ (c >> 8) }
        return c ^ 0xffffffff
    }
}
