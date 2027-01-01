// 只在模擬器編譯：假儀表。照官方側錄的規矩回覆、檢查 App 送的每個封包和每張圖，畫出儀表大概的樣子
#if targetEnvironment(simulator)
import SwiftUI
import UIKit
import CryptoKit

@MainActor
final class FakeMeter: NSObject, ObservableObject, MeterPort, StreamDelegate {
    static let shared = FakeMeter()
    weak var meter: Meter?
    // 劇本
    var plugged = true, key = true
    var answers: [Int] = []                 // 每次詢問怎麼按：0 同意、15 不同意、10 沒按；用完都算同意
    var delay = 1.0
    var rate = 60000.0                      // 傳圖每秒幾個 byte；12/24 實車大約 52 KB
    var refuse = 0                          // 接下來有幾次「第 2 段」故意不收
    var cut = false                         // 下一張大圖傳到一半就熄火
    var sticky = false                      // 斷線後還記著舊任務，不讓新的進來
    private(set) var cancels = 0
    var forget = 40.0                       // 這麼多秒沒傳圖就忘記這趟導航，之後的圖都回 5（有人讀儀表程式推算 40 到 60 秒，取最短的）
    var ghosts = 0                          // 接下來有幾次說「這個編號已經有圖」
    var room = 99                           // 最多放幾張，滿了回 1（記憶體不足）
    private(set) var bare = 0, bareIcons: [Int] = []        // 開始以後，中間沒有圖（會跑出原廠畫面）的更新有幾次
    private var drawn = false
    private(set) var mixed = 0                               // 日夜的圖混在一起、或和儀表的底色不同的更新有幾次
    private func dark(_ u: UIImage) -> Bool {
        var b = [UInt8](repeating: 0, count: 1024)
        b.withUnsafeMutableBytes { q in
            guard let g = u.cgImage, let c = CGContext(data: q.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            c.interpolationQuality = .high; c.draw(g, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        var l = 0, a = 1
        for i in stride(from: 0, to: 1024, by: 4) { l += Int(b[i]) + Int(b[i + 1]) + Int(b[i + 2]); a += Int(b[i + 3]) }
        return Double(l) / Double(3 * a) < 0.5
    }
    private(set) var full = 0, forgot = 0, idleMax = 0.0, heapMax = 0, topNo = 0, reuse = 0
    private var gone = false, lastFile = Date(), usedNo = Set<Int>()
    // 畫面
    @Published var night = false
    @Published var turnPic: UIImage?
    @Published var topPic: UIImage?
    @Published var lowPic: UIImage?
    @Published var infoPic: UIImage?
    @Published var wholePic: UIImage?
    @Published var nearPic: UIImage?
    @Published var dist = 0
    var screen = 16, page = 1, icon = 0
    @Published var face = false             // 截圖時把儀表的樣子蓋在畫面上
    var wholeAt = CGPoint.zero, nearAt = CGPoint.zero
    // 統計
    private(set) var asks = 0, navs = 0, images = 0, bytes = 0, most = 0, icons: [Int] = [], errors = 0, gapMax = 0.0, dones = 0, sizes: [String: [Int]] = [:]
    private(set) var topNone = 0, topAll = 0, topWait = 0      // 第 1 頁有圖的時候，上條出現過以後又變空的有幾次；topWait＝剛開始導航、第一張上條還在傳
    private var topSeen = false
    private var task = 0, live = false, probed = false, lastNav = Date.distantPast
    private struct Send { var no: Int, crc: UInt32, size: Int, data = Data(), seq = 0 }
    private var pending: [Int: Send] = [:], files: [Int: (ft: Int, data: Data, img: UIImage)] = [:], shown = Set<Int>(), usedFt = Set<Int>()
    private final class Side { let i: InputStream, o: OutputStream; var rx = Data(), tx = Data(); init(_ i: InputStream, _ o: OutputStream) { self.i = i; self.o = o } }
    private var side: [String: Side] = [:]

    // 連線不正常的情況
    var speed = 0.0, reads = 0              // 車速（公尺／秒，錶速會快約一成）、被讀過幾次
    var deaf = 0                            // 接下來有幾次開了通道卻完全不回應
    var boot: [Double] = []                 // 剛轉 ON：開了通道以後幾秒就關掉（實車 12/24 連續 8 次）
    private(set) var link: Int? = 1, opens = 0
    var odo = 24049                         // 里程
    // 時鐘頁（位置 0x0200）
    var pageSay: [Int] = []                 // 接下來幾次「開始」故意回什麼；用完就照規矩
    var pageCut = 0, pageOff = 0            // 傳到第幾個檔時斷線、熄火（0＝不會）
    var pageBad = 0                         // 第幾個檔的資料故意說不行（一次）
    var pageSlow = 1.5                      // 說完成以後幾秒才回
    var pageJump = true                     // 裝好以後自己換到時鐘頁
    var pageStuck = 0                       // 斷線以後還記著的時鐘頁任務，沒先結束它就不讓新的進來
    var pageWindow = 999.0                  // 開始以後這麼多秒就自己收掉任務（別人的儀表 10 到 15 秒）
    var pageOffSay: Int?                    // 鑰匙 OFF 時才來裝：nil＝照收、-1＝不理人、其他＝回這個代碼。真的儀表會怎樣還沒在車上試過，三種都測
    var pageRoll = 0                        // 傳到第幾個檔時起步，之後的檔都回 25（車在移動）
    var odoLate = 0                         // 接下來幾次讀騎乘狀態，里程回 0（剛轉 ON 時）
    private(set) var pageOffs = 0           // 鑰匙 OFF 時裝了幾次
    private(set) var pageDrops = 0
    private var badID: Data?, wipedAt = Date.distantPast, begun = Date()
    private(set) var clockID: Data?, clockFiles: [String: Data] = [:], pageNew = 0, pageHad = 0, pageTries = 0, pageKeep = 0, pageGone = 0, broken = false
    private struct Part { var name: String, md5: Data, crc: UInt32, size: Int, data: Data }
    private struct Job { var id: Int, size: Int, who: Data, got: [(name: String, data: Data)] = [], open: [Int: Part] = [:], last = 0, at = Date() }
    private var job: Job?, partial: [String: Data] = [:], kept: [String: Data] = [:]
    private var mute = false
    /// 官方 App 也在背景（照 12/24、12/26 實車紀錄）：儀表一連上它就開通道，3 秒後還開著就停手，不然 0.6 秒後再搶一次。front＝我們的 App 在畫面上，它搶不走，但也不會停
    var rival = false, front = false, wake = 0.1
    private(set) var stolen = 0
    private var its = false, bout = 0
    private func fight() {
        bout += 1; its = false
        guard rival else { return }
        let n = bout, w = wake
        Task { @MainActor [weak self] in
            await SelfTest.nap(w)
            while let self, self.rival, self.plugged, self.bout == n {
                if self.side["sunray.control"] == nil || !self.front {
                    if self.side["sunray.control"] != nil {
                        self.stolen += 1
                        self.shut("sunray.data"); self.shut("sunray.control"); self.live = false; self.files = [:]; self.shown = []; self.screen = 0; self.page = 0
                    }
                    self.its = true
                }
                await SelfTest.nap(3)
                if self.its { return }
                await SelfTest.nap(0.6)
            }
        }
    }
    /// 藍牙悄悄斷掉：通道看起來還開著，什麼都不回，系統也沒通知
    func freeze() { mute = true }
    /// 悄悄斷線又連上，系統沒通知 App，只有連線編號換了
    func swapLink() { mute = true; link = (link ?? 0) + 1 }
    /// 連上了，但系統沒通知、清單裡也沒有，要重新要一次才看得到
    var hidden = false, refreshes = 0
    func refresh() { refreshes += 1; hidden = false }
    var info: String? { plugged && !hidden ? "假儀表／模擬" : nil }
    var clean: Bool { !live && files.isEmpty && side["sunray.data"] == nil }
    var stored: Int { files.count }

    private func fail(_ s: String) { errors += 1; SelfTest.say("✗ 假儀表：\(s)") }

    func open(_ proto: String) -> Pipe? {
        guard plugged else { return nil }
        if side[proto] != nil { fail("\(proto) 開了兩次") }
        var ai: InputStream?, ao: OutputStream?, bi: InputStream?, bo: OutputStream?
        Stream.getBoundStreams(withBufferSize: 4096, inputStream: &bi, outputStream: &ao)
        Stream.getBoundStreams(withBufferSize: 4096, inputStream: &ai, outputStream: &bo)
        guard let ai, let ao, let bi, let bo else { return nil }
        let s = Side(bi, bo)
        for x in [bi as Stream, bo as Stream] { x.delegate = self; x.schedule(in: .main, forMode: .common); x.open() }
        side[proto] = s
        if proto == "sunray.control" {
            probed = false; opens += 1; mute = deaf > 0; its = false
            if deaf > 0 { deaf -= 1 }
            if !boot.isEmpty { let t = boot.removeFirst(); DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self, weak s] in MainActor.assumeIsolated { if let self, let s, self.side[proto] === s { self.shut(proto) } } } }
        }
        return Pipe(input: ai, output: ao, owner: nil)
    }
    private func shut(_ p: String) {
        guard let s = side.removeValue(forKey: p) else { return }
        if p == "sunray.control" { loseJob() }
        if p == "sunray.data" { pending = [:] }      // 傳到一半通道斷了，App 沒辦法取消，不算錯
        for x in [s.i as Stream, s.o as Stream] { x.delegate = nil; x.close(); x.remove(from: .main, forMode: .common) }
    }

    // 劇本動作
    func turnKey(_ on: Bool) { key = on; notify(195, Data([on ? 1 : 0])); if !on { drive(false) } }
    private var riding = false
    func drive(_ on: Bool) { riding = on; notify(194, Data([on ? 1 : 0])); if on, page != 1 { page = 1; pageNote() } }
    func plug(_ on: Bool) {
        plugged = on
        if on { link = (link ?? 0) + 1 }
        if !on { shut("sunray.data"); shut("sunray.control"); pending = [:]; shown = []; if !sticky { live = false; files = [:] } }
        meter?.plugged(on)
        if on { fight() } else { bout += 1 }
    }
    func flip(_ p: Int) { page = p; pageNote() }
    /// 忘記這趟導航：畫面還在，箭頭和距離照收，圖都不收
    func forgetNow() { gone = true; forgot += 1; files = [:]; pending = [:]; shown = []; turnPic = nil; topPic = nil; lowPic = nil; infoPic = nil; wholePic = nil; nearPic = nil }
    private func fileCame() {
        let q = -lastFile.timeIntervalSinceNow
        lastFile = Date(); idleMax = max(idleMax, q)
        if q > forget, !gone { SelfTest.say("假儀表：\(Int(q)) 秒沒傳圖，忘了這趟導航"); forgetNow() }
    }
    private func pageNote() { var d = Data(count: 67); d[0] = UInt8(screen); d[42] = UInt8(page); notify(193, d) }

    nonisolated func stream(_ s: Stream, handle e: Stream.Event) { MainActor.assumeIsolated { event(s, e) } }
    private func event(_ s: Stream, _ e: Stream.Event) {
        guard let (name, x) = side.first(where: { $0.value.i === s || $0.value.o === s }) else { return }
        if e == .hasBytesAvailable {
            var b = [UInt8](repeating: 0, count: 4096)
            while x.i.hasBytesAvailable { let n = x.i.read(&b, maxLength: b.count); if n <= 0 { break }; x.rx.append(b, count: n) }
            if mute { x.rx = Data() } else { eat(name, x) }
        } else if e == .hasSpaceAvailable { flush(x) } else if e == .endEncountered { shut(name) }
    }
    private func flush(_ x: Side) {
        while x.o.hasSpaceAvailable, !x.tx.isEmpty {
            let q = x.tx, n = q.withUnsafeBytes { x.o.write($0.bindMemory(to: UInt8.self).baseAddress!, maxLength: $0.count) }
            if n <= 0 { break }
            x.tx = Data(q.dropFirst(n))
        }
    }
    private func put(_ ch: String, _ cmd: UInt8, _ attr: UInt8, _ d: Data) {
        guard let x = side[ch] else { return }
        var f = Data([0xA5, 0x5A, cmd, attr, 0, 0])
        f.le(UInt32(d.count)); f.append(d)
        x.tx.append(f); flush(x)
    }
    private func notify(_ c: UInt8, _ d: Data) { put("sunray.control", c, 16, d) }

    private func eat(_ ch: String, _ x: Side) {
        if ch == "sunray.control", !probed {
            guard x.rx.count >= 5 else { return }
            if x.rx.prefix(5) != Data([5, 0, 0, 0, 0]) { fail("沒有先探詢") }
            probed = true
            x.rx = Data(x.rx.dropFirst(5))
            x.tx.append(Data([0x85, 0x27, 0, 0, 0]) + Data(count: 39)); flush(x)
        }
        while x.rx.count >= 10 {
            let b = [UInt8](x.rx.prefix(10))
            guard b[0] == 0xA5, b[1] == 0x5A, b[4] == 0, b[5] == 0 else { fail("\(ch) 封包開頭不對 \(x.rx.prefix(16).hex)"); x.rx = Data(); return }
            let n = Int(b[6]) | Int(b[7]) << 8 | Int(b[8]) << 16 | Int(b[9]) << 24
            guard n <= 16390 else { fail("封包太長 \(n)"); x.rx = Data(); return }
            guard x.rx.count >= 10 + n else { return }
            let p = Data(x.rx.dropFirst(10).prefix(n))
            x.rx = Data(x.rx.dropFirst(10 + n))
            handle(ch, Int(b[2]), Int(b[3]), p)
        }
    }

    private func handle(_ ch: String, _ cmd: Int, _ attr: Int, _ p: Data) {
        func reply(_ d: Data) { put(ch, UInt8(cmd), UInt8(attr | 8), d) }
        func st(_ s: Int) -> Data { var d = Data(); d.le(UInt16(s)); return d }
        func size(_ n: Int) { if p.count != n { fail("指令\(cmd) 長度 \(p.count)，應該 \(n)") } }
        if (cmd == 11 || cmd == 13) != (ch == "sunray.data") { fail("指令\(cmd) 走錯通道") }
        switch cmd {
        case 5: reply(st(0) + Data(count: 80))
        case 2: size(12); reply(st(0)); if attr != 2 { fail("校時屬性 \(attr)") }
        case 4: size(20); reply(st(0))
        case 14: size(1); reply(st(5))
        case 12:
            size(0); reads += 1
            let o = odoLate > 0 ? 0 : odo
            odoLate = max(0, odoLate - 1)
            reply(Data([0, 0, key ? 1 : 0, UInt8(o & 255), UInt8(o >> 8 & 255), UInt8(o >> 16 & 255), 0, 8, 0, 67, UInt8(min(255, max(0, speed * 3.6 * 1.11)))]))
        case 10:
            size(27)
            let id = p.u16(0), a = Int(p[10])
            if p.count == 27, p.u16(2) == 2 { pageTask(id, a, p); return }
            if job != nil { fail("時鐘頁還沒裝完就開始導航") }
            if p[2] != 1 || p[3] != 0 || p[4] != 0 || p[5] != 1 || p.subdata(in: 6..<10) != Data(repeating: 0xff, count: 4) { fail("協商內容不對 \(p.hex)") }
            if a == 1 {
                asks += 1
                if live, sticky { var d = st(13); d.le(UInt16(id)); d.append(1); reply(d); return }
                if live { fail("任務還沒結束又開新的") }
                if side["sunray.data"] == nil { fail("詢問前沒開傳圖通道") }
                if !key { fail("鑰匙 OFF 還問") }
                let r = answers.isEmpty ? 0 : answers.removeFirst()
                task = id
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    MainActor.assumeIsolated {
                        guard self.side["sunray.control"] != nil else { return }
                        var d = st(self.key ? r : 10); d.le(UInt16(id)); d.append(1)
                        if r == 0, self.key { self.live = true; self.topSeen = false; self.gone = false; self.drawn = false; self.lastFile = Date(); self.usedNo = []; self.pending = [:]; self.files = [:]; self.shown = []; self.screen = 4; self.page = 1; self.pageNote(); self.lastNav = Date() }
                        self.put(ch, 10, 10, d)
                    }
                }
            } else if a == 3 {
                dones += 1; sticky = false
                if !pending.isEmpty { fail("結束時還有 \(pending.count) 張傳到一半的圖，沒有取消") }
                if live { idleMax = max(idleMax, -lastFile.timeIntervalSinceNow) }
                var d = st(live && !gone && id == task ? 0 : 5); d.le(UInt16(id)); d.append(3)
                if !files.isEmpty { SelfTest.say("假儀表：結束時還有 \(files.count) 張圖沒刪") }
                live = false; files = [:]; shown = []; pending = [:]; screen = 0; page = 0
                turnPic = nil; topPic = nil; lowPic = nil; infoPic = nil; wholePic = nil; nearPic = nil
                reply(d); pageNote()
            } else { fail("協商屬性 \(a)") }
        case 8:
            size(42)
            if attr != 16 { fail("導航更新屬性 \(attr)") }
            guard live else { fail("沒有任務還送導航更新"); return }
            navs += 1
            gapMax = max(gapMax, -lastNav.timeIntervalSinceNow); lastNav = Date()
            dist = Int(Int32(bitPattern: UInt32(p.u16(0)) | UInt32(p.u16(2)) << 16)); icon = Int(p[6]); night = p[32] == 1
            if icons.last != icon { icons.append(icon) }
            if p.u16(4) != (dist >= 0 && icon >= 100 ? 0 : 0xffff) { fail("右側的數字 \(p.u16(4))，距離 \(dist)、圖示 \(icon)") }
            func img(_ i: Int, _ what: String, _ w: Int, _ h: Int = 0) -> UIImage? {
                let k = p.u16(i)
                if k == 0 { return nil }
                guard let f = files[k] else { if !gone { fail("\(what) 用了沒傳好的圖 \(k)") }; return nil }
                shown.insert(k)
                if Int(f.img.size.width) != w || Int(f.img.size.height) != (h > 0 ? h : w) { fail("\(what) 大小 \(f.img.size)") }
                return f.img
            }
            shown = []
            func at(_ i: Int, _ id: Int) -> CGPoint {
                let x = p.u16(i), y = p.u16(i + 2)
                if id == 0 ? (x != 0xffff || y != 0xffff) : (x >= 480 || y >= 480) { fail("座標不對 \(id) \(x),\(y)") }
                return CGPoint(x: x, y: y)
            }
            turnPic = img(7, "中間的圖", 265); lowPic = img(9, "下條", 251, 77); topPic = img(11, "上條", 265, 92)
            if turnPic != nil { drawn = true } else if drawn, !gone, icon != 104 {
                bare += 1; if bareIcons.last != icon { bareIcons.append(icon) }
                SelfTest.say("　原廠畫面：圖示 \(icon)、距離 \(dist)，儀表裡 \(files.count) 張（正在收 \(pending.count) 張），每秒 \(Int(rate / 1000)) KB")
                for x in (meter?.book.lines ?? []).suffix(26) { SelfTest.say("　　" + x.prefix(130)) }
            }
            if topPic != nil { topSeen = true }
            if turnPic != nil, icon < 100 { topAll += 1; if topPic == nil { if topSeen { topNone += 1 } else { topWait += 1 } } }
            if let u = turnPic, dark(u) != night { mixed += 1 } else if let u = lowPic, dark(u) != night { mixed += 1 }
            infoPic = img(13, "資訊頁", 480); wholePic = img(15, "全程圖", 480); nearPic = img(21, "附近圖", 480)
            wholeAt = at(17, p.u16(15)); nearAt = at(23, p.u16(21))
            if p[31] != 1 || p[41] != 0xff || p.u16(27) != 0xffff || p.u16(29) != 0xffff { fail("固定欄位不對 \(p.hex)") }
        case 11:
            if expired() { let d = say(5, p.u16(0), p.u16(4), 0, 0); put("sunray.data", 11, 10, d); return }
            if job != nil { pageFile(p); return }
            if !live, p.count > 32 { put("sunray.data", 11, 10, say(5, p.u16(0), p.u16(4), 0, 0)); return }
            size(32)
            let op = p.u16(2), ft = p.u16(4), no = p.u16(6)
            let crc = UInt32(p.u16(22)) | UInt32(p.u16(24)) << 16, n = p.u16(26) | p.u16(28) << 16
            func ans(_ s: Int, _ v: Int) { var d = st(s); d.le(UInt16(task)); d.le(UInt16(ft)); d.le(UInt32(v)); reply(d) }
            guard live, p.u16(0) == task else { fail("傳圖的任務不對"); ans(8, 0); return }
            fileCame()
            if op == 1, !usedFt.insert(ft).inserted { fail("ftid \(ft) 重複") }
            if gone { ans(5, 0); return }
            if op == 1 {
                if ghosts > 0 { ghosts -= 1; ans(21, 0); return }
                if files.count >= room { full += 1; ans(1, 0); return }
                if files[no] != nil || no == 0 || no > 250 { fail("fileId \(no) 重複或超過 250") }
                if !usedNo.insert(no).inserted { reuse += 1 }
                topNo = max(topNo, no)
                pending[ft] = Send(no: no, crc: crc, size: n); ans(0, 0)
            } else if op == 2 {
                guard let s = pending.removeValue(forKey: ft) else { fail("沒開始就完成"); ans(2, 0); return }
                if s.data.count != n || s.size != n { fail("大小不對 \(s.data.count) \(n)"); ans(9, 0); return }
                if Self.crc(s.data) != crc { fail("檢查碼不對"); ans(24, 0); return }
                guard let i = UIImage(data: s.data) else { fail("圖打不開"); ans(8, 0); return }
                let b = [UInt8](s.data), png = b[0] == 0x89
                if n > (png ? 31_680 : 38_830) { fail("圖太大 \(n)，比官方在車上傳過的還大") }
                if png { if b[24] != 8 || b[25] != 6 { fail("PNG 不是 8 位元 RGBA：\(b[24]) \(b[25])") } } else { jpeg(b) }
                files[no] = (ft, s.data, i); images += 1; bytes += n; most = max(most, files.count)
                let heap = files.values.reduce(0) { $0 + $1.data.count }
                heapMax = max(heapMax, heap)
                if files.count > 21 || heap > 393_000 { fail("同時放 \(files.count) 張 \(heap / 1024) KB，比官方在車上放過的還多") }
                sizes[png ? (Int(i.size.width) == 265 && Int(i.size.height) == 265 ? "中間的圖" : "上下條") : "全螢幕頁", default: []].append(n)
                ans(0, n)
            } else if op == 3 {
                guard let f = files[no], f.ft == ft else { fail("刪不存在的圖 \(no)"); ans(2, 0); return }
                if shown.contains(no) { SelfTest.say("假儀表：刪掉正在顯示的圖 \(no)（結束時正常）") }
                files[no] = nil; ans(0, 0)
            } else if op == 4 {   // 官方：傳到一半取消回 0，已經傳完的回 23
                if pending.removeValue(forKey: ft) != nil { cancels += 1; ans(0, 0) } else { ans(23, 0) }
            } else { fail("傳圖操作 \(op)"); ans(4, 0) }
        case 13:
            if expired() || (!live && job == nil && pageDrops > 0) { put("sunray.data", 13, 10, say(5, p.u16(0), p.u16(2), 0, 0, 0, 0, 0)); return }
            if job != nil { pageData(p); return }
            let ft = p.u16(2), q = p.u16(4)
            fileCame()
            if gone { reply(st(5)); return }
            guard live, p.u16(0) == task, var s = pending[ft] else { fail("資料沒有對應的傳圖"); reply(st(8)); return }
            if q != s.seq + 1 { fail("分段序號 \(q)") }
            if q == 2, refuse > 0 { refuse -= 1; var d = st(8); d.le(UInt16(task)); d.le(UInt16(ft)); d.append(Data(count: 10)); reply(d); return }
            s.seq = q; s.data.append(p.dropFirst(6)); pending[ft] = s
            if cut, s.data.count < s.size { cut = false; turnKey(false) }
            var d = st(0); d.le(UInt16(task)); d.le(UInt16(ft)); d.le(UInt16(q)); d.le(UInt32(p.count - 6)); d.le(UInt32(s.data.count))
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(p.count) / rate) { MainActor.assumeIsolated { reply(d) } }   // 藍牙大約每秒 60 KB
        default: fail("沒看過的指令 \(cmd)")
        }
    }
    // MARK: 時鐘頁：照官方 Android App 和 AK550 車主裝時鐘的規矩檢查
    private func say(_ n: Int...) -> Data { var d = Data(); n.forEach { d.le(UInt16($0)) }; return d }
    /// 斷線：任務沒了，傳到一半的檔留著
    private func loseJob() {
        guard let j = job else { return }
        for x in j.open.values where !x.data.isEmpty { partial[x.name] = x.data }
        for x in j.got { kept[x.name] = x.data }
        pageStuck = j.id; job = nil; broken = true; clockID = nil; badID = nil
    }
    /// 時間到，自己把任務收掉
    private func expired() -> Bool {
        guard let j = job, -begun.timeIntervalSinceNow > pageWindow else { return false }
        pageDrops += 1; loseJob(); pageStuck = 0; badID = j.who
        return true
    }
    private func pageTask(_ id: Int, _ a: Int, _ p: Data) {
        func back(_ s: Int, _ t: Double = 0.1) { var d = say(s, id); d.append(UInt8(a)); DispatchQueue.main.asyncAfter(deadline: .now() + t) { MainActor.assumeIsolated { self.put("sunray.control", 10, 10, d) } } }
        if p.u16(4) != 0x0200 { fail("檔案任務的位置不對 \(p.u16(4))，只能是時鐘"); back(4); return }
        let who = p.subdata(in: 11..<27), n = p.u16(6) | p.u16(8) << 16
        switch a {
        case 1:
            pageTries += 1
            if live { fail("導航中開時鐘頁的任務") }
            if side["sunray.data"] == nil { fail("裝時鐘頁沒有先開傳圖通道") }
            if !pageSay.isEmpty { back(pageSay.removeFirst()); return }
            if pageStuck > 0 { back(13); return }
            if !key { pageOffs += 1; if let x = pageOffSay { if x >= 0 { back(x) }; return } }
            if riding { back(25); return }
            if who == clockID || who == badID { back(21); return }      // 裝壞的那個編號也會說已經有了
            if n < 1000 || n > 400_000 { fail("時鐘頁大小不對 \(n)") }
            if -wipedAt.timeIntervalSinceNow < 2 { fail("拿掉以後太快又開始裝") }
            job = Job(id: id, size: n, who: who); begun = Date(); back(0)
        case 2:
            pageKeep += 1
            if job?.id != id, pageDrops == 0 { fail("沒有任務還說「還在傳」") }
            back(0)
        case 3:
            if pageStuck > 0 { if id != pageStuck { fail("結束的不是卡住的那個任務") }; pageStuck = 0; back(0); return }
            guard let j = job else { back(5); return }
            if j.id != id || j.who != who || j.size != n { fail("時鐘頁「完成」和「開始」對不起來") }
            job = nil
            let all = j.got.reduce(0) { $0 + $1.data.count }
            if all == j.size, j.open.isEmpty { check(j); clockID = who; clockFiles = Dictionary(uniqueKeysWithValues: j.got.map { ($0.name, $0.data) }); kept = clockFiles; partial = [:]; broken = false } else {
                for x in j.got { kept[x.name] = x.data }
                broken = true; clockID = nil; badID = who
            }
            back(0, pageSlow)
            if pageJump, clockID != nil { DispatchQueue.main.asyncAfter(deadline: .now() + pageSlow + 1) { MainActor.assumeIsolated { if self.job == nil, !self.live { self.screen = 16; self.page = 0; self.pageNote() } } } }
        case 4:
            pageGone += 1
            if n != 0 { fail("拿掉時鐘頁的大小不是 0") }
            let was = clockID != nil || broken
            clockID = nil; badID = nil; clockFiles = [:]; kept = [:]; partial = [:]; broken = false; wipedAt = Date(); back(was ? 0 : 2)
        default: fail("時鐘頁任務操作 \(a)"); back(4)
        }
    }
    private func pageFile(_ p: Data) {
        guard var j = job, p.count >= 32 else { return }
        let op = p.u16(2), no = p.u16(4), md = p.subdata(in: 6..<22), crc = UInt32(p.u16(22)) | UInt32(p.u16(24)) << 16, n = p.u16(26) | p.u16(28) << 16, l = p.u16(30)
        func back(_ s: Int, _ v: Int) { var d = say(s, j.id, no); d.le(UInt32(v)); put("sunray.data", 11, 10, d) }
        guard p.count == 32 + l, let name = String(data: p.dropFirst(32), encoding: .utf8) else { fail("檔名長度不對 \(p.count) \(l)"); back(6, 0); return }
        if p.u16(0) != j.id { fail("時鐘頁的檔案不是這個任務的"); back(23, 0); return }
        if -j.at.timeIntervalSinceNow > 10 { fail("時鐘頁超過 10 秒沒有動作") }
        j.at = Date()
        if !name.hasPrefix(md.map { String(format: "%02x", $0) }.joined() + ".") { fail("檔名不是內容的 MD5：\(name)") }
        if op == 1, no == pageRoll { pageRoll = 0; drive(true) }
        if riding { back(25, 0); return }
        if op == 1 {
            if no != j.last + 1 { fail("檔案順序 \(no)，上一個是 \(j.last)") }
            j.last = no
            if let x = kept[name] { j.got.append((name, x)); pageHad += 1; job = j; back(21, 0); return }
            let half = partial.removeValue(forKey: name) ?? Data()
            if half.count >= n { j.got.append((name, half)); pageNew += 1; job = j; back(0, n); return }      // 上次就傳完了，只差沒說
            j.open[no] = Part(name: name, md5: md, crc: crc, size: n, data: half); job = j; back(0, half.count)
        } else if op == 2 {
            guard let x = j.open.removeValue(forKey: no) else { fail("沒開始就完成"); back(2, 0); return }
            if x.data.count != n || x.size != n || x.crc != crc || Self.crc(x.data) != crc || Data(Insecure.MD5.hash(data: x.data)) != md { fail("時鐘頁第 \(no) 個檔內容不對 \(x.data.count)／\(n)"); job = j; back(24, 0); return }
            j.got.append((name, x.data)); pageNew += 1; bytes += n; job = j; back(0, n)
        } else { fail("時鐘頁檔案操作 \(op)"); back(4, 0) }
    }
    private func pageData(_ p: Data) {
        guard var j = job else { return }
        let no = p.u16(2), n = p.count - 6
        guard p.u16(0) == j.id, var x = j.open[no] else { fail("時鐘頁的資料沒有對應的檔"); put("sunray.data", 13, 10, say(8, p.u16(0), no)); return }
        if p.u16(4) != 1 { fail("時鐘頁分段序號 \(p.u16(4))，應該固定 1") }
        if n > 11_816 || (n % 4 != 0 && x.data.count + n != x.size) { fail("時鐘頁一段 \(n) bytes") }
        j.at = Date()
        if pageBad == no { pageBad = 0; job = j; put("sunray.data", 13, 10, say(8, j.id, no, 0, 0, 0, 0, 0)); return }
        x.data.append(p.dropFirst(6)); j.open[no] = x; job = j
        if pageCut == no { pageCut = 0; plug(false); return }
        if pageOff == no { pageOff = 0; turnKey(false) }
        var d = say(0, j.id, no, 0); d.le(UInt32(n)); d.le(UInt32(x.data.count))
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(p.count) / rate) { MainActor.assumeIsolated { self.put("sunray.data", 13, 10, d) } }
    }
    /// 裝好的那一頁，每個檔、設定檔的每一格都對一次
    private func check(_ j: Job) {
        guard let c = j.got.last, c.name.hasSuffix(".cfg") else { fail("設定檔不是最後一個"); return }
        if c.data.count > 8191 { fail("設定檔太大 \(c.data.count)") }
        if Data(Insecure.MD5.hash(data: c.data)) != j.who { fail("任務的編號不是設定檔的 MD5") }
        let names = Set(j.got.dropLast().map { $0.name }), box = Dictionary(uniqueKeysWithValues: j.got.map { ($0.name, $0.data) })
        guard let o = (try? JSONSerialization.jsonObject(with: c.data)) as? [String: Any], Set(o.keys) == ["files", "configuration"], let f = o["files"] as? [String], let g = (o["configuration"] as? [String: Any])?["widgets"] as? [[String: Any]] else { fail("設定檔讀不懂"); return }
        if Set(f) != names || f.count != names.count { fail("設定檔列的檔和傳的不一樣") }
        var used = Set<String>()
        for w in g {
            let n = w["name"] as? String ?? "", form = w["format"] as? String ?? ""
            func l(_ k: String) -> [String] { let v = w[k] as? [String] ?? ["?"]; used.formUnion(v); return v }
            switch n {
            case "BackgroundWidget":
                if Set(w.keys) != ["name", "images", "imageType"] || w["imageType"] as? String != "single" || l("images").count != 1 { fail("底圖設定不對") }
                let d = box[l("images")[0]] ?? Data(), i = UIImage(data: d)
                if i?.size != CGSize(width: 480, height: 480) || d.count > 66_578 { fail("底圖 \(i?.size ?? .zero) \(d.count) bytes") }
                jpeg([UInt8](d))
            case "ClockDigitWidget", "DateWidget":
                var k: Set = ["name", "format", "digitImages", "monthImages", "periodImages", "punctuationImages", "weekdayImages"]
                if n == "DateWidget" { k.formUnion(["centerX", "centerY"]) }
                if Set(w.keys) != k { fail("\(n) 的欄位不對 \(w.keys.sorted())") }
                let q = [l("digitImages").count, l("monthImages").count, l("periodImages").count, l("punctuationImages").count, l("weekdayImages").count]
                let ok = n == "ClockDigitWidget" ? form == "HH:mm" && q == [10, 0, 0, 1, 0] : form == "EEEE" ? q == [0, 0, 0, 0, 7] : ["MMMM dd", "dd MMMM"].contains(form) && q == [10, 12, 0, 0, 0]
                if !ok { fail("\(n) \(form) 的圖數不對 \(q)") }
            default: fail("沒看過的零件 \(n)")
            }
        }
        if used != names { fail("有圖沒用到或少了 \(used.symmetricDifference(names).count) 張") }
        for (n, d) in box where n.hasSuffix(".png") {
            let b = [UInt8](d)
            guard b.count > 26, b[0] == 0x89, let i = UIImage(data: d) else { fail("\(n) 不是 PNG（Xcode 改過？）"); continue }
            if b[24] != 8 || b[25] != 6 { fail("\(n) 不是 8 位元 RGBA") }
            if i.size.width * i.size.height > 16_000 { fail("\(n) 太大 \(i.size)") }
        }
    }
    /// 儀表會拼出來的樣子：只用傳進來的檔和設定
    func clockPicture(_ at: Date) -> UIImage? {
        guard let c = clockFiles.first(where: { $0.key.hasSuffix(".cfg") }), let o = (try? JSONSerialization.jsonObject(with: c.value)) as? [String: Any], let g = (o["configuration"] as? [String: Any])?["widgets"] as? [[String: Any]] else { return nil }
        let t = Calendar(identifier: .gregorian).dateComponents([.month, .day, .hour, .minute, .weekday], from: at), f = UIGraphicsImageRendererFormat()
        f.scale = 1
        let box = clockFiles
        return UIGraphicsImageRenderer(size: CGSize(width: 480, height: 480), format: f).image { _ in
            for w in g {
                func l(_ k: String, _ i: Int) -> UIImage? { (w[k] as? [String]).flatMap { i < $0.count ? box[$0[i]] : nil }.flatMap { UIImage(data: $0) } }
                func two(_ n: Int) -> [UIImage?] { [l("digitImages", n / 10), l("digitImages", n % 10)] }
                var v: [UIImage?] = [], gap = -1
                switch w["format"] as? String ?? "" {
                case "HH:mm": v = two(t.hour!) + [l("punctuationImages", 0)] + two(t.minute!)
                case "MMMM dd": v = [l("monthImages", t.month! - 1)] + two(t.day!); gap = 0
                case "dd MMMM": v = two(t.day!) + [l("monthImages", t.month! - 1)]; gap = 1
                case "EEEE": v = [l("weekdayImages", t.weekday! - 1)]
                default: l("images", 0)?.draw(at: .zero); continue
                }
                let q = v.compactMap { $0 }, cx = (w["centerX"] as? Double) ?? 240, cy = (w["centerY"] as? Double) ?? 240
                let wide = q.map { Double($0.size.width) }.reduce(gap < 0 ? 0 : 6, +)
                var x = cx - wide / 2
                for (i, u) in q.enumerated() {
                    u.draw(at: CGPoint(x: x.rounded(), y: (cy - Double(u.size.height) / 2).rounded()))
                    x += Double(u.size.width) + (i == gap ? 6 : 0)
                }
            }
        }
    }
    private func jpeg(_ b: [UInt8]) {
        var i = 2
        while i + 9 < b.count, b[i] == 0xff {
            let m = b[i + 1], n = Int(b[i + 2]) << 8 | Int(b[i + 3])
            if m >= 0xc0, m <= 0xcf, m != 0xc4, m != 0xc8, m != 0xcc {
                if m != 0xc0 { fail("JPEG 不是基準格式 \(m)") }
                if b[i + 9] != 3 || b[i + 11] != 0x22 || b[i + 14] != 0x11 || b[i + 17] != 0x11 { fail("JPEG 取樣和官方不同") }
                if sizes["全螢幕頁"] == nil { SelfTest.say("JPEG 標頭 SOF\(m - 0xc0) \(b[4 + i]) 位元 \(b[i + 9]) 色，取樣 \(String(b[i + 11], radix: 16))／\(String(b[i + 14], radix: 16))（官方 22／11）") }
                return
            }
            i += 2 + n
        }
        fail("JPEG 讀不懂")
    }
    /// 和 App 分開寫的檢查碼，互相對照
    private static func crc(_ d: Data) -> UInt32 {
        var c: UInt32 = .max
        for x in [UInt8](d) + [UInt8](repeating: 0, count: (4 - d.count % 4) % 4) { c ^= UInt32(x); for _ in 0..<8 { c = c & 1 == 1 ? c >> 1 ^ 0xEDB88320 : c >> 1 } }
        return ~c
    }
    func report(_ s: String, forgot expect: Int = 0) {
        if forgot != expect { fail("忘記導航 \(forgot) 次，應該 \(expect) 次") }
        let avg: (String) -> String = { k in let v = self.sizes[k] ?? [0]; return "\(v.reduce(0, +) / max(1, v.count) / 1024) KB（最大 \((v.max() ?? 0) / 1024)）" }
        SelfTest.say("\(s)：詢問 \(asks)、更新 \(navs)（最長間隔 \(String(format: "%.1f", gapMax)) 秒）、圖 \(images) 張、同時最多 \(most) 張、中間的圖平均 \(avg("中間的圖"))、上下條 \(avg("上下條"))、全螢幕頁平均 \(avg("全螢幕頁"))、取消 \(cancels) 張、錯誤 \(errors)、圖示 \(icons)")
        SelfTest.say(String(format: "　最久 %.0f 秒沒傳圖、忘記 %d 次、同時最大 %d KB、編號最大 %d、重用 %d 次", idleMax, forgot, heapMax / 1024, topNo, reuse))
        SelfTest.say("\(bare == 0 ? "◯" : "✗") \(s)：跑出原廠畫面 \(bare) 次\(bare == 0 ? "" : "，圖示 \(bareIcons)")")
        SelfTest.say(String(format: "%@ %@：上條中途空掉 %d／%d 次更新（%.1f%%），剛開始等第一張 %d 次（%d 趟），儀表說放不下 %d 次", Double(topNone) <= max(2, Double(topAll) * 0.02) && topWait <= 3 * max(1, asks) ? "◯" : "✗", s, topNone, topAll, 100 * Double(topNone) / Double(max(1, topAll)), topWait, asks, full))
        SelfTest.say("\(mixed == 0 ? "◯" : "✗") \(s)：日夜的圖混在一起 \(mixed) 次")
        clear()
    }
    func clear() {
        bare = 0; bareIcons = []; mixed = 0; topNone = 0; topAll = 0; topWait = 0
        full = 0; forgot = 0; idleMax = 0; heapMax = 0; topNo = 0; reuse = 0
        asks = 0; navs = 0; images = 0; bytes = 0; most = 0; icons = []; gapMax = 0; dones = 0; sizes = [:]; cancels = 0
    }
}

