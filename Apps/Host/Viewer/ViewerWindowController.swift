import AppKit
import ApplicationServices
import Observation
import PadBridgeKit
import SwiftUI

/// 「別の Host を操作」の接続先選びと、見る側のウィンドウを管理する。
/// 開いていないときは探索も接続もせず、Host のメニューバーだけの見え方も変えない。
@MainActor
@Observable
final class ViewerWindowController: NSObject, NSWindowDelegate {
    private(set) var session: ViewerSession?
    private(set) var discoveredHosts: [DiscoveredHost] = []
    private(set) var savedHosts: [SavedViewerHost] = []
    private(set) var isLocalNetworkDenied = false
    /// キーボードを相手へ送るか。⌃⌥Esc かツールバーの切り替えで止められる。
    private(set) var captureEnabled = true
    /// アクセシビリティの許可があり、システムキーを送るイベントタップを使えるか。
    private(set) var tapAvailable = AXIsProcessTrusted()
    /// 接続先選びで表示する断りの理由 (自分自身のアドレスなど)。
    var pickerError: String?

    weak var screenView: ViewerScreenView?

    /// システムキーを送るイベントタップが設置されているか。
    var isTapActive: Bool { eventTap.isActive }

    private let store = ViewerSavedHostStore()
    private var browser: HostBrowser?
    private var pickerWindow: NSWindow?
    private var viewerWindow: NSWindow?
    private var isPickerOpen = false
    private var isViewerOpen = false
    private var modifierTracker = ViewerModifierTracker()
    private var pressedKeys = ViewerPressedKeys()
    private let eventTap = ViewerEventTap()

