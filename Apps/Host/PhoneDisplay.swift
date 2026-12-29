import AppKit
import ApplicationServices
import os
import PadBridgeKit

/// 1 接続で 1 つの追加ディスプレイを所有する。向きが変わっても同じ画面にモードだけを適用する。
@MainActor
final class PhoneDisplay {
    enum Failure: Error {
        case invalidDimensions
        case unavailable
    }

    private static let logger = Logger(subsystem: "dev.void2610.padbridge.host", category: "phone-display")
    private var device: PBPhoneDisplay?
    private var dimensions: (width: Int, height: Int, scale: Int)?
    private var modeAttempts = 0
    private var extendAttempts = 0
    private var focusObserver: AXObserver?
    private var observedPID: pid_t?
    private var pendingFit: DispatchWorkItem?
    private var fitNumber = 0
    private let windows = PhoneWindows()
    private let queue = DispatchQueue(label: "dev.void2610.padbridge.host.phone-windows")

    var displayID: CGDirectDisplayID? { device?.displayID }

    /// applySettings 直後は古い向きや等倍モードのことがある。論理サイズと画素数の両方を確認する。
    var isReady: Bool {
        guard let id = displayID, let dimensions, CGDisplayIsActive(id) > 0, CGDisplayIsInMirrorSet(id) == 0,
              let mode = CGDisplayCopyDisplayMode(id) else { return false }
        return CGDisplayBounds(id).size == CGSize(width: dimensions.width, height: dimensions.height)
            && matchesTarget(mode)
    }

    private func matchesTarget(_ mode: CGDisplayMode) -> Bool {
        guard let dimensions else { return false }
        return mode.width == dimensions.width && mode.height == dimensions.height
            && mode.pixelWidth == dimensions.width * dimensions.scale && mode.pixelHeight == dimensions.height * dimensions.scale
    }

