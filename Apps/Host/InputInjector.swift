import AppKit
import CoreGraphics
import Foundation
import PadBridgeKit

/// iPad から届いた操作を、CGEvent として Mac に注入する。HostServer の入力キュー上でのみ使う。
nonisolated final class InputInjector: @unchecked Sendable {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var clickCounter: ClickCounter
    private var currentClickCount = 1
    private var pressedButtons: Set<MouseButton> = []
    private var trackpadButtons: Set<MouseButton> = []
    private var lastMotion: TimeInterval?
    private var pressedKeys: Set<UInt16> = []
    private var scrollWheel = ScrollWheel()
    private(set) var location = CGPoint.zero
    // iPad に表示しているディスプレイ。タッチ位置はこのディスプレイ上の割合で届く
    private var displayID: CGDirectDisplayID?
    private var typeless = TypelessToggle()
    private var heldModifiers = HeldModifiers()
    private let queue: DispatchQueue
    private let keyRepeatDelay: TimeInterval
    private let keyRepeatInterval: TimeInterval
    private var keyRepeat = KeyRepeat()
    private var keyRepeatTimer: DispatchSourceTimer?
    private var keyRepeatStartedAt: TimeInterval = 0
    // 離した通知が届かずに繰り返し続けても、ここで止める。実際のキーをこれより長く押し続けることはまずない
    private static let maxKeyRepeatDuration: TimeInterval = 30

    /// `queue` は HostServer の入力キュー。押したままのキーのリピートもこのキューで送る。
    init(queue: DispatchQueue, doubleClickInterval: TimeInterval, keyRepeatDelay: TimeInterval, keyRepeatInterval: TimeInterval) {
        self.queue = queue
        // iPad の指は狙った位置から数ポイントずれるので、Mac のマウスより判定を緩める
        clickCounter = ClickCounter(interval: doubleClickInterval, maxDistance: 16)
        self.keyRepeatDelay = keyRepeatDelay
        self.keyRepeatInterval = keyRepeatInterval
    }

    func handle(_ message: ControlMessage) {
        switch message {
        case let .mouseMove(point):
            move(to: screenPoint(point))
        case let .mouseButton(button, isDown, point):
            press(button, isDown: isDown, at: screenPoint(point))
        case let .scroll(dx, dy):
            scroll(dx: dx, dy: dy)
        case let .key(usage, isDown, modifiers):
            key(usage: usage, isDown: isDown, modifiers: modifiers)
        case let .voiceInput(isActive):
            setVoiceInput(isActive)
        case let .desktopSwipe(direction):
            perform(DesktopAction(swipe: direction))
        default:
            break
        }
    }

    func setDisplay(_ displayID: CGDirectDisplayID?) {
        if self.displayID != displayID { releaseTrackpad() }
        self.displayID = displayID
    }

    /// 合成イベントを送った最後の位置とは異なる。手元のマウスや別のアプリからの移動も反映する。
    func systemCursor(on id: CGDirectDisplayID) -> NormalizedPoint? {
        guard (displayID ?? CGMainDisplayID()) == id, let point = CGEvent(source: nil)?.location else { return nil }
        return normalized(point, on: id)
    }

    private func normalized(_ point: CGPoint, on id: CGDirectDisplayID) -> NormalizedPoint? {
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty, bounds.contains(point) else { return nil }
        return NormalizedPoint(x: (point.x - bounds.minX) / bounds.width, y: (point.y - bounds.minY) / bounds.height)
    }

    func releaseTrackpad() {
        lastMotion = nil
        for button in trackpadButtons where pressedButtons.contains(button) {
            press(button, isDown: false, at: location)
        }
        trackpadButtons.removeAll()
    }

    enum TrackpadResult {
        case outsideView
        case leftUp(NormalizedPoint)
    }

    /// クリック時は指の位置を使わない。表示外での押下は無視し、押したボタンは必ず解放する。
    func trackpad(_ event: TrackpadEvent, on id: CGDirectDisplayID) -> TrackpadResult? {
        guard (displayID ?? CGMainDisplayID()) == id, !CGDisplayBounds(id).isEmpty else { return nil }
        switch event {
        case let .motion(dx, dy, visible):
            let now = ProcessInfo.processInfo.systemUptime
            // 同じ移動中に CGEvent の反映を待たずに次の差分が届いても取りこぼさない。
            let continuing = lastMotion.map { now - $0 < 0.032 } ?? false
            let start = continuing || !trackpadButtons.isEmpty ? normalized(location, on: id) : systemCursor(on: id)
            if let end = visible.movingCursor(from: start, dx: dx, dy: dy) {
                move(to: screenPoint(end))
                lastMotion = now
            }
        case let .button(button, down, visible):
            lastMotion = nil
            if down {
                guard !pressedButtons.contains(button) else { return nil }
                guard let point = systemCursor(on: id), visible.includes(point) else { return .outsideView }
                trackpadButtons.insert(button)
                press(button, isDown: true, at: screenPoint(point))
            } else if trackpadButtons.remove(button) != nil, pressedButtons.contains(button) {
                press(button, isDown: false, at: location)
                if button == .left, let point = normalized(location, on: id) { return .leftUp(point) }
            }
        case let .scroll(dx, dy, visible):
            guard let point = systemCursor(on: id), visible.includes(point) else { return nil }
            scroll(dx: dx, dy: dy)
        case .observe, .position, .focus, .outsideView:
            break
        }
        return nil
    }

    /// 表示するディスプレイを選び直したときに、ポインタをそのディスプレイの中央へ移動する。
    /// Mission Control など、ディスプレイごとの操作スペースではポインタのあるディスプレイに作用する操作を、表示中のディスプレイに作用させるため。
    func moveToDisplayCenter() {
        move(to: screenPoint(NormalizedPoint(x: 0.5, y: 0.5)))
    }

    /// Typeless のマイクが開始・停止したときに呼ぶ。
    func typelessRecordingChanged(_ isRecording: Bool) {
        typeless.observe(isRecording: isRecording, at: ProcessInfo.processInfo.systemUptime)
    }

    /// 接続が切れたときに、押しっぱなしのボタンやキーが残らないよう全部離す。
    func releaseAll() {
        if typeless.isStartedByPad {
            setVoiceInput(false)
        }
        releaseHeldInput()
    }

    /// 押したままのボタンとキーを離す。iPad がバックグラウンドに回ったときにも呼ぶ (iPadOS に奪われて離した通知が届かなかったキーを、Mac に残さない)。
    func releaseHeldInput() {
        releaseTrackpad()
        stopKeyRepeat()
        for button in pressedButtons {
            press(button, isDown: false, at: location)
        }
        for keyCode in pressedKeys {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { continue }
            if KeyboardMapping.isModifier(macVirtualKeyCode: keyCode) {
                event.type = .flagsChanged
            }
            event.flags = CGEventFlags(rawValue: 0x100)
            event.post(tap: .cghidEventTap)
        }
        pressedKeys.removeAll()
        heldModifiers.removeAll()
    }

    /// Typeless の音声入力を開始 (true) / 終了 (false) する。
    /// Typeless の音声入力のショートカットは押すたびに開始と完了が切り替わり、長押しすると使い方の案内が出るだけなので、短く 1 回押す。
    private func setVoiceInput(_ isActive: Bool) {
        // 起動待ちは押すと決める前に行う。押すと決めた時刻から待つと、待つ間に離したときの完了が「まだ開始していない」とみなされて押されない
        if isActive {
            Self.waitForTypelessRestart()
            Self.launchTypelessIfNeeded()
        }
        guard typeless.shouldPress(toBecome: isActive, isRecording: TypelessMonitor.isRecording(), at: ProcessInfo.processInfo.systemUptime) else { return }
        // Typeless 側でショートカットを変更しても追従できるよう、押すたびに設定を読み直す
        let shortcut = Self.typelessPushToTalk()
        post(shortcut.events(isDown: true))
        Thread.sleep(forTimeInterval: 0.05)
        post(shortcut.events(isDown: false))
    }

    /// Typeless のマイク設定のために終了して再起動している間は、完了するまで待つ。途中で押すと、終了しかけた Typeless に届かないか、別のプロセスが起動してしまう。
    private static func waitForTypelessRestart() {
        let deadline = Date.now + 15
        while TypelessMicrophoneSetup.isRestartingTypeless, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// Typeless が起動していなければ起動する。起動していないとショートカットを押しても何も起きないため。
    /// 起動してからショートカットを受け付けるまで少しかかるので、受け付け開始まで待つ (入力キュー上なので、待つ間ほかの操作は後回しになる)。
    private static func launchTypelessIfNeeded() {
        guard !TypelessApp.isRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: TypelessApp.bundleIdentifier) else { return }
        let launched = DispatchSemaphore(value: 0)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in launched.signal() }
        _ = launched.wait(timeout: .now() + 10)
        let deadline = Date.now + 10
        while !TypelessApp.isListeningForShortcut(), Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    private func post(_ events: [TypelessShortcut.KeyEvent]) {
        for keyEvent in events {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyEvent.keyCode, keyDown: keyEvent.isDown) else { continue }
            if keyEvent.isModifier {
                event.type = .flagsChanged
            }
            event.flags = CGEventFlags(rawValue: keyEvent.flags)
            event.post(tap: .cghidEventTap)
        }
    }

    /// Typeless の設定ファイルを読み取るだけで、書き換えはしない。読み取れなければ Typeless の既定 (LeftCtrl+Fn) を使う。
    private static func typelessPushToTalk() -> TypelessShortcut {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Typeless/app-settings.json")
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let shortcuts = settings["keyboardShortcut"] as? [String: Any],
              let text = shortcuts["pushToTalk"] as? String,
              let shortcut = TypelessShortcut(text)
        else { return .typelessDefault }
        return shortcut
    }

    private var displayBounds: CGRect {
        let bounds = displayID.map(CGDisplayBounds) ?? .null
        // ディスプレイを取り外した直後で、Host がまだ表示するディスプレイを切り替えていない間はサイズ 0 が返る。メインディスプレイ上として扱う
        return bounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : bounds
    }

    private func screenPoint(_ point: NormalizedPoint) -> CGPoint {
        let bounds = displayBounds
        // 右端と下端 (割合 1) は隣のディスプレイの端にあたるので、表示中のディスプレイの内側に収める
        return CGPoint(x: min(bounds.minX + point.x * bounds.width, bounds.maxX - 1), y: min(bounds.minY + point.y * bounds.height, bounds.maxY - 1))
    }

    private func move(to point: CGPoint) {
        location = point
        if pressedButtons.contains(.left) {
            postMouse(.leftMouseDragged, button: .left, clickCount: currentClickCount)
        } else if pressedButtons.contains(.right) {
            postMouse(.rightMouseDragged, button: .right, clickCount: currentClickCount)
        } else {
            postMouse(.mouseMoved, button: .left, clickCount: nil)
        }
    }

    private func press(_ button: MouseButton, isDown: Bool, at point: CGPoint) {
        location = point
        if isDown {
            currentClickCount = clickCounter.registerDown(button: button, x: point.x, y: point.y, time: ProcessInfo.processInfo.systemUptime)
            pressedButtons.insert(button)
        } else {
            pressedButtons.remove(button)
        }
        switch button {
        case .left: postMouse(isDown ? .leftMouseDown : .leftMouseUp, button: .left, clickCount: currentClickCount)
        case .right: postMouse(isDown ? .rightMouseDown : .rightMouseUp, button: .right, clickCount: currentClickCount)
        }
    }

    private func scroll(dx: Double, dy: Double) {
        let bounds = displayBounds
        guard let (wheelX, wheelY) = scrollWheel.pixels(dx: dx, dy: dy, width: Double(bounds.width), height: Double(bounds.height)) else { return }
        let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: wheelY, wheel2: wheelX, wheel3: 0)
        // ⌘ を押しながらのスクロールで拡大するアプリがあるので、押されている修飾キーを付与する
        event?.flags = CGEventFlags(rawValue: heldModifiers.mouseEventFlags)
        // LinearMouse などは HID 層でホイールに速度と加速を適用するので、その後段に注入し、指を動かした分だけ動かす
        event?.post(tap: .cgSessionEventTap)
    }

    private func key(usage: Int, isDown: Bool, modifiers: KeyModifiers) {
        guard let keyEvent = heldModifiers.keyEvent(usage: usage, isDown: isDown, modifiers: modifiers) else { return }
        heldModifiers.apply(keyEvent)
        if isDown {
            pressedKeys.insert(keyEvent.keyCode)
        } else {
            pressedKeys.remove(keyEvent.keyCode)
        }
        post(keyEvent)
        if keyRepeat.apply(keyEvent, heldModifiers: heldModifiers.modifiers) {
            startKeyRepeat()
        } else if keyRepeat.key == nil {
            stopKeyRepeat()
        }
    }

    private func startKeyRepeat() {
        keyRepeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Mac のキーボード設定の「キーのリピート入力認識までの時間」と「キーのリピート」に合わせる
        timer.schedule(deadline: .now() + keyRepeatDelay, repeating: keyRepeatInterval)
        timer.setEventHandler { [weak self] in self?.postKeyRepeat() }
        timer.resume()
        keyRepeatTimer = timer
        keyRepeatStartedAt = ProcessInfo.processInfo.systemUptime
    }

    private func stopKeyRepeat() {
        keyRepeatTimer?.cancel()
        keyRepeatTimer = nil
        keyRepeat.stop()
    }

    private func postKeyRepeat() {
        guard ProcessInfo.processInfo.systemUptime - keyRepeatStartedAt < Self.maxKeyRepeatDuration,
              let key = keyRepeat.key, let event = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: true)
        else {
            stopKeyRepeat()
            return
        }
        event.flags = CGEventFlags(rawValue: key.flags)
        // 実際のキーボードのリピートと同じフラグを付け、アプリが押し続けによる入力として扱えるようにする
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        event.post(tap: .cghidEventTap)
    }

    private func perform(_ action: DesktopAction) {
        switch action {
        case let .switchSpace(toRight):
            SpaceSwitcher.switchSpace(toRight: toRight)
        case let .controlArrow(usage):
            for case let .key(usage, isDown, modifiers) in RemoteKeys.controlArrow(usage: usage) {
                key(usage: usage, isDown: isDown, modifiers: modifiers)
            }
        }
    }

    private func post(_ keyEvent: MacKeyEvent) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyEvent.keyCode, keyDown: keyEvent.isDown) else { return }
        if keyEvent.isFlagsChanged {
            event.type = .flagsChanged
        }
        event.flags = CGEventFlags(rawValue: keyEvent.flags)
        event.post(tap: .cghidEventTap)
    }

    private func postMouse(_ type: CGEventType, button: CGMouseButton, clickCount: Int?) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location, mouseButton: button) else { return }
        if let clickCount {
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        }
        // ⌘クリックや ⇧クリックになるよう、押されている修飾キーを付与する
        event.flags = CGEventFlags(rawValue: heldModifiers.mouseEventFlags)
        event.post(tap: .cghidEventTap)
    }
}
