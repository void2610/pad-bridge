import CoreGraphics
import Foundation

/// 指を離してもポインタをディスプレイ上の同じ場所に保つ。拡大中は見えている範囲だけを操作する。
public struct TouchPointer: Equatable, Sendable {
    public private(set) var position = NormalizedPoint(x: 0.5, y: 0.5)

    public init() {}

    /// 直接操作、Apple Pencil、マウスで示した場所からトラックパッド操作を続ける。
    @discardableResult
    public mutating func place(at point: CGPoint, video: CGRect) -> NormalizedPoint {
        guard !video.isEmpty, point.x.isFinite, point.y.isFinite else { return position }
        position = NormalizedPoint(x: (point.x - video.minX) / video.width, y: (point.y - video.minY) / video.height)
        return position
    }

    public func location(in video: CGRect) -> CGPoint {
        CGPoint(x: video.minX + position.x * video.width, y: video.minY + position.y * video.height)
    }

    /// 遅くなぞれば小さなボタンを狙え、速いスワイプなら画面を横断できるようにする。
    @discardableResult
    public mutating func move(dx: CGFloat, dy: CGFloat, interval: TimeInterval, video: CGRect, area: CGRect) -> NormalizedPoint {
        let visible = video.intersection(area)
        guard !visible.isEmpty, dx.isFinite, dy.isFinite, interval.isFinite else { return position }
        let current = location(in: video)
        if dx == 0, dy == 0, visible.contains(current) { return position }
        let speed = hypot(dx, dy) / max(interval, 1.0 / 240)
        let gain = 0.55 + 1.35 * min(1, max(0, (speed - 75) / 650))
        let point = CGPoint(x: min(max(current.x + dx * gain, visible.minX), visible.maxX),
                            y: min(max(current.y + dy * gain, visible.minY), visible.maxY))
        return place(at: point, video: video)
    }
}
