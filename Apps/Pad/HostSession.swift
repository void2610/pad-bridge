import Foundation
import Network
import Observation
import os
import PadBridgeKit
import UIKit

/// 1 台の接続先 (Mac または Windows PC) との接続。操作用と映像用の 2 本の接続を持ち、切断されたら自分で再接続する。
@Observable
final class HostSession {
    enum Phase {
        case connecting
        case connected
        case reconnecting
    }

    let host: DiscoveredHost
    let renderer = VideoRenderer()
    private(set) var phase = Phase.connecting {
        didSet {
            if phase == .connected {
                reachabilityTask?.cancel()
                reachabilityTask = nil
                isUnreachable = false
            } else if oldValue == .connected {
                // 再接続のたびに数え直すと、再接続の間隔 (最大 5 秒) より長く待てないので、接続が切れたときから数える
                watchReachability()
            }
        }
    }
    /// 接続を試みてしばらくたっても接続できない。「接続中…」が続くだけで理由が分からないので、確認すべきことを通知する。
    private(set) var isUnreachable = false
    private(set) var isHostBusy = false
    /// Mac に接続中の端末の名前。届いていれば、この端末に切り替えられる。
    private(set) var busyDeviceName: String?
    private var busyNoticeExpiry: Task<Void, Never>?
    private var reachabilityTask: Task<Void, Never>?
    private(set) var hostStatus: HostStatus?

    /// Windows の Host につないでいる間だけ true。項目が無い古い Mac の Host は Mac として扱う。
    var isWindows: Bool {
        hostStatus?.isWindows == true
    }
    private(set) var videoSize = CGSize.zero
    /// 映像を表示しているか。映像の接続を再確立している間は、前のサイズが残っていても表示していない。
    private(set) var isVideoShown = false
    private(set) var isRecoveringVideo = false
    /// Mac が 2 秒ごとに送る映像の状態と、その間に iPad に届いた映像のフレーム数とデータ量。「接続の状態」に表示する。
    private(set) var videoStats: VideoStats?
    private(set) var receivedRate: (framesPerSecond: Double, megabitsPerSecond: Double)?
    /// Mac との接続経路 (Wi-Fi ネットワークか、Wi-Fi ダイレクトか)。状態が届くたびに読み直す。
    private(set) var route: String?
    private let receiveMeter = ReceiveRateMeter()
    // Mac に要求したフレームレート (fps)。Mac は接続のたびに 60 から始める
    private var requestedFrameRate = PreferredFrameRate.normal
    private var powerObservers: [any NSObjectProtocol] = []
    /// 現在表示している映像に写っている、Mac のディスプレイの範囲。
    private(set) var videoRegion = VideoRegion.full
    // 送信を要求した範囲。再接続したときに要求し直す
    private var requestedRegion = VideoRegion.full
    /// Mac の Typeless が音声入力中か。押した直後は要求した状態を先に表示し、Mac から実際の状態が届いたらそれに合わせる。
    private(set) var isVoiceInputActive = false
    /// iPad のマイクを使えないときの通知。
    private(set) var microphoneNotice: String?
    /// Mac で再生中のオーディオを iPad で再生するか。再生している間、Mac のスピーカーからは出ない。
    /// バックグラウンドに移っている間は Mac で再生する。iPad をしまったまま Mac を開いたときに、Mac が無音のままにならないように。
    private(set) var playsMacAudio = UserDefaults.standard.bool(forKey: HostSession.playsMacAudioKey)
    /// Mac に接続中の、表示可能なディスプレイ。2 台以上あれば、表示するディスプレイを選べる。
    private(set) var displays: [RemoteDisplay] = []
    /// 現在表示している Mac のディスプレイ。
    private(set) var shownDisplayID: UInt32?
    /// Mac の文字入力が英数とかなのどちらか。古い Host からは届かないので nil のままになる。
    private(set) var macInputMode: MacInputMode?
    /// Mac の画面がロックされているか。ロック中は映像が止まり、入力も届かないことがあるので、黒いままの理由を表示する。
    private(set) var isMacScreenLocked = false
    /// Mac の Host のビルド元コミット。「接続の状態」に表示する。古い Host からは届かない。
    private(set) var hostCommit: String?
    /// 表示するディスプレイが切り替わったときや、回線に合わせて画質を変えたときに、短時間だけ表示する通知。Mac が自分で切り替えたときも、何が起きたか分かるように。
    /// 種類ごとに保持し、ディスプレイ切り替えの通知で画質低下の通知が消えないようにする。
    private(set) var notices: [TransientNotice] = []
    private var noticeTasks: [TransientNotice.Kind: Task<Void, Never>] = [:]

    /// iPad のマイクで拾っている音量 (0...1)。画面の再描画ごとに読む値なので、変化を SwiftUI には通知しない。
    @ObservationIgnored var microphoneLevel: Float {
        microphone.level
    }

    private static let logger = Logger(subsystem: "dev.void2610.padbridge.pad", category: "session")
    private static let playsMacAudioKey = "playsMacAudio"
    // 映像の受信とデコードを操作の通信から切り離し、映像が重くても操作が遅れないようにする
    private let videoQueue = DispatchQueue(label: "dev.void2610.padbridge.pad.video")
    private var control: MessageChannel?
    private var video: MessageChannel?
    private var isClosed = false
    private var isForeground = true
    private var isInteractionActive = true
    private var isWaitingForForeground = false
    // iPad から開始した音声入力か。バックグラウンドに移るときに、Mac で直接開始した音声入力まで止めないために保持する
    private var isVoiceInputStartedHere = false
    private let microphone = MicrophoneStreamer()
    private var microphoneRequest = 0
    private var microphoneStopTask: Task<Void, Never>?
    private var retryDelay: Duration = .milliseconds(500)
    private var retryTask: Task<Void, Never>?
    private var welcomeTimeout: Task<Void, Never>?
    private var firstFrameTimeout: Task<Void, Never>?
    private var videoRetryTask: Task<Void, Never>?
    // 映像の再接続の間隔。Mac がキャプチャを開始できないときに、0.5 秒おきに再接続し続けないよう延ばしていく
    private var videoRetryDelay: Duration = .milliseconds(500)
    private(set) var modifierLatch = ModifierLatch()
    private var pointerModifiers = PointerModifierHold()
    private var appSwitcher = AppSwitcher()
    // ハードウェアキーボードの ⌘ を、Windows では Ctrl として送るための置き換え
    private var commandControlRemapper = CommandControlRemapper()
    private var appSwitchCommit: Task<Void, Never>?

