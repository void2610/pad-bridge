@preconcurrency import AVFoundation
import os
import PadBridgeKit
import UIKit

/// バックグラウンド移行前にオーディオセッションを確保し、移行が続いた場合に再生を始める。
/// 要求があれば、同じエンジンで Mac のオーディオも再生する。
/// AVAudioSession の有効化や経路変更は、デバイスの応答待ちで数十秒かかることがある。
/// UI と接続処理を止めない。再生状態とエンジンには必ず queue 上から開始・停止の順に触れる。
nonisolated final class BackgroundAudio: @unchecked Sendable {
    static let shared = BackgroundAudio()
    let macAudio = MacAudioPlayer()

    private static let logger = Logger(subsystem: "dev.void2610.padbridge.pad", category: "audio")
    private let queue = DispatchQueue(label: "dev.void2610.padbridge.pad.playback", qos: .userInitiated)
    private var playback: Playback?
    private var sessionActive = false
    private var usesMicrophone = false
    private var isRunning = false
    private var observers: [NSObjectProtocol] = []
    @MainActor private var pendingStart: DispatchWorkItem?
    @MainActor private var handoff = UIBackgroundTaskIdentifier.invalid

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

    /// inactive は通知センターの開閉でも発生する。この時点では出力デバイスを起動しない。
    func prepareForBackground() {
        queue.async { [self] in
            if !sessionActive { applyCategory() }
        }
    }

    /// 短いアプリ切り替えのたびに RemoteIO を起動・停止すると、起動が戻らず OS に
    /// 強制終了されることがある。接続を引き継ぐ間だけ実行時間を確保し、復帰・切断なら取り消す。
    @MainActor func keepConnectionAlive() {
        guard pendingStart == nil else { return }
        let id = UIApplication.shared.beginBackgroundTask(withName: "PadBridge connection handoff") { [weak self] in
            self?.cancelHandoff()
        }
        guard id != .invalid else {
            start()
            return
        }
        handoff = id
        let work = DispatchWorkItem { @Sendable [self] in
            startPlayback()
            DispatchQueue.main.async { [self] in
                if handoff == id { cancelHandoff() }
            }
        }
        pendingStart = work
        queue.asyncAfter(deadline: .now() + 4, execute: work)
    }

    @MainActor func cancelHandoff() {
        pendingStart?.cancel()
        pendingStart = nil
        if handoff != .invalid {
            UIApplication.shared.endBackgroundTask(handoff)
            handoff = .invalid
        }
    }

    func start(needsMicrophone: Bool = false, ready: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async { [self] in
            // 録音許可を得た音声入力だけが入出力経路を必要とする。再生中のカテゴリ変更で
            // エンジンが停止することがあるので、録音を始める前に再起動も済ませる。
            if needsMicrophone, !usesMicrophone {
                usesMicrophone = true
                sessionActive = false
            }
            startPlayback()
            if let ready { DispatchQueue.main.async(execute: ready) }
        }
    }

    private func startPlayback() {
        if !sessionActive { applyCategory() }
        if playback == nil {
            let graph = Playback(macAudio: macAudio)
            playback = graph
            observeSystemEvents(engine: graph.engine)
        }
        isRunning = true
        restartEngine()
    }

    /// マイクだけを止め、Mac のサウンド再生やバックグラウンドの接続は保つ。
    func finishRecording() {
        queue.async { [self] in
            guard usesMicrophone else { return }
            usesMicrophone = false
            if isRunning {
                applyCategory()
                restartEngine()
            }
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

    @MainActor func stop() {
        cancelHandoff()
        queue.async { [self] in
            guard isRunning || sessionActive else { return }
            if isRunning {
                playback?.player.stop()
                playback?.engine.stop()
            }
            isRunning = false
            sessionActive = false
            usesMicrophone = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func applyCategory() {
        do {
            try setCategory()
            try AVAudioSession.sharedInstance().setActive(true)
            sessionActive = true
        } catch {
            sessionActive = false
            Self.logger.error("オーディオセッションを設定できない: \(error, privacy: .public)")
        }
    }

    private func setCategory() throws {
        let session = AVAudioSession.sharedInstance()
        if usesMicrophone {
            try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        } else {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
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
                guard let self, isRunning else { return }
                applyCategory()
                restartEngine()
            }
        })
        // オーディオ系が再構築されると、オーディオセッションの設定も消えてエンジンが停止する
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self, isRunning else { return }
                applyCategory()
                restartEngine()
            }
        })
        // 出力先の変更や設定の切り替えでエンジンが停止するので、その都度再起動する
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in self?.restartEngine() }
        })
    }
}
