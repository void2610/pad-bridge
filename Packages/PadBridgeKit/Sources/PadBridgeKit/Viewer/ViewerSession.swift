import CoreGraphics
import Foundation
import Network
import Observation
import os

/// Mac の Host から別の Host を見て操作する接続。操作用と映像用の 2 本の接続を持ち、
/// 切断されたら自分で再接続する。通信形式と相手側の Host は iPad アプリと同じものをそのまま使う。
/// 音・マイク・Typeless・スマホモード・クリップボードのメッセージは送らない。
@MainActor
@Observable
public final class ViewerSession {
    public let host: DiscoveredHost
    public let renderer = VideoRenderer()
    public private(set) var phase: ViewerConnectionState.Phase = .connecting
    /// welcome の前に切られたか。Windows のサービス版が許可されていない端末を断るときの形。
    public private(set) var closedBeforeWelcome = false
    public private(set) var hostName: String?
    public private(set) var hostStatus: HostStatus?
    public private(set) var displays: [RemoteDisplay] = []
    public private(set) var shownDisplayID: UInt32?
    /// 相手の画面がロックされているか。ロック中は入力を送らない。
    public private(set) var isLocked = false
    public private(set) var videoSize = CGSize.zero
    /// 映像が届いて表示できるか。
    public private(set) var isVideoShown = false

    /// Windows の Host につないでいる間だけ true。項目が無い古い Mac の Host は Mac として扱う。
    public var isWindows: Bool {
        hostStatus?.isWindows == true
    }

    public var busyDeviceName: String? {
        if case let .busy(deviceName) = phase { return deviceName }
        return nil
    }

    /// 状態を日本語で表す。ウィンドウの状態表示に使う。
    public var statusText: String {
        switch phase {
        case .connecting:
            return "「\(host.displayName)」に接続中…"
        case .reconnecting:
            return state.hasConnectedOnce
                ? "接続が切れました。再接続しています…"
                : "接続できません。もう一度試しています…"
        case let .busy(deviceName):
            return deviceName.map { "「\($0)」が使用中です" } ?? "別の端末が使用中です"
        case .idleStopped:
            return "使われていないため、接続を手放しました"
        case .refusedSelf:
            return "この Mac 自身の Host です"
        case .closed:
            return "切断しました"
        case .connected:
            if isLocked { return "相手の画面がロックされています" }
            if hostStatus?.canCaptureScreen == false { return "相手に画面収録の許可がありません" }
            if hostStatus?.canControlInput == false { return "相手にアクセシビリティの許可がありません" }
            return "「\(hostName ?? host.displayName)」に接続中"
        }
    }

    /// 状態の補足。理由が特定できないものは、可能性として示す。
    public var statusNote: String? {
        if phase == .refusedSelf {
            return "別の Host を選んでください。"
        }
        if phase == .reconnecting, !state.hasConnectedOnce, state.consecutiveFailures >= 4 {
            return "相手の PadBridge Host が起動しているか、Tailscale が両方でつながっているか確かめてください。"
        }
        if closedBeforeWelcome, phase == .reconnecting {
            return "相手に接続を断られました。Windows のサービス版では、許可された端末だけが接続できます。"
        }
        if phase == .connected, hostStatus?.canCaptureScreen == false {
            return "相手の Mac のメニューで「画面収録」を許可してください。"
        }
        if phase == .connected, hostStatus?.canControlInput == false {
            return "相手の Mac のメニューで「アクセシビリティ」を許可してください。許可されるまで操作は届きません。"
        }
        return nil
    }

    private static let logger = Logger(subsystem: "dev.void2610.padbridge.kit", category: "viewer")
    private let deviceName: String
    private let selfIdentity: ViewerSelfIdentity?
    private let maxVideoSize: @MainActor () -> (width: Int, height: Int)
    private let videoQueue = DispatchQueue(label: "dev.void2610.padbridge.viewer.video")
    private var state = ViewerConnectionState()
    private var control: MessageChannel?
    private var video: MessageChannel?
    private var retryTask: Task<Void, Never>?
    private var welcomeTimeout: Task<Void, Never>?
    private var videoRetryTask: Task<Void, Never>?
    private var videoRetryDelay: Duration = .milliseconds(500)
    private var firstFrameTimeout: Task<Void, Never>?
    private var wantsVideo = true
    private var heldInput = HeldInputTracker()
    /// 普通のキーのフラグにだけ付いていた修飾キーを、代わりに左キーで送った記録。
    /// 修飾キー自身の押下を送れなかった分 (ロック中など) を、相手に残さないために使う。
    /// キーは修飾キーの usage、値はその修飾キーを必要としている普通のキーの usage。
    private var substitutedModifiers: [Int: Set<Int>] = [:]
    private var commandControlRemapper = CommandControlRemapper()
    private var mouseMoves = ViewerMouseMoveCoalescer()
    private var mouseMoveFlushScheduled = false