/// 儀表大概的樣子。中間 265×265 置中，上條、下條緊貼（AK550 車主在同版儀表上量的）；左右的距離和路口數是儀表自己畫，這裡用文字代替、位置是示意
struct FakeMeterView: View {
    @ObservedObject var m = FakeMeter.shared
    var body: some View {
        if m.face {
            VStack(spacing: 14) { face(1, 330); HStack(spacing: 8) { face(2, 130); face(3, 130); face(4, 130) } }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.gray)
        }
    }
    private func face(_ p: Int, _ size: CGFloat) -> some View {
        let z = size / 480, ink = m.night ? Color.white : .black
        return ZStack {
            Circle().fill(m.night ? Color.black : .white)
            if p == 1 {
                if let t = m.turnPic { Image(uiImage: t).resizable().frame(width: 265 * z, height: 265 * z).position(x: 240.5 * z, y: 247.5 * z) }
                if let t = m.topPic { Image(uiImage: t).resizable().frame(width: 265 * z, height: 92 * z).position(x: 240.5 * z, y: 69 * z) }
                if let t = m.lowPic { Image(uiImage: t).resizable().frame(width: 251 * z, height: 77 * z).position(x: 240.5 * z, y: 418.5 * z) }
                Text("\(m.dist)\nm").font(.footnote.bold()).multilineTextAlignment(.center).foregroundStyle(ink).position(x: 52 * z, y: 240 * z)      // 實車：左邊距離、右邊路口數（使用者 12/28 說的）
                Text("-").font(.footnote.bold()).foregroundStyle(ink).position(x: 425 * z, y: 240 * z)
            } else if let i = p == 4 ? m.nearPic : p == 3 ? m.wholePic : m.infoPic {
                Image(uiImage: i).resizable().clipShape(Circle())
                if p > 2 { Circle().fill(.blue).overlay(Circle().stroke(.white, lineWidth: 2)).frame(width: 11, height: 11).position(x: (p == 4 ? m.nearAt : m.wholeAt).x * z, y: (p == 4 ? m.nearAt : m.wholeAt).y * z) }
            } else { Text("沒有圖").font(.caption2).foregroundStyle(ink) }
        }.frame(width: size, height: size)
    }
}
#endif
