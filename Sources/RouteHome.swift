// 選目的地、看路線、開始導航
import SwiftUI
import MapKit
import CoreLocation
import Network

func kmText(_ k: Double) -> String { k < 0.995 ? "\(Int((k * 100).rounded()) * 10) 公尺" : String(format: "%.1f 公里", k) }
func minText(_ m: Int) -> String { m < 60 ? "\(m) 分" : "\(m / 60) 小時 \(m % 60) 分" }

/// 存起來的行程：只記要經過的點，路線每次用手機裡的圖檔重算
struct Trip: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String, stops: [Place]        // 最後一個是目的地
    var at = 0                              // 下次從第幾站接著走，0＝從頭
    var count: Int { stops.filter(\.stop).count }
}

// MARK: - 起點、終點、算路線
@MainActor
final class Planner: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var here: CLLocationCoordinate2D?
    @Published var denied = false
    @Published var online = true
    @Published var from: Place?            // nil＝目前位置
    @Published var to: Place?
    @Published var via: [Place] = []       // 中繼點，照順序
    @Published var result: RouteResult?
    @Published var busy = false
    @Published var waiting = false         // 等定位
    @Published var error: String?
    @Published var saved: [Place] { didSet { Self.write(saved, "saved") } }
    @Published var recent: [Place] { didSet { Self.write(recent, "recent") } }
    @Published var trips: [Trip] { didSet { UserDefaults.standard.set(try? JSONEncoder().encode(trips), forKey: "trips") } }
    @Published var tripID: UUID? { didSet { UserDefaults.standard.set(tripID?.uuidString, forKey: "tripID") } }
    private let lm = CLLocationManager()
    private let net = NWPathMonitor()
    private var job = 0
    private var stale = false                  // here 是上次的舊位置

    override init() {
        saved = Self.read("saved")
        recent = Self.read("recent")
        trips = UserDefaults.standard.data(forKey: "trips").flatMap { try? JSONDecoder().decode([Trip].self, from: $0) } ?? []
        super.init()
        // 上次導航到一半 App 被關掉：20 小時內打開就接回目的地和剩下的中繼點
        let t = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "tripAt") < 72000 ? Self.read("trip") : []
        to = t.first
        via = Array(t.dropFirst())
        tripID = t.isEmpty ? nil : UserDefaults.standard.string(forKey: "tripID").flatMap { UUID(uuidString: $0) }
        UserDefaults.standard.removeObject(forKey: "trip")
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
        if here == nil, let x = lm.location { here = x.coordinate; stale = true }   // 室內沒網路時定位很慢，先用上次的位置
        lm.startUpdatingLocation()
        if to != nil, result == nil, !busy { go() }
    }

    func rest() { lm.stopUpdatingLocation() }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let x = locations.last, x.horizontalAccuracy >= 0, x.horizontalAccuracy < 500 else { return }
        let c = x.coordinate
        Task { @MainActor in
            let old = self.here, was = self.stale
            self.here = c
            self.stale = false
            if self.waiting { self.go() } else if was, self.from == nil, self.to != nil, let o = old, kmBetween(o.latitude, o.longitude, c.latitude, c.longitude) > 0.2 { self.go() }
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

    func clear() { from = nil; to = nil; via = []; tripID = nil; go() }

    // MARK: 行程
    var trip: Trip? { trips.first { $0.id == tripID } }
    /// 中繼點加目的地，照順序
    var stops: [Place] { via + (to.map { [$0] } ?? []) }
    func arrange(_ l: [Place]) {
        guard var z = l.last else { return }
        z.pass = nil
        to = z; via = Array(l.dropLast())
        go()
    }
    func save(_ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines), t = Trip(name: n.isEmpty ? "到\(to?.name ?? "")" : n, stops: stops)
        guard !t.stops.isEmpty else { return }
        trips.insert(t, at: 0)
        tripID = t.id
    }
    /// 這條行程改過了，存回去
    func update() { if let i = trips.firstIndex(where: { $0.id == tripID }) { trips[i].stops = stops; trips[i].at = 0 } }
    func load(_ t: Trip, from i: Int) {
        guard let z = t.stops.last else { return }
        tripID = t.id; from = nil; to = z; via = Array(t.stops.dropLast().dropFirst(i))
        go()
    }
    /// 騎到哪一站了：下次從那裡接著走。rest＝還沒到的點加目的地
    func mark(_ rest: [Place]) {
        guard let i = trips.firstIndex(where: { $0.id == tripID }), rest.count <= trips[i].stops.count, trips[i].stops.suffix(rest.count).map(\.id) == rest.map(\.id) else { return }
        let n = trips[i].stops.count - rest.count
        if trips[i].at != n { trips[i].at = n }
    }
    /// 從行程中間開始時，前面跳過了幾站
    var skipped: Int {
        guard let t = trip, t.stops.count > stops.count, t.stops.suffix(stops.count).map(\.id) == stops.map(\.id) else { return 0 }
        return t.stops.prefix(t.stops.count - stops.count).filter(\.stop).count
    }
    /// 第幾站（只經過的不算）
    static func number(_ l: [Place], _ i: Int) -> Int { l.prefix(i + 1).filter(\.stop).count }
    func finish() { if let i = trips.firstIndex(where: { $0.id == tripID }), trips[i].at != 0 { trips[i].at = 0 } }
    /// 騎到一半結束：留下還沒到的中繼點，從現在的位置重算
    func again(_ left: [Place]) {
        guard to != nil else { return }
        via = left; from = nil; here = nil; result = nil
        start()
    }

    func addVia(_ x: Place) {
        via.append(x)
        recent = Array(([x] + recent.filter { $0.id != x.id }).prefix(15))
        go()
    }
    func dropVia(_ i: Int) { guard via.indices.contains(i) else { return }; via.remove(at: i); go() }
    func liftVia(_ i: Int) { guard i > 0, via.indices.contains(i) else { return }; via.swapAt(i, i - 1); go() }

    func toggle(_ x: Place) {
        if saved.contains(where: { $0.id == x.id }) { saved.removeAll { $0.id == x.id } } else { saved.insert(x, at: 0) }
    }

    func pick(_ x: Place, _ k: SearchView.Kind) {
        switch k {
        case .to: setTo(x)
        case .from: from = x; go()
        case .via: addVia(x)
        }
    }

    func swap() {
        guard let t = to else { return }
        guard let f = from ?? here.map({ Place(name: "剛才的位置", detail: "", lat: $0.latitude, lon: $0.longitude) }) else { return }
        from = t
        to = f
        via.reverse()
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
        let my = job, b = to.at, v = via
        Task.detached(priority: .userInitiated) {
            let r: Result<RouteResult, Error> = Result { try Router.shared.route(a, b, via: v) }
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
    /// 沒網路或 8 秒沒回應時回傳 nil（手機裡的結果早就先顯示了）
    static func find(_ q: String, _ near: CLLocationCoordinate2D) async -> [Place]? {
        #if targetEnvironment(simulator)
        if SelfTest.offline { return nil }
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { s.cancel(); o.done(nil) }
        }
    }
}

