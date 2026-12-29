import CoreGraphics
import Foundation

/// 絶対位置のタップと明確に分ける。指を置いた場所をクリック先として送らない。
public enum TrackpadEvent: Codable, Equatable, Sendable {
    case observe(Bool)
    case motion(dx: Double, dy: Double, within: VideoRegion)
    case button(MouseButton, isDown: Bool, within: VideoRegion)
    case scroll(dx: Double, dy: Double, within: VideoRegion)
    /// ここからは Host → 端末。別の画面上にある場合は nil。
    case position(NormalizedPoint?)
    case outsideView
    case focus(NormalizedPoint?)
}

extension VideoRegion {
    /// 拡大映像の送信範囲には先読みの余白がある。クリックには実際に見える部分だけを使う。
    public static func interactive(video: CGRect, area: CGRect) -> VideoRegion? {
        let visible = video.intersection(area)
        guard !visible.isEmpty, video.width > 0, video.height > 0 else { return nil }
        return VideoRegion(x: (visible.minX - video.minX) / video.width,
                           y: (visible.minY - video.minY) / video.height,
                           width: visible.width / video.width, height: visible.height / video.height)
    }

    public func includes(_ point: NormalizedPoint) -> Bool {
        (x ... x + width).contains(point.x) && (y ... y + height).contains(point.y)
    }

    /// カーソルが別画面なら、初めてスライドしたときだけ表示域の中央から動かす。
    /// 拡大中に見切れたカーソルは最も近い端から戻す。
    public func movingCursor(from current: NormalizedPoint?, dx: Double, dy: Double) -> NormalizedPoint? {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return nil }
        func offset(_ value: Double?, _ origin: Double, _ span: Double, _ delta: Double) -> Double {
            let start = min(max(value ?? (origin + span / 2), origin), origin + span)
            return min(max(start + delta, origin), origin + span)
        }
        return NormalizedPoint(x: offset(current?.x, x, width, dx), y: offset(current?.y, y, height, dy))
    }
}
