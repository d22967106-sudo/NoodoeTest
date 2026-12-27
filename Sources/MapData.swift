// 台灣離線圖檔：從 GitHub Release 下載、解壓縮、檢查，存在手機裡
import SwiftUI
import UIKit
import Compression
import CryptoKit

struct Err: LocalizedError {
    let s: String
    init(_ s: String) { self.s = s }
    var errorDescription: String? { s }
}

struct MapMeta: Codable {
    struct File: Codable { let name: String; let gz: String; let gz_size: Int64; let size: Int64; let sha256: String }
    let built: String
    let files: [File]
    var gzMB: Int { Int(files.reduce(0) { $0 + $1.gz_size } / 1_000_000) }
}

@MainActor
final class MapData: ObservableObject {
    enum State: Equatable { case none, working(String, Double), ready(String), failed(String) }
    @Published var state: State = .none
    var ready: Bool { if case .ready = state { return true }; return false }

    static let base = URL(string: "https://github.com/d22967106-sudo/NoodoeTest/releases/download/map/")!
    nonisolated static var dir: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("map", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    nonisolated static var tar: URL { dir.appendingPathComponent("tiles.tar") }
    nonisolated static var db: URL { dir.appendingPathComponent("search.sqlite") }
    nonisolated static var draw: URL { dir.appendingPathComponent("draw2.sqlite") }
    nonisolated static var oldDraw: URL { dir.appendingPathComponent("draw.sqlite") }      // 1.0.6 以前的
    private static var metaURL: URL { dir.appendingPathComponent("map.json") }

    /// 更新失敗時，舊圖檔還能用
    var hasOld: Bool { FileManager.default.fileExists(atPath: Self.metaURL.path) && FileManager.default.fileExists(atPath: Self.tar.path) }

    init() { load() }

    private(set) var loadMs = 0
    /// 檢查手機裡有沒有完整的圖檔
    func load() {
        let t0 = Date()
        defer { loadMs = Int(-t0.timeIntervalSinceNow * 1000) }
        guard let d = try? Data(contentsOf: Self.metaURL), let m = try? JSONDecoder().decode(MapMeta.self, from: d) else { state = .none; return }
        for f in m.files where Self.size(Self.dir.appendingPathComponent(f.name)) != f.size { state = .none; return }
        OfflineSearch.shared = OfflineSearch(Self.db)
        DrawData.shared.open(FileManager.default.fileExists(atPath: Self.draw.path) ? Self.draw : Self.oldDraw)
        noDraw = !DrawData.shared.fine
        state = .ready(m.built)
    }
    /// 還沒有新的道路資料（1.0.6 以前升級上來的）：可以導航，轉彎圖是舊畫法
    @Published private(set) var noDraw = false
    /// 要下載多少，例如「約 33 MB」；空的＝還不知道
    @Published private(set) var weight = ""
    private var peeked = false
    var note: ((String) -> Void)?      // 寫進紀錄
    /// 清單上的檔，手機裡已經有一樣的就不用再下載
    private func need(_ m: MapMeta) -> [MapMeta.File] {
        let have = (try? JSONDecoder().decode(MapMeta.self, from: Data(contentsOf: Self.metaURL)))?.files ?? []
        return m.files.filter { f in !have.contains { $0.name == f.name && $0.sha256 == f.sha256 } || Self.size(Self.dir.appendingPathComponent(f.name)) != f.size }
    }
    private static func mb(_ l: [MapMeta.File]) -> Int { Int((Double(l.reduce(Int64(0)) { $0 + $1.gz_size }) / 1_000_000).rounded()) }
    /// 先看清單，算出實際要抓多少
    func peek() async {
        guard noDraw, !peeked else { return }
        peeked = true
        var rq = URLRequest(url: Self.base.appendingPathComponent("map2.json"))
        rq.cachePolicy = .reloadIgnoringLocalCacheData; rq.timeoutInterval = 10
        guard let (d, r) = try? await URLSession.shared.data(for: rq), (r as? HTTPURLResponse)?.statusCode == 200, let m = try? JSONDecoder().decode(MapMeta.self, from: d) else { peeked = false; return }
        let n = Self.mb(need(m))
        weight = "約 \(n) MB" + (n > 100 ? "（圖檔也有更新，建議接 Wi-Fi）" : "")
    }

    #if targetEnvironment(simulator)
    /// 測試用：裝成從 0.9 升級上來，只有路線和搜尋資料
    func pretend09() {
        DrawData.shared.close()
        for u in [Self.draw, Self.oldDraw] { try? FileManager.default.removeItem(at: u) }
        if let x = try? Data(contentsOf: Self.metaURL), var j = try? JSONSerialization.jsonObject(with: x) as? [String: Any], let f = j["files"] as? [[String: Any]] {
            j["files"] = f.filter { !(($0["name"] as? String) ?? "").hasPrefix("draw") }
            try? JSONSerialization.data(withJSONObject: j).write(to: Self.metaURL)
        }
        load()
    }
    #endif

    nonisolated static func size(_ u: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    func download() async {
        if case .working = state { return }
        UIApplication.shared.isIdleTimerDisabled = true   // 下載中不要自動鎖螢幕
        let bg = UIApplication.shared.beginBackgroundTask(withName: "map")   // 短暫切出 App 時還能繼續一下
        defer { UIApplication.shared.isIdleTimerDisabled = false; UIApplication.shared.endBackgroundTask(bg) }
        state = .working("連線中", 0)
        do {
            var rq = URLRequest(url: Self.base.appendingPathComponent("map2.json"))
            rq.cachePolicy = .reloadIgnoringLocalCacheData
            let (d, r) = try await URLSession.shared.data(for: rq)
            guard (r as? HTTPURLResponse)?.statusCode == 200 else { throw Err("找不到圖檔清單，請稍後再試") }
            let meta = try JSONDecoder().decode(MapMeta.self, from: d)
            let todo = need(meta), began = Date()
            note?("⬇️ 下載圖檔：\(todo.map(\.name).joined(separator: "、"))，約 \(Self.mb(todo)) MB")
            let need = todo.reduce(Int64(0)) { $0 + $1.size + $1.gz_size }
            if let free = try? Self.dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free < need + 100_000_000 {
                throw Err("手機空間不夠，需要約 \((need + 100_000_000) / 1_000_000) MB")
            }
            let total = max(1, Double(todo.reduce(Int64(0)) { $0 + $1.gz_size }))
            var done = 0.0
            for f in todo {
                let before = done, part = Double(f.gz_size)
                let watch = DownloadWatch { p in
                    Task { @MainActor in if case .working = self.state { self.state = .working("下載中", (before + p * part) / total) } }
                }
                let (loc, resp) = try await URLSession.shared.download(from: Self.base.appendingPathComponent(f.gz), delegate: watch)
                let tmp = Self.dir.appendingPathComponent(f.gz)
                try? FileManager.default.removeItem(at: tmp)
                try FileManager.default.moveItem(at: loc, to: tmp)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Err("下載失敗，請再試一次") }
                done += part
                state = .working("解壓縮、檢查中", done / total)
                let out = Self.dir.appendingPathComponent(f.name + ".new")
                try await Task.detached(priority: .userInitiated) { try Gunzip.run(tmp, to: out, size: f.size, sha256: f.sha256) }.value
                try? FileManager.default.removeItem(at: tmp)
            }
            Router.shared.close(); OfflineSearch.shared = nil; DrawData.shared.close()   // 全部成功才換上新圖檔
            for f in todo {
                var to = Self.dir.appendingPathComponent(f.name)
                try? FileManager.default.removeItem(at: to)
                try FileManager.default.moveItem(at: Self.dir.appendingPathComponent(f.name + ".new"), to: to)
                var v = URLResourceValues(); v.isExcludedFromBackup = true
                try? to.setResourceValues(v)
            }
            try d.write(to: Self.metaURL)
            if !meta.files.contains(where: { $0.name == "draw.sqlite" }) { try? FileManager.default.removeItem(at: Self.oldDraw) }      // 舊的道路資料用不到了
            load()
            if !ready { throw Err("圖檔不完整，請再下載一次") }
            note?("⬇️ 下載好了，花 \(Int(-began.timeIntervalSinceNow)) 秒，轉彎圖用\(noDraw ? "舊" : "新")畫法")
        } catch {
            for n in (try? FileManager.default.contentsOfDirectory(atPath: Self.dir.path)) ?? [] where n.hasSuffix(".new") || n.hasSuffix(".gz") {
                try? FileManager.default.removeItem(at: Self.dir.appendingPathComponent(n))   // 沒完成的暫存檔
            }
            state = .failed(error.localizedDescription)
            note?("❌ 下載圖檔失敗：\(error.localizedDescription)")
        }
    }
}

/// 回報下載進度
final class DownloadWatch: NSObject, URLSessionTaskDelegate {
    private var ob: NSKeyValueObservation?
    private var last = -1.0
    private let cb: @Sendable (Double) -> Void
    init(_ cb: @escaping @Sendable (Double) -> Void) { self.cb = cb }
    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        ob = task.progress.observe(\.fractionCompleted) { [weak self] p, _ in
            guard let self, p.fractionCompleted - self.last >= 0.01 else { return }
            self.last = p.fractionCompleted
            self.cb(p.fractionCompleted)
        }
    }
}