/// 邊打字邊跳建議（Apple，要網路）
@MainActor
final class Hints: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var list: [MKLocalSearchCompletion] = []
    private let c = MKLocalSearchCompleter()
    override init() {
        super.init()
        c.delegate = self
        c.resultTypes = [.address, .pointOfInterest]
    }
    func ask(_ s: String, _ at: CLLocationCoordinate2D) {
        #if targetEnvironment(simulator)
        if SelfTest.offline { list = []; return }
        #endif
        guard !s.isEmpty else { c.cancel(); list = []; return }
        c.region = MKCoordinateRegion(center: at, latitudinalMeters: 60_000, longitudinalMeters: 60_000)
        c.queryFragment = s
    }
    nonisolated func completerDidUpdateResults(_ c: MKLocalSearchCompleter) { MainActor.assumeIsolated { self.list = Array(self.c.results.prefix(6)) } }
    nonisolated func completer(_ c: MKLocalSearchCompleter, didFailWithError error: Error) { MainActor.assumeIsolated { self.list = [] } }
    /// 建議只有名字，點下去才查位置
    static func place(_ x: MKLocalSearchCompletion) async -> Place? {
        guard let r = try? await MKLocalSearch(request: .init(completion: x)).start() else { return nil }
        for m in r.mapItems {
            let c = m.placemark.coordinate
            if (21.5...26.6).contains(c.latitude), (117.9...122.8).contains(c.longitude) { return Place(name: m.name ?? x.title, detail: m.placemark.title ?? x.subtitle, lat: c.latitude, lon: c.longitude) }
        }
        return nil
    }
}

// MARK: - 選地點
struct SearchView: View {
    enum Kind: Int, Identifiable {
        case from, to, via
        var id: Int { rawValue }
        var name: String { self == .to ? "目的地" : self == .from ? "起點" : "中繼點" }
    }
    let kind: Kind
    @ObservedObject var p: Planner
    let onMap: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Bool
    @State private var q = ""
    @State private var off: [Place] = []
    @State private var on: [Place] = []
    @State private var note = ""
    @State private var looking = false
    @StateObject private var hints = Hints()
    @State private var taking = false
    private let quick = [("加油站", "fuelpump"), ("便利商店", "storefront"), ("廁所", "toilet"), ("停車場", "parkingsign"), ("機車行", "wrench.adjustable"), ("醫院", "cross.case")]
    private var text: String { q.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Text("選\(kind.name)").font(.headline).foregroundStyle(Tea.ink)
                HStack { Button("關閉") { dismiss() }.foregroundStyle(Tea.sub); Spacer() }
            }.padding(.top, 18)
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(Tea.sub)
                TextField("", text: $q, prompt: Text("地址、店名、地標").foregroundColor(Tea.sub.opacity(0.7))).focused($focus).foregroundStyle(Tea.ink).autocorrectionDisabled().submitLabel(.search)
                if !q.isEmpty { Button { q = ""; focus = true } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Tea.line) } }
            }
            .padding(.horizontal, 14).padding(.vertical, 13)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Tea.line, lineWidth: 1))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    if text.isEmpty { start } else { results }
                }.padding(.top, 4).padding(.bottom, 30)
            }.scrollDismissesKeyboard(.immediately).scrollIndicators(.hidden)
        }
        .padding(.horizontal, 20)
        .background(Tea.paper)
        .presentationCornerRadius(24)
        .task(id: q) { await look() }
        .onChange(of: q) { _, _ in hints.ask(text, p.here ?? CLLocationCoordinate2D(latitude: 23.9, longitude: 120.7)) }
        .onAppear {
            focus = true
            #if targetEnvironment(simulator)
            if let t = SelfTest.query { focus = false; q = t }
            #endif
        }
    }

    @ViewBuilder private var start: some View {
        VStack(spacing: 10) {
            if kind == .from { line("location", "目前位置") { p.from = nil; p.go(); dismiss() } }
            line("hand.tap", "在地圖上選") { dismiss(); onMap() }
        }
        VStack(alignment: .leading, spacing: 10) {
            title("附近的")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(quick, id: \.0) { k in
                    Button { focus = false; q = k.0 } label: {
                        VStack(spacing: 6) {
                            Image(systemName: k.1).font(.system(size: 19)).frame(height: 24)
                            Text(k.0).font(.footnote.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .foregroundStyle(Tea.ink).frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(Tea.paper, in: RoundedRectangle(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Tea.line, lineWidth: 1))
                    }
                }
            }
        }
        if !p.saved.isEmpty { VStack(alignment: .leading, spacing: 4) { title("常用地點"); ForEach(p.saved) { x in row(x, "star") { p.saved.removeAll { $0.id == x.id } } } } }
        if !p.recent.isEmpty { VStack(alignment: .leading, spacing: 4) { title("最近選過"); ForEach(p.recent) { x in row(x, "clock") { p.recent.removeAll { $0.id == x.id } } } } }
    }

    @ViewBuilder private var results: some View {
        if !hints.list.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                title("建議（要網路）")
                ForEach(Array(hints.list.enumerated()), id: \.offset) { _, h in
                    Button { take(h) } label: { PlaceRow(x: Place(name: h.title, detail: h.subtitle, lat: 0, lon: 0), icon: "text.magnifyingglass") }.disabled(taking)
                }
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            title("手機裡的資料（沒網路也能用）")
            if off.isEmpty { Text(looking ? "搜尋中…" : "沒有找到。可以換個說法，或在地圖上選。").font(.subheadline).foregroundStyle(Tea.sub).padding(.vertical, 6) }
            ForEach(off) { row($0, "mappin") }
        }
        VStack(alignment: .leading, spacing: 4) {
            title("Apple 搜尋（要網路）")
            if !note.isEmpty { Text(note).font(.subheadline).foregroundStyle(Tea.sub).padding(.vertical, 6) }
            ForEach(on) { row($0, "mappin") }
        }
        line("hand.tap", "在地圖上選") { dismiss(); onMap() }
    }

    private func title(_ s: String) -> some View { Text(s).font(.footnote.weight(.semibold)).foregroundStyle(Tea.sub) }

    private func line(_ icon: String, _ s: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 12) {
                Image(systemName: icon).foregroundStyle(Tea.accent).frame(width: 24)
                Text(s).font(.subheadline.weight(.medium)).foregroundStyle(Tea.ink)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Tea.line)
            }
            .padding(14).background(Tea.paper, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Tea.line, lineWidth: 1))
        }
    }

    @ViewBuilder private func row(_ x: Place, _ icon: String, _ delete: (() -> Void)? = nil) -> some View {
        let km = p.here.map { kmText(kmBetween($0.latitude, $0.longitude, x.lat, x.lon)) } ?? ""
        let b = Button { pick(x) } label: { PlaceRow(x: x, icon: icon, right: km) }
        if let delete { b.contextMenu { Button("從清單刪除", role: .destructive, action: delete) } } else { b }
    }

    private func take(_ h: MKLocalSearchCompletion) {
        taking = true
        Task {
            let x = await Hints.place(h)
            taking = false
            if let x { pick(x) } else { note = "「\(h.title)」查不到台灣的位置，請看其他結果。" }
        }
    }

    private func pick(_ x: Place) {
        p.pick(x, kind)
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

struct PlaceRow: View {
    let x: Place
    let icon: String
    var right = ""
    var body: some View {
        HStack(spacing: 12) {
            TeaIcon(name: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(x.name).font(.subheadline.weight(.semibold)).foregroundStyle(Tea.ink).multilineTextAlignment(.leading)
                if !x.detail.isEmpty { Text(x.detail).font(.caption).foregroundStyle(Tea.sub).lineLimit(2).multilineTextAlignment(.leading) }
            }
            Spacer(minLength: 6)
            if !right.isEmpty { Text(right).font(.footnote).foregroundStyle(Tea.sub) }
        }
        .padding(.vertical, 6).contentShape(Rectangle())
    }
}

// MARK: - 下載圖檔
struct DownloadView: View {
    @ObservedObject var d: MapData
    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            MiniMap().frame(width: 230, height: 170)
            Text(d.hasOld ? "更新台灣圖檔" : "先下載台灣圖檔").font(.title2.bold()).foregroundStyle(Tea.ink).padding(.top, 6)
            Text(d.hasOld ? "只下載手機裡沒有的部分。" : "下載約 175 MB，放在手機裡約 360 MB。\n下載一次以後，沒網路也能選目的地、導航。").font(.subheadline).multilineTextAlignment(.center).foregroundStyle(Tea.sub)
            switch d.state {
            case .working(let s, let v):
                GeometryReader { g in
                    Capsule().fill(Tea.soft).overlay(alignment: .leading) { Capsule().fill(Tea.accent).frame(width: max(8, g.size.width * v)) }
                }.frame(height: 8)
                Text("\(s) \(Int(v * 100))%").font(.subheadline.weight(.medium)).monospacedDigit().foregroundStyle(Tea.ink)
                Text("完成前請不要關掉或切到別的 App").font(.footnote).foregroundStyle(Tea.sub)
            case .failed(let s):
                TeaNote(text: s, color: Tea.brick)
                Button("再試一次") { Task { await d.download() } }.buttonStyle(TeaFill(wide: true))
                if d.hasOld { Button("先用舊圖檔") { d.load() }.buttonStyle(TeaLine()) }
            default:
                Button("下載") { Task { await d.download() } }.buttonStyle(TeaFill(wide: true))
            }
            Spacer()
            Text("NoodoeTest \(appVersion)").font(.caption).foregroundStyle(Tea.sub).padding(.bottom, 12)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Tea.page)
    }
}

