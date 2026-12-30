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
