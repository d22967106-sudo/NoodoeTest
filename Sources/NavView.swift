// 導航中的手機畫面：儀表狀態、下一個彎、和儀表同一張路線圖
import SwiftUI

struct NavView: View {
    @ObservedObject var nav: Navigator
    @ObservedObject var meter: Meter
    @State private var ask = false
    @State private var skip = false

    var body: some View {
        VStack(spacing: 14) {
            status
            if nav.done { arrived } else {
                if let x = nav.news { closed(x) }
                turn
                disc
                trip
                Spacer(minLength: 0)
                controls
            }
        }
        .padding(.horizontal, 20).padding(.top, 10).padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Tea.page)
        #if targetEnvironment(simulator)
        .overlay { FakeMeterView() }
        #endif
        .confirmationDialog("要結束導航嗎？", isPresented: $ask, titleVisibility: .visible) {
            Button("結束導航", role: .destructive) { nav.stop() }
            Button("繼續", role: .cancel) {}
        }
        .confirmationDialog("不去「\(nav.todo.first(where: \.stop)?.name ?? "")」了嗎？", isPresented: $skip, titleVisibility: .visible) {
            Button("跳過這個中繼點") { nav.skip() }
            Button("照原來的走", role: .cancel) {}
        }
    }

    private var stuck: Bool { if case .failed = meter.phase { return true }; return meter.phase == .refused }

    private var status: some View {
        let big = meter.phase == .asking
        return HStack(spacing: 10) {
            Image(systemName: meter.phase == .running ? "checkmark.circle.fill" : big ? "hand.tap.fill" : "speedometer").font(.system(size: big ? 24 : 16, weight: .semibold))
            VStack(alignment: .leading, spacing: 3) {
                Text((nav.done || meter.phase == .keyOff) && meter.paging ? "正在把新里程換到時鐘頁，可以熄火，手機先別離開車子" : nav.done && meter.phase == .idle ? "儀表已結束導航" : meter.phase.text).font(big ? .headline : .footnote.weight(.semibold))
                if meter.robbed > 0, meter.phase != .idle { Text("官方 Noodoe App 也在搶連線，把它往上滑掉比較穩").font(.caption) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if stuck { Button("再問一次") { meter.askAgain() }.buttonStyle(TeaLine()) }
            if nav.sim, !big { Text("模擬").font(.caption.weight(.semibold)).padding(.horizontal, 9).padding(.vertical, 4).background(Tea.line, in: Capsule()) }
        }
        .foregroundStyle(big ? Color.white : meter.phase == .running ? Tea.accent : Tea.ink)
        .padding(.horizontal, 14).padding(.vertical, big ? 16 : 10)
        .background(big ? Tea.accent : Tea.soft, in: RoundedRectangle(cornerRadius: 16))
    }

    private var turn: some View {
        HStack(spacing: 16) {
            Image(systemName: nav.show.symbol).font(.system(size: 32, weight: .bold)).foregroundStyle(.white).frame(width: 68, height: 68).background(Tea.accent, in: RoundedRectangle(cornerRadius: 20))
            VStack(alignment: .leading, spacing: 1) {
                Text(nav.show.dist).font(.system(size: 36, weight: .bold)).monospacedDigit().foregroundStyle(Tea.ink)
                Text(nav.show.text + (nav.show.road.isEmpty ? "" : "・\(nav.show.road)")).font(.subheadline.weight(.medium)).foregroundStyle(Tea.sub).lineLimit(1)
                if nav.show.hook { Text("看標誌兩段式左轉").font(.caption.weight(.semibold)).foregroundStyle(Tea.accent) }
            }
            Spacer(minLength: 0)
        }
        .padding(14).background(Tea.paper, in: RoundedRectangle(cornerRadius: 24)).overlay(RoundedRectangle(cornerRadius: 24).stroke(Tea.line, lineWidth: 1))
    }

    private var disc: some View {
        GeometryReader { g in
            let w = min(g.size.width, g.size.height)
            ZStack {
                Circle().fill(Tea.map)
                if let p = nav.picture {
                    Image(uiImage: p).resizable().interpolation(.high).frame(width: w, height: w).clipShape(Circle())
                    if nav.here {
                        Image(systemName: "location.north.fill").font(.system(size: 22, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 40, height: 40).background(Tea.accent, in: Circle()).overlay(Circle().stroke(.white, lineWidth: 3))
                            .position(x: w / 2, y: w * 320 / 480)
                    }
                }
                Circle().stroke(Tea.line, lineWidth: 2)
            }
            .frame(width: w, height: w).frame(maxWidth: .infinity)
        }
        .frame(maxHeight: 390)
    }

    private var trip: some View {
        VStack(spacing: 8) {
            HStack {
                item("到達", nav.show.eta); Spacer(); item("還有", nav.show.left); Spacer(); item("距離", nav.show.km); Spacer(); item("時速", "\(nav.show.speed)")
            }
            if let k = nav.show.sky {
                Rectangle().fill(Tea.line).frame(height: 1)
                HStack(spacing: 8) {
                    Image(systemName: k == 0 ? "cloud.rain.fill" : "sun.max.fill").foregroundStyle(Tea.accent)
                    Text(k == 0 ? "\(nav.show.rain)鐘後有雨" : "\(nav.show.rain)鐘後離開雨區").foregroundStyle(Tea.ink)
                    Spacer(minLength: 0)
                    Text(nav.show.rainFar).foregroundStyle(Tea.sub)
                }.font(.footnote.weight(.semibold)).monospacedDigit()
            }
            if !nav.show.dig.isEmpty {
                Rectangle().fill(Tea.line).frame(height: 1)
                HStack(spacing: 8) {
                    Image(systemName: "cone.fill").foregroundStyle(Tea.accent)
                    Text(nav.show.digWhat).lineLimit(1).foregroundStyle(Tea.ink)
                    Spacer(minLength: 0)
                    Text(nav.show.dig).foregroundStyle(Tea.sub)
                }.font(.footnote.weight(.semibold)).monospacedDigit()
            }
            if !nav.show.note.isEmpty { Text(nav.show.note).font(.footnote.weight(.medium)).foregroundStyle(Tea.accent) }
            if !nav.show.via.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "mappin").foregroundStyle(Tea.accent)
                    Text(nav.show.via).lineLimit(1).foregroundStyle(Tea.ink)
                    Spacer(minLength: 0)
                    Button("跳過") { skip = true }.buttonStyle(TeaLine())
                }.font(.footnote.weight(.medium))
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 12).background(Tea.paper, in: RoundedRectangle(cornerRadius: 20)).overlay(RoundedRectangle(cornerRadius: 20).stroke(Tea.line, lineWidth: 1))
    }
    private func item(_ a: String, _ b: String) -> some View {
        VStack(spacing: 2) {
            Text(a).font(.caption).foregroundStyle(Tea.sub)
            Text(b).font(.headline).monospacedDigit().foregroundStyle(Tea.ink)
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if nav.sim {
                HStack(spacing: 8) {
                    Button { nav.paused.toggle() } label: { Label(nav.paused ? "繼續" : "暫停", systemImage: nav.paused ? "play.fill" : "pause.fill") }
                    ForEach([1.0, 2, 4], id: \.self) { x in
                        Button("\(Int(x)) 倍") { nav.rate = x }.fontWeight(nav.rate == x ? .bold : .regular).opacity(nav.rate == x ? 1 : 0.55)
                    }
                }.buttonStyle(TeaLine())
            }
            HStack(spacing: 10) {
                Button { nav.edit(true) } label: {
                    Text("改路線").font(.headline).foregroundStyle(Tea.accent).padding(.vertical, 14).frame(maxWidth: .infinity)
                        .background(Tea.paper, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Tea.accent, lineWidth: 1.5))
                }
                Button("結束導航") { ask = true }.buttonStyle(TeaFill(wide: true))
            }
        }
    }
    /// 休息後再查到的封閉
    private func closed(_ x: Hit) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "minus.circle.fill").font(.title3).foregroundStyle(.white, Tea.brick)
                VStack(alignment: .leading, spacing: 2) {
                    Text((x.sure ? "前面" : "前面可能經過") + x.shut.title).font(.subheadline.weight(.semibold)).foregroundStyle(Tea.ink)
                    Text(x.shut.end + "。" + x.shut.text).font(.caption).foregroundStyle(Tea.sub).lineLimit(3)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button("避開") { nav.answer(true) }.buttonStyle(TeaChip())
                Button("照原路走") { nav.answer(false) }.buttonStyle(TeaLine())
            }
        }.padding(12).background(Tea.rose, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).stroke(Tea.roseLine, lineWidth: 1))
    }

    private var arrived: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "flag.checkered").font(.system(size: 44, weight: .bold)).foregroundStyle(.white).frame(width: 110, height: 110).background(Tea.accent, in: Circle())
            Text("到了").font(.largeTitle.bold()).foregroundStyle(Tea.ink)
            Text(nav.show.text).font(.headline).foregroundStyle(Tea.sub)
            Spacer()
            Button("完成") { nav.close() }.buttonStyle(TeaFill(wide: true))
        }.frame(maxWidth: .infinity)
    }
}