struct AboutView: View {
    @ObservedObject var d: MapData
    @Environment(\.dismiss) private var dismiss
    @AppStorage("early") private var early = 500.0
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ZStack {
                Text("設定").font(.headline).foregroundStyle(Tea.ink).frame(maxWidth: .infinity)
                HStack { Spacer(); Button("完成") { dismiss() }.fontWeight(.semibold).foregroundStyle(Tea.accent) }
            }
            card {
                HStack {
                    Text("路線圖提早多遠顯示").foregroundStyle(Tea.sub)
                    Spacer()
                    ForEach([300.0, 500, 800], id: \.self) { x in
                        Button("\(Int(x))") { early = x }.font(.subheadline.weight(.semibold)).foregroundStyle(early == x ? Color.white : Tea.ink)
                            .padding(.horizontal, 11).padding(.vertical, 6).background(early == x ? Tea.accent : Tea.soft, in: Capsule())
                    }
                    Text("公尺").foregroundStyle(Tea.sub)
                }.font(.subheadline)
            }
            card {
                item("版本", "NoodoeTest \(appVersion)")
                if case .ready(let s) = d.state { item("圖檔日期", s) }
                if let n = Signed.days { item("簽名到期", "\(Signed.date)（剩 \(max(0, Int(n))) 天）") }
                Button("更新圖檔（最多約 175 MB）") { dismiss(); Task { await d.download() } }.buttonStyle(TeaFill(wide: true)).padding(.top, 4)
            }
            card {
                item("底圖", "Apple 地圖")
                item("路線計算", "Valhalla")
                Link(destination: URL(string: "https://www.openstreetmap.org/copyright")!) {
                    HStack { Text("路線和地點").foregroundStyle(Tea.sub); Spacer(); Text("© OpenStreetMap contributors").foregroundStyle(Tea.accent) }.font(.subheadline)
                }
            }
            Spacer()
        }
        .padding(20).background(Tea.page).presentationCornerRadius(24)
    }
    private func item(_ a: String, _ b: String) -> some View {
        HStack { Text(a).foregroundStyle(Tea.sub); Spacer(); Text(b).foregroundStyle(Tea.ink) }.font(.subheadline)
    }
    private func card<V: View>(@ViewBuilder _ v: () -> V) -> some View {
        VStack(spacing: 14) { v() }.padding(16).background(Tea.paper, in: RoundedRectangle(cornerRadius: 20)).overlay(RoundedRectangle(cornerRadius: 20).stroke(Tea.line, lineWidth: 1))
    }
}

// MARK: - 行程
/// 選一條存好的行程：接著走、從頭，或點其中一站
struct TripView: View {
    let t: Trip
    @ObservedObject var p: Planner
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var naming = false
    @State private var removing = false
    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Text(t.name).font(.headline).foregroundStyle(Tea.ink).lineLimit(1).padding(.horizontal, 60)
                HStack {
                    Button("關閉") { dismiss() }.foregroundStyle(Tea.sub)
                    Spacer()
                    Menu {
                        Button("改名") { name = t.name; naming = true }
                        Button("刪除行程", role: .destructive) { removing = true }
                    } label: { Image(systemName: "ellipsis.circle").font(.system(size: 20)).foregroundStyle(Tea.accent).frame(width: 44, height: 32) }
                }
            }.padding(.top, 18)
            if t.at > 0, t.stops.indices.contains(t.at) {
                Button { go(t.at) } label: { Label("接著走：\(t.stops[t.at].stop ? "第 \(Planner.number(t.stops, t.at)) 站 " : "")\(t.stops[t.at].name)", systemImage: "location.north.fill").lineLimit(1) }.buttonStyle(TeaFill(wide: true))
                Button("從頭開始") { go(0) }.buttonStyle(TeaLine())
            } else {
                Button { go(0) } label: { Label("從頭開始", systemImage: "location.north.fill") }.buttonStyle(TeaFill(wide: true))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    Text("或點一站，從那裡開始走").font(.footnote.weight(.semibold)).foregroundStyle(Tea.sub)
                    ForEach(Array(t.stops.enumerated()), id: \.offset) { i, x in
                        Button { go(i) } label: { StopRow(n: Planner.number(t.stops, i), x: x, last: i == t.stops.count - 1) }
                    }
                }.padding(.bottom, 24)
            }.scrollIndicators(.hidden)
        }
        .padding(.horizontal, 20).background(Tea.paper).presentationCornerRadius(24)
        .alert("行程改名", isPresented: $naming) {
            TextField("名稱", text: $name)
            Button("儲存") { if let i = p.trips.firstIndex(where: { $0.id == t.id }), !name.isEmpty { p.trips[i].name = name }; dismiss() }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("要刪除「\(t.name)」嗎？", isPresented: $removing, titleVisibility: .visible) {
            Button("刪除", role: .destructive) { p.trips.removeAll { $0.id == t.id }; dismiss() }
            Button("取消", role: .cancel) {}
        }
    }
    private func go(_ i: Int) { p.load(t, from: i); dismiss() }
}

