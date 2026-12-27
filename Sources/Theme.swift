// 奶茶風：顏色和元件照使用者的「摳摳手帳」焦糖奶茶配色
import SwiftUI
import UIKit

extension Color {
    init(hex: UInt32) { self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255) }
}

enum Tea {
    static let paper = Color(hex: 0xFFFBF5)     // 卡片、面板
    static let page = Color(hex: 0xFBF6EF)      // 頁面底色
    static let map = Color(hex: 0xEEDFCC)
    static let park = Color(hex: 0xE0DDBF)
    static let water = Color(hex: 0xD9E2E4)
    static let soft = Color(hex: 0xF6E7D6)      // 淡色區塊
    static let line = Color(hex: 0xE5D3BF)      // 框線
    static let accent = Color(hex: 0xA0612B)    // 焦糖
    static let ink = Color(hex: 0x3A2618)
    static let sub = Color(hex: 0x7D6450)
    static let brick = Color(hex: 0xAE5A4D)     // 錯誤
    static let rose = Color(hex: 0xFAECE6)      // 封閉的卡片
    static let roseLine = Color(hex: 0xE2BEB4)
    static let tint = Color(hex: 0xFBEEDD)      // 蓋在 Apple 地圖上，讓底圖變奶茶色

    static func apply() {
        let n = UINavigationBarAppearance()
        n.configureWithOpaqueBackground()
        n.backgroundColor = UIColor(paper)
        n.shadowColor = .clear
        n.titleTextAttributes = [.foregroundColor: UIColor(ink)]
        UINavigationBar.appearance().standardAppearance = n
        UINavigationBar.appearance().scrollEdgeAppearance = n
        let t = UITabBarAppearance()
        t.configureWithOpaqueBackground()
        t.backgroundColor = UIColor(paper)
        t.shadowColor = UIColor(line)
        for i in [t.stackedLayoutAppearance, t.inlineLayoutAppearance, t.compactInlineLayoutAppearance] {
            i.normal.iconColor = UIColor(sub)
            i.normal.titleTextAttributes = [.foregroundColor: UIColor(sub)]
            i.selected.iconColor = UIColor(accent)
            i.selected.titleTextAttributes = [.foregroundColor: UIColor(accent)]
        }
        UITabBar.appearance().standardAppearance = t
        UITabBar.appearance().scrollEdgeAppearance = t
    }
}

/// 焦糖色實心按鈕
struct TeaFill: ButtonStyle {
    var wide = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).foregroundStyle(.white)
            .padding(.horizontal, 24).padding(.vertical, 14).frame(maxWidth: wide ? .infinity : nil)
            .background(Tea.accent.opacity(configuration.isPressed ? 0.75 : 1), in: RoundedRectangle(cornerRadius: wide ? 16 : 26))
    }
}
/// 小的焦糖色膠囊
struct TeaChip: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, 18).padding(.vertical, 9).background(Tea.accent.opacity(configuration.isPressed ? 0.75 : 1), in: Capsule())
    }
}
/// 白底框線膠囊
struct TeaLine: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.medium)).foregroundStyle(Tea.ink).lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(configuration.isPressed ? Tea.soft : Tea.paper, in: Capsule())
            .overlay(Capsule().stroke(Tea.line, lineWidth: 1))
    }
}
/// 浮在地圖上的圓形按鈕
struct TeaRound: ButtonStyle {
    var fill = false
    @Environment(\.isEnabled) private var on
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 17, weight: .semibold)).foregroundStyle(fill ? Color.white : on ? Tea.ink : Tea.line)
            .frame(width: 44, height: 44)
            .background { Circle().fill(fill ? Tea.accent : Tea.paper).shadow(color: .black.opacity(0.12), radius: 5, y: 2) }
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}
/// 淡色圓底小圖示
struct TeaIcon: View {
    let name: String
    var on = false
    var body: some View {
        Image(systemName: name).font(.system(size: 16, weight: .semibold)).foregroundStyle(on ? Color.white : Tea.accent)
            .frame(width: 40, height: 40).background(on ? Tea.accent : Tea.soft, in: Circle())
    }
}
/// 提醒區塊
struct TeaNote: View {
    let text: String
    var icon = "exclamationmark.triangle"
    var color = Tea.accent
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).font(.subheadline.weight(.semibold)).foregroundStyle(color)
            Text(text).font(.footnote).foregroundStyle(Tea.ink).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12).background(Tea.soft, in: RoundedRectangle(cornerRadius: 14))
    }
}
/// 奶茶色小地圖插圖
struct MiniMap: View {
    var body: some View {
        Canvas { c, s in
            func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s.width, y: y * s.height) }
            func path(_ v: [(Double, Double)]) -> Path { var q = Path(); q.addLines(v.map { p($0.0, $0.1) }); return q }
            func block(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
                c.fill(Path(roundedRect: CGRect(x: x * s.width, y: y * s.height, width: w * s.width, height: h * s.height), cornerRadius: 10), with: .color(Tea.park))
            }
            c.fill(Path(CGRect(origin: .zero, size: s)), with: .color(Tea.map))
            block(0.06, 0.40, 0.22, 0.26); block(0.72, 0.62, 0.22, 0.22)
            c.stroke(path([(0.66, -0.1), (0.62, 0.3), (0.70, 0.6), (0.60, 1.1)]), with: .color(Tea.water), style: StrokeStyle(lineWidth: 18, lineCap: .round, lineJoin: .round))
            for r in [[(-0.1, 0.32), (1.1, 0.22)], [(-0.1, 0.78), (1.1, 0.54)], [(0.18, -0.1), (0.22, 1.1)], [(0.42, -0.1), (0.46, 1.1)], [(0.86, -0.1), (0.84, 1.1)]] {
                c.stroke(path(r), with: .color(.white), lineWidth: 7)
            }
            let r = [(0.21, 0.72), (0.445, 0.665), (0.435, 0.275), (0.855, 0.24)]
            c.stroke(path(r), with: .color(.white), style: StrokeStyle(lineWidth: 11, lineCap: .round, lineJoin: .round))
            c.stroke(path(r), with: .color(Tea.accent), style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round))
            for (i, q) in r.enumerated() {
                let z: Double = i == 0 || i == 3 ? 9 : 6, o = p(q.0, q.1), e = Path(ellipseIn: CGRect(x: o.x - z, y: o.y - z, width: 2 * z, height: 2 * z))
                c.fill(e, with: .color(i == 3 ? Tea.ink : .white))
                c.stroke(e, with: .color(i == 3 ? Tea.ink : Tea.accent), lineWidth: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24))
    }
}
