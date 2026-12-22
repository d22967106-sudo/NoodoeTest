// NoodoeTest：最小版 Noodoe 儀表測試 App
// 流程：開 sunray.control → 握手（照 iOS 側錄）→ 開始導航協商 → 每秒送「右轉」距離遞減 → 結束協商
import SwiftUI
import UIKit
import ExternalAccessory
import CoreLocation

@main
struct NoodoeTestApp: App {
    @StateObject private var meter = Meter()
    @State private var tab = ProcessInfo.processInfo.environment["NT_TAB"] == nil ? 0 : 1   // 模擬器截圖用
    init() { Tea.apply() }
    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                RouteHome().tabItem { Label("路線", systemImage: "map").environment(\.symbolVariants, .none) }.tag(0)
                ContentView().environmentObject(meter).tabItem { Label("儀表測試", systemImage: "speedometer").environment(\.symbolVariants, .none) }.tag(1)
            }.tint(Tea.accent)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Meter
    var body: some View {
        VStack(spacing: 10) {
            Text("儀表測試（0.8.2 的功能）").font(.headline)
            if !m.stage.isEmpty { Text(m.stage).font(.title3).bold().multilineTextAlignment(.center) }
            HStack {
                Button { Task { await m.navTest() } } label: { Text("開始測試").foregroundStyle(.white) }
                    .buttonStyle(.borderedProminent).disabled(m.busy)
                Button("只校時") { Task { await m.syncOnly() } }
                    .buttonStyle(.bordered).disabled(m.busy)
            }
            HStack {
                Button("重送握手") { Task { await m.resendHandshake() } }
                    .buttonStyle(.bordered).disabled(m.busy)
                Button("重新連線") { Task { await m.reconnect() } }
                    .buttonStyle(.bordered).disabled(m.busy && !m.paused)   // 0.8.2：熄火暫停時也能按
                Button("複製紀錄") { UIPasteboard.general.string = m.log.joined(separator: "\n") }
                    .buttonStyle(.bordered)
            }
            ScrollViewReader { p in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(m.log.enumerated()), id: \.offset) { i, s in
                            Text(s).font(.system(size: 11, design: .monospaced)).id(i)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
                .background(Tea.paper, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Tea.line, lineWidth: 1))
                .onChange(of: m.log.count) { n in p.scrollTo(n - 1, anchor: .bottom) }
            }
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity).foregroundStyle(Tea.ink).background(Tea.page)
    }
}

extension Data {
    mutating func le<T: FixedWidthInteger>(_ v: T) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }
    var hex: String { map { String(format: "%02x", $0) }.joined(separator: " ") }
}

final class Meter: NSObject, ObservableObject, StreamDelegate {
    @Published var log: [String] = []
    @Published var busy = false
    @Published var stage = ""                // 0.8：目前測試階段（大字顯示）

    private var session: EASession?        // sunray.control（送指令）
    private var dataSession: EASession?    // sunray.data（只聽，看回覆是否走這裡）
    private var outQ = Data()
    private var inBufs: [ObjectIdentifier: Data] = [:]
    private var opened = Set<ObjectIdentifier>()
    private var waiters: [UInt8: (Int, (Data?) -> Void)] = [:]
    private var waiterSeq = 0
    private var statusTimer: Timer?
    private var taskCounter: UInt16 = 0      // 0.6：taskId 每次嘗試遞增、不重複
    private var lastForeground: UInt32 = 0   // 0.6：儀表通知 193 的畫面值
    private var handshakeDone = false        // 0.7：這次連線是否已握手（照官方只做一次）
    private var outQData = Data()            // 0.8：data 通道輸出佇列（傳圖）
    private var ftCounter: UInt16 = 13       // 0.8：fileTransferId 累加（官方晚上從 14 起）
    private var fileFt: [UInt16: UInt16] = [:]   // 0.8：fileId → 傳送時的 ftid（刪除時要用同一個）
    private var navActive = false, resuming = false   // 0.8：熄火重接
    private var navPaused = false { didSet { if paused != navPaused { paused = navPaused } } }
    @Published var paused = false                     // 0.8.2：熄火暫停中（讓「重新連線」可以按）
    private var taskOpen = false                      // 0.8.2：導航任務還沒結束（手動重新連線前先結束）
    private var curTask: UInt16 = 0
    private var testImages: [(Data, String)] = []   // 0.8.1：圖片本身；fileId 每次導航任務重新分配
    private var curIds: [UInt16] = []                 // 0.8.1：目前這次任務各張圖的 fileId
    private var fileIdCounter: UInt16 = 0             // 0.8.1：照官方 fileId 一直遞增
    private var ending = false                        // 0.8.1：鑰匙 OFF 收尾中（鑰匙 ON 要等它做完）
    private let loc = CLLocationManager()    // 0.8：照官方，導航時背景定位，讓 App 鎖螢幕也繼續跑
    private var locCount = 0