/// 一站：編號、名字；只經過的用小圓點
struct StopRow: View {
    let n: Int, x: Place
    var last = false
    var body: some View {
        HStack(spacing: 10) {
            Group {
                if !x.stop { Circle().fill(Tea.accent).frame(width: 8, height: 8) } else if last { Image(systemName: "flag.checkered").font(.system(size: 11, weight: .bold)) } else { Text("\(n)").font(.footnote.weight(.bold)) }
            }.foregroundStyle(x.stop ? .white : Tea.accent).frame(width: 26, height: 26).background(x.stop ? (last ? Tea.ink : Tea.accent) : Tea.soft, in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(x.name).font(.subheadline.weight(.semibold)).foregroundStyle(Tea.ink).lineLimit(1)
                if !x.stop || !x.detail.isEmpty { Text(x.stop ? x.detail : "只經過").font(.caption).foregroundStyle(Tea.sub).lineLimit(1) }
            }
            Spacer(minLength: 6)
        }.padding(.vertical, 5).contentShape(Rectangle())
    }
}

/// 排順序：拖曳、刪除，或改成只經過
struct StopsView: View {
    private struct Item: Identifiable { let id = UUID(); var x: Place }
    @ObservedObject var p: Planner
    @Environment(\.dismiss) private var dismiss
    @State private var v: [Item] = []
    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Text("排順序").font(.headline).foregroundStyle(Tea.ink)
                HStack {
                    Button("取消") { dismiss() }.foregroundStyle(Tea.sub)
                    Spacer()
                    Button("完成") { p.arrange(v.map(\.x)); dismiss() }.font(.body.weight(.semibold)).foregroundStyle(Tea.accent).disabled(v.isEmpty)
                }
            }.padding(.top, 18).padding(.horizontal, 20)
            Text("按住右邊拖曳，最後一個是目的地。「只經過」不會叫你停，用來指定走哪條路。").font(.footnote).foregroundStyle(Tea.sub).padding(.horizontal, 20)
            List {
                ForEach($v) { $i in
                    HStack {
                        StopRow(n: Planner.number(v.map(\.x), v.firstIndex { $0.id == i.id } ?? 0), x: i.x, last: i.id == v.last?.id)
                        if i.id != v.last?.id { Button(i.x.stop ? "停靠" : "只經過") { i.x.pass = i.x.stop ? true : nil }.font(.footnote.weight(.semibold)).foregroundStyle(Tea.accent).buttonStyle(.borderless) }
                    }.listRowBackground(Tea.paper)
                }
                .onMove { v.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { v.remove(atOffsets: $0) }
            }.listStyle(.plain).scrollContentBackground(.hidden).environment(\.editMode, .constant(.active))
        }
        .background(Tea.paper).presentationCornerRadius(24)
        .onAppear { if v.isEmpty { v = p.stops.map { Item(x: $0) } } }
    }
}

