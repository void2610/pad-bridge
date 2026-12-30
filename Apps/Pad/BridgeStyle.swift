import SwiftUI

enum BridgeStyle {
    /// アイコンと同じ青から藍色。白い文字を重ねる面は明暗どちらでも同じ濃さにする。
    static let accent = LinearGradient(colors: [Color(red: 0.05, green: 0.36, blue: 0.89),
                                                Color(red: 0.31, green: 0.23, blue: 0.82)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
    // 明るいシートの上では青を濃く、暗いシートの上では文字を明るくする。
    static let tint = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.61, green: 0.68, blue: 1, alpha: 1)
            : UIColor(red: 0.26, green: 0.26, blue: 0.78, alpha: 1)
    })
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let chrome = Color(red: 0.065, green: 0.074, blue: 0.103)
    static let highlight = Color(red: 0.56, green: 0.78, blue: 1)
    static let dockHeight: CGFloat = 62
}

/// 大きな文字では、設定名がアイコンの下に回り込まないよう、行の幅を名前に使う。
struct SettingsLabel: View {
    let title: String
    let symbol: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            Text(title).fixedSize(horizontal: false, vertical: true)
        } else {
            Label(title, systemImage: symbol)
        }
    }
}

struct BridgeMark: View {
    var body: some View {
        Image(systemName: "macbook.and.iphone")
            .font(.system(size: 24, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 52, height: 52)
            .background(BridgeStyle.accent, in: .rect(cornerRadius: 15))
            .accessibilityHidden(true)
    }
}

/// 操作バーはキーの長押しと競合しない、表示専用のスクロール位置を使う。
extension BridgeStyle {
    static func scrollMarker(visible: CGFloat, content: CGFloat, offset: CGFloat) -> CGRect {
        guard visible > 0, content > visible + 1 else { return .zero }
        let width = min(visible, max(14, visible * visible / content))
        let progress = min(1, max(0, offset / (content - visible)))
        return CGRect(x: (visible - width) * progress, y: 0, width: width, height: 2)
    }
}

struct BarScrollPosition: ViewModifier {
    var color: Color = .white
    @State private var marker = CGRect.zero

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.hidden)
            .onScrollGeometryChange(for: CGRect.self) {
                BridgeStyle.scrollMarker(visible: $0.containerSize.width, content: $0.contentSize.width, offset: $0.contentOffset.x)
            } action: { _, value in
                marker = value
            }
            .overlay(alignment: .bottomLeading) {
                Capsule()
                    .fill(color.opacity(0.32))
                    .frame(width: marker.width, height: marker.height)
                    .offset(x: marker.minX, y: -1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}
