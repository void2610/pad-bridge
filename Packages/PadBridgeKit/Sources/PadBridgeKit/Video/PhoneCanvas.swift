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
        let limit = min(1, 2048 / max(viewport.width, viewport.height))
        let standard = (width: Int((viewport.width * limit).rounded()), height: Int((viewport.height * limit).rounded()))
        guard standard.width >= 160, standard.height >= 160 else { return nil }
        // 「広げる」は macOS が表示できる標準モードを基準にする。小さい横画面でも違いを出す。
        let base = moreSpace ? Self.desktopSize(width: standard.width, height: standard.height) : standard
        let ratio = min(moreSpace ? 1.5 : 1.0, 2048 / CGFloat(max(base.width, base.height)))
        width = Int((CGFloat(base.width) * ratio).rounded())
        height = Int((CGFloat(base.height) * ratio).rounded())
        scale = 2
        guard width >= 160, height >= 160 else { return nil }
    }

    /// 小さすぎる HiDPI モードは CGDisplayMode の候補にあってもデスクトップには選べない。
    /// 旧クライアントの要求にも同じ下限を使う。指定の縦横比を優先し、仮想画面の上限で止める。
    public static func desktopSize(width: Int, height: Int) -> (width: Int, height: Int) {
        guard PhoneWindowLayout.supports(width: width, height: height, scale: 2) else { return (width, height) }
        let scale = min(minimumDesktopScale(width: CGFloat(width), height: CGFloat(height)), 2048 / CGFloat(max(width, height)))
        return (Int((CGFloat(width) * scale).rounded()), Int((CGFloat(height) * scale).rounded()))
    }

    private static func minimumDesktopScale(width: CGFloat, height: CGFloat) -> CGFloat {
        max(1, 525 / min(width, height), 800 / max(width, height))
    }

    /// リサイズ後もウィンドウが収まらない場合だけ、現在の画面を広げる。すべて Mac の論理座標。
    public func fittingDesktop(window: CGSize, usableArea: CGSize, display: CGSize) -> (width: Int, height: Int)? {
        guard isSupported, [window, usableArea, display].allSatisfy({
            (1 ... 2048).contains($0.width) && (1 ... 2048).contains($0.height)
        }), usableArea.width <= display.width, usableArea.height <= display.height else { return nil }

        // AX と NSScreen の端数処理の違いで画面を広げ続けない。
        let overflowX = window.width - usableArea.width
        let overflowY = window.height - usableArea.height
        guard max(overflowX, overflowY) > 1 else { return nil }

        // 現在の画面に不足分だけ足すと、メニューバーや Dock の分を確保できる。
        let neededWidth = display.width + max(0, overflowX)
        let neededHeight = display.height + max(0, overflowY)
        guard max(neededWidth, neededHeight) <= 2048 else { return nil }

        // 不足した軸に 4 pt の余裕を持たせる。上限に達した軸だけ比率を緩めて全体を収める。
        let w = CGFloat(width), h = CGFloat(height)
        let factor = max(
            Self.minimumDesktopScale(width: w, height: h),
            (neededWidth + (overflowX > 1 ? 4 : 0)) / w,
            (neededHeight + (overflowY > 1 ? 4 : 0)) / h
        )
        return (Int(min(2048, w * factor).rounded(.up)), Int(min(2048, h * factor).rounded(.up)))
    }

    public var isSupported: Bool {
        PhoneWindowLayout.supports(width: width, height: height, scale: scale)
    }
}