    override init() {
        super.init()
        eventTap.onEvent = { [weak self] type, keyCode, flags, isRepeat in
            MainActor.assumeIsolated {
                // 届いた時点で条件を満たすときだけ処理する。キーウィンドウでなくなった後に
                // 押下が届いて、相手に押しっぱなしが残るのを防ぐ
                guard let self, ViewerCaptureGate.shouldHandleTapEvent(
                    isKeyWindow: self.viewerWindow?.isKeyWindow == true,
                    captureEnabled: self.captureEnabled,
                    isConnected: self.session?.phase == .connected
                ) else { return }
                switch type {
                case .keyDown: self.handleKeyDown(keyCode: keyCode, rawFlags: flags, isRepeat: isRepeat)
                case .keyUp: self.handleKeyUp(keyCode: keyCode, rawFlags: flags)
                case .flagsChanged: self.handleFlagsChanged(keyCode: keyCode, rawFlags: flags)
                default: break
                }
            }
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(applicationDidResignActive), name: NSApplication.didResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(applicationWillTerminate), name: NSApplication.willTerminateNotification, object: nil)
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(systemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(screenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
    }

    // MARK: - 自分自身の判定

    var selfIdentity: ViewerSelfIdentity {
        let name = Host.current().localizedName ?? "Mac"
        var names = [name]
        // Host.current().name は名前解決で固まることがあるので使わない
        var hostName = [CChar](repeating: 0, count: 256)
        if gethostname(&hostName, hostName.count) == 0 {
            names.append(String(decoding: hostName.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        return ViewerSelfIdentity(
            bonjourName: name,
            names: names,
            addresses: Self.localAddresses(),
            port: PadBridgeService.port.rawValue
        )
    }

    private static func localAddresses() -> [String] {
        var addresses: [String] = []
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return [] }
        defer { freeifaddrs(interfaces) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            guard let address = current.pointee.ifa_addr else { continue }
            let family = address.pointee.sa_family
            guard family == sa_family_t(AF_INET) || family == sa_family_t(AF_INET6) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                addresses.append(String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            }
        }
        return addresses
    }

    // MARK: - 接続先選び

    func showPicker(activate: Bool = true) {
        savedHosts = store.load()
        pickerError = nil
        startBrowsing()
        let window = pickerWindow ?? makePickerWindow()
        pickerWindow = window
        isPickerOpen = true
        updateActivationPolicy()
        show(window, activate: activate)
    }

    private func makePickerWindow() -> NSWindow {
        let window = ViewerPickerWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 580),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "別の Host を操作"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: ViewerPickerView(controller: self))
        window.center()
        return window
    }

    private func startBrowsing() {
        guard browser == nil else { return }
        let browser = HostBrowser(
            onHostsChanged: { [weak self] hosts in
                guard let self else { return }
                // 自分自身は一覧に出さない
                discoveredHosts = hosts.filter { !selfIdentity.isSelfBonjour(name: $0.name) }
            },
            onLocalNetworkDeniedChanged: { [weak self] isDenied in
                self?.isLocalNetworkDenied = isDenied
            }
        )
        self.browser = browser
        browser.start()
    }

    private func stopBrowsing() {
        browser?.stop()
        browser = nil
        discoveredHosts = []
    }

    /// 保存した接続先を追加・編集する。問題があれば理由を返す。
    func saveSavedHost(_ host: SavedViewerHost, isNew: Bool) -> String? {
        if let error = ViewerHostValidation.validate(
            name: host.name,
            address: host.address,
            existing: savedHosts,
            excludingID: isNew ? nil : host.id,
            selfIdentity: selfIdentity
        ) {
            return error
        }
        var host = host
        host.name = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = host.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if isNew {
            savedHosts.append(host)
        } else if let index = savedHosts.firstIndex(where: { $0.id == host.id }) {
            savedHosts[index] = host
        }
        store.save(savedHosts)
        return nil
    }

    func deleteSavedHost(_ host: SavedViewerHost) {
        savedHosts.removeAll { $0.id == host.id }
        store.save(savedHosts)
    }

    // MARK: - 接続

    func connect(to host: DiscoveredHost, activate: Bool = true) {
        // 自分自身にはつながない (合わせ鏡になる)
        if host.isAddressed, let parsed = HostAddress.parse(host.name),
           let reason = selfIdentity.refusalReason(for: parsed) {
            pickerError = reason
            return
        }
        if !host.isAddressed, selfIdentity.isSelfBonjour(name: host.name) {
            pickerError = "この Mac 自身です。別の Host を選んでください。"
            return
        }
        pickerError = nil
        if let session, session.host.id == host.id, session.phase != .closed {
            showViewer(activate: activate)
            pickerWindow?.close()
            return
        }
        session?.close()
        modifierTracker.reset()
        pressedKeys.reset()
        let session = ViewerSession(
            host: host,
            deviceName: Host.current().localizedName ?? "Mac",
            selfIdentity: selfIdentity,
            maxVideoSize: { [weak self] in
                // 要求する最大サイズは表示中の画面の画素数。ウィンドウの大きさでは張り直さない
                let screen = self?.viewerWindow?.screen ?? NSScreen.main
                guard let screen else { return (1920, 1080) }
                let scale = screen.backingScaleFactor
                return (Int(screen.frame.width * scale), Int(screen.frame.height * scale))
            }
        )
        self.session = session
        captureEnabled = true
        showViewer(activate: activate)
        pickerWindow?.close()
        // 最初から完全に隠れていると遮蔽の変化が来ないため、始める前に今の状態を渡す
        applyVideoVisibility()
        session.start()
        updateTap()
    }

    func showViewer(activate: Bool = true) {
        guard session != nil else { return }
        let window = viewerWindow ?? makeViewerWindow()
        viewerWindow = window
        isViewerOpen = true
        updateActivationPolicy()
        show(window, activate: activate)
        // 出した時点の遮蔽と最小化の状態を渡す (変化の通知だけでは初期状態が漏れる)
        applyVideoVisibility()
        if activate {
            window.makeFirstResponder(screenView)
        }
    }

    private func makeViewerWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "別の Host を操作"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.minSize = NSSize(width: 480, height: 360)
        window.collectionBehavior = [.fullScreenPrimary]
        window.acceptsMouseMovedEvents = true
        window.contentViewController = NSHostingController(rootView: ViewerRootView(controller: self))
        window.center()
        return window
    }

    private func show(_ window: NSWindow, activate: Bool) {
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
    }

    /// 切断して接続先選びに戻る。
    func disconnect() {
        viewerWindow?.close()
        showPicker()
    }

    private func updateActivationPolicy() {
        // 見る側のウィンドウを開いている間だけ Dock に出す。閉じたらメニューバーだけに戻る
        NSApp.setActivationPolicy(isPickerOpen || isViewerOpen ? .regular : .accessory)
    }

    // MARK: - キーの送信

    func setCaptureEnabled(_ enabled: Bool) {
        guard enabled != captureEnabled else { return }
        captureEnabled = enabled
        if enabled {
            synchronizeModifiers()
        } else {
            // 止めた時点で押したままのものを相手側で離す
            session?.releaseHeldInput()
            modifierTracker.reset()
            pressedKeys.reset()
        }
        updateTap()
    }

    func handleKeyDown(keyCode: UInt16, rawFlags: UInt64, isRepeat: Bool) {
        if ViewerEscapeCombo.matches(keyCode: keyCode, rawFlags: rawFlags) {
            setCaptureEnabled(!captureEnabled)
            return
        }
        // リピートは送らない。相手がリピートする
        guard captureEnabled, !isRepeat, let session,
              let usage = KeyboardMapping.hidUsage(forMacVirtualKeyCode: keyCode) else { return }
        pressedKeys.keyDown(keyCode)
        session.sendKey(usage: usage, isDown: true, modifiers: ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags))
    }