    /// 初期設定と回転時にだけ呼ぶ。macOS が新しい画面を自動でミラーリングした場合は
    /// 先に仮想画面を分離する。ミラー中のモード変更は物理画面にも作用するため行わない。
    func prepareForStreaming() -> Bool {
        if isReady { return true }
        guard let id = displayID, CGDisplayIsOnline(id) > 0, CGDisplayIsBuiltin(id) == 0 else { return false }
        if CGDisplayIsInMirrorSet(id) != 0 {
            if extendAttempts < 3 {
                extendAttempts += 1
                applyTemporary { CGConfigureDisplayMirrorOfDisplay($0, id, kCGNullDirectDisplay) }
            }
            return false
        }
        guard CGDisplayIsActive(id) > 0, modeAttempts < 3 else { return false }
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        if let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode],
           let requested = modes.first(where: { $0.isUsableForDesktopGUI() && matchesTarget($0) }) {
            modeAttempts += 1
            applyTemporary { CGConfigureDisplayWithDisplayMode($0, id, requested, nil) }
        }
        return false
    }

    private func applyTemporary(_ change: (CGDisplayConfigRef) -> CGError) {
        var config: CGDisplayConfigRef?
        var status = CGBeginDisplayConfiguration(&config)
        if status == .success, let config {
            status = change(config)
            if status == .success {
                status = CGCompleteDisplayConfiguration(config, .forAppOnly)
            } else {
                CGCancelDisplayConfiguration(config)
            }
        }
        if status != .success {
            Self.logger.error("Temporary virtual display configuration failed (CGError \(status.rawValue))")
        }
    }

    func logTimeout() {
        guard let id = displayID, let dimensions else { return }
        let mode = CGDisplayCopyDisplayMode(id)
        Self.logger.error("Virtual display timeout: expected \(dimensions.width)x\(dimensions.height) @\(dimensions.scale)x, actual \(mode?.width ?? 0)x\(mode?.height ?? 0), pixels \(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0), active=\(CGDisplayIsActive(id)), mirrored=\(CGDisplayIsInMirrorSet(id))")
    }

    var canvas: PhoneCanvas?
    var onDesktopSizeChange: ((Int, Int) -> Void)?
    var onFullScreenChange: ((Bool) -> Void)?
    private(set) var isFrontWindowFullScreen = false {
        didSet {
            if oldValue != isFrontWindowFullScreen { onFullScreenChange?(isFrontWindowFullScreen) }
        }
    }

    nonisolated init() {}

    func configure(width: Int, height: Int, scale: Int) throws {
        guard PhoneWindowLayout.supports(width: width, height: height, scale: scale) else { throw Failure.invalidDimensions }
        // 従来のクライアントは macOS のデスクトップ表示に必要な最小サイズを考慮していない。
        let target = PhoneCanvas.desktopSize(width: width, height: height)
        let size = (target.width, target.height, scale)
        modeAttempts = 0
        extendAttempts = 0
        if let device {
            if let dimensions, dimensions == size { return }
            guard device.updateWidth(UInt32(target.width), height: UInt32(target.height), scale: UInt32(scale)) else { throw Failure.unavailable }
        } else {
            // 以前の仮想画面が再接続されると、macOS 自身がウィンドウを移動・拡縮する。
            // その前に位置を記録し、後で実際に操作したウィンドウだけを復元する。
            let areas = DisplayCatalog.current().usableAreas
            let original = HostPhoneDock.visibleWindows()
            guard let created = PBPhoneDisplay(width: UInt32(target.width), height: UInt32(target.height), scale: UInt32(scale)) else {
                throw Failure.unavailable
            }
            queue.async { [windows] in windows.begin(original: original, areas: areas) }
            device = created
        }
        dimensions = size
    }

    /// Unity などはアクティブになった瞬間にプロジェクトを更新し、しばらく AX に応答しない。
    /// すでに表示中のウィンドウを選んだときは、前面にする前に専用画面に移しておく。
    func prepareWindow(pid: pid_t, frame: CGRect) async {
        guard let id = displayID, isReady, !CGDisplayBounds(id).contains(frame) else { return }
        let areas = DisplayCatalog.current().usableAreas
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [windows] in
                defer { continuation.resume() }
                windows.prepare(pid: pid, frame: frame, id: id, areas: areas)
            }
        }
    }

    /// 画面構成の反映後と、最前面アプリが変わったときに呼ぶ。アプリ内のウィンドウ切替にも追従する。
    func fitFrontWindow() {
        fitFrontWindow(checkOnly: false)
    }

    private func fitFrontWindow(checkOnly: Bool, attempt: Int = 0) {
        // 自分でサイズを測るために発生させた通知で、測定中の処理結果を取り消さない。
        if checkOnly, pendingFit != nil { return }
        pendingFit?.cancel()
        pendingFit = nil
        fitNumber &+= 1
        guard let id = displayID, let canvas, isReady, AXIsProcessTrusted(), CGDisplayIsActive(id) > 0,
              CGDisplayIsInMirrorSet(id) == 0,
              let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier
        else {
            pauseFitting()
            return
        }
        let areas = DisplayCatalog.current().usableAreas
        guard let target = areas[id], !target.isEmpty else { return }
        let pid = app.processIdentifier
        observeFocus(of: pid)

        // AX の呼び出しは相手アプリの応答を待つので通信キューや UI を止めない。
        let number = fitNumber
        let display = CGDisplayBounds(id).size
        let work = DispatchWorkItem { @Sendable [weak self, windows] in
            let result = windows.fit(pid: pid, id: id, areas: areas, display: display, canvas: canvas, checkOnly: checkOnly, firstAttempt: attempt == 0)
            DispatchQueue.main.async { [weak self] in
                guard let self, fitNumber == number else { return }
                pendingFit = nil
                guard displayID == id, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                switch result {
                case .retry:
                    // 再オープン時はアプリのアクティブ化がウィンドウ生成より先に通知される。
                    if attempt < 8 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                            guard let self, fitNumber == number else { return }
                            fitFrontWindow(checkOnly: false, attempt: attempt + 1)
                        }
                    }
                case let .resize(width, height):
                    isFrontWindowFullScreen = false
                    onDesktopSizeChange?(width, height)
                case let .shown(fullScreen):
                    isFrontWindowFullScreen = fullScreen
                }
            }
        }
        pendingFit = work
        queue.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    func pauseFitting() {
        fitNumber &+= 1
        pendingFit?.cancel()
        pendingFit = nil
        if let focusObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(focusObserver), .commonModes)
        }
        focusObserver = nil
        observedPID = nil
        isFrontWindowFullScreen = false
    }

    func stop() {
        pauseFitting()
        guard let id = displayID else { return }
        let areas = DisplayCatalog.current().usableAreas
        let primary = CGMainDisplayID()
        // ディスプレイを消す前に戻す。先に消すと macOS がすべてのウィンドウを別画面へ移してしまう。
        queue.sync { [windows] in windows.restore(id: id, primary: primary, areas: areas) }
        canvas = nil
        device = nil
        dimensions = nil
        // WindowServer が仮想画面を削除した後に位置やサイズを補正する場合がある。
        queue.asyncAfter(deadline: .now() + 0.35) { [windows] in windows.finishRestore(id: id) }
    }

    isolated deinit {
        stop()
    }

    private func observeFocus(of pid: pid_t) {
        guard observedPID != pid else { return }
        pauseFitting()
        var observer: AXObserver?
        let created = AXObserverCreate(pid, { _, _, notification, context in
            guard let context else { return }
            // ソースはメインループのみに登録し、stop / deinit で解除する。
            MainActor.assumeIsolated {
                let display = Unmanaged<PhoneDisplay>.fromOpaque(context).takeUnretainedValue()
                display.fitFrontWindow(checkOnly: notification as String == kAXWindowResizedNotification)
            }
        }, &observer)
        guard created == .success, let observer else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for notification in [kAXFocusedWindowChangedNotification, kAXWindowResizedNotification, kAXWindowCreatedNotification] {
            AXObserverAddNotification(observer, app, notification as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        focusObserver = observer
        observedPID = pid
    }
}

/// PhoneDisplay のシリアルキューからのみ操作する。
private nonisolated final class PhoneWindows: @unchecked Sendable {
    private static let logger = Logger(subsystem: "dev.void2610.padbridge.host", category: "window-fit")
    private var original: [HostPhoneDock.VisibleWindow] = []
    private var originalAreas: [UInt32: CGRect] = [:]
    private var saved: [AXUIElement: PhoneWindowLayout] = [:]
    private var lastWindow: AXUIElement?
    private var lastTarget: CGRect?
    private var restoring: (id: UInt32, targets: [(AXUIElement, CGRect)])?
    private var wasFullScreen = false

    nonisolated enum Result: Sendable {
        case retry
        case resize(Int, Int)
        case shown(fullScreen: Bool)
    }

    private func applicationWindow(_ app: AXUIElement) -> AXUIElement? {
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let value = read(app, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() {
                let item = unsafeDowncast(value, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(item, 0.12)
                // Finder のデスクトップはフォーカスを持てても移動できない。
                if isSettable(item, kAXPositionAttribute) || read(item, "AXFullScreen") as? Bool == true {
                    return item
                }
            }
        }
        // 一部のアプリでは再オープン直後にメインウィンドウがまだ決まっていない。
        guard let windows = read(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        return windows.first { window in
            AXUIElementSetMessagingTimeout(window, 0.12)
            return read(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole && isSettable(window, kAXPositionAttribute)
        }
    }

    func begin(original: [HostPhoneDock.VisibleWindow], areas: [UInt32: CGRect]) {
        self.original = original
        originalAreas = areas
        restoring = nil
    }

    private func remember(_ window: AXUIElement, pid: pid_t, frame: CGRect, id: UInt32, areas: [UInt32: CGRect]) {
        guard saved[window] == nil else { return }
        // AX にウィンドウ番号はない。仮想画面へ自動移動したものだけ、現在の位置と
        // プロセスが一意に一致する WindowServer の番号を使って接続前の配置を引く。
        if RemoteDisplay.showing(window: frame, displays: areas) == id || areas[id]?.contains(frame.origin) == true {
            let matches = HostPhoneDock.visibleWindows(of: pid).filter {
                $0.frame.insetBy(dx: -2, dy: -2).contains(frame) && frame.insetBy(dx: -2, dy: -2).contains($0.frame)
            }
            if matches.count == 1, let previous = original.first(where: { $0.owner == pid && $0.id == matches[0].id }) {
                saved[window] = PhoneWindowLayout(window: previous.frame, usableAreas: originalAreas)
                return
            }
        }
        saved[window] = PhoneWindowLayout(window: frame, usableAreas: areas)
    }

    func prepare(pid: pid_t, frame visibleFrame: CGRect, id: UInt32, areas: [UInt32: CGRect]) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let area = areas[id], let window = applicationWindow(app) else { return }
        AXUIElementSetMessagingTimeout(window, 0.25)
        // 非アクティブなアプリの別のウィンドウや別の操作スペースは移動しない。
        guard let frame = DisplayCatalog.frame(of: window),
              visibleFrame.insetBy(dx: -2, dy: -2).contains(frame),
              frame.insetBy(dx: -2, dy: -2).contains(visibleFrame),
              read(window, "AXFullScreen") as? Bool != true, isSettable(window, kAXPositionAttribute) else { return }
        remember(window, pid: pid, frame: frame, id: id, areas: areas)
        let size = isSettable(window, kAXSizeAttribute) ? area.size : frame.size
        move(window, from: frame, to: CGRect(origin: area.origin, size: size), centerIn: area)
        Self.logger.debug("Prepositioned window for pid=\(pid)")
    }

    func fit(pid: pid_t, id: UInt32, areas: [UInt32: CGRect], display: CGSize, canvas: PhoneCanvas, checkOnly: Bool, firstAttempt: Bool) -> Result {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.35)
        guard let target = areas[id], read(app, kAXFrontmostAttribute) as? Bool == true,
              let window = applicationWindow(app) else {
            Self.logger.debug("Waiting for a focused window, pid=\(pid)")
            return .retry
        }
        AXUIElementSetMessagingTimeout(window, 0.3)
        if read(window, kAXMinimizedAttribute) as? Bool == true {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            return .retry
        }
        guard let frame = DisplayCatalog.frame(of: window), !frame.isEmpty else { return .retry }
        let fullScreen = read(window, "AXFullScreen") as? Bool == true
        if fullScreen {
            wasFullScreen = true
            return .shown(fullScreen: RemoteDisplay.showing(window: frame, displays: areas) == id)
        }
        let changed = lastWindow != window
        if !checkOnly, firstAttempt, changed { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
        if checkOnly, !changed, lastTarget == target, !wasFullScreen, target.insetBy(dx: -1, dy: -1).contains(frame) {
            return .shown(fullScreen: false)
        }
        guard isSettable(window, kAXPositionAttribute) else {
            Self.logger.debug("Window cannot be moved, pid=\(pid)")
            return .retry
        }
        let resizable = read(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole && isSettable(window, kAXSizeAttribute)
        remember(window, pid: pid, frame: frame, id: id, areas: areas)
        let base = PhoneCanvas.desktopSize(width: canvas.width, height: canvas.height)
        let normal = CGSize(width: base.width, height: base.height)
        // 別のアプリの最小幅に合わせた画面を引き継がない。まず本来の表示領域に収めて実寸を測る。
        let measuring = changed && normal != display
        let reference = measuring ? normal : display
        let usable = CGSize(width: max(1, target.width + reference.width - display.width),
                            height: max(1, target.height + reference.height - display.height))
        let size = resizable ? usable : frame.size
        move(window, from: frame, to: CGRect(origin: target.origin, size: size), centerIn: target)
        guard let actual = DisplayCatalog.frame(of: window), !actual.isEmpty else { return .retry }
        Self.logger.debug("Window fit pid=\(pid), size=\(actual.width)x\(actual.height) area=\(target.width)x\(target.height) onDisplay=\(target.intersects(actual))")
        let required = canvas.fittingDesktop(window: actual.size, usableArea: usable, display: reference)
        let desired = required.map { CGSize(width: $0.width, height: $0.height) } ?? reference
        wasFullScreen = false
        lastWindow = window
        lastTarget = target
        if desired != display {
            return .resize(Int(desired.width), Int(desired.height))
        }
        if measuring, resizable, actual.size != target.size {
            move(window, from: actual, to: target, centerIn: target)
        }
        guard target.intersects(actual) else { return .retry }
        // 画面をまたぐ移動中は以前の画面の高さまでしか広がらないことがある。
        // 一度だけ移動後にやり直す。固定幅の設定ウィンドウには繰り返し要求しない。
        if firstAttempt, resizable, actual.height < target.height - 1 { return .retry }
        return .shown(fullScreen: false)
    }

    func restore(id: UInt32, primary: UInt32, areas: [UInt32: CGRect]) {
        defer {
            original.removeAll()
            originalAreas.removeAll()
            saved.removeAll()
            lastWindow = nil
            lastTarget = nil
            wasFullScreen = false
        }
        var targets: [(AXUIElement, CGRect)] = []
        for (window, layout) in saved {
            AXUIElementSetMessagingTimeout(window, 0.2)
            guard let frame = DisplayCatalog.frame(of: window),
                  let target = layout.restore(current: frame, phoneID: id, mainID: primary, usableAreas: areas),
                  read(window, "AXFullScreen") as? Bool != true else { continue }
            targets.append((window, target))
            move(window, from: frame, to: target, centerIn: nil)
        }
        restoring = (id, targets)
    }

    func finishRestore(id: UInt32) {
        guard let restoring, restoring.id == id else { return }
        self.restoring = nil
        guard CGDisplayIsOnline(id) <= 0 else { return }
        for (window, target) in restoring.targets {
            guard saved[window] == nil, let current = DisplayCatalog.frame(of: window), current != target,
                  read(window, "AXFullScreen") as? Bool != true else { continue }
            if current.size != target.size { setSize(target.size, on: window) }
            _ = setPosition(target.origin, on: window)
        }
    }

    private func move(_ window: AXUIElement, from frame: CGRect, to target: CGRect, centerIn area: CGRect?) {
        // 先に縮小して移してから拡大する。移動前のディスプレイの高さに拘束されないようにする。
        let smaller = CGSize(width: min(frame.width, target.width), height: min(frame.height, target.height))
        if smaller != frame.size { setSize(smaller, on: window) }
        guard setPosition(target.origin, on: window) else {
            if smaller != frame.size { setSize(frame.size, on: window) }
            return
        }
        // 物理画面上で一度縮めた際に高さが制限されても、移動先では全面まで広げ直す。
        if target.size != smaller || (smaller != frame.size && DisplayCatalog.frame(of: window)?.size != target.size) {
            setSize(target.size, on: window)
        }
        // アプリごとの最小幅・最大高さ等が適用された後の実寸で配置し直す。
        guard let actual = DisplayCatalog.frame(of: window) else { return }
        let position = area.map { PhoneWindowLayout.centeredOrigin(size: actual.size, in: $0) } ?? target.origin
        if position != actual.origin { _ = setPosition(position, on: window) }
    }

    private func read(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private func isSettable(_ window: AXUIElement, _ name: String) -> Bool {
        var result: DarwinBoolean = false
        return AXUIElementIsAttributeSettable(window, name as CFString, &result) == .success && result.boolValue
    }

    private func setSize(_ size: CGSize, on window: AXUIElement) {
        var size = size
        if let value = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
        }
    }

    private func setPosition(_ origin: CGPoint, on window: AXUIElement) -> Bool {
        var origin = origin
        guard let value = AXValueCreate(.cgPoint, &origin) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }
}
