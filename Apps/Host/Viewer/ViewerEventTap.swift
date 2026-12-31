import AppKit
import CoreGraphics
import Foundation

/// ⌘Tab・⌘Space・Mission Control・⌘Q など、macOS が先に取るキーを相手へ送るためのイベントタップ。
/// 見る側のウィンドウがキーで、キーの送信が有効な間だけ設置する。
/// コールバックは専用スレッドで短く保ち、実際の送信はメインスレッドで行う。無効化されたら戻す。
nonisolated final class ViewerEventTap: @unchecked Sendable {
    private let lock = NSLock()
    private var _onEvent: ((CGEventType, UInt16, UInt64, Bool) -> Void)?
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?

    /// キーの種類、仮想キーコード、フラグ、リピートかどうか。メインスレッドで呼ばれる。
    var onEvent: ((CGEventType, UInt16, UInt64, Bool) -> Void)? {
        get { lock.withLock { _onEvent } }
        set { lock.withLock { _onEvent = newValue } }
    }

    var isActive: Bool {
        lock.withLock { tap != nil }
    }

    /// アクセシビリティの許可がないと作成できない。その場合は false を返し、普通のキーだけを送る。
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard tap == nil else { return true }
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue) | (1 << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let tap = Unmanaged<ViewerEventTap>.fromOpaque(userInfo).takeUnretainedValue()
                return tap.handle(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        // タップの処理でメインスレッドを止めないよう、専用スレッドのランループで受ける
        let context = TapThreadContext(tap: tap, source: source)
        let thread = Thread { [weak self] in
            guard let self else { return }
            let runLoop = CFRunLoopGetCurrent()
            lock.withLock { self.runLoop = runLoop }
            CFRunLoopAddSource(runLoop, context.source, .commonModes)
            CGEvent.tapEnable(tap: context.tap, enable: true)
            CFRunLoopRun()
        }
        thread.name = "dev.void2610.padbridge.viewer.event-tap"
        thread.start()
        return true
    }

    /// タップを必ず外す。手元の Mac の入力を止めたままにしない。
    func stop() {
        let (tap, runLoop) = lock.withLock { () -> (CFMachPort?, CFRunLoop?) in
            let values = (self.tap, self.runLoop)
            self.tap = nil
            self.runLoop = nil
            return values
        }
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let runLoop {
            CFRunLoopStop(runLoop)
        }
        CFMachPortInvalidate(tap)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // 無効化されたら戻す。戻せない間はキーが手元に届くので、入力が止まることはない
            if let tap = lock.withLock({ tap }) {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        case .keyDown, .keyUp, .flagsChanged:
            let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags.rawValue
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            let onEvent = onEvent
            DispatchQueue.main.async {
                onEvent?(type, keyCode, flags, isRepeat)
            }
            // 手元では処理せず、相手へ送る
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }
}

/// 専用スレッドへタップとソースを渡すためだけの入れ物。使うのはそのスレッドだけ。
private nonisolated final class TapThreadContext: @unchecked Sendable {
    let tap: CFMachPort
    let source: CFRunLoopSource?

    init(tap: CFMachPort, source: CFRunLoopSource?) {
        self.tap = tap
        self.source = source
    }
}