    let dock = PadPhoneDock()
    let transfer = PadTransfer()
    private var viewport = CGSize.zero
    private(set) var requestedCanvas: PhoneCanvas?
    private var canvasTask: Task<Void, Never>?
    // 接続先のカーソルを使う場合、映像用の接続が画面一覧の通知を追い越すことがある。
    // 表示先が決まる前に端末の仮のカーソル位置へクリックを送らない。
    var isWaitingForCursorDisplay: Bool {
        isVideoShown && usesHostCursor && shownDisplayID == nil
    }

    var acceptsScreenTouches: Bool {
        isInteractionActive && isVideoShown && !isMacScreenLocked && !isWaitingForCursorDisplay &&
            (!supportsWorkspace || !phoneMode || (phoneReady && canvasTask == nil))
    }

    // 操作と映像は別の接続。画面の作成完了が、回転後の映像より先に届くことがある。
    // 拡大中の切り出し映像は縦横が逆でも正しい。全体表示のときだけ向きを照合する。
    private var hasPreviousOrientation: Bool {
        guard phoneReady, canvasTask == nil, let canvas = requestedCanvas, videoRegion.isFull else { return false }
        return (canvas.width > canvas.height && videoSize.width < videoSize.height) ||
            (canvas.width < canvas.height && videoSize.width > videoSize.height)
    }
    private(set) var fullScreenApp = false
    private(set) var phoneReady = false
    private(set) var phoneMode = false
    private var hasChosenInitialDisplay = false
    private(set) var moreSpace = UserDefaults.standard.bool(forKey: "phoneMoreSpace")
    /// iPad でも初回から入力欄の通知を受け取る。明示的にオフにした端末では設定を優先する。
    private(set) var automaticKeyboard = enabledByDefault("automaticKeyboard")
    /// 同じ入力欄をタップし直しても、手動で閉じたキーボードをもう一度開ける。
    private(set) var keyboardRequest = 0
    /// 入力内容は扱わない。クリックした場所だけをキーボード表示中の目印にする。
    @ObservationIgnored private var focusSequence: UInt64 = 0
    @ObservationIgnored private var waitingForSequence: UInt64?
    @ObservationIgnored private var pendingTextPoint: NormalizedPoint?
    @ObservationIgnored private var pressedTextPoint: NormalizedPoint?
    private(set) var inputPoint: NormalizedPoint?
    private(set) var keepsInputVisible = enabledByDefault("keepsInputVisible")
    private(set) var touchMode = TouchInterpreter.Mode(rawValue: UserDefaults.standard.string(forKey: "touchMode") ?? "") ?? .scroll
    private(set) var hostCursor: NormalizedPoint?
    @ObservationIgnored private var trackedDisplay: UInt32?
    @ObservationIgnored private var cursorPressed = false
    @ObservationIgnored private var awaitingCursorFocus = false
    private(set) var zoomReset = 0
    private(set) var savesBandwidth = UserDefaults.standard.bool(forKey: "savesBandwidth")

    var usesHostCursor: Bool {
        touchMode == .trackpad && hostStatus?.supportsTrackpad == true && !isWindows
    }

    private func updateCursorTracking() {
        let display = usesHostCursor && isInteractionActive && phase == .connected && !isMacScreenLocked ? shownDisplayID : nil
        guard trackedDisplay != display else { return }
        if let old = trackedDisplay { send(.trackpad(displayID: old, event: .observe(false))) }
        hostCursor = nil
        trackedDisplay = display
        if let display { send(.trackpad(displayID: display, event: .observe(true))) }
    }

    func fitVideo() {
        zoomReset &+= 1
        requestVideoRegion(.full)
    }

    func setSavesBandwidth(_ enabled: Bool) {
        savesBandwidth = enabled
        UserDefaults.standard.set(enabled, forKey: "savesBandwidth")
        requestFrameRateIfChanged()
    }

    // bool(forKey:) は設定画面の Bool と起動引数の YES / NO の両方を解釈できる。
    private static func enabledByDefault(_ key: String) -> Bool {
        let defaults = UserDefaults.standard
        return defaults.object(forKey: key) == nil || defaults.bool(forKey: key)
    }

    func setTouchMode(_ mode: TouchInterpreter.Mode, showHint: Bool = true) {
        guard mode != touchMode else { return }
        cancelPendingClick()
        if mode == .trackpad { UserDefaults.standard.set(touchMode.rawValue, forKey: "directTouchMode") }
        touchMode = mode
        updateCursorTracking()
        UserDefaults.standard.set(mode.rawValue, forKey: "touchMode")
        if showHint, Self.enabledByDefault("showModeHint") {
            showNotice(TransientNotice(kind: .touchMode, text: mode.hint, systemImage: mode.symbol))
        }
    }

    func toggleTrackpad() {
        let direct = UserDefaults.standard.string(forKey: "directTouchMode") == TouchInterpreter.Mode.drag.rawValue
            ? TouchInterpreter.Mode.drag : .scroll
        setTouchMode(touchMode == .trackpad ? direct : .trackpad)
    }

    func setKeepsInputVisible(_ enabled: Bool) {
        keepsInputVisible = enabled
        UserDefaults.standard.set(enabled, forKey: "keepsInputVisible")
    }

