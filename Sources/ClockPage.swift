// 沙灘時鐘頁：裝在儀表「時鐘」那一頁。時間、日期、星期由儀表自己拼；里程和風景由手機畫成一張底圖
// 圖由 design/dashboard/clock4.py 產生，全部包在 Resources/clock.pack（分開放的話 Xcode 會改 PNG，儀表看不懂）
import SwiftUI
import UIKit
import CryptoKit

/// 要傳的一個檔。名字照官方：內容的 MD5＋副檔名
struct PageFile: Sendable { let name: String, data: Data, md5: Data }
/// 一整頁：圖在前、設定檔最後。有人先傳設定檔，儀表就不回應了
struct PageBundle: Sendable {
    let id: Data, files: [PageFile]
    var bytes: Int { files.reduce(0) { $0 + $1.data.count } }
}

enum ClockPage {
    struct Info: Decodable, Sendable { let odo: [String: [Double]], odoY, odoWide, odoGap, kmGap, dateX, weekX, dateY: Double, skies: Int }
    static let pack: [String: Data] = {
        guard let u = Bundle.main.url(forResource: "clock", withExtension: "pack"), let d = try? Data(contentsOf: u) else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Data] ?? [:]
    }()
    static let info: Info? = pack["clock"].flatMap { try? JSONDecoder().decode(Info.self, from: $0) }
    /// 官方裝在這種儀表上的底圖，最大 66,578 bytes。不送比它大的
    static let limit = 66_000
    static func image(_ n: String) -> UIImage? { pack[n].flatMap { UIImage(data: $0) } }

    private static func canvas(_ f: (CGContext) -> Void) -> UIImage {
        let r = UIGraphicsImageRendererFormat()
        r.scale = 1; r.opaque = true; r.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: 480, height: 480), format: r).image { x in x.cgContext.interpolationQuality = .high; f(x.cgContext) }
    }
    /// 底圖：第 sky 張沙灘，加上寫在沙上的里程
    static func background(_ km: Int, _ sky: Int) -> UIImage? {
        guard let f = info, let base = image("sky_\(sky)") else { return nil }
        let s = String(max(0, km)).map { String($0) } + ["km"], w = s.map { f.odo[$0]?[1] ?? 0 }
        let all = w.reduce(0, +) + f.odoGap * Double(s.count - 2) + f.kmGap, z = min(1, f.odoWide / all)
        return canvas { _ in
            base.draw(in: CGRect(x: 0, y: 0, width: 480, height: 480))
            var x = 240 - all * z / 2
            for (i, c) in s.enumerated() {
                if let g = image("odo_" + c), let o = f.odo[c] {
                    let a = Double(g.size.width) * z, b = Double(g.size.height) * z
                    g.draw(in: CGRect(x: (x - o[0] * z).rounded(), y: (f.odoY - b / 2).rounded(), width: a.rounded(), height: b.rounded()))
                }
                x += (w[i] + (i == s.count - 2 ? f.kmGap : f.odoGap)) * z
            }
        }
    }
    static func jpeg(_ i: UIImage) -> Data {
        var d = Data()
        for q in [0.85, 0.8, 0.75, 0.7, 0.62, 0.54, 0.45, 0.35, 0.25] { d = i.jpegData(compressionQuality: q) ?? Data(); if d.count <= limit { break } }
        return d
    }

    /// 要傳的全部檔案。dayFirst＝日期排成「26 Dec」（官方 App 只用過日在前面；「12/26」是照儀表程式看可以，還沒在車上看過）
    /// nudge＝星期往右移幾點：設定檔的 MD5 就是這一頁的編號，裝壞的那個編號儀表會說「已經有了」，換一個才能重裝，圖不用重傳
    static func bundle(km: Int, sky: Int, dayFirst: Bool, nudge: Int = 0) -> PageBundle? {
        guard let f = info, let g = background(km, sky) else { return nil }
        func file(_ d: Data, _ e: String) -> PageFile {
            let m = Data(Insecure.MD5.hash(data: d))
            return PageFile(name: m.map { String(format: "%02x", $0) }.joined() + "." + e, data: d, md5: m)
        }
        func pics(_ n: [String]) -> [PageFile] { n.compactMap { pack[$0] }.map { file($0, "png") } }
        let back = file(jpeg(g), "jpg")
        let time = pics((0..<10).map { "time_\($0)" }), colon = pics(["time_colon"]), day = pics((0..<10).map { "day_\($0)" }), week = pics((0..<7).map { "week_\($0)" })
        let month = pics((1...12).map { (dayFirst ? "mon_" : "month_") + "\($0)" })
        guard !back.data.isEmpty, time.count == 10, colon.count == 1, day.count == 10, week.count == 7, month.count == 12 else { return nil }
        var seen = Set<String>()
        let all = ([back] + time + colon + month + day + week).filter { seen.insert($0.name).inserted }
        func l(_ v: [PageFile]) -> String { "[" + v.map { "\"\($0.name)\"" }.joined(separator: ",") + "]" }
        func date(_ format: String, _ x: Double, _ d: [PageFile], _ m: [PageFile], _ w: [PageFile]) -> String {
            "{\"name\":\"DateWidget\",\"format\":\"\(format)\",\"centerX\":\(Int(x)),\"centerY\":\(Int(f.dateY)),\"digitImages\":\(l(d)),\"monthImages\":\(l(m)),\"periodImages\":[],\"punctuationImages\":[],\"weekdayImages\":\(l(w))}"
        }
        let parts: [String] = [
            "{\"name\":\"BackgroundWidget\",\"images\":\(l([back])),\"imageType\":\"single\"}",
            "{\"name\":\"ClockDigitWidget\",\"format\":\"HH:mm\",\"digitImages\":\(l(time)),\"monthImages\":[],\"periodImages\":[],\"punctuationImages\":\(l(colon)),\"weekdayImages\":[]}",
            date(dayFirst ? "dd MMMM" : "MMMM dd", f.dateX, day, month, []),
            date("EEEE", f.weekX + Double(nudge), [], [], week)
        ]
        let text = "{\"files\":\(l(all)),\"configuration\":{\"widgets\":[" + parts.joined(separator: ",") + "]}}"
        let cfg = file(Data(text.utf8), "cfg")
        return PageBundle(id: cfg.md5, files: all + [cfg])
    }

    /// 手機上的預覽：照儀表的拼法，一張接一張、整串置中
    static func preview(_ km: Int, _ sky: Int, _ at: Date, dayFirst: Bool) -> UIImage? {
        guard let f = info, let base = background(km, sky) else { return nil }
        let c = Calendar(identifier: .gregorian).dateComponents([.month, .day, .hour, .minute, .weekday], from: at)
        let h = c.hour ?? 0, n = c.minute ?? 0, d = c.day ?? 1, m = c.month ?? 1
        func row(_ s: [String], _ x: Double, _ y: Double, _ gap: Int, _ wide: Double) {      // gap＝第幾張後面空一格
            let v = s.compactMap { image($0) }, all = v.map { Double($0.size.width) }.reduce(gap < v.count ? wide : 0, +)
            var p = x - all / 2
            for (i, g) in v.enumerated() {
                g.draw(at: CGPoint(x: p.rounded(), y: (y - Double(g.size.height) / 2).rounded()))
                p += Double(g.size.width) + (i == gap - 1 ? wide : 0)
            }
        }
        return canvas { _ in
            base.draw(at: .zero)
            row(["time_\(h / 10)", "time_\(h % 10)", "time_colon", "time_\(n / 10)", "time_\(n % 10)"], 240, 240, 9, 0)
            row(dayFirst ? ["day_\(d / 10)", "day_\(d % 10)", "mon_\(m)"] : ["month_\(m)", "day_\(d / 10)", "day_\(d % 10)"], f.dateX, f.dateY, dayFirst ? 2 : 1, 6)
            row(["week_\((c.weekday ?? 1) - 1)"], f.weekX, f.dateY, 9, 0)
        }
    }
}

