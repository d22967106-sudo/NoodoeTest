// NoodoeTest：離線算路線，把導航顯示在 Noodoe 儀表上
import SwiftUI
import UIKit

let appVersion = "1.0.12"

@main
struct NoodoeTestApp: App {
    private let nav: Navigator      // 不用 @StateObject：導航每 0.7 秒更新一次，最外層的分頁跟著重做，會越騎越吃記憶體
    @State private var tab = 0
    @State private var on = false
    init() {
        Tea.apply()
        #if targetEnvironment(simulator)
        if let o = SelfTest.env["NT_OUT"] { freopen(o + "/stdout.txt", "a", stdout) }      // 按鈕測試看不到 App 印的東西，存成檔案
        SelfTest.watchEnd()
        let port: MeterPort = FakeMeter.shared
        #else
        let port: MeterPort = RealPort()
        #endif
        nav = Navigator(port)
        let m = nav.meter
        Roads.shared.log = { m.log($0) }; Rain.shared.log = { m.log($0) }
    }
    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                RouteHome(nav: nav).tabItem { Label("路線", systemImage: "map").environment(\.symbolVariants, .none) }.tag(0)
                MeterTab(m: nav.meter).tabItem { Label("儀表", systemImage: "speedometer").environment(\.symbolVariants, .none) }.tag(1)
            }
            .tint(Tea.accent)
            .onReceive(nav.$on.combineLatest(nav.$editing)) { a, e in let x = a && !e; if on != x { on = x } }      // 改路線時先收起導航頁
            .fullScreenCover(isPresented: Binding(get: { on }, set: { _ in })) { NavView(nav: nav, meter: nav.meter) }
        }
    }
}

/// 儀表分頁：校時、重新連線、紀錄
struct MeterTab: View {
    @ObservedObject var m: Meter
    @State private var copied = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("儀表").font(.title2.bold()).foregroundStyle(Tea.ink)
            HStack(spacing: 12) {
                TeaIcon(name: m.linked ? "checkmark" : "bolt.horizontal", on: m.linked)
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.linked ? "已連線" : "還沒連線").font(.headline).foregroundStyle(Tea.ink)
                    Text(m.linked ? "每分鐘自動校時一次" : "鑰匙轉 ON、官方 Noodoe App 關掉，再按校時").font(.footnote).foregroundStyle(Tea.sub)
                }
                Spacer(minLength: 0)
                if m.busy { ProgressView().tint(Tea.accent) }
            }
            .padding(14).background(Tea.paper, in: RoundedRectangle(cornerRadius: 20)).overlay(RoundedRectangle(cornerRadius: 20).stroke(Tea.line, lineWidth: 1))
            HStack(spacing: 8) {
                Button("校時") { Task { await m.sync(); await m.refreshClock("校時") } }
                Button("重新連線") { Task { await m.reconnect() } }
            }.buttonStyle(TeaLine()).disabled(m.busy || m.paging)
            ClockCard(m: m, c: m.clock)
            HStack {
                Text("紀錄").font(.footnote.weight(.semibold)).foregroundStyle(Tea.sub)
                Spacer()
                Button(copied == "now" ? "已複製" : "複製這次") { copy("now", m.book.text) }
                Button(copied == "old" ? "已複製" : "複製上一次") { copy("old", m.book.last) }
            }.buttonStyle(TeaLine()).padding(.top, 4)
            LogList(book: m.book)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).background(Tea.page)
    }
    private func copy(_ k: String, _ s: String) {
        UIPasteboard.general.string = s.isEmpty ? "沒有紀錄" : s
        copied = k
        Task { try? await Task.sleep(nanoseconds: 2_000_000_000); copied = "" }
    }
}

struct LogList: View {
    @ObservedObject var book: LogBook
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 3) {
                ForEach(Array(book.lines.suffix(300).reversed().enumerated()), id: \.offset) { _, s in
                    Text(s).font(.system(size: 11, design: .monospaced)).foregroundStyle(Tea.ink)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
        .background(Tea.paper, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Tea.line, lineWidth: 1))
    }
}