enum Gunzip {
    /// 邊讀邊解壓縮，順便算 SHA-256，不會把整個檔案放進記憶體
    static func run(_ src: URL, to dst: URL, size: Int64, sha256: String) throws {
        let inp = try FileHandle(forReadingFrom: src)
        defer { try? inp.close() }
        let h = [UInt8](try inp.read(upToCount: 4096) ?? Data())
        guard h.count > 18, h[0] == 0x1f, h[1] == 0x8b, h[2] == 8 else { throw Err("壓縮檔格式不對") }
        var i = 10
        if h[3] & 4 != 0 { i += 2 + Int(h[10]) + (Int(h[11]) << 8) }
        if h[3] & 8 != 0 { while h[i] != 0 { i += 1 }; i += 1 }
        if h[3] & 16 != 0 { while h[i] != 0 { i += 1 }; i += 1 }
        if h[3] & 2 != 0 { i += 2 }
        try inp.seek(toOffset: UInt64(i))
        var left = MapData.size(src) - Int64(i) - 8
        FileManager.default.createFile(atPath: dst.path, contents: nil)
        let out = try FileHandle(forWritingTo: dst)
        defer { try? out.close() }
        var sha = SHA256(), n: Int64 = 0
        let f = try OutputFilter(.decompress, using: .zlib, bufferCapacity: 1 << 18) { (d: Data?) in
            guard let d, !d.isEmpty else { return }
            sha.update(data: d); n += Int64(d.count)
            try out.write(contentsOf: d)
        }
        while left > 0 {
            let end: Bool = try autoreleasepool {
                guard let c = try inp.read(upToCount: Int(min(left, 1 << 20))), !c.isEmpty else { return true }
                left -= Int64(c.count)
                try f.write(c)
                return false
            }
            if end { break }
        }
        try f.finalize()
        let hex = sha.finalize().map { String(format: "%02x", $0) }.joined()
        guard n == size, hex == sha256 else { throw Err("檔案檢查碼不對，請再下載一次") }
    }
}

