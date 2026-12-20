// NoodoeTest：最小版 Noodoe 儀表測試 App
// 流程：開 sunray.control → 握手（照 iOS 側錄）→ 開始導航協商 → 每秒送「右轉」距離遞減 → 結束協商
import SwiftUI
import UIKit
import ExternalAccessory

@main
struct NoodoeTestApp: App {
    @StateObject private var meter = Meter()
    var body: some Scene {
        WindowGroup { ContentView().environmentObject(meter) }
    }
}

struct ContentView: View {
    @EnvironmentObject var m: Meter
    var body: some View {
        VStack(spacing: 10) {
            Text("NoodoeTest 0.7").font(.headline)
            HStack {
                Button("開始測試") { Task { await m.navTest() } }
                    .buttonStyle(.borderedProminent).disabled(m.busy)
                Button("免同意測試") { Task { await m.navTest(direct: true) } }
                    .buttonStyle(.borderedProminent).tint(.orange).disabled(m.busy)
                Button("只校時") { Task { await m.syncOnly() } }
                    .buttonStyle(.bordered).disabled(m.busy)
            }
            HStack {
                Button("重送握手") { Task { await m.resendHandshake() } }
                    .buttonStyle(.bordered).disabled(m.busy)
                Button("重新連線") { Task { await m.reconnect() } }
                    .buttonStyle(.bordered).disabled(m.busy)
                Button("複製紀錄") { UIPasteboard.general.string = m.log.joined(separator: "\n") }
                    .buttonStyle(.bordered)
            }
            ScrollViewReader { p in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(m.log.enumerated()), id: \.offset) { i, s in
                            Text(s).font(.system(size: 11, design: .monospaced)).id(i)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: m.log.count) { n in p.scrollTo(n - 1, anchor: .bottom) }
            }
        }.padding()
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

