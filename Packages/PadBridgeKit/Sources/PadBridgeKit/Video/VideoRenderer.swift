import AVFoundation
import CoreMedia

/// 受信した H.264 を表示レイヤに流す。状態の変更は映像用キュー上に限る。
public nonisolated final class VideoRenderer: @unchecked Sendable {
    public enum Update: Sendable {
        case needsKeyFrame
        case showing(CGSize, VideoRegion, isKeyFrame: Bool)
    }

    public let displayLayer = AVSampleBufferDisplayLayer()
    private var stream: ObjectIdentifier?
    private var formatDescription: CMVideoFormatDescription?
    private var waitingForKeyFrame = true
    private var size = CGSize.zero
    private var region: VideoRegion?

    public init() {}

    /// 前の接続から遅れて届く映像を混ぜない。新しいキーフレームから描き直す。
    public func reset(stream: ObjectIdentifier?) {
        self.stream = stream
        displayLayer.sampleBufferRenderer.flush()
        formatDescription = nil
        waitingForKeyFrame = true
        size = .zero
        region = nil
    }

    public func handle(_ message: WireMessage, stream: ObjectIdentifier) -> Update? {
        guard self.stream == stream else { return nil }
        switch message {
        case let .videoFormat(format):
            // サイズだけ届いた段階では前の画面が残っている。タップを有効にするのは映像が届いてから。
            formatDescription = try? format.makeFormatDescription()
            size = CGSize(width: format.width, height: format.height)
            region = nil
            return nil
        case let .videoFrame(frame):
            return enqueue(frame)
        case .control, .audio, .audioOpus, .macAudio, .macAudioOpus:
            return nil
        }
    }

    private func enqueue(_ frame: VideoFrame) -> Update? {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            if !frame.isKeyFrame { return restartFromKeyFrame() }
        }
        if waitingForKeyFrame, !frame.isKeyFrame { return nil }
        guard let formatDescription, let sampleBuffer = try? frame.makeSampleBuffer(formatDescription: formatDescription) else {
            return restartFromKeyFrame()
        }
        waitingForKeyFrame = false
        renderer.enqueue(sampleBuffer)
        guard frame.isKeyFrame || frame.region != region else { return nil }
        region = frame.region
        return .showing(size, frame.region, isKeyFrame: frame.isKeyFrame)
    }

    private func restartFromKeyFrame() -> Update? {
        guard !waitingForKeyFrame else { return nil }
        waitingForKeyFrame = true
        region = nil
        return .needsKeyFrame
    }
}