/// 免費簽名 7 天到期，到期後 App 打不開，長途前要先重裝
enum Signed {
    static let until: Date? = {
        #if targetEnvironment(simulator)
        if let x = SelfTest.env["NT_SIGN"], let n = Double(x) { return Date(timeIntervalSinceNow: n * 86400) }
        #endif
        guard let p = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"), let d = FileManager.default.contents(atPath: p),
              let a = d.range(of: Data("<?xml".utf8)), let b = d.range(of: Data("</plist>".utf8)), a.lowerBound < b.upperBound,
              let x = try? PropertyListSerialization.propertyList(from: d.subdata(in: a.lowerBound..<b.upperBound), options: [], format: nil) as? [String: Any] else { return nil }
        return x["ExpirationDate"] as? Date
    }()
    static var days: Double? { until.map { $0.timeIntervalSinceNow / 86400 } }
    static var date: String {
        guard let until else { return "" }
        let f = DateFormatter()
        f.dateFormat = "M/d HH:mm"
        return f.string(from: until)
    }
    /// 剩不到 2 天才提醒
    static var warning: String? {
        guard let days, days < 2 else { return nil }
        return "App 的簽名 \(date) 到期，到期後打不開。騎長途前先用 Sideloadly 重裝一次，不用刪 App。"
    }
    /// 出發時寫進紀錄：會影響背景定位和能不能打開的手機狀態
    @MainActor static var phone: String {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let b = UIDevice.current.batteryLevel
        return "🔋 電量 \(b < 0 ? "不明" : "\(Int(b * 100))%")、低耗電模式\(ProcessInfo.processInfo.isLowPowerModeEnabled ? "開" : "關")\(days.map { String(format: "、簽名剩 %.1f 天", $0) } ?? "")"
    }
}