    override init() {
        super.init()
        EAAccessoryManager.shared().registerForLocalNotifications()
        let nc = NotificationCenter.default
        nc.addObserver(forName: .EAAccessoryDidConnect, object: nil, queue: .main) { [weak self] _ in
            self?.add("🔌 配件連上（iOS 通知）")
        }
        nc.addObserver(forName: .EAAccessoryDidDisconnect, object: nil, queue: .main) { [weak self] _ in
            self?.add("🔌 配件斷線（iOS 通知）")
            if self?.session != nil { self?.close("配件斷線") }
        }
        add("App 啟動（0.7）；鑰匙 ON 後等「🔌 配件連上」再按按鈕")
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
        inBufs.removeAll(); opened.removeAll(); outQ = Data()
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

    func send(_ cmd: UInt8, _ attr: UInt8, _ d: Data) {
        let f = frame(cmd, attr, d)
        add("排入 指令\(cmd) 屬性\(attr)：\(f.prefix(52).hex)")
        outQ.append(f)
        flush()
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
            if s === session?.outputStream { flush() }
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
    func request(_ cmd: UInt8, _ attr: UInt8, _ d: Data, timeout: Double = 3) async -> Data? {
        await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            DispatchQueue.main.async {
                self.waiterSeq += 1
                let id = self.waiterSeq
                if let old = self.waiters.removeValue(forKey: cmd) { old.1(nil) }
                self.waiters[cmd] = (id, { c.resume(returning: $0) })
                self.send(cmd, attr, d)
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
        let pref = Data([0, 0, 0, 0, 0x32, 0, 2, 1, 0x0a])   // 0.5：照官方 20B（0.4 多了 2 個 0 → 狀態 8） + Data("My Scooter".utf8) + Data([0])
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
            guard let self = self, self.session != nil else { return }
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

    private func nav(_ dist: Int32, _ cnt: Int16, _ icon: UInt8) -> Data {
        var d = Data()
        d.le(dist); d.le(cnt); d.append(icon)
        for _ in 0..<5 { d.le(UInt16(0)) }            // 各圖片 ID：未用填 0
        d.le(UInt16(0xffff)); d.le(UInt16(0xffff))    // BestFit X/Y
        d.le(UInt16(0))                               // 2DView ID
        for _ in 0..<4 { d.le(UInt16(0xffff)) }       // 2D X/Y、NextTurn X/Y
        let h = Calendar.current.component(.hour, from: Date())
        let night: UInt8 = (h >= 18 || h < 6) ? 1 : 0
        d.append(contentsOf: [1, night])              // 靠左 1、夜間（0.7 照官方：晚上填 1）
        d.le(UInt16(0))                               // 速限
        d.append(contentsOf: [0, 0])                  // 單位、測速
        d.le(UInt16(0)); d.le(UInt16(0))              // 測速距離、角度
        d.append(0xff)                                // 轉彎後圖示
        return d   // 42B
    }

    @MainActor func resendHandshake() async {
        busy = true; defer { busy = false }
        guard await connect() else { return }
        await handshake()
    }

    @MainActor func reconnect() async {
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

    @MainActor func navTest(direct: Bool = false) async {
        busy = true; defer { busy = false }
        guard await connect() else { return }
        // 0.7：照官方，握手只在連線時做一次；已握手過就不再重送（避免開始導航前又寫入偏好設定）
        if handshakeDone { add("（這次連線已握手過，照官方不再重送）") } else { await handshake(); await sleep(2) }

        // 0.7：照官方，導航前讀騎乘狀態（順便確認鑰匙 ON）＋校時（GPS 精度照官方填 0x19）
        if let r = await request(12, READ, Data()), r.count >= 3 {
            if r[r.startIndex + 2] == 0 { add("❌ 儀表回報鑰匙 OFF：請把鑰匙轉 ON 再按"); return }
            add("✅ 儀表回報鑰匙 ON")
        } else { add("⚠️ 騎乘狀態沒有回覆（仍繼續）") }
        send(2, WRITE, mobileStatus(gpsAccuracy: 0x19))

        if direct {
            add("🧪 免同意測試：協商尾段 NavStartUIType＝1，看儀表會不會不問就直接開始（若還是跳出詢問，照樣馬上按同意）")
        } else {
            add("👉 現在請盯著儀表，詢問一跳出就馬上按「同意」")
        }
        var task = nextTask()
        var ok = false
        for attempt in 1...3 {
            openData()   // 0.7：照官方，每個導航任務協商前才開 data 通道
            add("開始協商 taskId \(task)（第 \(attempt) 次）" + (direct ? "（免同意）" : ""))
            guard let r = await request(10, WRITE, negotiate(task, 1, direct: direct), timeout: 30), r.count >= 2 else {
                add("開始協商 30 秒沒回覆"); closeData(); break
            }
            let st = status(r)
            if st == 0 { ok = true; break }
            closeData()   // 0.7：照官方，任務失敗就關 data 通道
            if (st == 10 || st == 15) && attempt < 3 {
                add("狀態 \(st)（\(statusName(st))）→ 3 秒後換編號再問一次：請盯著儀表，跳出詢問馬上按「同意」")
                await sleep(3); task = nextTask(); continue
            }
            add("開始協商回狀態 \(st)（\(statusName(st))），停止"); break
        }
        guard ok else { add("❌ 開始導航協商失敗，測試中止"); return }
        add("✅ 開始導航協商成功（taskId \(task)）" + (direct ? "：免同意模式" : ""))

        send(8, NOTIFY, nav(-1, -1, 105)); await sleep(1)           // 載入中
        var n = 0
        for d in stride(from: 300, through: 0, by: -10) {
            send(8, NOTIFY, nav(Int32(d), 0, 24)); await sleep(1)   // 右轉（近）
            n += 1
            if n % 10 == 0 { send(12, READ, Data()) }              // 0.7：照官方，導航中每 10 秒讀騎乘狀態
        }
        send(8, NOTIFY, nav(0, 0, 106)); await sleep(2)             // 到達
        send(8, NOTIFY, nav(0, 0, 104)); await sleep(1)             // 導航結束
        // 結束協商的屬性 3 放在第 11 byte（照官方側錄 … ff ff ff ff 03 …）
        if let r = await request(10, WRITE, negotiate(task, 3)), r.count >= 2 {
            let st = status(r)
            add(st == 0 ? "✅ 結束協商成功" : "⚠️ 結束協商回狀態 \(st)（\(statusName(st))）")
        } else { add("⚠️ 結束協商沒有回覆") }
        closeData()   // 0.7：照官方，導航結束就關 data 通道
        add("— 測試流程完成，請按「複製紀錄」—")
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
        dataSession = nil
        add("關閉 sunray.data（照官方：導航任務結束或失敗就關）")
    }

    private func nextTask() -> UInt16 {
        taskCounter = taskCounter >= 30000 ? 1 : taskCounter + 1
        return taskCounter
    }
}