/// 時鐘頁現在的狀況，存在手機裡
@MainActor final class ClockState: ObservableObject {
    private static let u = UserDefaults.standard
    /// 裝好在儀表裡
    @Published private(set) var on = ClockState.u.bool(forKey: "clockOn") { didSet { Self.u.set(on, forKey: "clockOn") } }
    /// 裝到一半斷掉，儀表上那一頁可能是壞的
    @Published var half = ClockState.u.bool(forKey: "clockHalf") { didSet { Self.u.set(half, forKey: "clockHalf") } }
    /// 導航結束、校時的時候自動換新里程
    @Published var auto = !ClockState.u.bool(forKey: "clockManual") { didSet { Self.u.set(!auto, forKey: "clockManual") } }
    @Published var dayFirst = ClockState.u.bool(forKey: "clockDayFirst") { didSet { Self.u.set(dayFirst, forKey: "clockDayFirst") } }
    @Published private(set) var km = ClockState.u.integer(forKey: "clockKm") { didSet { Self.u.set(km, forKey: "clockKm") } }
    @Published private(set) var sky = ClockState.u.integer(forKey: "clockSky") { didSet { Self.u.set(sky, forKey: "clockSky") } }
    @Published private(set) var at = ClockState.u.double(forKey: "clockAt") { didSet { Self.u.set(at, forKey: "clockAt") } }
    /// 儀表最後一次回報的里程
    @Published var odo = ClockState.u.integer(forKey: "odo") { didSet { if odo != oldValue { Self.u.set(odo, forKey: "odo") } } }
    /// 裝好以後儀表會不會自己跳到這一頁：0 還不知道、1 會、2 不會
    @Published var jump = ClockState.u.integer(forKey: "clockJump") { didSet { Self.u.set(jump, forKey: "clockJump") } }
    /// 裝到哪裡了；上次為什麼沒裝成
    @Published var part = 0.0
    @Published var step = ""
    @Published var bad = ""
    func done(_ k: Int, _ s: Int) { on = true; half = false; km = k; sky = s; at = Date().timeIntervalSince1970; bad = "" }
    func gone() { on = false; half = false; bad = "" }
    /// 上次試著裝的天空。裝到一半停掉的那一張不能再用：儀表會說「已經有了」，要整頁拿掉重傳
    var tried = ClockState.u.object(forKey: "clockTried") as? Int ?? -1 { didSet { Self.u.set(tried, forKey: "clockTried") } }
    /// 下一張：和現在不一樣的天空
    var next: Int {
        #if targetEnvironment(simulator)
        if let force { return force }
        #endif
        let n = max(1, ClockPage.info?.skies ?? 1), v = (0..<n).filter { ($0 != sky || at == 0) && (!half || $0 != tried) }
        return v.randomElement() ?? 0
    }
    #if targetEnvironment(simulator)
    var force: Int?
    #endif
    var when: String {
        guard at > 0 else { return "" }
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.dateFormat = "M/d HH:mm"
        return f.string(from: Date(timeIntervalSince1970: at))
    }
    /// 預覽要畫的里程：裝好的那張；還沒裝就用儀表最後回報的
    var shown: Int { on && km > 0 ? km : odo > 0 ? odo : 12345 }
}