    // 長押しのリピートや非同期のペーストを、入力先が変わったあとまで持ち越さない。
    @ObservationIgnored private var inputGeneration: UInt64 = 0
    var activeInputGeneration: UInt64? {
        guard phase == .connected, !isClosed, isInteractionActive, !isMacScreenLocked else { return nil }
        return inputGeneration
    }

    private func beginClick() {
        cancelPendingClick()
        guard hostStatus?.supportsFocusSequence == true else { return }
        focusSequence &+= 1
        waitingForSequence = focusSequence
        // 判定結果だけを待つ。押下と解放は応答を待たず、続けて送る。
        send(.textFocusSequence(focusSequence))
    }

    func cancelPendingClick() {
        waitingForSequence = nil
        cursorPressed = false
        awaitingCursorFocus = false
        pressedTextPoint = nil
        pendingTextPoint = nil
    }

    func resetInputPoint() {
        inputGeneration &+= 1
        cancelPendingClick()
        inputPoint = nil
    }

    var supportsWorkspace: Bool {
        phase == .connected && !isWindows && hostStatus?.supportsWorkspace == true && !isMacScreenLocked
    }

    var showsDock: Bool {
        supportsWorkspace && phoneMode && !fullScreenApp
    }

    init(host: DiscoveredHost) {
        self.host = host
        dock.send = { [weak self] message in
            guard let self, supportsWorkspace, phoneMode else { return }
            if case .activate = message { resetInputPoint() }
            send(.phoneDock(message))
        }
        transfer.send = { [weak self] message in
            guard let self, supportsWorkspace else { return }
            send(.transfer(message))
        }
    }

    func setPhoneMode(_ enabled: Bool) {
        guard enabled != phoneMode else { return }
        let leavingPhoneDisplay = phoneReady
        resetInputPoint()
        phoneMode = enabled
        phoneReady = false
        fullScreenApp = false
        cancelCanvasRequest()
        if enabled {
            updateCanvas()
        } else {
            dock.reset()
            if leavingPhoneDisplay, let video { watchFirstFrame(on: video) }
            if supportsWorkspace { send(.phoneDisplay(nil)) }
        }
    }

    func setMoreSpace(_ enabled: Bool) {
        moreSpace = enabled
        UserDefaults.standard.set(enabled, forKey: "phoneMoreSpace")
        updateCanvas()
    }

    func setAutomaticKeyboard(_ enabled: Bool) {
        resetInputPoint()
        automaticKeyboard = enabled
        UserDefaults.standard.set(enabled, forKey: "automaticKeyboard")
        if supportsWorkspace { send(.observeTextFocus(enabled)) }
    }

    func setViewport(_ size: CGSize) {
        viewport = size
        updateCanvas()
    }

