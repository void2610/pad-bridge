@preconcurrency import AVFoundation
import os
import PadBridgeKit

/// バックグラウンド移行前に他のアプリのオーディオとミックスして無音の再生を始め、接続を保つ。
/// 要求があれば、同じエンジンで Mac のオーディオも再生する。
/// AVAudioSession の有効化や経路変更は、デバイスの応答待ちで数十秒かかることがある。
/// UI と接続処理を止めない。再生状態とエンジンには必ず queue 上から開始・停止の順に触れる。
nonisolated final class BackgroundAudio: @unchecked Sendable {
    static let shared = BackgroundAudio()
    let macAudio = MacAudioPlayer()

    private static let logger = Logger(subsystem: "dev.void2610.padbridge.pad", category: "audio")
    private let queue = DispatchQueue(label: "dev.void2610.padbridge.pad.playback", qos: .userInitiated)
    private var playback: Playback?
    private var isRunning = false
    private var observers: [NSObjectProtocol] = []

    private init() {}

    private struct Playback {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let silence: AVAudioPCMBuffer

        init(macAudio: MacAudioPlayer) {
            let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4410)!
            silence.frameLength = silence.frameCapacity
            if let samples = silence.floatChannelData?[0] {
                samples.update(repeating: 0, count: Int(silence.frameLength))
            }
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.attach(macAudio.node)
            engine.connect(macAudio.node, to: engine.mainMixerNode, format: macAudio.format)
        }
    }

    func start(ready: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [self] in
            if !isRunning {
                if playback == nil {
                    let graph = Playback(macAudio: macAudio)
                    playback = graph
                    observeSystemEvents(engine: graph.engine)
                }
                isRunning = true
                applyCategory()
                restartEngine()
            }
            if let ready { DispatchQueue.main.async(execute: ready) }
        }
    }

    /// 動いているはずなのに停止していたら、再生し直す。
    func resumeIfNeeded() {
        queue.async { [self] in
            guard isRunning, let playback, !playback.engine.isRunning || !playback.player.isPlaying else { return }
            Self.logger.notice("無音の再生が停止していたので再開する")
            applyCategory()
            restartEngine()
        }
    }

    func stop() {
        queue.async { [self] in
            guard isRunning else { return }
            isRunning = false
            playback?.player.stop()
            playback?.engine.stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func applyCategory() {
        guard isRunning else { return }
        do {
            try setCategory()
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            Self.logger.error("オーディオセッションを設定できない: \(error, privacy: .public)")
        }
    }

    private func setCategory() throws {
        // Typeless の音声入力でマイクも使うので、録音可能なカテゴリにしておく (切り替えると再生中の無音が止まるため、最初からこれにする)
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
    }

    private func restartEngine() {
        guard isRunning, let playback else { return }
        let engine = playback.engine, player = playback.player
        do {
            if !engine.isRunning {
                try engine.start()
            }
            if !player.isPlaying {
                player.scheduleBuffer(playback.silence, at: nil, options: .loops)
                player.play()
            }
        } catch {
            Self.logger.error("無音の再生を開始できない: \(error, privacy: .public)")
        }
    }

    private func observeSystemEvents(engine: AVAudioEngine) {
        let center = NotificationCenter.default
        // 電話や Siri による中断のあと、再開可能になったら再生し直す
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended
            else { return }
            self?.queue.async { [weak self] in
                self?.applyCategory()
                self?.restartEngine()
            }
        })
        // オーディオ系が再構築されると、オーディオセッションの設定も消えてエンジンが停止する
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                self?.applyCategory()
                self?.restartEngine()
            }
        })
        // 出力先の変更や設定の切り替えでエンジンが停止するので、その都度再起動する
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in self?.restartEngine() }
        })
    }
}
