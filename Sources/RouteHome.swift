// 選目的地、看路線（第 2 步，還沒接儀表）
import SwiftUI
import MapKit
import CoreLocation
import Network

let appVersion = "0.9.0"

func kmText(_ k: Double) -> String { k < 0.995 ? "\(Int((k * 100).rounded()) * 10) 公尺" : String(format: "%.1f 公里", k) }
func minText(_ m: Int) -> String { m < 60 ? "\(m) 分" : "\(m / 60) 小時 \(m % 60) 分" }

// MARK: - 起點、終點、算路線
@MainActor
final class Planner: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var here: CLLocationCoordinate2D?
    @Published var denied = false
    @Published var online = true
    @Published var from: Place?            // nil＝目前位置
    @Published var to: Place?
    @Published var result: RouteResult?
    @Published var busy = false
    @Published var waiting = false         // 等定位
    @Published var error: String?
    @Published var saved: [Place] { didSet { Self.write(saved, "saved") } }
    @Published var recent: [Place] { didSet { Self.write(recent, "recent") } }
    private let lm = CLLocationManager()
    private let net = NWPathMonitor()
    private var job = 0

    override init() {
        saved = Self.read("saved")
        recent = Self.read("recent")
        super.init()
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyBest
        lm.distanceFilter = 10
        net.pathUpdateHandler = { [weak self] p in
            let ok = p.status == .satisfied
            Task { @MainActor in self?.online = ok }
        }
        net.start(queue: .main)
    }

    private static func read(_ k: String) -> [Place] {
        UserDefaults.standard.data(forKey: k).flatMap { try? JSONDecoder().decode([Place].self, from: $0) } ?? []
    }
    private static func write(_ v: [Place], _ k: String) { UserDefaults.standard.set(try? JSONEncoder().encode(v), forKey: k) }

    func start() {
        lm.requestWhenInUseAuthorization()
        lm.startUpdatingLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let x = locations.last, x.horizontalAccuracy >= 0, x.horizontalAccuracy < 500 else { return }
        let c = x.coordinate
        Task { @MainActor in
            self.here = c
            if self.waiting { self.go() }
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus
        Task { @MainActor in
            self.denied = s == .denied || s == .restricted
            if self.denied, self.waiting { self.go() }
        }
    }

    func setTo(_ x: Place) {
        to = x
        recent = Array(([x] + recent.filter { $0.id != x.id }).prefix(15))
        go()
    }

    func toggle(_ x: Place) {
        if saved.contains(where: { $0.id == x.id }) { saved.removeAll { $0.id == x.id } } else { saved.insert(x, at: 0) }
    }

    func swap() {
        guard let t = to else { return }
        guard let f = from ?? here.map({ Place(name: "剛才的位置", detail: "", lat: $0.latitude, lon: $0.longitude) }) else { return }
        from = t
        to = f
        go()
    }

    func go() {
        error = nil
        result = nil
        waiting = false
        busy = false
        job += 1
        guard let to else { return }
        guard let a = from?.at ?? here else {
            if denied { error = "App 沒有定位權限。請到「設定 → NoodoeTest → 位置」打開，或點上面的起點自己選。" } else { waiting = true }
            return
        }
        busy = true
        let my = job, b = to.at
        Task.detached(priority: .userInitiated) {
            let r: Result<RouteResult, Error> = Result { try Router.shared.route(a, b) }
            await self.finish(my, r)
        }
    }

    private func finish(_ my: Int, _ r: Result<RouteResult, Error>) {
        guard my == job else { return }
        busy = false
        switch r {
        case .success(let x): result = x
        case .failure(let e): error = e.localizedDescription
        }
    }
}