    private func updateCanvas() {
        guard supportsWorkspace, phoneMode, isForeground,
              let canvas = PhoneCanvas(viewport: viewport, moreSpace: moreSpace), canvas != requestedCanvas else { return }
        canvasTask?.cancel()
        requestedCanvas = canvas
        requestedRegion = .full
        // Dock やセーフエリアが反映される前の一時的なサイズで画面を作らせない。
        canvasTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.send(.videoRegion(.full))
            // Host の登録待ちは通常最大約 3 秒。応答が来なければ一度だけ同じサイズを再要求する。
            for _ in 0 ..< 2 {
                guard let self, supportsWorkspace, isForeground, requestedCanvas == canvas else { return }
                send(.phoneDisplay(canvas))
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
            }
            self?.returnToMirroring()
        }
    }

    private func cancelCanvasRequest() {
        canvasTask?.cancel()
        canvasTask = nil
        requestedCanvas = nil
    }

    private func returnToMirroring() {
        setPhoneMode(false)
        showNotice(TransientNotice(kind: .workspace, text: "専用画面を作成できないため、ミラーリングに戻りました。", systemImage: "display.trianglebadge.exclamationmark"), for: .seconds(5))
    }

    private func resetWorkspace() {
        resetInputPoint()
        trackedDisplay = nil
        hostCursor = nil
        phoneReady = false
        cancelCanvasRequest()
        fullScreenApp = false
        transfer.reset()
        dock.reset()
    }

    private func resumeWorkspace() {
        updateCursorTracking()
        guard supportsWorkspace else { return }
        if automaticKeyboard { send(.observeTextFocus(true)) }
        updateCanvas()
    }

    private func watchReachability() {
        reachabilityTask?.cancel()
        reachabilityTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, phase != .connected else { return }
            isUnreachable = true
        }
    }

    func start() {
        watchReachability()
        // 低電力モードや本体の発熱状態が変わったら、受信したい映像のフレームレートを要求し直す
        powerObservers = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestFrameRateIfChanged() }
            }
        }
        connectControl()
    }

    func send(_ message: ControlMessage) {
        control?.send(.control(message))
    }

    /// ハードウェアキーボードのキー。Windows では ⌘ を Ctrl として送る
    /// (画面上のキーのバーの Win や Windows のショートカットは send でそのまま Win として送る)。
    func sendHardwareKey(_ message: ControlMessage) {
        send(commandControlRemapper.map(message, isWindows: isWindows))
    }

    /// Host の状態を受け取る。接続先の OS が変わったら、押したままの ⌘ や
    /// アプリ切替の修飾キーを離してから切り替える (押しっぱなしにしない)。
    private func updateHostStatus(_ status: HostStatus) {
        if hostStatus?.isWindows != status.isWindows {
            commandControlRemapper.releaseHeldCommand().forEach(send)
            commitAppSwitch()
            if status.isWindows {
                // マイクと Typeless、PC のサウンドの再生は Windows の Host が対応していない
                stopVoiceInputStartedHere()
                stopMicrophone()
            }
        }
        hostStatus = status
    }

    private func resetModifiers() {
        modifierLatch = ModifierLatch()
        pointerModifiers = PointerModifierHold()
        commandControlRemapper.reset()
    }

    func toggleModifier(_ modifier: KeyModifiers) {
        modifierLatch.tap(modifier, at: ProcessInfo.processInfo.systemUptime)
    }

    /// バーのキーを押す。バーの修飾キーが有効なら一緒に押す。
    func tapKey(usage: Int) {
        tapKey(usage: usage, modifiers: modifierLatch.active)
        modifierLatch.consume()
    }

    /// バーの修飾キーの状態を使わず、渡した修飾キーで押す。リピート時に使う。
    func tapKey(usage: Int, modifiers: KeyModifiers) {
        RemoteKeys.withModifiers(modifiers, RemoteKeys.tap(usage: usage)).forEach(send)
    }

    /// ソフトウェアキーボードで入力した文字を、そのまま Mac に送る。
    func typeText(_ text: String) {
        guard !text.isEmpty else { return }
        RemoteKeys.typed(text, modifiers: modifierLatch.active).forEach(send)
        modifierLatch.consume()
    }

    /// 画面のタッチによるクリックやドラッグに、バーの修飾キーを適用して送る。
    func sendPointer(_ messages: [ControlMessage]) {
        // ロック・非アクティブ時の解放は releaseHeldInput に任せる。
        // あとから UIKit のキャンセルが届いても、ボタンを二度離さない。
        guard phase == .connected, isInteractionActive, !isMacScreenLocked else { return }
        // 手動キーボードでも、読み込み中のペーストを次のクリック先へ送らない。
        if messages.contains(where: {
            switch $0 {
            case .mouseButton(_, true, _), .trackpad(_, .button(_, true, _)): true
            default: false
            }
        }) { inputGeneration &+= 1 }
        if supportsWorkspace, automaticKeyboard {
            for message in messages {
                // Host はボタンを離すたびに入力欄を調べる。ドラッグや中断で勝手に開かないよう、
                // 同じ場所で押して離した場合だけ結果を受け取る。
                switch message {
                case .trackpad(_, .button(.left, true, _)):
                    beginClick()
                    cursorPressed = true
                case .trackpad(_, .button(.left, false, _)):
                    awaitingCursorFocus = cursorPressed
                    cursorPressed = false
                case .trackpad(_, .motion), .trackpad(_, .button), .trackpad(_, .scroll):
                    cancelPendingClick()
                case let .mouseButton(.left, true, point):
                    beginClick()
                    pressedTextPoint = point
                case let .mouseButton(.left, false, point):
                    pendingTextPoint = pressedTextPoint == point ? point : nil
                    pressedTextPoint = nil
                case let .mouseMove(point):
                    if point != pressedTextPoint { pressedTextPoint = nil }
                case .mouseButton, .scroll:
                    cancelPendingClick()
                default: break
                }
            }
        }
        let wrapped = pointerModifiers.wrap(messages, modifiers: modifierLatch.active)
        wrapped.messages.forEach(send)
        if wrapped.didUseModifiers {
            modifierLatch.consume()
        }
    }

    /// 拡大中は、表示範囲だけを Mac の解像度で送ってもらう。
    func requestVideoRegion(_ region: VideoRegion) {
        guard region != requestedRegion else { return }
        requestedRegion = region
        send(.videoRegion(region))
    }

    func selectDisplay(_ id: UInt32) {
        // 再接続中は Mac に届かないので、表示だけ先に切り替えない
        guard phase == .connected, id != shownDisplayID else { return }
        send(.selectDisplay(id: id))
        showDisplay(id)
    }

    /// 最前面のウィンドウをこのディスプレイへ移す。移せたら Mac がそのディスプレイを表示する。
    func moveFrontWindow(to id: UInt32) {
        guard phase == .connected else { return }
        send(.moveFrontWindow(toDisplay: id))
    }

    private func showDisplay(_ id: UInt32) {
        guard id != shownDisplayID else { return }
        resetInputPoint()
        let isSwitching = shownDisplayID != nil
        shownDisplayID = id
        updateCursorTracking()
        guard isSwitching else { return }
        // 前のディスプレイで拡大していた範囲は、別のディスプレイでは意味がない。切り替え前に要求した範囲が後から届いても、全体に戻させる
        requestedRegion = .full
        send(.videoRegion(.full))
        // ミラーと専用画面が同じ向きでも、前の画面の座標で次の画面を押さない。
        // 新しい映像が切替通知を追い越した場合にも、静止画のまま待ち続けない。
        if let video {
            watchFirstFrame(on: video)
            send(.requestKeyFrame)
        }
        if !phoneMode { announceDisplay(id) }
    }

    private func announceDisplay(_ id: UInt32) {
        guard let display = displays.first(where: { $0.id == id }) else { return }
        showNotice(TransientNotice(kind: .display, text: "\(display.label) を表示中", systemImage: "display"))
    }

    private func showNotice(_ notice: TransientNotice, for duration: Duration = .seconds(2)) {
        if let index = notices.firstIndex(where: { $0.kind == notice.kind }) {
            notices[index] = notice
        } else {
            notices.append(notice)
        }
        noticeTasks[notice.kind]?.cancel()
        noticeTasks[notice.kind] = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.notices.removeAll { $0.kind == notice.kind }
        }
    }

    /// 低電力モードのときや本体が高温のときは、フレームレートを半分にしてもらい、デコードと描画の電力消費と発熱を抑える。
    private func requestFrameRateIfChanged() {
        let rate = PreferredFrameRate.choose(
            isLowPowerMode: savesBandwidth || ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalState: ProcessInfo.processInfo.thermalState, current: requestedFrameRate
        )
        guard rate != requestedFrameRate, phase == .connected else { return }
        requestedFrameRate = rate
        send(.videoFrameRate(rate))
    }

    /// 映像を止めたら、前の映像の状態を表示したままにしない。
    private func clearVideoStats() {
        videoStats = nil
        receivedRate = nil
        route = nil
        receiveMeter.reset()
    }

    private func clearNotices() {
        noticeTasks.values.forEach { $0.cancel() }
        noticeTasks = [:]
        notices = []
    }

    func setPlaysMacAudio(_ isEnabled: Bool) {
        playsMacAudio = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: Self.playsMacAudioKey)
        updateMacAudio()
    }

    private func updateMacAudio() {
        // Windows の Host は PC のサウンドの再生に対応していない
        let isEnabled = playsMacAudio && isForeground && !isWindows
        if isEnabled {
            sendMacAudioCodec()
        }
        send(.macAudio(isEnabled: isEnabled))
        if !isEnabled {
            BackgroundAudio.shared.macAudio.reset()
            if isForeground, !microphone.isRunning { BackgroundAudio.shared.stop() }
        }
    }

    /// Mac のオーディオを Opus で送ってもらう。無圧縮だと約 1.5 Mbps になり、遅い回線では映像の帯域を圧迫する。
    private func sendMacAudioCodec() {
        BackgroundAudio.shared.start()
        send(.macAudioCodec(BackgroundAudio.shared.macAudio.canDecodeOpus ? .opus : .pcm))
    }

    func swipeDesktop(_ direction: TouchInterpreter.SwipeDirection) {
        send(.desktopSwipe(direction))
    }

    /// iPadOS が先に受け取って Mac に届かないショートカットを、「…」から送る。
    func sendShortcut(usage: Int, modifiers: KeyModifiers) {
        RemoteKeys.withModifiers(modifiers, RemoteKeys.tap(usage: usage)).forEach(send)
    }

    func showDock() {
        if phoneMode, supportsWorkspace {
            // フルスクリーン中も下端スワイプでアプリを選び直せる。
            fullScreenApp = false
            return
        }
        send(.showDock)
    }

    /// Command+Tab (Windows では Alt+Tab) のアプリ切り替え。タップのたびに次のアプリへ進み、1 秒タップがなければ確定する。
    func switchApp() {
        appSwitcher.tap(at: ProcessInfo.processInfo.systemUptime, isWindows: isWindows).forEach(send)
        appSwitchCommit?.cancel()
        appSwitchCommit = Task { [weak self] in
            try? await Task.sleep(for: .seconds(AppSwitcher.commitDelay))
            guard let self, !Task.isCancelled else { return }
            appSwitcher.commitIfDue(at: ProcessInfo.processInfo.systemUptime).forEach(send)
        }
    }

    private func commitAppSwitch() {
        appSwitchCommit?.cancel()
        appSwitchCommit = nil
        appSwitcher.commit().forEach(send)
    }

    /// Mac の Typeless で音声入力を開始する (true) か、終了する (false)。
    /// 開始時は iPad のマイク音声を Mac へ送り始めてから、Typeless を起動する。Mac は蓋を閉じると内蔵マイクが使えないため。
    func setVoiceInput(_ isActive: Bool) {
        // Windows の Host はマイクと Typeless に対応していない
        guard !isWindows, isVoiceInputActive != isActive else { return }
        isVoiceInputActive = isActive
        isVoiceInputStartedHere = isActive
        if isActive {
            startMicrophone()
        } else {
            send(.voiceInput(isActive: false))
            // Mac が Typeless を停止したら通知が来て停止する。来なかったときのために、少し待ってからも停止する
            microphoneStopTask?.cancel()
            microphoneStopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.stopMicrophone()
            }
        }
    }

    private func startMicrophone() {
        microphoneStopTask?.cancel()
        microphoneRequest &+= 1
        let request = microphoneRequest
        microphone.requestPermission { [weak self] permission in
            guard let self, microphoneRequest == request, isVoiceInputActive, isVoiceInputStartedHere else { return }
            switch permission {
            case .granted:
                microphoneNotice = nil
                if !microphone.isRunning, let channel = control {
                    // デバイスの準備を待つ間に指を離したり接続先が変わったら開始しない。
                    BackgroundAudio.shared.start(needsMicrophone: true) { [weak self, weak channel] in
                        guard let self, let channel, channel === control, microphoneRequest == request,
                              isVoiceInputActive, isVoiceInputStartedHere else { return }
                        captureMicrophone(on: channel)
                        send(.voiceInput(isActive: true))
                    }
                    return
                }
            case .denied:
                microphoneNotice = "Mac のマイクで音声入力します。この端末のマイクを使うには、設定の「PadBridge」でマイクを許可してください。"
            }
            send(.voiceInput(isActive: true))
        }
    }

    private func captureMicrophone(on channel: MessageChannel) {
        // Tailscale の中継などの細い回線でも、無圧縮の 768 kbps が映像の帯域を食わないように
        if hostStatus?.acceptsOpusMicrophone == true, let encoder = OpusEncoder.padMicrophone() {
            microphone.start { samples in encoder.encode(samples).forEach { channel.send(.audioOpus($0)) } }
        } else {
            microphone.start { samples in channel.send(.audio(samples)) }
        }
        // iPad のスピーカーで再生した Mac のオーディオを、マイクから Typeless に入れない
        BackgroundAudio.shared.macAudio.setSuppressed(microphone.isRunning)
        if !microphone.isRunning {
            // 電話のあとや、ほかのアプリがマイクを使っているときは開始できない。黙って Mac の無音を音声入力させない
            microphoneNotice = "この端末のマイクを開始できなかったため、Mac のマイクで音声入力します。"
        }
    }

    private func stopMicrophone() {
        microphoneStopTask?.cancel()
        microphoneStopTask = nil
        microphoneRequest &+= 1
        microphone.stop()
        BackgroundAudio.shared.macAudio.setSuppressed(false)
        if isForeground, !playsMacAudio || isWindows {
            BackgroundAudio.shared.stop()
        } else {
            BackgroundAudio.shared.finishRecording()
        }
    }

    func close() {
        resetWorkspace()
        powerObservers.forEach(NotificationCenter.default.removeObserver)
        powerObservers = []
        commitAppSwitch()
        stopVoiceInputStartedHere()
        stopMicrophone()
        isClosed = true
        retryTask?.cancel()
        videoRetryTask?.cancel()
        // 次に接続したセッションのマイクや「届かない」の表示に、前のセッションの予約が影響しないように
        microphoneStopTask?.cancel()
        reachabilityTask?.cancel()
        busyNoticeExpiry?.cancel()
        replaceControl(with: nil)
        stopVideo()
        clearNotices()
        // 次に接続したときに、前の接続で溜まった Mac のオーディオが再生されないように
        BackgroundAudio.shared.macAudio.reset()
        BackgroundAudio.shared.stop()
    }

    /// 確認中に接続先が空いたり、使用中の端末名が変わったりしたら古い確認は使わない。
    func takeOver(from deviceName: String) {
        guard !isClosed, isForeground, isHostBusy, busyDeviceName == deviceName else { return }
        retryTask?.cancel()
        retryTask = nil
        connectControl(takingOver: true)
    }

    /// 画面を開くときには音声ハードウェアの準備を待たない。バックグラウンドへ
    /// 移るときは、まだアプリが前面にいる inactive の段階でセッションを確保する。
    func resignActive() {
        // ホームへ戻る途中やコントロールセンターを開いた時点でカーソルの通知を止める。
        isInteractionActive = false
        inputGeneration &+= 1
        cancelPendingClick()
        updateCursorTracking()
        commitAppSwitch()
        resetModifiers()
        send(.releaseHeldInput)
        if isForeground, phase == .connected, !isClosed { BackgroundAudio.shared.prepareForBackground() }
    }

    /// バックグラウンドに移っている間は操作用の接続だけ保ち、映像は止めてバッテリーと通信量を抑える。
    func setForeground(_ isForeground: Bool) {
        self.isForeground = isForeground
        isInteractionActive = isForeground
        updateCursorTracking()
        if isForeground {
            BackgroundAudio.shared.cancelHandoff()
        } else {
            if phase == .connected, !isClosed { BackgroundAudio.shared.keepConnectionAlive() }
            resetInputPoint()
            if canvasTask != nil { cancelCanvasRequest() }
        }
        if !isForeground, transfer.isBusy { transfer.cancel() }
        if playsMacAudio {
            updateMacAudio()
        }
        if isForeground, isWaitingForForeground {
            isWaitingForForeground = false
            watchReachability()
            retryDelay = .milliseconds(500)
            connectControl()
        } else if isForeground {
            if playsMacAudio && !isWindows || microphone.isRunning {
                BackgroundAudio.shared.resumeIfNeeded()
            } else {
                BackgroundAudio.shared.stop()
            }
            startVideoIfNeeded()
            updateCanvas()
        } else {
            // iPadOS に奪われて離した通知が届かなかったキーやボタンを、接続先に押したまま残さない
            send(.releaseHeldInput)
            resetModifiers()
            // 押しっぱなしのままバックグラウンドに移ると、Mac の Typeless が音声入力し続けてしまう
            stopVoiceInputStartedHere()
            stopMicrophone()
            commitAppSwitch()
            stopVideo()
        }
    }

    private func stopVoiceInputStartedHere() {
        if isVoiceInputStartedHere {
            setVoiceInput(false)
        }
    }

    // MARK: - 操作用の接続

    private func connectControl(takingOver: Bool = false) {
        let channel = MessageChannel(connection: NWConnection(to: host.endpoint, using: .padBridge()), queue: .main)
        replaceControl(with: channel)
        // TCP が開いたまま Host が応答しないと、keepalive だけでは検知できない。
        welcomeTimeout = Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, let channel, control === channel else { return }
            connectionLost()
        }
        channel.start(
            onStateChange: { [weak self, weak channel] state in
                MainActor.assumeIsolated {
                    guard let self, let channel, channel === self.control else { return }
                    self.controlStateChanged(state, takingOver: takingOver)
                }
            },
            onMessage: { [weak self, weak channel] message in
                MainActor.assumeIsolated {
                    // 再接続したあとに、前の接続から遅れて届いたものを接続済みとして扱わない
                    guard let self, let channel, channel === self.control else { return }
                    self.handleControl(message)
                }
            }
        )
    }

    private func replaceControl(with channel: MessageChannel?) {
        welcomeTimeout?.cancel()
        welcomeTimeout = nil
        let old = control
        control = channel
        old?.cancel()
    }

    private func controlStateChanged(_ state: NWConnection.State, takingOver: Bool) {
        switch state {
        case .ready:
            let deviceName = UIDevice.current.name
            send(takingOver ? .takeOver(deviceName: deviceName) : .hello(role: .control, deviceName: deviceName, maxVideoWidth: 0, maxVideoHeight: 0))
        case let .waiting(error), let .failed(error):
            Self.logger.info("接続できない: \(error, privacy: .public)")
            connectionLost()
        case .cancelled:
            connectionLost()
        default:
            break
        }
    }

    private func connectionLost() {
        guard !isClosed, retryTask == nil else { return }
        dropConnection()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, .seconds(5))
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            retryTask = nil
            connectControl()
        }
    }

    /// バックグラウンドにいる間に接続を手放した。フォアグラウンドに戻るまで再接続しない。
    private func waitForForeground() {
        isWaitingForForeground = true
        dropConnection()
        // アプリを動かし続けるための再生なので、保つ接続が無い間は要らない
        BackgroundAudio.shared.stop()
        // 戻った直後に、離れていた間の時間で「接続できません」を表示しない
        reachabilityTask?.cancel()
        isUnreachable = false
    }

    private func dropConnection() {
        resetWorkspace()
        // 接続が切れた時点で Mac 側は iPad が開始した音声入力を停止する。再接続したら Mac から実際の状態が届く
        isVoiceInputActive = false
        isVoiceInputStartedHere = false
        // 再接続するまで Mac の文字入力の状態は分からない。再接続すると Mac から届く
        macInputMode = nil
        // 接続先が押していたキーを解除する。次の接続に遅延した ⌘Tab のキーアップを送らない。
        appSwitchCommit?.cancel()
        appSwitchCommit = nil
        appSwitcher = AppSwitcher()
        resetModifiers()
        // 再接続先の displays を待つ。以前の仮想画面に対する observe を先送りしない。
        shownDisplayID = nil
        displays = []
        hostCommit = nil
        hostStatus = nil
        isMacScreenLocked = false
        stopMicrophone()
        replaceControl(with: nil)
        stopVideo()
        phase = .reconnecting
    }

    private func handleControl(_ message: WireMessage) {
        switch message {
        case let .macAudio(samples):
            // 切断後 (バックグラウンドに移ったあと) も、送信途中のオーディオが少し届く。再生すると停止したはずの音が再び出るので破棄する
            if playsMacAudio, isForeground, !isWindows {
                BackgroundAudio.shared.macAudio.feed(samples)
            }
            return
        case let .macAudioOpus(packet):
            if playsMacAudio, isForeground, !isWindows {
                BackgroundAudio.shared.macAudio.feedOpus(packet)
            }
            return
        default:
            break
        }
        guard case let .control(message) = message else { return }
        switch message {
        case let .hostBusyBy(deviceName):
            busyDeviceName = deviceName
        case .hostBusy:
            // 使っていない端末が再接続を試し続けると、使用中の端末の回線が切れた隙に接続を奪う
            guard isForeground else {
                waitForForeground()
                break
            }
            isHostBusy = true
            busyNoticeExpiry?.cancel()
            // 最大 5 秒間隔の再接続中も表示を維持する。ただし Host が見えなくなれば
            // 古い「使用中」を残さず、通常の接続エラーに戻す。
            busyNoticeExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(12))
                guard let self, !Task.isCancelled else { return }
                isHostBusy = false
                busyDeviceName = nil
            }
            connectionLost()
        case .sessionIdleTimeout:
            if isForeground {
                connectionLost()
            } else {
                waitForForeground()
            }
        case let .welcome(_, status):
            welcomeTimeout?.cancel()
            welcomeTimeout = nil
            isHostBusy = false
            busyDeviceName = nil
            busyNoticeExpiry?.cancel()
            busyNoticeExpiry = nil
            // ロックされていれば、続けて Mac が通知する
            isMacScreenLocked = false
            if let commit = BuildCommit.current() {
                send(.buildCommit(commit))
            }
            // 接続しただけでは戻さない。接続直後に Mac に切断されることが続くときに、0.5 秒おきに再接続し続けないように
            retryDelay = .milliseconds(500)
            updateHostStatus(status)
            phase = .connected
            // 再接続では直前の表示を保つ。未対応の Host に仮想画面の要求を送らない。
            if !hasChosenInitialDisplay {
                hasChosenInitialDisplay = true
                phoneMode = status.supportsWorkspace == true && !status.isWindows &&
                    UserDefaults.standard.bool(forKey: "startInPhoneMode")
            }
            resumeWorkspace()
            // Mac は接続のたびにディスプレイ全体から始めるので、拡大していれば要求し直す
            if !requestedRegion.isFull {
                send(.videoRegion(requestedRegion))
            }
            if playsMacAudio, isForeground, !isWindows {
                sendMacAudioCodec()
                send(.macAudio(isEnabled: true))
            }
            requestedFrameRate = PreferredFrameRate.normal
            requestFrameRateIfChanged()
            startVideoIfNeeded()
        case let .hostStatus(status):
            updateHostStatus(status)
            updateCursorTracking()
        case let .displays(displays, shownID):
            self.displays = displays
            showDisplay(shownID)
        case let .macInputMode(mode):
            macInputMode = mode
        case let .macScreenLocked(isLocked):
            isMacScreenLocked = isLocked
            if isLocked {
                // 操作バーが消える前に、この端末で開始した音声入力だけを終了する。
                stopVoiceInputStartedHere()
                // ロック中は接続先の停止通知を待たずに録音を止める。
                if microphone.isRunning { stopMicrophone() }
                commitAppSwitch()
                // 修飾キーを押している途中のドラッグも、Mac 側でキーとボタンを一緒に離す。
                send(.releaseHeldInput)
                resetModifiers()
                resetWorkspace()
            } else {
                resumeWorkspace()
                if let video, !isVideoShown { watchFirstFrame(on: video) }
            }
        case let .phoneDisplayResult(canvas, available):
            guard requestedCanvas == canvas else { return }
            canvasTask?.cancel()
            canvasTask = nil
            if available {
                phoneReady = true
                if hasPreviousOrientation, let video { watchFirstFrame(on: video) }
            } else {
                returnToMirroring()
            }
        case let .phoneFullScreen(full):
            if phoneMode { fullScreenApp = full }
        case let .phoneDock(event):
            guard supportsWorkspace, phoneMode else { return }
            let previous = dock.frontmost
            dock.receive(event)
            // Mac 側で切り替わったときも、前のアプリのクリック判定を受け取らない。
            if previous != dock.frontmost { resetInputPoint() }
        case let .transfer(event):
            if supportsWorkspace { transfer.receive(event) }
        case let .trackpad(display, event):
            guard display == trackedDisplay, usesHostCursor else { return }
            switch event {
            case let .position(point):
                hostCursor = point
            case .outsideView:
                showNotice(TransientNotice(kind: .touchMode, text: "カーソルが画面外です。指を滑らせると戻ります。", systemImage: "cursorarrow.motionlines"))
            case let .focus(point):
                guard waitingForSequence == nil, awaitingCursorFocus, automaticKeyboard, isInteractionActive, supportsWorkspace else { return }
                awaitingCursorFocus = false
                inputPoint = point
                if point != nil { keyboardRequest &+= 1 }
            default: break
            }
        case let .textFocusSequence(number):
            if number == waitingForSequence { waitingForSequence = nil }
        case let .editableFocus(editable):
            guard waitingForSequence == nil, supportsWorkspace, isInteractionActive, automaticKeyboard, let point = pendingTextPoint else { return }
            pendingTextPoint = nil
            if editable {
                inputPoint = point
                keyboardRequest &+= 1
            } else {
                inputPoint = nil
            }
        case let .buildCommit(hostCommit):
            self.hostCommit = hostCommit
        case let .videoStats(stats):
            // 映像を止めた直後に届いた分で、止める前の状態を再表示しない
            guard video != nil else { break }
            videoStats = stats
            receivedRate = receiveMeter.take(at: ProcessInfo.processInfo.systemUptime)
            route = control?.connection.currentPath?.availableInterfaces.first.map { ConnectionRoute.label(interfaceName: $0.name, type: $0.type) }
        case let .videoQuality(isReduced):
            // 映像がぼやけたり元に戻ったりした理由が分かるように
            let notice = isReduced
                ? TransientNotice(kind: .quality, text: "回線が遅いため、画質を下げています", systemImage: "wifi.exclamationmark")
                : TransientNotice(kind: .quality, text: "画質を戻しました", systemImage: "wifi")
            showNotice(notice, for: .seconds(3))
        case let .voiceInputState(isActive):
            isVoiceInputActive = isActive
            if !isActive {
                isVoiceInputStartedHere = false
                stopMicrophone()
            }
        default:
            break
        }
    }

    // MARK: - 映像用の接続

    private func startVideoIfNeeded() {
        guard phase == .connected, isForeground, video == nil, !isClosed else { return }
        videoRetryTask?.cancel()
        let renderer = renderer
        videoRegion = .full
        let channel = MessageChannel(connection: NWConnection(to: host.endpoint, using: .padBridge()), queue: videoQueue)
        video = channel
        let stream = ObjectIdentifier(channel)
        videoQueue.async { renderer.reset(stream: stream) }
        watchFirstFrame(on: channel)
        let size = Self.maxVideoSize()
        let acknowledger = VideoAcknowledger()
        let receiveMeter = receiveMeter
        channel.start(
            onStateChange: { [weak self, weak channel] state in
                switch state {
                case .ready:
                    channel?.send(.control(.hello(role: .video, deviceName: "", maxVideoWidth: size.width, maxVideoHeight: size.height)))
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
                // 描画前に応答を返し、描画時間で Mac の送信を待たせない
                if let reply = acknowledger.reply(to: message) {
                    channel?.send(reply)
                }
                if case let .videoFrame(frame) = message {
                    receiveMeter.record(bytes: frame.data.count, at: ProcessInfo.processInfo.systemUptime)
                }
                guard let update = renderer.handle(message, stream: stream) else { return }
                Task { @MainActor in
                    guard let self, let channel, channel === self.video else { return }
                    switch update {
                    case .needsKeyFrame:
                        self.watchFirstFrame(on: channel)
                        self.send(.requestKeyFrame)
                    case let .showing(size, region, isKeyFrame):
                        guard self.isVideoShown || isKeyFrame else { return }
                        self.videoSize = size
                        self.videoRegion = region
                        if self.hasPreviousOrientation {
                            if self.isVideoShown { self.watchFirstFrame(on: channel) }
                            return
                        }
                        self.firstFrameTimeout?.cancel()
                        self.firstFrameTimeout = nil
                        self.isRecoveringVideo = false
                        self.isVideoShown = true
                        self.videoRetryDelay = .milliseconds(500)
                    }
                }
            }
        )
    }

    /// 操作の接続を保ったまま、映像だけが開いたまま止まる場合に備える。
    /// 接続・画面の切り替え・回転・デコード再開時だけ待ち、通常の静止画のフレーム間隔は制限しない。
    private func watchFirstFrame(on channel: MessageChannel) {
        isVideoShown = false
        firstFrameTimeout?.cancel()
        firstFrameTimeout = Task { [weak self, weak channel] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, let channel, video === channel, !isMacScreenLocked else { return }
            isRecoveringVideo = true
            send(.requestKeyFrame)
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, video === channel, !isMacScreenLocked else { return }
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
        isRecoveringVideo = false
        clearVideoStats()
        old?.cancel()
        if old != nil {
            videoQueue.async { [renderer] in renderer.reset(stream: nil) }
        }
    }

    private func videoLost() {
        stopVideo()
        isRecoveringVideo = true
        let delay = videoRetryDelay
        videoRetryDelay = min(videoRetryDelay * 2, .seconds(5))
        videoRetryTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.startVideoIfNeeded()
        }
    }

    /// 横向きにしたときのディスプレイの画素数。Mac はこれに収まるサイズでディスプレイをキャプチャする。
    private static func maxVideoSize() -> (width: Int, height: Int) {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        let bounds = screen?.nativeBounds ?? CGRect(x: 0, y: 0, width: 2048, height: 2732)
        return (Int(max(bounds.width, bounds.height)), Int(min(bounds.width, bounds.height)))
    }
}

enum HIDUsage {
    static let returnKey = 0x28
    static let escape = 0x29
    static let backspace = 0x2A
    static let tab = 0x2B
}

/// ディスプレイ上に短時間だけ表示する通知。
struct TransientNotice: Equatable, Identifiable {
    enum Kind {
        case touchMode
        case display
        case quality
        case workspace
    }

    var kind: Kind
    var text: String
    var systemImage: String

    var id: Kind {
        kind
    }
}