    override init() {
        super.init()
        EAAccessoryManager.shared().registerForLocalNotifications()
        let nc = NotificationCenter.default
        nc.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.add("🔌 配件連上（iOS 通知）")
            if let s = self, s.navActive, s.navPaused { Task { @MainActor in await s.resumeAfterReconnect() } }
        }
        nc.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.add("🔌 配件斷線（iOS 通知）")
            if let s = self, s.navActive { s.navPaused = true }
            if self?.session != nil { self?.close("配件斷線") }
        }
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.add("📱 App 進入背景（鎖螢幕或切出）")
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.add("📱 App 回到前景")
        }
        loc.delegate = self
        loc.requestWhenInUseAuthorization()
        add("App 啟動（0.8.2）；鑰匙 ON 後等「🔌 配件連上」再按按鈕")
    }

    // 指令與屬性
    private let READ: UInt8 = 1, WRITE: UInt8 = 2, NOTIFY: UInt8 = 16

    func add(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
        let line = "\(f.string(from: Date())) \(s)"
        if Thread.isMainThread { log.append(line) } else { DispatchQueue.main.async { self.log.append(line) } }
    }

    private func name(_ st: Stream) -> String {
        let ctl = (st === session?.inputStream || st === session?.outputStream)
        let inp = st is InputStream
        return (ctl ? "control" : "data") + (inp ? "收" : "送")
    }

    private func attach(_ s: EASession) {
        for st in [s.inputStream as Stream?, s.outputStream as Stream?] {
            st?.delegate = self
            st?.schedule(in: .main, forMode: .default)
            st?.open()
        }
    }

    // MARK: 連線
    @MainActor func connect() async -> Bool {
        if session != nil { return true }
        let accs = EAAccessoryManager.shared().connectedAccessories
        add("已連接配件數：\(accs.count)")
        for a in accs {
            add("配件：\(a.name)／\(a.manufacturer)／\(a.modelNumber)／韌體 \(a.firmwareRevision)／協定 \(a.protocolStrings)")
        }
        guard let acc = accs.first(where: { $0.protocolStrings.contains("sunray.control") }) else {
            add("❌ 找不到 sunray.control 配件（儀表沒連上手機，或官方 App 正占用）")
            return false
        }
        guard let s = EASession(accessory: acc, forProtocol: "sunray.control") else {
            add("❌ 無法開啟連線（EASession nil）— 可能被 Team ID 擋")
            return false
        }
        session = s
        attach(s)
        add("✅ EASession 開啟成功（sunray.control）")
        // 0.3：照官方，一開始只開 control，不開 sunray.data
        // 等通道真的開好再送（最多 3 秒）
        for _ in 0..<30 {
            if let o = session?.outputStream, o.streamStatus == .open, o.hasSpaceAvailable { break }
            await sleep(0.1)
        }
        add("通道狀態：control送 \(session?.outputStream?.streamStatus.rawValue ?? 99)、control收 \(session?.inputStream?.streamStatus.rawValue ?? 99)（2＝已開）")
        await sleep(0.5)
        return true
    }

    private func close(_ why: String) {
        add("連線關閉：\(why)")
        for s in [session, dataSession].compactMap({ $0 }) {
            for st in [s.inputStream as Stream?, s.outputStream as Stream?] {
                st?.close(); st?.remove(from: .main, forMode: .default)
            }
        }
        session = nil; dataSession = nil; lastForeground = 0; handshakeDone = false
        inBufs.removeAll(); opened.removeAll(); outQ = Data(); outQData = Data(); fileFt.removeAll()
        statusTimer?.invalidate(); statusTimer = nil
        for (_, w) in waiters { w.1(nil) }
        waiters.removeAll()
    }

    // MARK: 送收
    private func frame(_ cmd: UInt8, _ attr: UInt8, _ d: Data) -> Data {
        var f = Data([0xA5, 0x5A, cmd, attr, 0, 0])
        f.le(UInt32(d.count))
        f.append(d)
        return f
    }

    func send(_ cmd: UInt8, _ attr: UInt8, _ d: Data, toData: Bool = false) {
        let f = frame(cmd, attr, d)
        add("排入\(toData ? "〔data〕" : "") 指令\(cmd) 屬性\(attr)：\(f.prefix(52).hex)")
        if toData { outQData.append(f); flushData() } else { outQ.append(f); flush() }
    }

    /// 0.8：data 通道寫出（傳圖用；照官方，控制 11 和資料 13 都走 data 通道）
    private func flushData() {
        guard let out = dataSession?.outputStream else { add("⚠️ 沒有 data 輸出通道"); return }
        while out.hasSpaceAvailable && !outQData.isEmpty {
            let n = outQData.withUnsafeBytes { p -> Int in
                out.write(p.bindMemory(to: UInt8.self).baseAddress!, maxLength: outQData.count)
            }
            if n <= 0 { add("⚠️ data 寫出失敗（\(n)）"); break }
            outQData = Data(outQData.dropFirst(n))
        }
    }

    private func flush() {
        guard let out = session?.outputStream else { add("⚠️ 沒有輸出通道"); return }
        if !outQ.isEmpty && !out.hasSpaceAvailable { add("（輸出通道暫時不可寫，狀態 \(out.streamStatus.rawValue)，等待中）") }
        while out.hasSpaceAvailable && !outQ.isEmpty {
            let n = outQ.withUnsafeBytes { p -> Int in
                out.write(p.bindMemory(to: UInt8.self).baseAddress!, maxLength: outQ.count)
            }
            add("→ 實際寫出 \(n)B")
            if n <= 0 { break }
            outQ = Data(outQ.dropFirst(n))
        }
    }

    func stream(_ s: Stream, handle e: Stream.Event) {
        let id = ObjectIdentifier(s)
        switch e {
        case .openCompleted:
            if !opened.contains(id) { opened.insert(id); add("[\(name(s))] 開啟完成") }
        case .hasSpaceAvailable:
            if s === session?.outputStream { flush() } else if s === dataSession?.outputStream { flushData() }
        case .hasBytesAvailable:
            guard let inp = s as? InputStream else { return }
            var buf = [UInt8](repeating: 0, count: 4096)
            var got = Data()
            while inp.hasBytesAvailable {
                let n = inp.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                got.append(buf, count: n)
            }
            add("[\(name(s))] ← 收到原始 \(got.count)B：\(got.prefix(48).hex)")
            inBufs[id, default: Data()].append(got)
            parse(id)
        case .errorOccurred, .endEncountered:
            let why = e == .errorOccurred ? "錯誤 \(s.streamError?.localizedDescription ?? "")" : "對方結束"
            if let d = dataSession, s === d.inputStream || s === d.outputStream {
                add("[data] \(why)：只關 data 通道"); closeData()
            } else { close("[\(name(s))] \(why)") }
        default: add("[\(name(s))] 事件 \(e.rawValue)")
        }
    }

    private func parse(_ id: ObjectIdentifier) {
        while true {
            let b = [UInt8](inBufs[id] ?? Data())
            guard let i = (0..<max(0, b.count - 1)).first(where: { b[$0] == 0xA5 && b[$0 + 1] == 0x5A }) else {
                inBufs[id] = b.count > 1 ? Data(b.suffix(1)) : Data(b)
                return
            }
            let r = Array(b[i...])
            if r.count < 10 { inBufs[id] = Data(r); return }
            let len = Int(UInt32(r[6]) | UInt32(r[7]) << 8 | UInt32(r[8]) << 16 | UInt32(r[9]) << 24)
            if len > 20000 { inBufs[id] = Data(r.dropFirst(2)); continue }
            if r.count < 10 + len { inBufs[id] = Data(r); return }
            let payload = Data(r[10..<(10 + len)])
            inBufs[id] = Data(r.dropFirst(10 + len))
            handle(r[2], r[3], payload)
        }
    }

    private func handle(_ cmd: UInt8, _ attr: UInt8, _ p: Data) {
        var msg = "收 指令\(cmd) 屬性\(attr) 長\(p.count)：\(p.prefix(40).hex)"
        if attr & 8 != 0, p.count >= 2 { msg += "（狀態 \(status(p)) \(statusName(status(p)))）" }
        add(msg)
        // 0.6：儀表通知 193（c1）開頭 4 bytes＝目前畫面（NewDoe 文件：4＝導航畫面）
        if cmd == 0xC1, p.count >= 4 {
            let b = [UInt8](p.prefix(4))
            let fg = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            if fg != lastForeground {
                if fg == 4 { add("📺 儀表已進入導航畫面（193 畫面值 4）") }
                else if lastForeground == 4 { add("📺 儀表離開導航畫面（193 畫面值 \(fg)）") }
                else { add("📺 儀表畫面值 \(fg)（193）") }
                lastForeground = fg
            }
        }
        // 0.8：鑰匙 OFF／ON（195）時照官方結束導航、再重新開始
        if cmd == 0xC3, attr & 16 != 0, p.count >= 1 {
            let on = p[p.startIndex] != 0
            add(on ? "🔑 鑰匙 ON（195）" : "🔑 鑰匙 OFF（195）")
            if navActive && !on && !navPaused { navPaused = true; Task { @MainActor in await self.onKeyOff() } }
            if navActive && on && navPaused { Task { @MainActor in await self.onKeyOn() } }
        }
        if attr & 8 != 0, let w = waiters.removeValue(forKey: cmd) { w.1(p) }
    }

    /// 0.6：狀態碼中文名稱（APK Sunray_1_5_Commands.REPLY_STATUS／SunrayCMUConstants）
    private func statusName(_ s: Int) -> String {
        switch s {
        case 0: return "成功"
        case 1: return "記憶體不足"
        case 2: return "找不到"
        case 3: return "不支援"
        case 4: return "參數錯誤"
        case 5: return "狀態不對"
        case 6: return "長度錯誤"
        case 7: return "旗標錯誤"
        case 8: return "資料錯誤"
        case 9: return "資料大小錯誤"
        case 10: return "逾時 TIMEOUT"
        case 11: return "空值"
        case 12: return "位址錯誤"
        case 13: return "忙碌"
        case 14: return "裝置錯誤"
        case 15: return "被拒絕 ERROR_DELETE"
        case 16: return "已取消"
        case 21: return "已存在"
        case 23: return "編號錯誤"
        case 24: return "資料損毀"
        case 25: return "車在移動"
        default: return "未知"
        }
    }

    private func status(_ p: Data) -> Int { Int(p[p.startIndex]) | Int(p[p.startIndex + 1]) << 8 }

    /// 送出並等回覆（屬性含 REPLY 8）；逾時回 nil
    func request(_ cmd: UInt8, _ attr: UInt8, _ d: Data, timeout: Double = 3, toData: Bool = false) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            DispatchQueue.main.async {
                self.waiterSeq += 1
                let id = self.waiterSeq
                if let old = self.waiters.removeValue(forKey: cmd) { old.1(nil) }
                self.waiters[cmd] = (id, { c.resume(returning: $0) })
                self.send(cmd, attr, d, toData: toData)
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                    if let w = self.waiters[cmd], w.0 == id {
                        self.waiters.removeValue(forKey: cmd)
                        self.add("⏱ 指令\(cmd) 等回覆逾時")
                        w.1(nil)
                    }
                }
            }
        }
    }

    private func sleep(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000)) }

    // MARK: 握手（照 iOS 側錄順序；不送 IS_VERSION_MATCHED）
    private func mobileStatus(gpsAccuracy: UInt8 = 0xff) -> Data {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: Date())
        let wd = UInt8((c.weekday! + 5) % 7 + 1)   // 1 週一 … 7 週日
        return Data([UInt8(c.year! - 2000), UInt8(c.month!), UInt8(c.day!), UInt8(c.hour!), UInt8(c.minute!), UInt8(c.second!),
                     wd, 3, 3, gpsAccuracy, 0xff, 1])   // GPS 精度（官方導航前填 0x19）、電量、地圖可用（官方填 1）
    }

    /// 0.3：照官方側錄，5 個指令一次連發（一次寫出），不等回覆；之後等 3 秒收回覆
    @MainActor func handshake() async {
        // 0.4：官方側錄發現，開通道後官方 App 先送 5 bytes「舊版探詢」05 00 00 00 00，
        // 儀表回 85 開頭的資料後，才送 A5 5A 握手。
        add("— 探詢（照官方）—")
        let before0 = log.count
        add("排入 探詢：05 00 00 00 00")
        outQ.append(Data([0x05, 0, 0, 0, 0]))
        flush()
        for _ in 0..<20 {
            if log[before0...].contains(where: { $0.contains("← 收到") }) { break }
            await sleep(0.1)
        }
        add(log[before0...].contains(where: { $0.contains("← 收到") }) ? "✅ 探詢有回覆" : "❌ 探詢 2 秒內沒回覆（仍繼續握手）")
        add("— 握手開始（連發）—")
        let pref = Data([0, 0, 0, 0, 0x32, 0, 2, 1, 0x0a]) + Data("My Scooter".utf8) + Data([0])   // 0.8：補回被註解吃掉的車名，共 20B（照官方）
        let cmds: [(UInt8, UInt8, Data)] = [
            (5, READ, Data()),            // DEVICE_INFO
            (2, WRITE, mobileStatus()),   // MOBILE_STATUS（校時）
            (4, WRITE, pref),             // PREFERENCE（官方直接寫）
            (14, WRITE, Data([0])),       // BREATHING_LIGHT
            (12, READ, Data()),           // RIDING_STATUS
        ]
        for (c, a, d) in cmds {
            let f = frame(c, a, d)
            add("排入 指令\(c) 屬性\(a)：\(f.prefix(52).hex)")
            outQ.append(f)
        }
        let before = log.count
        flush()
        await sleep(3)
        let got = log[before...].contains { $0.contains("← 收到") }
        add(got ? "✅ 儀表有回覆！" : "❌ 3 秒內沒收到任何回覆")
        add("— 握手結束 —")
        handshakeDone = got
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self = self, self.session != nil, !self.navActive else { return }   // 0.8.2：照官方，導航中不送
            self.send(2, self.WRITE, self.mobileStatus())
        }
    }

    // MARK: 導航
    /// 0.6 修正：APK 欄位順序＝taskId(2)｜傳輸類型(2)=DATA 1｜位置(2)=NAVIGATION 0x0100｜總大小(4)=-1｜屬性(1)｜尾段(16)
    /// 0.5 把屬性放在第 3 byte（傳輸類型的位置）：開始剛好對（都是 1），結束（3）會送錯
    /// direct：尾段＝區域 0｜顯示網路 0｜NavStartUIType 1（START_DIRECTLY_FROM_WARRANTY，試看能否免同意）
    private func negotiate(_ task: UInt16, _ att: UInt8, direct: Bool = false) -> Data {
        var d = Data(); d.le(task)
        d.append(contentsOf: [0x01, 0x00, 0x00, 0x01, 0xff, 0xff, 0xff, 0xff, att])
        var tail = Data(count: 16)
        if direct { tail[2] = 1 }
        d.append(tail)
        return d   // 27B
    }

    private func nav(_ dist: Int32, _ cnt: Int16, _ icon: UInt8, nextTurn: UInt16 = 0, curRoad: UInt16 = 0,
                     nextRoad: UInt16 = 0, after: UInt8 = 0xff) -> Data {
        var d = Data()
        d.le(dist); d.le(cnt); d.append(icon)
        d.le(nextTurn); d.le(curRoad); d.le(nextRoad)   // 0.8：下一轉彎圖、目前路名、下一路名（fileId，未用填 0）
        d.le(UInt16(0)); d.le(UInt16(0))                // 整體狀態、BestFit：未用填 0
        d.le(UInt16(0xffff)); d.le(UInt16(0xffff))      // BestFit X/Y
        d.le(UInt16(0))                                 // 2DView ID
        for _ in 0..<4 { d.le(UInt16(0xffff)) }         // 2D X/Y、NextTurn X/Y（官方下一轉彎圖也填 FFFF）
        let h = Calendar.current.component(.hour, from: Date())
        let night: UInt8 = (h >= 18 || h < 6) ? 1 : 0
        d.append(contentsOf: [1, night])                // 靠左 1、夜間（照官方：晚上填 1）
        d.le(UInt16(0))                                 // 速限
        d.append(contentsOf: [0, 0])                    // 單位、測速
        d.le(UInt16(0)); d.le(UInt16(0))                // 測速距離、角度
        d.append(after)                                 // 0.8：轉彎後圖示（測連續彎；不用填 FF）
        return d   // 42B
    }

    @MainActor func resendHandshake() async {
        busy = true; defer { busy = false }
        guard await connect() else { return }
        await handshake()
    }

    @MainActor func reconnect() async {
        if navActive {   // 0.8.2：測試中（例如熄火後一直沒接回）按「重新連線」
            if resuming { add("（正在重新開始導航：請看儀表，跳出詢問就按同意）"); return }
            add("🔄 測試中手動重新連線：先結束舊任務，再重新連線、重新開始導航")
            navPaused = true; resuming = true
            if session != nil && taskOpen { await endNav() }
            if session != nil { close("手動重新連線") }
            await sleep(1)
            let ok = await connect()
            if ok { await handshake() }
            resuming = false
            guard ok else { add("❌ 重新連線失敗，測試中止"); navActive = false; return }
            await onKeyOn()
            return
        }
        busy = true; defer { busy = false }
        if session != nil { close("手動重新連線") }
        await sleep(1)
        guard await connect() else { return }
        await handshake()
    }

    @MainActor func syncOnly() async {
        busy = true; defer { busy = false }
        guard await connect() else { return }
        await handshake()
        add("✅ 已送校時，請看儀表時鐘是否和手機一致")
    }

    // 0.8：測試腳本（每秒減 10m；每段測一項）
    private struct Step { let dist: Int32; let icon: UInt8; let next: UInt16; let cur: UInt16; let nxtRoad: UInt16; let after: UInt8; let stage: String }
    private func script() -> [Step] {
        var s: [Step] = []
        for d in stride(from: 800, through: 520, by: -10) { s.append(Step(dist: Int32(d), icon: 23, next: 0, cur: 0, nxtRoad: 0, after: 0xff, stage: "① 800→520m：遠箭頭，沒有圖")) }
        for d in stride(from: 500, through: 360, by: -10) { s.append(Step(dist: Int32(d), icon: 24, next: 1, cur: 2, nxtRoad: 3, after: 0xff, stage: "② 500→360m：官方路線圖＋假路名")) }
        for d in stride(from: 340, through: 220, by: -10) { s.append(Step(dist: Int32(d), icon: 24, next: 1, cur: 0, nxtRoad: 0, after: 0xff, stage: "③ 340→220m：只有官方路線圖")) }
        for d in stride(from: 200, through: 100, by: -10) { s.append(Step(dist: Int32(d), icon: 24, next: 4, cur: 0, nxtRoad: 0, after: 0xff, stage: "④ 200→100m：我們畫的連續彎路線圖")) }
        for d in stride(from: 80, through: 0, by: -10) { s.append(Step(dist: Int32(d), icon: 24, next: 4, cur: 0, nxtRoad: 0, after: 22, stage: "⑤ 80→0m：連續彎路線圖＋轉彎後圖示（左轉）")) }
        return s
    }

    @MainActor func navTest() async {
        busy = true; defer { busy = false; stage = "" }
        guard await connect() else { return }
        // 照官方，握手只在連線時做一次
        if handshakeDone { add("（這次連線已握手過，照官方不再重送）") } else { await handshake(); await sleep(2) }
        if testImages.isEmpty {
            testImages = [
                (TestImages.officialJunction, "官方路線圖"),
                (roadNameImage("測試路一段", w: 251, h: 77, color: UIColor(red: 170/255, green: 170/255, blue: 170/255, alpha: 1)), "假目前路名"),
                (roadNameImage("示範街二巷", w: 265, h: 92, color: UIColor(red: 0, green: 145/255, blue: 1, alpha: 1)), "假下一路名"),
                (junctionImage(), "我們畫的連續彎路線圖"),
            ]
            for (d, l) in testImages { add("圖片 \(l)：\(d.count)B" + pngInfo(d)) }
        }
        startLocation()
        navActive = true; navPaused = false
        defer { navActive = false; navPaused = false; stopLocation() }
        guard await startNav() else { add("❌ 開始導航協商失敗，測試中止"); return }

        var n = 0
        for st in script() {
            while navPaused && navActive { await sleep(0.2) }
            guard navActive else { break }
            if stage != st.stage { stage = st.stage; add("—— \(st.stage) ——") }
            send(8, NOTIFY, nav(st.dist, 0, st.icon, nextTurn: fid(st.next), curRoad: fid(st.cur), nextRoad: fid(st.nxtRoad), after: st.after))
            await sleep(1)
            n += 1
            if n % 10 == 0 { send(12, READ, Data()); add("📍 定位更新累計 \(locCount) 次") }   // 照官方，導航中每 10 秒讀騎乘狀態
        }
        guard navActive else { add("❌ 測試中止"); return }
        stage = "⑥ 到達 → 結束"
        send(8, NOTIFY, nav(0, 0, 106)); await sleep(2)             // 到達
        send(8, NOTIFY, nav(0, 0, 104)); await sleep(1)             // 導航結束
        await endNav()
        add("— 測試流程完成，請按「複製紀錄」—")
    }

    /// 0.8：讀騎乘狀態＋校時 → 開 data 通道 → 協商（逾時／被拒絕自動再問，最多 3 次）→ 成功後送載入中並傳圖
    @MainActor private func startNav() async -> Bool {
        var keyOn: UInt8? = nil
        for i in 1...3 {   // 0.8.1：讀到 OFF 就 1 秒後再確認，最多 3 次
            guard let r = await request(12, READ, Data()), r.count >= 3 else { break }
            keyOn = r[r.startIndex + 2]
            if keyOn != 0 || i == 3 { break }
            add("儀表回報鑰匙 OFF，1 秒後再確認（第 \(i) 次）")
            await sleep(1)
        }
        if keyOn == 0 { add("❌ 儀表回報鑰匙 OFF：請把鑰匙轉 ON 再按"); return false }
        add(keyOn == nil ? "⚠️ 騎乘狀態沒有回覆（仍繼續）" : "✅ 儀表回報鑰匙 ON")
        send(2, WRITE, mobileStatus(gpsAccuracy: 0x19))
        add("👉 現在請盯著儀表，詢問一跳出就馬上按「同意」")
        var task = nextTask()
        for attempt in 1...3 {
            openData()   // 照官方，每個導航任務協商前才開 data 通道
            add("開始協商 taskId \(task)（第 \(attempt) 次）")
            guard let r = await request(10, WRITE, negotiate(task, 1), timeout: 30), r.count >= 2 else {
                add("開始協商 30 秒沒回覆"); closeData(); return false
            }
            let st = status(r)
            if st == 0 {
                curTask = task; taskOpen = true
                add("✅ 開始導航協商成功（taskId \(task)）")
                send(8, NOTIFY, nav(-1, -1, 105))           // 載入中（照官方：成功後馬上送）
                await sleep(0.5)
                curIds = testImages.map { _ in nextFileId() }   // 0.8.1：照官方每次用新的 fileId
                for (i, (d, l)) in testImages.enumerated() { _ = await sendImage(task, fileId: curIds[i], d, label: l) }
                return true
            }
            closeData()   // 照官方，任務失敗就關 data 通道
            if (st == 10 || st == 15) && attempt < 3 {
                add("狀態 \(st)（\(statusName(st))）→ 3 秒後換編號再問一次：請盯著儀表，跳出詢問馬上按「同意」")
                await sleep(3); task = nextTask(); continue
            }
            add("開始協商回狀態 \(st)（\(statusName(st))），停止"); return false
        }
        return false
    }

    /// 0.8：照官方傳一張圖（走 data 通道）：控制 11 op1 → 資料 13（每段 16384B，序號 1、2…）→ 控制 11 op2
    @MainActor private func sendImage(_ task: UInt16, fileId: UInt16, _ img: Data, label: String) async -> Bool {
        guard !img.isEmpty else { add("❌ 圖片 \(label) 是空的，略過"); return false }
        ftCounter = ftCounter >= 30000 ? 14 : ftCounter + 1
        let ft = ftCounter
        let crc = crc32Padded(img)
        func ctrl(_ op: UInt16) -> Data {
            var d = Data(); d.le(task); d.le(op); d.le(ft); d.le(fileId); d.append(Data(count: 14))
            d.le(crc); d.le(Int32(img.count)); d.le(UInt16(0))
            return d   // 32B
        }
        add("🖼 傳圖 \(label)：fileId \(fileId)、ftid \(ft)、\(img.count)B、CRC \(String(format: "%08x", crc))")
        guard let r1 = await request(11, WRITE, ctrl(1), timeout: 5, toData: true), r1.count >= 2, status(r1) == 0 else {
            add("❌ 傳圖開始（op1）沒有成功：\(label)"); return false
        }
        var seq: UInt16 = 1
        var off = 0
        while off < img.count {
            let n = min(16384, img.count - off)
            var d = Data(); d.le(task); d.le(ft); d.le(seq)
            d.append(img.subdata(in: (img.startIndex + off)..<(img.startIndex + off + n)))
            guard let r = await request(13, WRITE, d, timeout: 5, toData: true), r.count >= 2, status(r) == 0 else {
                add("❌ 傳圖資料第 \(seq) 段沒有成功：\(label)"); return false
            }
            off += n; seq += 1
        }
        guard let r2 = await request(11, WRITE, ctrl(2), timeout: 5, toData: true), r2.count >= 2, status(r2) == 0 else {
            add("❌ 傳圖完成（op2）沒有成功：\(label)"); return false
        }
        fileFt[fileId] = ft
        add("✅ 傳圖完成：\(label)")
        return true
    }

    /// 0.8：照官方，結束時先刪圖（op3，用原本的 ftid），再送結束協商，最後關 data 通道
    @MainActor private func endNav() async {
        for (i, (_, l)) in testImages.enumerated() where i < curIds.count {
            let id = curIds[i]
            guard let ft = fileFt[id] else { continue }
            var d = Data(); d.le(curTask); d.le(UInt16(3)); d.le(ft); d.le(id); d.append(Data(count: 14))
            d.le(UInt32(0)); d.le(Int32(0)); d.le(UInt16(0))
            if let r = await request(11, WRITE, d, timeout: 3, toData: true), r.count >= 2 {
                add("刪除圖片 \(l)：狀態 \(status(r))（\(statusName(status(r)))）")
            } else { add("刪除圖片 \(l)：沒有回覆") }
            fileFt[id] = nil
        }
        if let r = await request(10, WRITE, negotiate(curTask, 3)), r.count >= 2 {
            let st = status(r)
            add(st == 0 ? "✅ 結束協商成功" : "⚠️ 結束協商回狀態 \(st)（\(statusName(st))）")
        } else { add("⚠️ 結束協商沒有回覆") }
        taskOpen = false
        closeData()
    }

    /// 0.8：鑰匙 OFF（照官方）：讀騎乘狀態＋校時 → 刪圖 → 結束協商 → 關 data 通道；之後等鑰匙 ON
    @MainActor private func onKeyOff() async {
        ending = true; defer { ending = false }
        add("⏸ 鑰匙 OFF：照官方結束這次導航，等鑰匙 ON 後自動重新開始")
        stage = "⏸ 鑰匙 OFF：等你轉回 ON"
        send(12, READ, Data()); send(2, WRITE, mobileStatus())
        await endNav()
    }

    /// 0.8：鑰匙 ON：照官方重新協商（要再按同意），重傳圖片後接著倒數
    @MainActor private func onKeyOn() async {
        guard navActive, navPaused, !resuming else { return }
        resuming = true; defer { resuming = false }
        while ending { await sleep(0.2) }   // 0.8.1：等鑰匙 OFF 的刪圖、結束協商做完
        add("▶️ 鑰匙 ON：1 秒後重新開始導航（照官方，要再按一次同意）")
        stage = "▶️ 重新開始導航：請按同意"
        send(2, WRITE, mobileStatus())   // 0.8.1：照官方，鑰匙 ON 時先送一次手機狀態
        await sleep(1)
        if await startNav() { navPaused = false; add("▶️ 已接回導航，繼續倒數") }
        else { add("❌ 重新開始導航失敗，測試中止"); navActive = false }
    }

    /// 0.8：導航中配件斷線又連上：重新連線、握手後照鑰匙 ON 的流程接回
    @MainActor func resumeAfterReconnect() async {
        guard navActive, navPaused, !resuming else { return }
        add("🔌 導航中配件重新連上：2 秒後重新連線、握手，再重新開始導航")
        await sleep(2)
        guard await connect() else { add("❌ 重新連線失敗，測試中止"); navActive = false; return }
        await handshake()
        await onKeyOn()
    }

    // MARK: 0.8 圖片（用 iPhone 內建繪圖產生 PNG，格式和官方一樣：RGBA、圓形外透明）
    private func roadNameImage(_ text: String, w: CGFloat, h: CGFloat, color: UIColor) -> Data {
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = false; fmt.preferredRange = .standard   // 0.8.1：固定 8 位元 sRGB，和官方一樣
        let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { _ in
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: h * 0.45, weight: .medium), .foregroundColor: color]
            let str = NSAttributedString(string: text, attributes: attrs)
            let sz = str.size()
            str.draw(at: CGPoint(x: (w - sz.width) / 2, y: (h - sz.height) / 2))
        }
        return img.pngData() ?? Data()
    }

    /// 連續彎路線圖：從下方往上 → 右轉 → 馬上左轉往上（配色取自官方圖）
    private func junctionImage() -> Data {
        let S: CGFloat = 265
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = false; fmt.preferredRange = .standard   // 0.8.1：固定 8 位元 sRGB，和官方一樣
        let bg = UIColor(red: 50/255, green: 50/255, blue: 50/255, alpha: 1)
        let road = UIColor(red: 84/255, green: 84/255, blue: 84/255, alpha: 1)
        let routeC = UIColor(red: 39/255, green: 89/255, blue: 132/255, alpha: 1)
        let light = UIColor(red: 79/255, green: 211/255, blue: 1, alpha: 1)
        let img = UIGraphicsImageRenderer(size: CGSize(width: S, height: S), format: fmt).image { _ in
            let circle = UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: S, height: S))
            circle.addClip()
            bg.setFill(); circle.fill()
            road.setStroke()
            for (a, b) in [(CGPoint(x: 0, y: 150), CGPoint(x: S, y: 150)), (CGPoint(x: 0, y: 70), CGPoint(x: S, y: 70)),
                           (CGPoint(x: 120, y: 0), CGPoint(x: 120, y: S)), (CGPoint(x: 195, y: 0), CGPoint(x: 195, y: S))] {
                let l = UIBezierPath(); l.move(to: a); l.addLine(to: b); l.lineWidth = 12; l.stroke()
            }
            let route = UIBezierPath()
            route.move(to: CGPoint(x: 120, y: S)); route.addLine(to: CGPoint(x: 120, y: 150))
            route.addLine(to: CGPoint(x: 195, y: 150)); route.addLine(to: CGPoint(x: 195, y: 20))
            route.lineWidth = 26; route.lineJoinStyle = .miter
            routeC.setStroke(); route.stroke()
            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: 120, y: 195)); arrow.addLine(to: CGPoint(x: 120, y: 150))
            arrow.addLine(to: CGPoint(x: 195, y: 150)); arrow.addLine(to: CGPoint(x: 195, y: 75))
            arrow.lineWidth = 16; arrow.lineJoinStyle = .miter
            light.setStroke(); arrow.stroke()
            let head = UIBezierPath()
            head.move(to: CGPoint(x: 195, y: 40)); head.addLine(to: CGPoint(x: 173, y: 78)); head.addLine(to: CGPoint(x: 217, y: 78)); head.close()
            light.setFill(); head.fill()
        }
        return img.pngData() ?? Data()
    }

    // MARK: 0.8 CRC：官方＝檔案補 0 到 4 的倍數後算標準 CRC32（已用官方 4 個檔驗證）
    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
    private func crc32Padded(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for b in d { c = Meter.crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        for _ in 0..<((4 - d.count % 4) % 4) { c = Meter.crcTable[Int(c & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFFFFFF
    }

    // MARK: 0.8 背景定位（照官方 UIBackgroundModes 含 location）
    private func startLocation() {
        loc.desiredAccuracy = kCLLocationAccuracyBest
        loc.activityType = .otherNavigation
        loc.pausesLocationUpdatesAutomatically = false
        let st = loc.authorizationStatus
        if st == .authorizedWhenInUse || st == .authorizedAlways {
            loc.allowsBackgroundLocationUpdates = true
            loc.showsBackgroundLocationIndicator = true
            loc.startUpdatingLocation()
            add("📍 開始背景定位（照官方：導航時用定位，讓 App 鎖螢幕也繼續跑）")
        } else {
            add("⚠️ 沒有定位權限（\(st.rawValue)）：鎖螢幕時可能會停。請到 設定 → NoodoeTest → 位置 → 使用 App 期間")
            loc.requestWhenInUseAuthorization()
        }
    }

    private func stopLocation() {
        loc.stopUpdatingLocation()
        loc.allowsBackgroundLocationUpdates = false
    }

    // 0.7：照官方，data 通道只在導航任務期間開著
    private func openData() {
        guard dataSession == nil else { return }
        guard let acc = EAAccessoryManager.shared().connectedAccessories.first(where: { $0.protocolStrings.contains("sunray.data") }) else {
            add("⚠️ 找不到 sunray.data"); return
        }
        if let d = EASession(accessory: acc, forProtocol: "sunray.data") {
            dataSession = d; attach(d); add("✅ 開啟 sunray.data（照官方：導航任務開始前才開）")
        } else { add("⚠️ sunray.data 開不起來") }
    }

    private func closeData() {
        guard let d = dataSession else { return }
        for st in [d.inputStream as Stream?, d.outputStream as Stream?] {
            st?.delegate = nil; st?.close(); st?.remove(from: .main, forMode: .default)
        }
        dataSession = nil; outQData = Data()
        add("關閉 sunray.data（照官方：導航任務結束或失敗就關）")
    }

    /// 0.8.1：第幾張圖（1 起算）→ 目前的 fileId；0＝不用
    private func fid(_ slot: UInt16) -> UInt16 {
        guard slot > 0, Int(slot) <= curIds.count else { return 0 }
        let id = curIds[Int(slot) - 1]
        return fileFt[id] == nil ? 0 : id   // 0.8.1：傳圖失敗的不引用
    }

    private func nextFileId() -> UInt16 {
        fileIdCounter = fileIdCounter >= 60000 ? 1 : fileIdCounter + 1
        return fileIdCounter
    }

    /// 0.8.1：紀錄 PNG 的位元深度與色彩類型（官方＝8 位元、類型 6 RGBA）
    private func pngInfo(_ d: Data) -> String {
        guard d.count > 26, d.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]) else { return "" }
        return "（PNG \(d[d.startIndex + 24]) 位元、色彩類型 \(d[d.startIndex + 25])；官方＝8 位元、類型 6）"
    }

    private func nextTask() -> UInt16 {
        taskCounter = taskCounter >= 30000 ? 1 : taskCounter + 1
        return taskCounter
    }
}

// MARK: 0.8 定位代理
extension Meter: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        locCount += 1
    }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        add("⚠️ 定位錯誤：\(error.localizedDescription)")
    }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        add("📍 定位權限狀態：\(manager.authorizationStatus.rawValue)（4＝使用 App 期間、3＝永遠）")
    }
}
