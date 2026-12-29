import Foundation

/// キーボードを除く前の端末ビューから、Mac の論理サイズを決める。
/// Dock の高さとノッチなどの余白はビュー側で差し引く。
public struct PhoneCanvas: Equatable, Codable, Sendable {
    public let width: Int
    public let height: Int
    public let scale: Int

    public init?(viewport: CGSize, moreSpace: Bool) {
        guard viewport.width.isFinite, viewport.height.isFinite,
              viewport.width >= 160, viewport.height >= 160 else { return nil }
        let longer = max(viewport.width, viewport.height)
        let ratio = min(moreSpace ? 1.5 : 1.0, 2048 / longer)
        width = Int((viewport.width * ratio).rounded())
        height = Int((viewport.height * ratio).rounded())
        scale = 2
        guard width >= 160, height >= 160 else { return nil }
    }

    public var isSupported: Bool {
        PhoneWindowLayout.supports(width: width, height: height, scale: scale)
    }
}