// MARK: - Apple 搜尋（要網路）
@MainActor
enum OnlineSearch {
    private final class Once {
        private var c: CheckedContinuation<[Place]?, Never>?
        init(_ c: CheckedContinuation<[Place]?, Never>) { self.c = c }
        func done(_ r: [Place]?) { c?.resume(returning: r); c = nil }
    }
    /// 沒網路或 4 秒沒回應時回傳 nil
    static func find(_ q: String, _ near: CLLocationCoordinate2D) async -> [Place]? {
        #if targetEnvironment(simulator)
        if SelfTest.env["NT_OFFLINE"] != nil { return nil }
        #endif
        let rq = MKLocalSearch.Request()
        rq.naturalLanguageQuery = q
        rq.region = MKCoordinateRegion(center: near, latitudinalMeters: 60_000, longitudinalMeters: 60_000)
        let s = MKLocalSearch(request: rq)
        return await withCheckedContinuation { (k: CheckedContinuation<[Place]?, Never>) in
            let o = Once(k)
            s.start { r, e in
                guard let r else { o.done((e as? MKError)?.code == .placemarkNotFound ? [] : nil); return }
                var out: [Place] = []
                for m in r.mapItems {
                    let c = m.placemark.coordinate
                    guard (21.5...26.6).contains(c.latitude), (117.9...122.8).contains(c.longitude) else { continue }
                    let x = Place(name: m.name ?? "沒有名稱", detail: m.placemark.title ?? "", lat: c.latitude, lon: c.longitude)
                    if !out.contains(x) { out.append(x) }
                }
                o.done(out)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { s.cancel(); o.done(nil) }
        }
    }
}

// MARK: - 選地點
struct SearchView: View {
    enum Kind: Int, Identifiable { case from, to; var id: Int { rawValue } }
    let kind: Kind
    @ObservedObject var p: Planner
    let onMap: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var q = ""
    @State private var focus = true
    @State private var off: [Place] = []
    @State private var on: [Place] = []
    @State private var note = ""
    @State private var looking = false
    private let quick = ["加油站", "便利商店", "廁所", "停車場", "機車行", "醫院"]
    private var text: String { q.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                if text.isEmpty { start } else { results }
            }
            .searchable(text: $q, isPresented: $focus, placement: .navigationBarDrawer(displayMode: .always), prompt: "地址、店名、地標")
            .autocorrectionDisabled()
            .navigationTitle(kind == .to ? "選目的地" : "選起點")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("關閉") { dismiss() } } }
            .task(id: q) { await look() }
            #if targetEnvironment(simulator)
            .onAppear { if let t = SelfTest.env["NT_Q"] { focus = false; q = t } }
            #endif
        }
    }

    @ViewBuilder private var start: some View {
        Section {
            if kind == .from {
                Button { p.from = nil; p.go(); dismiss() } label: { Label("目前位置", systemImage: "location.fill") }
            }
            mapRow
        }
        Section("附近的") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 8) {
                ForEach(quick, id: \.self) { k in
                    Button { focus = false; q = k } label: { Text(k).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity) }.buttonStyle(.bordered)
                }
            }
        }
        if !p.saved.isEmpty {
            Section("常用地點") { ForEach(p.saved) { row($0) }.onDelete { p.saved.remove(atOffsets: $0) } }
        }
        if !p.recent.isEmpty {
            Section("最近選過") { ForEach(p.recent) { row($0) }.onDelete { p.recent.remove(atOffsets: $0) } }
        }
    }

    @ViewBuilder private var results: some View {
        Section("手機裡的資料（沒網路也能用）") {
            if off.isEmpty { Text(looking ? "搜尋中…" : "沒有找到。可以換個說法，或在地圖上選。").foregroundStyle(.secondary) }
            ForEach(off) { row($0) }
        }
        Section("Apple 搜尋（要網路）") {
            if !note.isEmpty { Text(note).foregroundStyle(.secondary) }
            ForEach(on) { row($0) }
        }
        Section { mapRow }
    }

    private var mapRow: some View {
        Button { dismiss(); onMap() } label: { Label("在地圖上選", systemImage: "hand.tap") }
    }

    private func row(_ x: Place) -> some View {
        Button { pick(x) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(x.name).foregroundStyle(Color.primary)
                    if !x.detail.isEmpty { Text(x.detail).font(.caption).foregroundStyle(Color.secondary).lineLimit(2) }
                }
                Spacer()
                if let h = p.here {
                    Text(kmText(kmBetween(h.latitude, h.longitude, x.lat, x.lon))).font(.caption).foregroundStyle(Color.secondary)
                }
            }
        }
    }

    private func pick(_ x: Place) {
        if kind == .to { p.setTo(x) } else { p.from = x; p.go() }
        dismiss()
    }

    private func look() async {
        let t = text
        guard !t.isEmpty else { off = []; on = []; note = ""; return }
        looking = true
        try? await Task.sleep(nanoseconds: 120_000_000)   // 還在打字就先不查
        if Task.isCancelled { return }
        let c = p.here ?? CLLocationCoordinate2D(latitude: 23.9, longitude: 120.7)
        let la = c.latitude, lo = c.longitude
        let r = await Task.detached(priority: .userInitiated) { OfflineSearch.shared?.find(t, la, lo, 12) ?? [] }.value
        if Task.isCancelled { return }
        off = r
        looking = false
        on = []
        note = "搜尋中…"
        try? await Task.sleep(nanoseconds: 500_000_000)
        if Task.isCancelled { return }
        let a = await OnlineSearch.find(t, c)
        if Task.isCancelled { return }
        on = a ?? []
        note = a == nil ? "沒有回應（可能沒網路），請用上面手機裡的資料。" : on.isEmpty ? "沒有找到。" : ""
    }
}

