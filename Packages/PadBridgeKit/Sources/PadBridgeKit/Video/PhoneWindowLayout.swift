import CoreGraphics

/// スマホモードのウィンドウ配置。位置とサイズはピクセルではなく Mac の論理座標。
public struct PhoneWindowLayout: Sendable {
    public static func supports(width: Int, height: Int, scale: Int) -> Bool {
        (160 ... 2048).contains(width) && (160 ... 2048).contains(height) && scale == 2
    }

    /// リサイズできないウィンドウは中央に寄せる。最小サイズが画面を超えるときは左上の操作部分を見せる。
    public static func centeredOrigin(size: CGSize, in target: CGRect) -> CGPoint {
        CGPoint(
            x: target.minX + max(0, ((target.width - size.width) / 2).rounded(.down)),
            y: target.minY + max(0, ((target.height - size.height) / 2).rounded(.down))
        )
    }

    private let original: CGRect
    private let sourceID: UInt32?
    private let source: CGRect?

    public init(window: CGRect, usableAreas: [UInt32: CGRect]) {
        original = window
        sourceID = RemoteDisplay.showing(window: window, displays: usableAreas)
        source = sourceID.flatMap { usableAreas[$0] }
    }

    /// 切断時に、Mac 側で別画面へ移し直したウィンドウを勝手に戻さない。
    /// 接続中に元の画面を取り外した、または仮想画面で新規に開いた場合は、残った画面に収める。
    public func restore(current: CGRect, phoneID: UInt32, mainID: UInt32, usableAreas: [UInt32: CGRect]) -> CGRect? {
        // 最小幅が端末の 2 倍以上だと面積で判断できない。配置した左上が画面内なら戻す。
        if usableAreas[phoneID]?.contains(current.origin) != true,
           let shown = RemoteDisplay.showing(window: current, displays: usableAreas), shown != phoneID { return nil }
        let remaining = usableAreas.filter { $0.key != phoneID && !$0.value.isEmpty }
        let destination = sourceID.flatMap { remaining[$0] } ?? remaining[mainID] ?? remaining.min { $0.key < $1.key }?.value
        guard let destination else { return nil }
        if destination == source { return original }
        return RemoteDisplay.moved(window: original, from: source ?? destination, to: destination)
    }
}