    /// `deviceName` は相手に伝えるこの Mac の名前。`maxVideoSize` は映像を要求する最大サイズで、
    /// 接続のたびに読む (ウィンドウの大きさを変えるたびに張り直さない)。
    public init(
        host: DiscoveredHost,
        deviceName: String,
        selfIdentity: ViewerSelfIdentity? = nil,
        maxVideoSize: @escaping @MainActor () -> (width: Int, height: Int)
    ) {
        self.host = host
        self.deviceName = deviceName
        self.selfIdentity = selfIdentity
        self.maxVideoSize = maxVideoSize
    }

    public func start() {
        perform(state.start())
    }

    /// ウィンドウを閉じる。押したままのものを相手側で離してから切断する。
    public func close() {
        guard phase != .closed else { return }
        releaseHeldInput()
        state.close()
        syncPhase()
        retryTask?.cancel()
        retryTask = nil
        welcomeTimeout?.cancel()
        welcomeTimeout = nil
        stopVideo()
        // 解放のメッセージが届く前に TCP を閉じない
        let old = control
        control = nil
        if let old {
            Task {
                try? await Task.sleep(for: .milliseconds(150))
                old.cancel()
            }
        }
        heldInput.removeAll()
        substitutedModifiers = [:]
        commandControlRemapper.reset()
    }

    /// 使用中の端末から切り替える。利用者が確認したときだけ呼ぶ。
    public func confirmTakeOver() {
        retryTask?.cancel()
        retryTask = nil
        perform(state.confirmTakeOver())
    }

    /// 手放されたあとなどに、利用者の操作で再接続する。
    public func reconnect() {
        retryTask?.cancel()
        retryTask = nil
        perform(state.manualReconnect())
    }

    /// ウィンドウが最小化・完全に隠れている間は映像を止め、戻ったら再開する。
    public func setVideoVisible(_ isVisible: Bool) {
        guard isVisible != wantsVideo else { return }
        wantsVideo = isVisible
        if isVisible {
            startVideoIfNeeded()
        } else {
            stopVideo()
        }
    }

    public func selectDisplay(_ id: UInt32) {
        guard phase == .connected, id != shownDisplayID else { return }
        // いまのディスプレイ向けの未送信の位置を先に送る。切り替えのあとに届くと
        // 古い位置が新しいディスプレイに当たってしまうため
        flushMouseMove()
        send(.selectDisplay(id: id))
        shownDisplayID = id
        if let video {
            watchFirstFrame(on: video)
            send(.requestKeyFrame)
        }
    }

    // MARK: - 入力