// MARK: 畫面
/// 圓形預覽，每分鐘換一次
struct ClockFace: View {
    @ObservedObject var c: ClockState
    @State private var pic: UIImage?
    var body: some View {
        TimelineView(.everyMinute) { t in
            ZStack {
                Circle().fill(Tea.map)
                if let pic { Image(uiImage: pic).resizable().interpolation(.high).clipShape(Circle()) }
                Circle().stroke(Tea.line, lineWidth: 1)
            }
            .task(id: "\(Int(t.date.timeIntervalSince1970 / 60))-\(c.shown)-\(c.sky)-\(c.dayFirst)") {
                let k = c.shown, s = c.sky, d = c.dayFirst, at = t.date
                pic = await Task.detached(priority: .userInitiated) { ClockPage.preview(k, s, at, dayFirst: d) }.value
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// 儀表分頁上的一張卡片，點開是設定
struct ClockCard: View {
    @ObservedObject var m: Meter
    @ObservedObject var c: ClockState
    @State private var open = false
    private var line: String {
        if m.paging { return c.step }
        if c.half { return "上次沒裝完，再裝一次就好" }
        return c.on ? "里程 \(c.km) km，\(c.when) 換的" : "還沒裝進儀表"
    }
    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 12) {
                ClockFace(c: c).frame(width: 58, height: 58)
                VStack(alignment: .leading, spacing: 3) {
                    Text("沙灘時鐘頁").font(.headline).foregroundStyle(Tea.ink)
                    Text(line).font(.footnote).foregroundStyle(c.half && !m.paging ? Tea.brick : Tea.sub).lineLimit(1).minimumScaleFactor(0.8)
                    if m.paging { ProgressView(value: c.part).tint(Tea.accent) }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Tea.sub)
            }
            .padding(12).background(Tea.paper, in: RoundedRectangle(cornerRadius: 20)).overlay(RoundedRectangle(cornerRadius: 20).stroke(Tea.line, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $open) { ClockSheet(m: m, c: c) }
    }
}

struct ClockSheet: View {
    @ObservedObject var m: Meter
    @ObservedObject var c: ClockState
    @Environment(\.dismiss) private var dismiss
    @State private var ask = false
    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack {
                    Text("沙灘時鐘頁").font(.title2.bold()).foregroundStyle(Tea.ink)
                    Spacer()
                    Button("關閉") { dismiss() }.buttonStyle(TeaLine())
                }
                ClockFace(c: c).frame(maxWidth: 300)
                if m.paging {
                    VStack(spacing: 8) {
                        ProgressView(value: c.part).tint(Tea.accent)
                        Text(c.step).font(.footnote.weight(.medium)).foregroundStyle(Tea.ink)
                        Text("可以熄火，手機先別離開車子").font(.footnote).foregroundStyle(Tea.sub)
                    }
                } else {
                    if !c.bad.isEmpty { TeaNote(text: c.bad, color: Tea.brick) }
                    Button(c.on ? "換一張新的" : "裝進儀表") { Task { await m.installClock("手動") } }.buttonStyle(TeaFill(wide: true)).disabled(m.busy)
                    Text(c.on ? "裝在儀表的時鐘頁，\(c.when) 換的\(c.jump == 2 ? "。導航結束後，按儀表的上下鍵切到時鐘頁" : "")" : "停車、鑰匙轉 ON、官方 Noodoe App 往上滑掉再按。第一次大約半分鐘，會換掉儀表現在的時鐘頁").font(.footnote).foregroundStyle(Tea.sub).multilineTextAlignment(.center)
                }
                VStack(spacing: 0) {
                    Toggle(isOn: $c.auto) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("導航結束、熄火時自動換新里程").foregroundStyle(Tea.ink)
                            Text("天空也會換一張").font(.caption).foregroundStyle(Tea.sub)
                        }
                    }.tint(Tea.accent).padding(14)
                    Divider().overlay(Tea.line)
                    HStack {
                        Text("日期").foregroundStyle(Tea.ink)
                        Spacer()
                        Picker("日期", selection: $c.dayFirst) { Text("12/26").tag(false); Text("26 Dec").tag(true) }.pickerStyle(.segmented).frame(width: 170)
                    }.padding(14)
                }
                .font(.subheadline.weight(.medium))
                .background(Tea.paper, in: RoundedRectangle(cornerRadius: 20)).overlay(RoundedRectangle(cornerRadius: 20).stroke(Tea.line, lineWidth: 1))
                .disabled(m.paging)
                Text("里程是換的時候畫上去的，騎車中不會跳。改了日期的排法，要再換一張才會變。\n官方 Noodoe App 連上儀表時，可能會把它自己的時鐘頁裝回去。").font(.footnote).foregroundStyle(Tea.sub).frame(maxWidth: .infinity, alignment: .leading)
                if c.on || c.half {
                    Button("從儀表拿掉這一頁") { ask = true }.font(.subheadline.weight(.medium)).foregroundStyle(Tea.brick).disabled(m.busy || m.paging)
                }
            }
            .padding(20)
        }
        .background(Tea.page)
        .confirmationDialog("要從儀表拿掉沙灘時鐘頁嗎？", isPresented: $ask, titleVisibility: .visible) {
            Button("拿掉", role: .destructive) { Task { await m.removeClock() } }
            Button("留著", role: .cancel) {}
        } message: { Text("想換回原本的時鐘頁，用官方 Noodoe App 再裝一次就好") }
    }
}