// MARK: - 主畫面
struct RouteHome: View {
    let nav: Navigator
    @State private var auto = false            // 從目前位置算好就開始導航
    @State private var hidden = false
    @StateObject private var d = MapData()
    @StateObject private var p = Planner()
    @State private var cam: MapCameraPosition = RouteHome.follow
    @State private var sel: Turn?
    @State private var sheet: SearchView.Kind?
    @State private var picking: SearchView.Kind?
    @State private var about = false
    @State private var copied = false
    @State private var tall = false            // 面板拉高
    @State private var opened: Trip?           // 正在看的行程
    @State private var sorting = false
    @State private var naming = false
    @State private var name = ""
    @State private var pickAt: (() -> CLLocationCoordinate2D?)?
    private static let follow: MapCameraPosition = .userLocation(fallback: .region(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 23.75, longitude: 120.95), span: MKCoordinateSpan(latitudeDelta: 3.8, longitudeDelta: 2.6))))
    private let head: CGFloat = 108            // 上方卡片的高度
    #if targetEnvironment(simulator)
    private var quiet: Bool { SelfTest.noMap }      // 長時間測試：Intel 模擬器畫首頁地圖會卡一分鐘，先不畫
    #else
    private let quiet = false
    #endif

    var body: some View {
        Group {
            if hidden { Tea.page } else if d.ready { main } else { DownloadView(d: d) }
        }
        .onReceive(nav.$on) { on in   // 導航時收掉後面的地圖，省電省記憶體
            if !on, hidden, !nav.sim, !nav.done { p.again(nav.todo) }
            if hidden != on { hidden = on }
            if on { p.rest() }
        }
        .sheet(item: $sheet) { k in SearchView(kind: k, p: p) { picking = k; tall = false } }
        .sheet(item: $opened) { t in TripView(t: t, p: p) }
        .sheet(isPresented: $sorting) { StopsView(p: p) }
        .alert("存成行程", isPresented: $naming) {
            TextField("名稱，例如：環島第 1 天", text: $name)
            Button("儲存") { p.save(name) }
            Button("取消", role: .cancel) {}
        }
        .onReceive(nav.$todo) { l in if nav.on, !nav.sim, let z = p.to { p.mark(l + [z]) } }
        .sheet(isPresented: $about) { AboutView(d: d).presentationDetents([.medium, .large]) }
        .onChange(of: p.result?.id) { _, _ in
            fit()
            if auto, let r = p.result, let to = p.to { auto = false; nav.start(r, to, sim: false, skipped: p.skipped) }
        }
        .onReceive(nav.$done) { if $0, !nav.sim { p.finish(); p.clear() } }   // 真的走完了，下一趟重新選
        .onChange(of: p.error) { _, e in if e != nil { auto = false } }
        .onChange(of: p.here == nil) { _, none in   // 第一次抓到位置就把地圖移過去
            if !none, let h = p.here, p.result == nil, picking == nil { cam = .region(MKCoordinateRegion(center: h, latitudinalMeters: 1500, longitudinalMeters: 1500)) }
        }
        #if targetEnvironment(simulator)
        .task { await simulate() }
        #endif
    }

    private var main: some View {
        GeometryReader { g in
            let top = g.safeAreaInsets.top, all = g.size.height + top, h = all * (tall ? 0.34 : 0.52)
            let cross = CGPoint(x: g.size.width / 2, y: top + head + (h - top - head - 24) / 2)
            MapReader { proxy in
                VStack(spacing: -24) {
                    map(cross, top).frame(height: h).overlay(alignment: .top) { header.padding(.top, top + 6) }
                    VStack(spacing: 0) {
                        Capsule().fill(Tea.line).frame(width: 40, height: 5).padding(.vertical, 10).frame(maxWidth: .infinity).contentShape(Rectangle())
                            .onTapGesture { withAnimation { tall.toggle() } }
                            .gesture(DragGesture(minimumDistance: 8).onEnded { v in withAnimation { tall = v.translation.height < 0 } })
                        bottom.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .background { UnevenRoundedRectangle(topLeadingRadius: 24, topTrailingRadius: 24).fill(Tea.paper).shadow(color: .black.opacity(0.08), radius: 9, y: -4) }
                }
                .onAppear { pickAt = { proxy.convert(cross, from: .global) } }
                .onChange(of: h) { _, _ in pickAt = { proxy.convert(cross, from: .global) } }
            }
            .frame(height: all)
            .ignoresSafeArea(edges: .top)
        }
        .background(Tea.map)
        .onAppear { p.start() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(spacing: 0) {
                field("circle.circle", p.from?.name ?? "目前位置", false) { sheet = .from }
                Rectangle().fill(Tea.line).frame(height: 1).padding(.leading, 46).padding(.trailing, 16)
                HStack(spacing: 0) {
                    field("mappin.and.ellipse", p.to?.name ?? "選目的地", p.to == nil) { sheet = .to }
                    if p.to != nil { Button { p.clear() } label: { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Tea.sub).frame(width: 44, height: 47) }.accessibilityLabel("清掉重選") }
                }
            }
            .background { RoundedRectangle(cornerRadius: 24).fill(Tea.paper).shadow(color: .black.opacity(0.10), radius: 5, y: 2) }
            VStack(spacing: 8) {
                Button { p.swap() } label: { Image(systemName: "arrow.up.arrow.down") }.buttonStyle(TeaRound()).disabled(p.to == nil)
                Button { about = true } label: { Image(systemName: "gearshape") }.buttonStyle(TeaRound())
            }
        }.padding(.horizontal, 14)
    }

    private func field(_ icon: String, _ text: String, _ hint: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(Tea.accent).frame(width: 20)
                Text(text).font(.subheadline.weight(.semibold)).lineLimit(1).foregroundStyle(hint ? Tea.sub : Tea.ink)
                Spacer(minLength: 0)
            }.padding(.horizontal, 14).frame(height: 47).contentShape(Rectangle())
        }
    }

    @ViewBuilder private func map(_ cross: CGPoint, _ top: CGFloat) -> some View {
        if quiet { Tea.map } else { appleMap(cross, top) }
    }
    private func appleMap(_ cross: CGPoint, _ top: CGFloat) -> some View {
        Map(position: $cam) {
            UserAnnotation()
            if let r = p.result {
                MapPolyline(coordinates: r.line).stroke(.white, style: StrokeStyle(lineWidth: 10, lineCap: .round, lineJoin: .round))
                MapPolyline(coordinates: r.line).stroke(Tea.accent, style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
                ForEach(r.turns.filter(\.isTurn)) { t in
                    Annotation("", coordinate: t.at) { Circle().fill(.white).frame(width: 9, height: 9).overlay(Circle().stroke(Tea.accent, lineWidth: 2.5)) }
                }
                ForEach(Array(r.vias.filter { $0.place.stop }.enumerated()), id: \.offset) { i, x in
                    Annotation("", coordinate: r.line[x.b]) {
                        Text("\(p.skipped + i + 1)").font(.footnote.weight(.bold)).foregroundStyle(.white).frame(width: 26, height: 26).background(Tea.accent, in: Circle()).overlay(Circle().stroke(.white, lineWidth: 2))
                    }
                }
                if let a = r.line.first { Annotation("", coordinate: a) { Circle().fill(.white).frame(width: 16, height: 16).overlay(Circle().stroke(Tea.accent, lineWidth: 4)) } }
                if let b = r.line.last {
                    Annotation("", coordinate: b) { Image(systemName: "flag.checkered").font(.system(size: 13, weight: .bold)).foregroundStyle(.white).frame(width: 30, height: 30).background(Tea.ink, in: Circle()) }
                }
            }
            if let t = sel {
                Annotation("", coordinate: t.at) {
                    Image(systemName: t.symbol).font(.system(size: 17, weight: .bold)).foregroundStyle(Tea.accent).frame(width: 38, height: 38).background(.white, in: Circle()).overlay(Circle().stroke(Tea.accent, lineWidth: 3))
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .including([.gasStation, .parking, .publicTransport, .hospital, .police])))
        .mapControls { EmptyView() }
        .safeAreaPadding(.top, top + head)
        .safeAreaPadding(.bottom, 26)
        .saturation(0.6)
        .colorMultiply(Tea.tint)
        .overlay {
            if picking != nil { Image(systemName: "plus").font(.system(size: 34, weight: .bold)).foregroundStyle(Tea.brick).position(cross).allowsHitTesting(false) }
        }
        .overlay(alignment: .bottomTrailing) {
            Button { sel = nil; withAnimation { cam = Self.follow } } label: { Image(systemName: "location") }.buttonStyle(TeaRound()).padding(.trailing, 14).padding(.bottom, 38)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 4) {
                if !p.online { tag("沒網路：底圖可能空白，路線照常") }
                tag("© OpenStreetMap contributors")
            }.padding(.bottom, 30)
        }
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.system(size: 10)).foregroundStyle(Tea.sub).padding(.horizontal, 7).padding(.vertical, 3).background(Tea.paper.opacity(0.85), in: Capsule()).allowsHitTesting(false)
    }

    @ViewBuilder private var bottom: some View {
        if let k = picking {
            pickBar(k)
        } else if p.waiting {
            VStack(spacing: 12) {
                ProgressView().tint(Tea.accent)
                Text("等定位中…").font(.headline).foregroundStyle(Tea.ink)
                Text("室內收不到時，可以點上面的起點自己選。").font(.footnote).foregroundStyle(Tea.sub)
            }.padding(.top, 40)
        } else if p.busy {
            VStack(spacing: 12) { ProgressView().tint(Tea.accent); Text("算路線中…").font(.headline).foregroundStyle(Tea.ink) }.padding(.top, 40)
        } else if let e = p.error {
            ScrollView {
                VStack(spacing: 16) {
                    TeaNote(text: e, color: Tea.brick)
                    Button("再試一次") { p.go() }.buttonStyle(TeaFill(wide: true))
                    if !p.via.isEmpty { stops }
                }.padding(20)
            }.scrollIndicators(.hidden)
        } else if let r = p.result {
            panel(r)
        } else {
            home
        }
    }

    private var home: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text("要去哪裡？").font(.title2.bold()).foregroundStyle(Tea.ink)
                Button { sheet = .to } label: { Label("選目的地", systemImage: "magnifyingglass") }.buttonStyle(TeaFill(wide: true))
                if let s = Signed.warning { TeaNote(text: s, icon: "clock.badge.exclamationmark") }
                if !p.trips.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("我的行程").font(.footnote.weight(.semibold)).foregroundStyle(Tea.sub)
                        ForEach(p.trips) { t in
                            Button { opened = t } label: {
                                PlaceRow(x: Place(name: t.name, detail: "\(t.count) 站，到\(t.stops.last?.name ?? "")" + (t.at > 0 && t.stops.indices.contains(t.at) ? "・下次從「\(t.stops[t.at].name)」接著走" : ""), lat: 0, lon: 0), icon: "point.topleft.down.to.point.bottomright.curvepath")
                            }
                        }
                    }
                }
                if !p.saved.isEmpty { list("常用地點", p.saved, "star") }
                if !p.recent.isEmpty { list("最近選過", Array(p.recent.prefix(8)), "clock") }
            }.padding(.horizontal, 20).padding(.top, 4).padding(.bottom, 20)
        }.scrollIndicators(.hidden)
    }

    private func list(_ s: String, _ v: [Place], _ icon: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(s).font(.footnote.weight(.semibold)).foregroundStyle(Tea.sub)
            ForEach(v) { x in Button { p.setTo(x) } label: { PlaceRow(x: x, icon: icon) } }
        }
    }

    private func pickBar(_ k: SearchView.Kind) -> some View {
        VStack(spacing: 18) {
            Text("移動地圖，讓十字對準\(k.name)").font(.headline).foregroundStyle(Tea.ink)
            HStack(spacing: 14) {
                Button("取消") { picking = nil }.buttonStyle(TeaLine())
                Button("選這裡") {
                    guard let c = pickAt?() else { return }
                    let n = OfflineSearch.shared?.nearest(c.latitude, c.longitude)
                    let x = Place(name: n.map { $0 + "附近" } ?? "地圖上的點", detail: "在地圖上選的", lat: c.latitude, lon: c.longitude)
                    picking = nil
                    p.pick(x, k)
                }.buttonStyle(TeaFill())
            }
        }.padding(.top, 26)
    }

    private func panel(_ r: RouteResult) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("路線").font(.footnote).foregroundStyle(Tea.sub)
                        Text(kmText(r.km)).font(.system(size: 30, weight: .bold)).foregroundStyle(Tea.ink)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 3) {
                        Text("約 \(minText(r.minutes))・\(r.turnCount) 個轉彎").foregroundStyle(Tea.ink)
                        Text("時間不含紅燈和塞車").foregroundStyle(Tea.sub)
                    }.font(.footnote).padding(.bottom, 5)
                }
                HStack(spacing: 10) {
                    Button { begin(r, sim: false) } label: { Label("開始導航", systemImage: "location.north.fill") }.buttonStyle(TeaFill(wide: true))
                    Button("模擬行駛") { begin(r, sim: true) }.buttonStyle(TeaLine())
                }.padding(.vertical, 2)
                stops
                if d.noDraw {
                    TeaNote(text: "轉彎圖換了新畫法，要再下載約 33 MB 的道路資料。不下載也能導航，只是用舊的圖。", icon: "arrow.down.circle")
                    Button("下載道路資料") { Task { await d.download() } }.buttonStyle(TeaLine())
                }
                if r.main { TeaNote(text: "有一段圖上的機車道沒接好，路線先畫在主線。騎到那裡請照標誌走機車道或慢車道。") }
                if r.ferry { TeaNote(text: "這條路線要搭渡輪。", icon: "ferry") }
                ForEach(r.vias.filter { $0.gap > 0.15 }, id: \.place.id) { x in TeaNote(text: "中繼點「\(x.place.name)」旁邊沒有路，路線只到最近的路，還差約 \(kmText(x.gap))。") }
                if r.gapB > 0.15 { TeaNote(text: "目的地旁邊沒有路，路線只到最近的路，離目的地約 \(kmText(r.gapB))。") }
                if r.gapA > 0.15 { TeaNote(text: "起點離最近的路約 \(kmText(r.gapA))。") }
                HStack(spacing: 8) {
                    if let t = p.to { Button { p.toggle(t) } label: { Label("常用", systemImage: p.saved.contains { $0.id == t.id } ? "star.fill" : "star") } }
                    Button("Google 地圖比對") { google(r) }
                    Button(copied ? "已複製" : "回報路線") { report(r) }
                }.buttonStyle(TeaLine())
                Rectangle().fill(Tea.line).frame(height: 1).padding(.top, 2)
                ForEach(r.turns) { t in Button { show(t) } label: { turnRow(t) } }
            }.padding(.horizontal, 20).padding(.bottom, 24)
        }.scrollIndicators(.hidden)
    }

    /// 中繼點：加、往前移、刪掉
    private var stops: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(p.via.prefix(p.via.count > 5 ? 4 : 5).enumerated()), id: \.offset) { i, x in
                HStack(spacing: 10) {
                    StopRow(n: p.skipped + Planner.number(p.via, i), x: x)
                    Button { p.dropVia(i) } label: { Image(systemName: "xmark").frame(width: 34, height: 34) }.accessibilityLabel("刪除中繼點")
                }.foregroundStyle(Tea.sub)
            }
            if p.via.count > 5 { Button { sorting = true } label: { Text("還有 \(p.via.count - 4) 個，全部列出來").font(.footnote.weight(.semibold)).foregroundStyle(Tea.accent) } }
            HStack(spacing: 8) {
                Button { sheet = .via } label: { Label(p.via.isEmpty ? "加中繼點" : "再加", systemImage: "plus") }
                if !p.via.isEmpty { Button("排順序") { sorting = true } }
                if let t = p.trip {
                    if t.stops != p.stops, t.stops.suffix(p.stops.count) != p.stops[...] { Button("存回行程") { p.update() } }
                } else { Button("存成行程") { name = ""; naming = true } }
            }.buttonStyle(TeaLine())
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Tea.paper, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Tea.line, lineWidth: 1))
    }

    /// 真的導航一定從目前位置出發；模擬就照畫面上這條路線
    private func begin(_ r: RouteResult, sim: Bool) {
        guard let to = p.to else { return }
        if sim { nav.start(r, to, sim: true, skipped: p.skipped); return }
        if p.from == nil, let h = p.here, let a = r.line.first, Router.km(h, a) < 0.08 { nav.start(r, to, sim: false, skipped: p.skipped); return }
        auto = true
        p.from = nil
        p.go()
    }

    private func turnRow(_ t: Turn) -> some View {
        HStack(spacing: 12) {
            TeaIcon(name: t.symbol, on: sel?.id == t.id)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.text).font(.subheadline.weight(.semibold)).foregroundStyle(Tea.ink)
                if !t.road.isEmpty { Text(t.road).font(.footnote).foregroundStyle(Tea.sub).multilineTextAlignment(.leading) }
                if t.hook { Text("禁止直接左轉，看標誌兩段式左轉").font(.caption.weight(.medium)).foregroundStyle(Tea.accent) }
                if t.main { Text("這段請走機車道或慢車道").font(.caption.weight(.medium)).foregroundStyle(Tea.accent) }
            }
            Spacer(minLength: 6)
            if t.km > 0 { Text(kmText(t.km)).font(.subheadline).foregroundStyle(Tea.ink) }
        }.contentShape(Rectangle())
    }

    private func fit() {
        sel = nil
        guard let r = p.result, !r.line.isEmpty else { return }
        let b = MKPolyline(coordinates: r.line, count: r.line.count).boundingMapRect
        withAnimation { cam = .rect(b.insetBy(dx: -b.width * 0.12 - 700, dy: -b.height * 0.12 - 700)) }
    }

    private func show(_ t: Turn) {
        sel = t
        withAnimation { cam = .region(MKCoordinateRegion(center: t.at, latitudinalMeters: 350, longitudinalMeters: 350)) }
    }

    private func google(_ r: RouteResult) {
        let s = p.via.filter(\.stop), all = s.isEmpty ? p.via : s, few = all.count > 9 ? (0..<9).map { all[$0 * (all.count - 1) / 8] } : all      // Google 最多 9 個
        let mid = few.map { "\($0.lat),\($0.lon)" }.joined(separator: "%7C"), way = mid.isEmpty ? "" : "&waypoints=" + mid
        guard let a = p.from?.at ?? r.line.first, let b = p.to?.at,
              let u = URL(string: "https://www.google.com/maps/dir/?api=1&origin=\(a.latitude),\(a.longitude)&destination=\(b.latitude),\(b.longitude)\(way)&travelmode=two-wheeler") else { return }
        UIApplication.shared.open(u)
    }

    /// 複製路線內容，貼到對話就能查是哪一段有問題
    private func report(_ r: RouteResult) {
        var built = "?"
        if case .ready(let s) = d.state { built = s }
        let f: (CLLocationCoordinate2D?) -> String = { c in c.map { String(format: "%.5f,%.5f", $0.latitude, $0.longitude) } ?? "?" }
        var s = "NoodoeTest \(appVersion) 路線回報｜圖檔 \(built)\n起點 \(p.from?.name ?? "目前位置") \(f(r.line.first))\n終點 \(p.to?.name ?? "") \(f(r.line.last))\n"
        for (i, x) in r.vias.enumerated() { s += "中繼點 \(i + 1) \(x.place.name) \(f(x.place.at))\n" }
        s += "\(kmText(r.km))、\(minText(r.minutes))、主線 \(r.main ? "有" : "無")、計算 \(r.ms) 毫秒\n"
        for t in r.turns { s += "\(t.id + 1). \(t.text) \(t.road) \(kmText(t.km))\(t.main ? "（主線）" : "")\(t.hook ? "（兩段式）" : "")\n" }
        Task {
            let w = await Task.detached { Router.shared.ways(r) }.value
            UIPasteboard.general.string = s + "道路編號 " + w
            copied = true
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            copied = false
        }
    }

    #if targetEnvironment(simulator)
    /// 走過每個畫面，每張等 GitHub 拍完截圖再換下一張
    private func simulate() async {
        if SelfTest.env["NT_FAKE"] != nil {      // 按鈕測試：接上假儀表，其他照平常
            let m = FakeMeter.shared
            m.meter = nav.meter; m.key = true; m.plugged = true
            // 每 0.5 秒摸一下檔案：測試看得出畫面有沒有卡住，卡住時先不要點
            if let o = SelfTest.env["NT_OUT"] { Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in try? Data([1]).write(to: URL(fileURLWithPath: o + "/beat")) } }
        }
        guard SelfTest.env["NT_DIR"] != nil else { return }
        func nap(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
        SelfTest.say(String(format: "啟動到畫面出現 %.1f 秒，其中開圖檔 %d 毫秒", SelfTest.sinceStart(), d.loadMs))
        let t0 = Date()
        await nap(1)
        SelfTest.say(String(format: "主執行緒延遲 %.1f 秒", -t0.timeIntervalSinceNow - 1))
        let over = SelfTest.env["NT_OVER"] != nil      // 從舊版直接蓋上來：用留下的圖檔往下測
        if d.ready, !over {   // 上一次是在導航中被關掉的
            for _ in 0..<60 { await nap(0.5); if p.result != nil { break } }
            let left = p.result?.vias.map(\.place.name) ?? []
            let one = SelfTest.env["NT_ONLY"] ?? ""
            if !one.isEmpty, !one.contains("park") { SelfTest.say("（這次沒跑停車那段，不用查接回行程）"); SelfTest.say("完成"); exit(0) }
            SelfTest.say("\(p.to?.name == "松山機場" && left == ["台北101"] ? "◯" : "✗") 導航中 App 被關掉，再打開：目的地 \(p.to?.name ?? "無")，剩下的中繼點 \(left.joined(separator: "、"))")
            await nap(3); await SelfTest.shot("12again"); SelfTest.say("完成"); exit(0)
        }
        if SelfTest.env["NT_QUICK"] != nil {   // 只測「從 0.9 升級」和各畫面
            await d.download()
            d.pretend09()
            let made = { (try? FileManager.default.attributesOfItem(atPath: MapData.tar.path))?[.modificationDate] as? Date }
            let old = made()
            SelfTest.say("裝成 0.9：圖檔可用 \(d.ready)、少道路資料 \(d.noDraw)")
            p.setTo(Place(name: "台北101", detail: "", lat: 25.0338, lon: 121.5645))
            for _ in 0..<40 { await nap(0.5); if p.result != nil { break } }
            await nap(4); await SelfTest.shot("31old")
            let t = Date()
            await d.download()
            SelfTest.say(String(format: "%@ 升級下載 %.0f 秒，少道路資料 %d，路線圖檔沒重抓 %d", d.noDraw || !d.ready || made() != old ? "✗" : "◯", -t.timeIntervalSinceNow, d.noDraw ? 1 : 0, made() == old ? 1 : 0))
            await nap(4); await SelfTest.shot("32new")
            SelfTest.say("完成")
            exit(0)
        }
        let only = (SelfTest.env["NT_ONLY"] ?? "").split(separator: ",").map(String.init)
        func part(_ s: String) -> Bool { only.isEmpty || only.contains(s) }
        let long = only.first { $0.hasPrefix("marathon") }
        if only.isEmpty || over { await SelfTest.shot("01first"); await SelfTest.run(d) } else { await d.download() }
        func go(_ n: String, _ la: Double, _ lo: Double, _ s: String?) async {
            p.setTo(Place(name: n, detail: "", lat: la, lon: lo))
            for _ in 0..<60 { await nap(0.5); if p.result != nil || p.error != nil { break } }
            await nap(5)
            if let s { await SelfTest.shot(s) }
        }
        if part("home") {
            await go("台北101", 25.0338, 121.5645, "02route")
            p.from = Place(name: "公館", detail: "", lat: 25.0149, lon: 121.5343)
            await go("松山機場", 25.0631, 121.5519, nil)
            if let r = p.result, let t = r.turns.first(where: \.hook) ?? r.turns.first(where: \.isTurn) { tall = true; show(t); await nap(5); await SelfTest.shot("03turn"); tall = false }
            about = true; await nap(2); await SelfTest.shot("11about"); about = false; await nap(1)
            p.via = [Place(name: "大安森林公園", detail: "台北市大安區", lat: 25.0297, lon: 121.5363), Place(name: "台北101", detail: "台北市信義區", lat: 25.0338, lon: 121.5645)]
            await go("松山機場", 25.0631, 121.5519, "04via")
            tall = true; await nap(2); await SelfTest.shot("05via"); tall = false
            SelfTest.say("\(p.result?.vias.count == 2 ? "◯" : "✗") 畫面上加兩個中繼點：\(p.result.map { kmText($0.km) } ?? "沒有路線")")
            p.save("台北半日"); p.trips[0].at = 1
            p.via += [Place(name: "士林夜市", detail: "台北市士林區", lat: 25.0880, lon: 121.5241), Place(name: "大直橋", detail: "台北市中山區", lat: 25.0800, lon: 121.5480, pass: true), Place(name: "內湖", detail: "台北市內湖區", lat: 25.0790, lon: 121.5750), Place(name: "南港", detail: "台北市南港區", lat: 25.0530, lon: 121.6070)]
            await go("松山機場", 25.0631, 121.5519, nil); tall = true; await nap(3); await SelfTest.shot("06many")
            sorting = true; await nap(2); await SelfTest.shot("07sort"); sorting = false; await nap(1.5); tall = false
            p.clear(); await nap(1); await SelfTest.shot("08home"); opened = p.trips.first; await nap(2); await SelfTest.shot("09trip"); opened = nil; await nap(1.5)
            SelfTest.query = "淡水老"; sheet = .to; await nap(9); await SelfTest.shot("10hint"); sheet = nil; SelfTest.query = nil; await nap(1.5)
            p.via = [Place(name: "大安森林公園", detail: "台北市大安區", lat: 25.0297, lon: 121.5363), Place(name: "台北101", detail: "台北市信義區", lat: 25.0338, lon: 121.5645)]
            await go("松山機場", 25.0631, 121.5519, nil)
            p.liftVia(1); for _ in 0..<40 { await nap(0.5); if p.result != nil { break } }
            SelfTest.say("\(p.result?.vias.first?.place.name == "台北101" ? "◯" : "✗") 第二個往前移：\(p.result?.vias.map(\.place.name).joined(separator: "、") ?? "")")
            p.via = []
        }
        if part("via") { SelfTest.viaRoutes() }
        if part("plan") { await SelfTest.plans(p); p.trips = []; p.clear() }
        if part("pic") { await SelfTest.pictures() }
        if part("follow") { SelfTest.follow() }
        if part("drive") { await SelfTest.drive(nav) }
        if part("long") { await SelfTest.long(nav) }
        if part("ride") { await SelfTest.viaRide(nav) }
        FakeMeter.shared.meter = nav.meter
        if part("miss") {
            // 真的導航：起點選在別處，按「開始導航」要改從目前位置出發
            p.from = Place(name: "別的地方", detail: "", lat: 25.0520, lon: 121.5200)
            p.via = [Place(name: "西門", detail: "", lat: 25.0421, lon: 121.5081)]
            await go("北門", 25.0471, 121.5113, nil)
            SelfTest.feeding = true
            if let r = p.result { begin(r, sim: false) }
            await SelfTest.miss(nav)
            SelfTest.say("\(p.to == nil && p.via.isEmpty ? "◯" : "✗") 走完以後回到「要去哪裡」")
        }
        if only.contains("grow") { await SelfTest.grow(nav) }
        if only.isEmpty || only.contains("cover") { await SelfTest.cover(nav) }
        if only.isEmpty || only.contains("rival") { await SelfTest.rival(nav) }
        if only.isEmpty || only.contains("link") { await SelfTest.link(nav) }
        if only.isEmpty || only.contains("clock") { await SelfTest.clock(nav) }
        if let x = only.first(where: { $0.hasPrefix("real=") }) {      // real=幾小時-種子
            let q = x.dropFirst(5).split(separator: "-"); FakeMeter.shared.meter = nav.meter
            await SelfTest.real(nav, Double(q.first ?? "") ?? 0.5, Int(q.last ?? "") ?? 0)
        }
        if let long { FakeMeter.shared.meter = nav.meter; await SelfTest.marathon(nav, Double(long.split(separator: "=").last ?? "") ?? 3) }
        if part("ignore") { SelfTest.feeding = true; await SelfTest.ignore(nav) }
        if part("park") {
            SelfTest.feeding = true
            // 停在第一個中繼點旁邊熄火、再騎到一半結束：只剩第二個；再開始導航，導航中 App 被關掉
            p.via = [Place(name: "西門", detail: "", lat: 25.0421, lon: 121.5081), Place(name: "台北101", detail: "", lat: 25.0338, lon: 121.5645)]
            await go("松山機場", 25.0631, 121.5519, nil)
            if let r = p.result { begin(r, sim: false) }
            await SelfTest.parked(nav)
            nav.stop()
            await nap(1)
            for _ in 0..<60 { await nap(0.5); if p.result != nil { break } }
            SelfTest.say("\(p.via.map(\.name) == ["台北101"] && p.result?.vias.count == 1 ? "◯" : "✗") 騎到一半結束：剩下的中繼點 \(p.via.map(\.name).joined(separator: "、"))")
            await nap(8)
            if let r = p.result { begin(r, sim: false) }
            for _ in 0..<60 { await nap(0.5); if nav.on { break } }
            await nap(3)
        }
        SelfTest.say("完成")
        exit(0)
    }
    #endif
}
