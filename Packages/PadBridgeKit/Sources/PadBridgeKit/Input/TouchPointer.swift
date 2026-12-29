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

    /// Mac と旧 Host のどちらも同じ移動量を使う。端で止める処理は移動前の位置が分かる側で行う。
    public static func delta(dx: CGFloat, dy: CGFloat, interval: TimeInterval, sensitivity: Double = 1) -> CGVector {
        guard dx.isFinite, dy.isFinite, interval.isFinite, sensitivity.isFinite else { return .zero }
        let speed = hypot(dx, dy) / max(interval, 1.0 / 240)
        let gain = (0.55 + 1.35 * min(1, max(0, (speed - 75) / 650))) * min(2.5, max(0.25, sensitivity))
        return CGVector(dx: dx * gain, dy: dy * gain)
    }

    /// 遅くなぞれば小さなボタンを狙え、速いスワイプなら画面を横断できるようにする。
    @discardableResult
    public mutating func move(dx: CGFloat, dy: CGFloat, interval: TimeInterval, video: CGRect, area: CGRect, sensitivity: Double = 1) -> NormalizedPoint {
        let visible = video.intersection(area)
        guard !visible.isEmpty, dx.isFinite, dy.isFinite, interval.isFinite else { return position }
        let current = location(in: video)
        if dx == 0, dy == 0, visible.contains(current) { return position }
        let delta = Self.delta(dx: dx, dy: dy, interval: interval, sensitivity: sensitivity)
        let point = CGPoint(x: min(max(current.x + delta.dx, visible.minX), visible.maxX),
                            y: min(max(current.y + delta.dy, visible.minY), visible.maxY))
        return place(at: point, video: video)
    }
}