    func handleKeyUp(keyCode: UInt16, rawFlags: UInt64) {
        pressedKeys.keyUp(keyCode)
        guard captureEnabled, let session,
              let usage = KeyboardMapping.hidUsage(forMacVirtualKeyCode: keyCode) else { return }
        session.sendKey(usage: usage, isDown: false, modifiers: ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags))
    }

    func handleFlagsChanged(keyCode: UInt16, rawFlags: UInt64) {
        guard captureEnabled, let session else { return }
        // 送れない間の変化は「送った」と記録しない。送れるようになったときに今の状態へ合わせる
        if session.canSendInput {
            session.sendKeyMessages(modifierTracker.flagsChanged(keyCode: keyCode, rawFlags: rawFlags))
        }
        // タップがないとき AppKit は ⌘ を押している間の keyUp を渡さない。
        // ⌘ を離したときに残っている普通のキーを離し、相手でリピートし続けるのを防ぐ
        if !eventTap.isActive,
           !ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags).contains(.command) {
            for pressedKeyCode in pressedKeys.commandReleased() {
                if let usage = KeyboardMapping.hidUsage(forMacVirtualKeyCode: pressedKeyCode) {
                    session.sendKey(usage: usage, isDown: false, modifiers: ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags))
                }
            }
        }
    }

    private func synchronizeModifiers() {
        guard captureEnabled, let session, session.canSendInput,
              viewerWindow?.isKeyWindow == true else { return }
        session.sendKeyMessages(modifierTracker.synchronize(rawFlags: UInt64(NSEvent.modifierFlags.rawValue)))
    }

    /// 接続・ロック・許可・映像の状態が変わった。送れるようになったら修飾キーを今の状態へ合わせ、
    /// 送れなくなったら記録を消す (相手側は解放済みなので、記録が残ると合わせ直せない)。
    func sessionStateChanged() {
        if session?.canSendInput == true {
            synchronizeModifiers()
        } else {
            modifierTracker.reset()
            pressedKeys.reset()
        }
        updateTap()
    }

    /// イベントタップは、実際に入力を送れるときだけ設置する。
    /// ロック中・操作の許可がない・映像がまだ出ていないときに残ると、手元の入力が死んでしまう。
    func updateTap() {
        tapAvailable = AXIsProcessTrusted()
        let shouldTap = ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: self.viewerWindow?.isKeyWindow == true,
            captureEnabled: captureEnabled,
            isConnected: session?.phase == .connected,
            isLocked: session?.isLocked == true,
            canControlInput: session?.hostStatus?.canControlInput == true,
            isVideoShown: session?.isVideoShown == true,
            tapAvailable: tapAvailable
        )
        if shouldTap {
            if !eventTap.start() {
                tapAvailable = false
            }
        } else {
            eventTap.stop()
        }
        screenView?.refreshCursor()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 押したままのものを離して、タップとカーソルを戻す。
    private func releaseAndReset() {
        session?.releaseHeldInput()
        modifierTracker.reset()
        pressedKeys.reset()
        eventTap.stop()
        screenView?.showCursor()
    }

    // MARK: - ウィンドウとアプリの状態

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === viewerWindow else { return }
        window.makeFirstResponder(screenView)
        synchronizeModifiers()
        updateTap()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === viewerWindow else { return }
        releaseAndReset()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === pickerWindow {
            isPickerOpen = false
            stopBrowsing()
        } else if window === viewerWindow {
            isViewerOpen = false
            releaseAndReset()
            session?.close()
            session = nil
        }
        updateActivationPolicy()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === viewerWindow else { return }
        // 最小化中は映像を止める
        session?.setVideoVisible(false)
        releaseAndReset()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === viewerWindow else { return }
        applyVideoVisibility()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === viewerWindow else { return }
        // 完全に隠れた間は映像を止め、戻ったら再開する
        applyVideoVisibility()
    }

    /// 今の遮蔽と最小化の状態を映像の要否へ反映する。同じ状態の繰り返しは
    /// セッション側で無視されるため、見えている通常の開き方では張り直しは起きない。
    private func applyVideoVisibility() {
        guard let window = viewerWindow else { return }
        session?.setVideoVisible(ViewerVideoVisibility.isVisible(
            occlusionVisible: window.occlusionState.contains(.visible),
            isMiniaturized: window.isMiniaturized
        ))
    }

    @objc private func applicationDidResignActive() {
        releaseAndReset()
    }

    @objc private func applicationWillTerminate() {
        eventTap.stop()
        screenView?.showCursor()
        session?.close()
    }

    @objc private func systemWillSleep() {
        releaseAndReset()
    }

    @objc private func systemDidWake() {
        updateTap()
    }

    @objc private func screenLocked() {
        releaseAndReset()
    }
}

/// 接続先を選ぶウィンドウ。⌘Q では常駐の Host 自体を終了させず、このウィンドウを閉じるだけにする。
/// メニューの「終了」は今までどおり終了する。
final class ViewerPickerWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if ViewerPickerKeyEquivalent.shouldClosePicker(
            keyCode: event.keyCode,
            rawFlags: UInt64(event.modifierFlags.rawValue)
        ) {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