// MARK: - 下載圖檔
struct DownloadView: View {
    @ObservedObject var d: MapData
    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "map.fill").font(.system(size: 52)).foregroundStyle(.tint)
            Text("先下載台灣圖檔").font(.title2).bold()
            Text("下載約 140 MB，放在手機裡約 320 MB。\n下載一次以後，沒網路也能選目的地、算路線。").multilineTextAlignment(.center).foregroundStyle(.secondary)
            switch d.state {
            case .working(let s, let v):
                ProgressView(value: v)
                Text("\(s) \(Int(v * 100))%").monospacedDigit()
                Text("完成前請不要關掉或切到別的 App").font(.footnote).foregroundStyle(.secondary)
            case .failed(let s):
                Text(s).foregroundStyle(.red).multilineTextAlignment(.center)
                Button("再試一次") { Task { await d.download() } }.buttonStyle(.borderedProminent).controlSize(.large)
                if d.hasOld { Button("先用舊圖檔") { d.load() }.buttonStyle(.bordered) }
            default:
                Button("下載") { Task { await d.download() } }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct AboutView: View {
    @ObservedObject var d: MapData
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("圖檔") {
                    if case .ready(let s) = d.state { LabeledContent("產生日期", value: s) }
                    Button("更新圖檔（下載約 140 MB）") { dismiss(); Task { await d.download() } }
                }
                Section("資料來源") {
                    Link("© OpenStreetMap contributors（ODbL）", destination: URL(string: "https://www.openstreetmap.org/copyright")!)
                    Text("路線計算：Valhalla")
                    Text("底圖：Apple 地圖")
                }
                Section("版本") { Text("NoodoeTest \(appVersion)") }
            }
            .navigationTitle("關於").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } } }
        }
    }
}