    /// マウスの移動。短時間に何度も届いたら最後の位置だけを送り、押下・解放・スクロール・キー・
    /// ディスプレイ切り替えとの順序は保つ。送信完了 (OS の送信バッファへ渡った時点) までの間に
    /// 来た移動も最新の 1 件だけ残し、手元の送信待ちに溜めない。相手へ届くまでの遅れは消せない。
    public func sendMouseMove(_ point: NormalizedPoint) {
        guard canSendInput else { return }
        mouseMoves.offer(point)
        guard !mouseMoveFlushScheduled else { return }
        mouseMoveFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.mouseMoveFlushScheduled = false
                self?.sendPendingMouseMove()
            }
        }
    }

    /// 送信中でなければ、残っている最新の位置を送る。
    private func sendPendingMouseMove() {
        guard canSendInput, let point = mouseMoves.takeForSend() else { return }
        transmitMouseMove(point)
    }

    private func transmitMouseMove(_ point: NormalizedPoint) {
        guard let channel = control else {
            // 送る先が無いので、この 1 件は完了したものとして件数だけ減らす
            mouseMoves.discardPending()
            _ = mouseMoves.sendCompleted()
            return
        }
        channel.send(.control(.mouseMove(point))) { [weak self, weak channel] in
            Task { @MainActor in
                // 張り替えたあとの接続の完了で、新しい接続の送信待ちを進めない
                guard let self, let channel, self.control === channel else { return }
                if !self.canSendInput {
                    // 未送信の位置だけ捨てる。送信完了の分は必ず 1 件減らす
                    self.mouseMoves.discardPending()
                }
                if let next = self.mouseMoves.sendCompleted() {
                    self.transmitMouseMove(next)
                }
            }
        }
    }

    public func sendMouseButton(_ button: MouseButton, isDown: Bool, at point: NormalizedPoint) {
        guard canSendInput else { return }
        flushMouseMove()
        guard heldInput.recordButton(button, isDown: isDown) else { return }
        send(.mouseButton(button, isDown: isDown, at: point))
    }

    /// スクロール量はディスプレイの幅・高さに対する割合 (`ViewerScroll.fraction`)。
    public func sendScroll(dx: Double, dy: Double) {
        guard canSendInput else { return }
        flushMouseMove()
        send(.scroll(dx: dx, dy: dy))
    }

    /// キーの押下・解放。Windows では ⌘ を Ctrl として送る。
    /// すでに送った押下・解放の重複は送らない (解放のあとに遅れて届いた解放など)。
    /// 普通のキーに付く修飾は、その修飾キー自身の押下を先に送ってある状態で送る。
    /// 修飾キーの押下が送れない間に捨てられていたら、左の修飾キーで代わりに送り、
    /// 普通のキーを離したときか、本物の修飾キーを離したときに必ず離す。
    /// 相手の Host はフラグ付きのキーを押すだけでは修飾キーを押したままにしないため、
    /// これがないと切断や `releaseHeldInput` でも修飾キーが相手に残る。
    public func sendKey(usage: Int, isDown: Bool, modifiers: KeyModifiers) {
        guard canSendInput else { return }
        flushMouseMove()
        if Self.modifier(forUsage: usage) != nil {
            sendModifierKey(usage: usage, isDown: isDown, modifiers: modifiers)
        } else if isDown {
            sendOrdinaryKeyDown(usage: usage, modifiers: modifiers)
        } else {
            sendOrdinaryKeyUp(usage: usage, modifiers: modifiers)
        }
    }

    private func sendModifierKey(usage: Int, isDown: Bool, modifiers: KeyModifiers) {
        if isDown {
            if substitutedModifiers.removeValue(forKey: usage) != nil {
                // 代わりに送った押下がそのまま本物の押下になる。二度は送らない
                return
            }
            guard heldInput.recordKey(usage: usage, isDown: true) else { return }
            emitKey(usage: usage, isDown: true, modifiers: modifiers)
            // 反対側を代わりに送っていたら、本物が押されたのでそちらは離す
            if let substituted = substitutedUsage(forSameModifierAs: usage) {
                substitutedModifiers.removeValue(forKey: substituted)
                if heldInput.recordKey(usage: substituted, isDown: false) {
                    emitKey(usage: substituted, isDown: false, modifiers: modifiers)
                }
            }
        } else {
            // 代わりに送った分は、本物の解放で離す (左右が入れ替わっていても同じ)
            let target = substitutedModifiers[usage] != nil ? usage : substitutedUsage(forSameModifierAs: usage)
            if let target {
                substitutedModifiers.removeValue(forKey: target)
                if heldInput.recordKey(usage: target, isDown: false) {
                    emitKey(usage: target, isDown: false, modifiers: modifiers)
                }
                return
            }
            guard heldInput.recordKey(usage: usage, isDown: false) else { return }
            emitKey(usage: usage, isDown: false, modifiers: modifiers)
        }
    }

    private func sendOrdinaryKeyDown(usage: Int, modifiers: KeyModifiers) {
        guard !heldInput.isHeld(usage: usage) else { return }
        var sentModifiers = Self.modifiers(ofUsages: heldInput.sentUsages)
        for (modifier, modifierUsage) in Self.leftModifierUsages where modifiers.contains(modifier) {
            if let substituted = substitutedUsage(forModifier: modifier) {
                substitutedModifiers[substituted, default: []].insert(usage)
                sentModifiers.insert(modifier)
            } else if !sentModifiers.contains(modifier) {
                guard heldInput.recordKey(usage: modifierUsage, isDown: true) else { continue }
                substitutedModifiers[modifierUsage] = [usage]
                sentModifiers.insert(modifier)
                emitKey(usage: modifierUsage, isDown: true, modifiers: sentModifiers)
            }
        }
        guard heldInput.recordKey(usage: usage, isDown: true) else { return }
        emitKey(usage: usage, isDown: true, modifiers: modifiers)
    }

    private func sendOrdinaryKeyUp(usage: Int, modifiers: KeyModifiers) {
        guard heldInput.recordKey(usage: usage, isDown: false) else { return }
        emitKey(usage: usage, isDown: false, modifiers: modifiers)
        // 代わりに送った修飾キーは、それを必要とする普通のキーが全部離れたら離す
        var remaining = Self.modifiers(ofUsages: heldInput.sentUsages)
        for (modifier, modifierUsage) in Self.leftModifierUsages.reversed() {
            guard var dependents = substitutedModifiers[modifierUsage], dependents.contains(usage) else { continue }
            dependents.remove(usage)
            if dependents.isEmpty {
                substitutedModifiers.removeValue(forKey: modifierUsage)
                remaining.remove(modifier)
                if heldInput.recordKey(usage: modifierUsage, isDown: false) {
                    emitKey(usage: modifierUsage, isDown: false, modifiers: remaining)
                }
            } else {
                substitutedModifiers[modifierUsage] = dependents
            }
        }
    }

    private func emitKey(usage: Int, isDown: Bool, modifiers: KeyModifiers) {
        send(commandControlRemapper.map(.key(usage: usage, isDown: isDown, modifiers: modifiers), isWindows: isWindows))
    }

    private func substitutedUsage(forModifier modifier: KeyModifiers) -> Int? {
        substitutedModifiers.keys.first { Self.modifier(forUsage: $0) == modifier }
    }

    private func substitutedUsage(forSameModifierAs usage: Int) -> Int? {
        guard let modifier = Self.modifier(forUsage: usage) else { return nil }
        return substitutedUsage(forModifier: modifier)
    }

    /// 修飾キーの左側の usage。代わりに送るときは左を使う。
    private static let leftModifierUsages: [(KeyModifiers, Int)] = [
        (.control, 0xE0), (.option, 0xE2), (.shift, 0xE1), (.command, 0xE3),
    ]

    private static func modifier(forUsage usage: Int) -> KeyModifiers? {
        switch usage {
        case 0xE0, 0xE4: .control
        case 0xE1, 0xE5: .shift
        case 0xE2, 0xE6: .option
        case 0xE3, 0xE7: .command
        default: nil
        }
    }

    private static func modifiers(ofUsages usages: Set<Int>) -> KeyModifiers {
        usages.reduce(into: KeyModifiers()) { result, usage in
            if let modifier = modifier(forUsage: usage) { result.insert(modifier) }
        }
    }

    public func sendKeyMessages(_ messages: [ControlMessage]) {
        for message in messages {
            if case let .key(usage, isDown, modifiers) = message {
                sendKey(usage: usage, isDown: isDown, modifiers: modifiers)
            }
        }
    }

    /// 押したままのキーとボタンを相手側で離す。非アクティブ・閉じる・ロック・スリープなどで呼ぶ。
    /// あとから手元で離されたキーの解放が届いても、`HeldInputTracker` が重複として捨てる。
    public func releaseHeldInput() {
        // 生きている接続での取り消しなので、未送信の位置だけ捨てて未完了の件数は保つ
        mouseMoves.discardPending()
        let wasHeld = !heldInput.isEmpty
        heldInput.removeAll()
        substitutedModifiers = [:]
        commandControlRemapper.reset()
        guard wasHeld, phase == .connected else { return }
        send(.releaseHeldInput)
    }

    /// いま入力を送れるか。接続済みで、ロックされておらず、相手に操作の許可がある。
    public var canSendInput: Bool {
        phase == .connected && !isLocked && hostStatus?.canControlInput == true
    }

    /// 押下・解放・スクロール・キー・ディスプレイ切り替えの前に、最後の位置を必ず送る。
    private func flushMouseMove() {
        guard canSendInput, let point = mouseMoves.takeForFlush() else { return }
        transmitMouseMove(point)
    }

    private func send(_ message: ControlMessage) {
        control?.send(.control(message))
    }

    // MARK: - 操作用の接続

    private func perform(_ actions: [ViewerConnectionState.Action]) {
        for action in actions {
            switch action {
            case let .connect(takeOver):
                connectControl(takingOver: takeOver)
            case let .scheduleReconnect(delay):
                scheduleReconnect(after: delay)
            }
        }
        syncPhase()
    }

    private func syncPhase() {
        phase = state.phase
        closedBeforeWelcome = state.closedBeforeWelcome
    }

    private func scheduleReconnect(after delay: Duration) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled, phase != .closed else { return }
            retryTask = nil
            connectControl(takingOver: false)
        }
    }

    private func connectControl(takingOver: Bool) {
        state.attemptStarted()
        syncPhase()
        let channel = MessageChannel(connection: NWConnection(to: host.endpoint, using: .padBridge()), queue: .main)
        let old = control
        control = channel
        // 接続を張り替えるので、前の接続の未送信・未完了は捨てる
        mouseMoves.reset()
        old?.cancel()
        // TCP が開いたまま Host が応答しないと、keepalive だけでは検知できない
        welcomeTimeout?.cancel()
        welcomeTimeout = Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, let channel, control === channel else { return }
            connectionLost()
        }
        channel.start(
            onStateChange: { [weak self, weak channel] connectionState in
                MainActor.assumeIsolated {
                    guard let self, let channel, channel === self.control else { return }
                    switch connectionState {
                    case .ready:
                        // MagicDNS の別名などで名前の照合をすり抜けても、実際の相手アドレスで
                        // 自分自身と分かったら hello を送らずに断る (合わせ鏡と注入の回り続けを防ぐ)
                        if let selfIdentity = self.selfIdentity,
                           case let .hostPort(peerHost, peerPort) = channel.connection.currentPath?.remoteEndpoint,
                           selfIdentity.refusalReason(forPeerAddress: "\(peerHost)", peerPort: peerPort.rawValue) != nil {
                            self.state.refuseSelf()
                            self.syncPhase()
                            self.dropConnection()
                            return
                        }
                        self.state.connectionReady()
                        self.send(takingOver
                            ? .takeOver(deviceName: self.deviceName)
                            : .hello(role: .control, deviceName: self.deviceName, maxVideoWidth: 0, maxVideoHeight: 0))
                    case let .waiting(error), let .failed(error):
                        Self.logger.info("接続できない: \(error, privacy: .public)")
                        self.connectionLost()
                    case .cancelled:
                        self.connectionLost()
                    default:
                        break
                    }
                }
            },
            onMessage: { [weak self, weak channel] message in
                MainActor.assumeIsolated {
                    guard let self, let channel, channel === self.control else { return }
                    self.handleControl(message)
                }
            }
        )
    }

    private func connectionLost() {
        guard phase != .closed, retryTask == nil else { return }
        dropConnection()
        perform(state.disconnected())
    }

    /// 接続を手放す。相手側は切断で押したままのものを離すので、ここでは記録だけ消す。
    private func dropConnection() {
        welcomeTimeout?.cancel()
        welcomeTimeout = nil
        mouseMoves.reset()
        heldInput.removeAll()
        substitutedModifiers = [:]
        commandControlRemapper.reset()
        hostName = nil
        hostStatus = nil
        displays = []
        shownDisplayID = nil
        isLocked = false
        stopVideo()
        let old = control
        control = nil
        old?.cancel()
    }

    private func handleControl(_ message: WireMessage) {
        guard case let .control(message) = message else { return }
        switch message {
        case let .hostBusyBy(deviceName):
            state.hostBusyBy(deviceName: deviceName)
        case .hostBusy:
            welcomeTimeout?.cancel()
            welcomeTimeout = nil
            dropConnection()
            perform(state.hostBusy())
        case .sessionIdleTimeout:
            welcomeTimeout?.cancel()
            welcomeTimeout = nil
            dropConnection()
            state.sessionIdleTimeout()
            syncPhase()
        case let .welcome(name, status):
            welcomeTimeout?.cancel()
            welcomeTimeout = nil
            state.welcomeReceived()
            syncPhase()
            hostName = name
            isLocked = false
            // buildCommit は送らない。相手のメニューに iPad アプリとの不一致と誤って出るため
            updateHostStatus(status)
            startVideoIfNeeded()
        case let .hostStatus(status):
            updateHostStatus(status)
        case let .displays(displays, shownID):
            self.displays = displays
            if shownID != shownDisplayID {
                let isSwitching = shownDisplayID != nil
                shownDisplayID = shownID
                if isSwitching, let video {
                    watchFirstFrame(on: video)
                    send(.requestKeyFrame)
                }
            }
        case let .macScreenLocked(locked):
            isLocked = locked
            if locked {
                // ロック中は入力が届かない。押したままのものを相手側で離す
                releaseHeldInput()
            } else if let video, !isVideoShown {
                watchFirstFrame(on: video)
            }
        default:
            break
        }
    }

    private func updateHostStatus(_ status: HostStatus) {
        if hostStatus?.isWindows != status.isWindows {
            // 接続先の OS が変わったら、押したままの ⌘ (または置き換えた Ctrl) を離してから切り替える
            commandControlRemapper.releaseHeldCommand().forEach(send)
            heldInput.removeKey(usage: 0xE3)
            heldInput.removeKey(usage: 0xE7)
            substitutedModifiers.removeValue(forKey: 0xE3)
        }
        hostStatus = status
        if !status.canControlInput {
            // 操作の許可が無くなったら、押したままのものを相手側で離す
            releaseHeldInput()
        }
        if status.canCaptureScreen {
            startVideoIfNeeded()
        } else {
            // 画面収録の許可がない間は映像が来ない。張り直し続けず、許可されたら状態の通知で再開する
            stopVideo()
        }
    }

    // MARK: - 映像用の接続

    private func startVideoIfNeeded() {
        guard phase == .connected, wantsVideo, video == nil, hostStatus?.canCaptureScreen != false else { return }
        videoRetryTask?.cancel()
        videoRetryTask = nil
        let renderer = renderer
        let channel = MessageChannel(connection: NWConnection(to: host.endpoint, using: .padBridge()), queue: videoQueue)
        video = channel
        let stream = ObjectIdentifier(channel)
        videoQueue.async { renderer.reset(stream: stream) }
        watchFirstFrame(on: channel)
        let size = maxVideoSize()
        let width = size.width > 0 ? size.width : 1920
        let height = size.height > 0 ? size.height : 1080
        let acknowledger = VideoAcknowledger()
        channel.start(
            onStateChange: { [weak self, weak channel] connectionState in
                switch connectionState {
                case .ready:
                    channel?.send(.control(.hello(role: .video, deviceName: "", maxVideoWidth: width, maxVideoHeight: height)))
                case .waiting, .failed, .cancelled:
                    Task { @MainActor in
                        guard let self, let channel, channel === self.video else { return }
                        self.videoLost()
                    }
                default:
                    break
                }
            },
            onMessage: { [weak self, weak channel] message in
                // 描画前に応答を返し、描画時間で相手の送信を待たせない
                if let reply = acknowledger.reply(to: message) {
                    channel?.send(reply)
                }
                guard let update = renderer.handle(message, stream: stream) else { return }
                Task { @MainActor in
                    guard let self, let channel, channel === self.video else { return }
                    switch update {
                    case .needsKeyFrame:
                        self.watchFirstFrame(on: channel)
                        self.send(.requestKeyFrame)
                    case let .showing(size, _, isKeyFrame):
                        guard self.isVideoShown || isKeyFrame else { return }
                        self.videoSize = size
                        self.firstFrameTimeout?.cancel()
                        self.firstFrameTimeout = nil
                        self.isVideoShown = true
                        self.videoRetryDelay = .milliseconds(500)
                    }
                }
            }
        )
    }

    /// 映像だけが開いたまま止まる場合に備える。接続・表示切り替え・デコード再開時だけ待ち、
    /// 通常の静止画のフレーム間隔は制限しない。
    private func watchFirstFrame(on channel: MessageChannel) {
        isVideoShown = false
        firstFrameTimeout?.cancel()
        firstFrameTimeout = Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, let channel, video === channel, !isLocked else { return }
            send(.requestKeyFrame)
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, video === channel, !isLocked else { return }
            videoLost()
        }
    }

    private func stopVideo() {
        firstFrameTimeout?.cancel()
        firstFrameTimeout = nil
        videoRetryTask?.cancel()
        videoRetryTask = nil
        let old = video
        video = nil
        isVideoShown = false
        old?.cancel()
        if old != nil {
            videoQueue.async { [renderer] in renderer.reset(stream: nil) }
        }
    }

    private func videoLost() {
        stopVideo()
        guard phase == .connected, wantsVideo else { return }
        let delay = videoRetryDelay
        videoRetryDelay = min(videoRetryDelay * 2, .seconds(5))
        videoRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.startVideoIfNeeded()
        }
    }
}
