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
            guard let created = PBPhoneDisplay(width: UInt32(target.width), height: UInt32(target.height), scale: UInt32(scale)) else {
                throw Failure.unavailable
            }
            device = created
        }
        dimensions = size
    }

    /// 画面構成の反映後と、最前面アプリが変わったときに呼ぶ。アプリ内のウィンドウ切替にも追従する。
    func fitFrontWindow() {
        fitFrontWindow(checkOnly: false)
    }

    private func fitFrontWindow(checkOnly: Bool) {
        pendingFit?.cancel()
        pendingFit = nil
        fitNumber &+= 1
        guard let id = displayID, AXIsProcessTrusted(), CGDisplayIsActive(id) > 0,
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
        let work = DispatchWorkItem { @Sendable [weak self, windows] in
            let isFullScreen = windows.fit(pid: pid, id: id, areas: areas, checkOnly: checkOnly)
            DispatchQueue.main.async { [weak self] in
                guard let self, fitNumber == number else { return }
                isFrontWindowFullScreen = isFullScreen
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
        device = nil
        dimensions = nil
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
        for notification in [kAXFocusedWindowChangedNotification, kAXWindowResizedNotification] {
            AXObserverAddNotification(observer, app, notification as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        focusObserver = observer
        observedPID = pid
    }
}

/// PhoneDisplay のシリアルキューからのみ操作する。
private nonisolated final class PhoneWindows: @unchecked Sendable {
    private var saved: [AXUIElement: PhoneWindowLayout] = [:]
    private var lastWindow: AXUIElement?
    private var lastTarget: CGRect?
    private var wasFullScreen = false

    func fit(pid: pid_t, id: UInt32, areas: [UInt32: CGRect], checkOnly: Bool) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.12)
        guard let target = areas[id], let focused = read(app, kAXFocusedWindowAttribute),
              CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        let window = unsafeDowncast(focused, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(window, 0.12)
        guard let frame = DisplayCatalog.frame(of: window), !frame.isEmpty else { return false }
        let fullScreen = read(window, "AXFullScreen") as? Bool == true
        defer {
            wasFullScreen = fullScreen
            lastWindow = window
            lastTarget = target
        }
        if fullScreen { return RemoteDisplay.showing(window: frame, displays: areas) == id }
        // リサイズしたという通知で再度リサイズを繰り返さない。フルスクリーンから戻ったときは合わせ直す。
        if checkOnly, lastWindow == window, lastTarget == target, !wasFullScreen { return false }
        guard isSettable(window, kAXPositionAttribute), read(app, kAXFrontmostAttribute) as? Bool == true else { return false }
        let resizable = read(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole && isSettable(window, kAXSizeAttribute)
        if saved[window] == nil {
            saved[window] = PhoneWindowLayout(window: frame, usableAreas: areas)
        }
        let size = resizable ? target.size : frame.size
        move(window, from: frame, to: CGRect(origin: target.origin, size: size), centerIn: target)
        return false
    }

    func restore(id: UInt32, primary: UInt32, areas: [UInt32: CGRect]) {
        defer {
            saved.removeAll()
            lastWindow = nil
            lastTarget = nil
            wasFullScreen = false
        }
        for (window, layout) in saved {
            AXUIElementSetMessagingTimeout(window, 0.08)
            guard let frame = DisplayCatalog.frame(of: window),
                  let target = layout.restore(current: frame, phoneID: id, mainID: primary, usableAreas: areas),
                  read(window, "AXFullScreen") as? Bool != true else { continue }
            move(window, from: frame, to: target, centerIn: nil)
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
        if target.size != smaller { setSize(target.size, on: window) }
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