// MARK: - 主畫面
struct RouteHome: View {
    @StateObject private var d = MapData()
    @StateObject private var p = Planner()
    @State private var cam: MapCameraPosition = .userLocation(fallback: .region(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 23.75, longitude: 120.95), span: MKCoordinateSpan(latitudeDelta: 3.8, longitudeDelta: 2.6))))
    @State private var sel: Turn?
    @State private var sheet: SearchView.Kind?
    @State private var picking: SearchView.Kind?
    @State private var center: CLLocationCoordinate2D?
    @State private var about = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if d.ready { main } else { DownloadView(d: d) }
            }
            .navigationTitle("路線 \(appVersion)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if d.ready { Button { about = true } label: { Image(systemName: "info.circle") } }
                }
            }
        }
        .sheet(item: $sheet) { k in SearchView(kind: k, p: p) { picking = k } }
        .sheet(isPresented: $about) { AboutView(d: d) }
        .onChange(of: p.result?.id) { _, _ in fit() }
        #if targetEnvironment(simulator)
        .task { await simulate() }
        #endif
    }

    private var main: some View {
        GeometryReader { g in
            VStack(spacing: 0) {
                header
                map.frame(height: g.size.height * 0.42)
                bottom.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .onAppear { p.start() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(spacing: 6) {
                field("circle.circle.fill", .green, p.from?.name ?? "目前位置", false) { sheet = .from }
                field("mappin.circle.fill", .red, p.to?.name ?? "點這裡選目的地", p.to == nil) { sheet = .to }
            }
            Button { p.swap() } label: { Image(systemName: "arrow.up.arrow.down").frame(width: 36, height: 44) }.disabled(p.to == nil)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    private func field(_ icon: String, _ color: Color, _ text: String, _ hint: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack {
                Image(systemName: icon).foregroundStyle(color)
                Text(text).lineLimit(1).foregroundStyle(hint ? Color.secondary : Color.primary)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var map: some View {
        Map(position: $cam) {
            UserAnnotation()
            if let r = p.result {
                MapPolyline(coordinates: r.line).stroke(.blue, lineWidth: 6)
                if let a = r.line.first { Marker("起點", systemImage: "circle.fill", coordinate: a).tint(.green) }
                if let b = r.line.last { Marker(p.to?.name ?? "終點", systemImage: "flag.checkered", coordinate: b).tint(.red) }
            }
            if let t = sel {
                Annotation(t.text, coordinate: t.at) {
                    Image(systemName: t.symbol).font(.headline).foregroundStyle(.white).padding(8).background(.orange, in: Circle())
                }
            }
        }
        .mapControls { MapUserLocationButton(); MapCompass(); MapScaleView() }
        .onMapCameraChange(frequency: .onEnd) { center = $0.region.center }
        .overlay { if picking != nil { Image(systemName: "plus").font(.largeTitle).foregroundStyle(.red).allowsHitTesting(false) } }
        .overlay(alignment: .topLeading) {
            if !p.online { tag("沒網路：底圖可能空白，路線照常") }
        }
        .overlay(alignment: .bottomTrailing) { tag("© OpenStreetMap contributors") }
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.caption2).padding(.horizontal, 6).padding(.vertical, 3).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 5)).padding(6).allowsHitTesting(false)
    }

    @ViewBuilder private var bottom: some View {
        if let k = picking {
            pickBar(k)
        } else if p.waiting {
            ProgressView("等定位中…").padding(.top, 40)
        } else if p.busy {
            ProgressView("算路線中…").padding(.top, 40)
        } else if let e = p.error {
            VStack(spacing: 14) {
                Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                Button("再試一次") { p.go() }.buttonStyle(.bordered)
            }.padding(24)
        } else if let r = p.result {
            panel(r)
        } else {
            home
        }
    }

    private var home: some View {
        List {
            Section { Button { sheet = .to } label: { Label("選目的地", systemImage: "magnifyingglass").font(.headline) } }
            if !p.saved.isEmpty { Section("常用地點") { ForEach(p.saved) { x in placeRow(x) } } }
            if !p.recent.isEmpty { Section("最近選過") { ForEach(p.recent.prefix(6)) { x in placeRow(x) } } }
        }.listStyle(.insetGrouped)
    }

    private func placeRow(_ x: Place) -> some View {
        Button { p.setTo(x) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(x.name).foregroundStyle(Color.primary)
                if !x.detail.isEmpty { Text(x.detail).font(.caption).foregroundStyle(Color.secondary).lineLimit(1) }
            }
        }
    }

    private func pickBar(_ k: SearchView.Kind) -> some View {
        VStack(spacing: 14) {
            Text("移動地圖，讓紅色十字對準\(k == .to ? "目的地" : "起點")").font(.headline)
            HStack(spacing: 16) {
                Button("取消") { picking = nil }.buttonStyle(.bordered)
                Button("選這裡") {
                    guard let c = center else { return }
                    let n = OfflineSearch.shared?.nearest(c.latitude, c.longitude)
                    let x = Place(name: n.map { $0 + "附近" } ?? "地圖上的點", detail: "在地圖上選的", lat: c.latitude, lon: c.longitude)
                    picking = nil
                    if k == .to { p.setTo(x) } else { p.from = x; p.go() }
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large)
        }.padding(.top, 28)
    }

    private func panel(_ r: RouteResult) -> some View {
        List {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(kmText(r.km))・約 \(minText(r.minutes))").font(.title2).bold()
                Text("\(r.turnCount) 個轉彎・手機算了 \(String(format: "%.2f", Double(r.ms) / 1000)) 秒").font(.caption).foregroundStyle(.secondary)
                if r.main { warn("有一段圖上的機車道沒接好，路線先畫在主線。騎到那裡請照標誌走機車道。") }
                if r.ferry { warn("這條路線要搭渡輪。") }
                if r.gapB > 0.15 { warn("目的地旁邊沒有路，路線只到最近的路，離目的地約 \(kmText(r.gapB))。") }
                if r.gapA > 0.15 { warn("起點離最近的路約 \(kmText(r.gapA))。") }
                HStack {
                    Button("Google 地圖比對") { google(r) }
                    Button(copied ? "已複製" : "回報路線") { report(r) }
                    if let t = p.to { Button(p.saved.contains { $0.id == t.id } ? "★ 常用" : "☆ 常用") { p.toggle(t) } }
                }.font(.footnote).buttonStyle(.bordered)
            }
            ForEach(r.turns) { t in
                Button { show(t) } label: { turnRow(t) }.listRowBackground(sel?.id == t.id ? Color.orange.opacity(0.15) : Color.clear)
            }
        }.listStyle(.plain)
    }

    private func warn(_ s: String) -> some View { Label(s, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange) }

    private func turnRow(_ t: Turn) -> some View {
        HStack(spacing: 14) {
            Image(systemName: t.symbol).font(.title3).frame(width: 30).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.road.isEmpty ? t.text : "\(t.text)　\(t.road)").foregroundStyle(Color.primary)
                if t.main { Text("這段請照標誌走機車道").font(.caption).foregroundStyle(Color.orange) }
            }
            Spacer()
            if t.km > 0 { Text("走 \(kmText(t.km))").font(.caption).foregroundStyle(Color.secondary) }
        }
    }

    private func fit() {
        sel = nil
        guard let r = p.result, !r.line.isEmpty else { return }
        let b = MKPolyline(coordinates: r.line, count: r.line.count).boundingMapRect
        withAnimation { cam = .rect(b.insetBy(dx: -b.width * 0.15 - 800, dy: -b.height * 0.15 - 800)) }
    }

    private func show(_ t: Turn) {
        sel = t
        withAnimation { cam = .region(MKCoordinateRegion(center: t.at, latitudinalMeters: 350, longitudinalMeters: 350)) }
    }

    private func google(_ r: RouteResult) {
        guard let a = p.from?.at ?? r.line.first, let b = p.to?.at,
              let u = URL(string: "https://www.google.com/maps/dir/?api=1&origin=\(a.latitude),\(a.longitude)&destination=\(b.latitude),\(b.longitude)&travelmode=two-wheeler") else { return }
        UIApplication.shared.open(u)
    }

    /// 複製路線內容，貼到對話就能查是哪一段有問題
    private func report(_ r: RouteResult) {
        var built = "?"
        if case .ready(let s) = d.state { built = s }
        let f: (CLLocationCoordinate2D?) -> String = { c in c.map { String(format: "%.5f,%.5f", $0.latitude, $0.longitude) } ?? "?" }
        var s = "NoodoeTest \(appVersion) 路線回報｜圖檔 \(built)\n起點 \(p.from?.name ?? "目前位置") \(f(r.line.first))\n終點 \(p.to?.name ?? "") \(f(r.line.last))\n"
        s += "\(kmText(r.km))、\(minText(r.minutes))、主線 \(r.main ? "有" : "無")、計算 \(r.ms) 毫秒\n"
        for t in r.turns { s += "\(t.id + 1). \(t.text) \(t.road) \(kmText(t.km))\(t.main ? "（主線）" : "")\n" }
        Task {
            let w = await Task.detached { Router.shared.ways(r) }.value
            UIPasteboard.general.string = s + "道路編號 " + w
            copied = true
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            copied = false
        }
    }

    #if targetEnvironment(simulator)
    private func simulate() async {
        await SelfTest.run(d)
        guard let u = SelfTest.env["NT_UI"] else { return }
        func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        await nap(2)
        switch u {
        case "route", "turn": p.setTo(Place(name: "台北101", detail: "台北市信義區・景點", lat: 25.0338, lon: 121.5645))
        case "bridge": p.from = Place(name: "三重", detail: "", lat: 25.0620, lon: 121.4990); p.setTo(Place(name: "台北車站", detail: "台北市中正區・車站", lat: 25.0478, lon: 121.5170))
        case "long": p.setTo(Place(name: "墾丁大街", detail: "屏東縣恆春鎮・景點", lat: 21.9450, lon: 120.7970))
        case "sea": p.setTo(Place(name: "海上", detail: "", lat: 25.5, lon: 120.6))
        case "search": sheet = .to
        case "pick": picking = .to
        case "about": about = true
        default: break
        }
        if u == "turn" {
            await nap(4)
            if let t = p.result?.turns.first(where: \.isTurn) { show(t) }
        }
    }
    #endif
}
