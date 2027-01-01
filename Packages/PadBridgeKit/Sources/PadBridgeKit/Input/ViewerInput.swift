import CoreGraphics
import Foundation

/// Mac の Host から別の Host を操作するときの、映像の表示範囲とマウス位置の変換。
/// ビュー座標は AppKit の左下原点 (上が正) を前提にする。
public enum ViewerGeometry {
    /// 映像の縦横比を保って、表示範囲いっぱいに収めた矩形。余りは黒い余白になる。
    public static func aspectFitRect(videoSize: CGSize, in bounds: CGRect) -> CGRect {
        guard videoSize.width > 0, videoSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        return CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// ビュー座標を相手のディスプレイ上の位置 (左上原点、0...1) にする。
    /// 黒い余白の中では nil (余白を押しても相手の画面の端を押さない)。
    /// `clamp` が true なら、ドラッグ中に外へ出ても端に丸めて続ける。
    public static func normalizedPoint(_ point: CGPoint, in videoRect: CGRect, clamp: Bool = false) -> NormalizedPoint? {
        guard videoRect.width > 0, videoRect.height > 0 else { return nil }
        let x = (point.x - videoRect.minX) / videoRect.width
        let y = 1 - (point.y - videoRect.minY) / videoRect.height
        if !clamp, !(0 ... 1).contains(x) || !(0 ... 1).contains(y) { return nil }
        return NormalizedPoint(x: x, y: y)
    }
}

/// Mac のスクロールイベントを、相手へ送る量 (ディスプレイの幅・高さに対する割合) にする。
public enum ViewerScroll {
    /// 行単位のホイール 1 行あたりのポイント数。1 ノッチ (通常 3 行) で内容が約 100 ポイント動く量に合わせる。
    public static let pointsPerLine: Double = 32

    /// `deltaX` / `deltaY` は `NSEvent.scrollingDeltaX/Y`。符号はそのまま送る
    /// (正が上・左へのスクロールで、相手の Host がホイールとして注入する向きと一致する。
    /// 自然なスクロールの向きは手元の macOS が delta の符号に反映済み)。
    /// トラックパッドの慣性も同じイベントで届くので、区別せずそのまま送る。
    public static func fraction(deltaX: Double, deltaY: Double, hasPreciseDeltas: Bool, videoRectSize: CGSize) -> (dx: Double, dy: Double)? {
        guard videoRectSize.width > 0, videoRectSize.height > 0, deltaX.isFinite, deltaY.isFinite else { return nil }
        let scale = hasPreciseDeltas ? 1 : pointsPerLine
        let dx = deltaX * scale / videoRectSize.width
        let dy = deltaY * scale / videoRectSize.height
        guard dx != 0 || dy != 0 else { return nil }
        return (dx, dy)
    }
}

/// 修飾キーの押下・解放を、左右別に相手へ送るための変換。
/// `rawFlags` は `NSEvent.modifierFlags.rawValue` または `CGEvent.flags.rawValue`。
/// 下位ビットに左右どちらのキーかを示すデバイス依存マスク (IOLLEvent.h の NX_DEVICE*KEYMASK) が入る。
public struct ViewerModifierTracker: Sendable {
    private var heldKeyCodes: Set<UInt16> = []

    public init() {}

    public var heldUsages: [Int] {
        heldKeyCodes.sorted().compactMap { KeyboardMapping.hidUsage(forMacVirtualKeyCode: $0) }
    }

    /// 修飾キーの状態変化 1 回分。押したか離したかはデバイス依存マスクで判定する。
    /// Caps Lock は状態が切り替わるたびに 1 回押して離す形で送り、相手の Caps Lock を切り替える。
    /// Fn (Globe) は HID usage がないので送らない。
    public mutating func flagsChanged(keyCode: UInt16, rawFlags: UInt64) -> [ControlMessage] {
        if keyCode == 0x39 {
            let modifiers = Self.keyModifiers(fromRawFlags: rawFlags)
            return RemoteKeys.tap(usage: 0x39, modifiers: modifiers)
        }
        guard let bit = Self.deviceBit(forKeyCode: keyCode),
              let usage = KeyboardMapping.hidUsage(forMacVirtualKeyCode: keyCode) else { return [] }
        let isDown = Self.isDown(keyCode: keyCode, deviceBit: bit, rawFlags: rawFlags)
        if isDown {
            guard heldKeyCodes.insert(keyCode).inserted else { return [] }
        } else {
            guard heldKeyCodes.remove(keyCode) != nil else { return [] }
        }
        return [.key(usage: usage, isDown: isDown, modifiers: Self.keyModifiers(fromRawFlags: rawFlags))]
    }

    /// ウィンドウがキーになったときなどに、いま押されている修飾キーと記録を合わせる。
    /// 押したままウィンドウを選ぶと押下の通知が届かないため、その分をここで送る。
    public mutating func synchronize(rawFlags: UInt64) -> [ControlMessage] {
        var messages: [ControlMessage] = []
        for (keyCode, bit) in Self.modifierKeyCodes {
            let isDown = Self.isDown(keyCode: keyCode, deviceBit: bit, rawFlags: rawFlags)
            if isDown, !heldKeyCodes.contains(keyCode) {
                messages += flagsChanged(keyCode: keyCode, rawFlags: rawFlags)
            } else if !isDown, heldKeyCodes.contains(keyCode) {
                messages += flagsChanged(keyCode: keyCode, rawFlags: rawFlags)
            }
        }
        return messages
    }

    /// 記録だけ消す。相手側の解放は `releaseHeldInput` が行う。
    public mutating func reset() {
        heldKeyCodes = []
    }

    /// 修飾キーとして送るキーコードと、そのデバイス依存マスク。
    static let modifierKeyCodes: [(keyCode: UInt16, deviceBit: UInt64)] = [
        (0x37, 0x8), // 左 Command
        (0x36, 0x10), // 右 Command
        (0x38, 0x2), // 左 Shift
        (0x3C, 0x4), // 右 Shift
        (0x3A, 0x20), // 左 Option
        (0x3D, 0x40), // 右 Option
        (0x3B, 0x1), // 左 Control
        (0x3E, 0x2000), // 右 Control
    ]

    private static func deviceBit(forKeyCode keyCode: UInt16) -> UInt64? {
        modifierKeyCodes.first { $0.keyCode == keyCode }?.deviceBit
    }

    private static func isDown(keyCode: UInt16, deviceBit: UInt64, rawFlags: UInt64) -> Bool {
        if rawFlags & deviceBit != 0 { return true }
        // デバイス依存マスクが付いていないイベント (合成イベントなど) では、左右共通のビットで判定する。
        // その場合は左右どちらか一方だけが押されているものとして扱う
        let deviceMask = modifierKeyCodes.reduce(UInt64(0)) { $0 | $1.deviceBit }
        guard rawFlags & deviceMask == 0 else { return false }
        return keyModifiers(fromRawFlags: rawFlags).contains(modifier(forKeyCode: keyCode))
    }

    private static func modifier(forKeyCode keyCode: UInt16) -> KeyModifiers {
        switch keyCode {
        case 0x37, 0x36: .command
        case 0x38, 0x3C: .shift
        case 0x3A, 0x3D: .option
        default: .control
        }
    }

    /// イベントのフラグから、相手へ送る修飾キーの組み合わせを取り出す。
    public static func keyModifiers(fromRawFlags rawFlags: UInt64) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        if rawFlags & (1 << 17) != 0 || rawFlags & 0x6 != 0 { modifiers.insert(.shift) }
        if rawFlags & (1 << 18) != 0 || rawFlags & 0x2001 != 0 { modifiers.insert(.control) }
        if rawFlags & (1 << 19) != 0 || rawFlags & 0x60 != 0 { modifiers.insert(.option) }
        if rawFlags & (1 << 20) != 0 || rawFlags & 0x18 != 0 { modifiers.insert(.command) }
        return modifiers
    }
}

/// 相手へ送ったままのキーとボタンの記録。
/// 解放を指示したあとに遅れて届いた解放や、イベントタップと通常のイベントの両方から
/// 届いた同じ操作を、二度送らないために使う。
public struct HeldInputTracker: Sendable {
    private var heldUsages: Set<Int> = []
    private var heldButtons: Set<MouseButton> = []

    public init() {}

    public var isEmpty: Bool { heldUsages.isEmpty && heldButtons.isEmpty }

    /// 相手へ押下を送ったままのキー。
    public var sentUsages: Set<Int> { heldUsages }

    public func isHeld(usage: Int) -> Bool {
        heldUsages.contains(usage)
    }

    /// このキー操作を相手へ送ってよいか。送る場合は記録も更新する。
    public mutating func recordKey(usage: Int, isDown: Bool) -> Bool {
        if isDown {
            return heldUsages.insert(usage).inserted
        }
        return heldUsages.remove(usage) != nil
    }

    /// このボタン操作を相手へ送ってよいか。送る場合は記録も更新する。
    public mutating func recordButton(_ button: MouseButton, isDown: Bool) -> Bool {
        if isDown {
            return heldButtons.insert(button).inserted
        }
        return heldButtons.remove(button) != nil
    }

    /// 記録からキー 1 つを外す。接続先の OS が変わって修飾キーを離したときに使う。
    public mutating func removeKey(usage: Int) {
        heldUsages.remove(usage)
    }

    /// 押したままのものを忘れる。相手側の解放は `releaseHeldInput` が行う。
    public mutating func removeAll() {
        heldUsages = []
        heldButtons = []
    }
}

/// 手元へ戻るための決まったキー操作 (Control + Option + Esc)。
/// 相手へ送らず、キー入力の送信を止める。
public enum ViewerEscapeCombo {
    public static let keyCode: UInt16 = 0x35

    public static func matches(keyCode: UInt16, rawFlags: UInt64) -> Bool {
        let modifiers = ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags)
        return keyCode == Self.keyCode && modifiers.contains(.control) && modifiers.contains(.option) && !modifiers.contains(.command)
    }
}

/// イベントタップを設置してよいか、届いたタップのイベントを処理してよいかの判断。
/// 実際に入力を送れるときだけタップを設置する。送れない間にタップが残ると、
/// キーが相手にも手元にも届かず、手元の入力が死んでしまう。
public enum ViewerCaptureGate {
    public static func shouldInstallTap(
        isKeyWindow: Bool,
        captureEnabled: Bool,
        isConnected: Bool,
        isLocked: Bool,
        canControlInput: Bool,
        isVideoShown: Bool,
        tapAvailable: Bool
    ) -> Bool {
        isKeyWindow && captureEnabled && isConnected && !isLocked && canControlInput && isVideoShown && tapAvailable
    }

    /// タップのイベントはメインへ非同期で渡る。届いた時点で条件を満たすときだけ処理する
    /// (キーウィンドウでなくなった後に押下が届いて、相手に押しっぱなしが残るのを防ぐ)。
    public static func shouldHandleTapEvent(
        isKeyWindow: Bool,
        captureEnabled: Bool,
        isConnected: Bool
    ) -> Bool {
        isKeyWindow && captureEnabled && isConnected
    }
}

/// 見る側のウィンドウが見えているか。完全に遮蔽されているか最小化中は見えていない。
public enum ViewerVideoVisibility {
    public static func isVisible(occlusionVisible: Bool, isMiniaturized: Bool) -> Bool {
        occlusionVisible && !isMiniaturized
    }
}

/// タップがないときに keyUp を取りこぼさないための記録。
/// AppKit は ⌘ を押している間の keyUp をビューへ渡さないので、⌘ を離したときに
/// 残っている普通のキーをこちらで離す。
public struct ViewerPressedKeys: Equatable, Sendable {
    private var keyCodes: Set<UInt16> = []

    public init() {}

    public mutating func keyDown(_ keyCode: UInt16) {
        keyCodes.insert(keyCode)
    }

    public mutating func keyUp(_ keyCode: UInt16) {
        keyCodes.remove(keyCode)
    }

    /// ⌘ が離された。残っているキーの仮想キーコードを返し、記録を空にする。
    public mutating func commandReleased() -> [UInt16] {
        let remaining = keyCodes.sorted()
        keyCodes.removeAll()
        return remaining
    }

    public mutating func reset() {
        keyCodes.removeAll()
    }
}

/// 送信待ちのマウス移動を最新の 1 件だけにまとめる。
/// まだ送信完了が届いていない移動がある間に来た移動は、送らずに最新の位置だけ残す。
/// 送信完了は OS の送信バッファへ渡った時点のことで、相手へ届いた時点ではない。
/// 保証できるのは、手元の送信待ちに移動を溜めないことまでで、バッファへ渡った分が
/// 相手へ届くまでの遅れまでは消せない。
public struct ViewerMouseMoveCoalescer: Sendable {
    /// まだ送っていない最新の位置。
    public private(set) var pending: NormalizedPoint?
    /// 送ったが、まだ送信完了が届いていない件数。押下などの前の flush は送信中でも
    /// 送るので、複数件が同時に未完了になりうる。真偽値では数えられない。
    public private(set) var inFlightCount = 0

    public init() {}

    /// 移動が来た。未送信の分は最新の位置で置き換える。
    public mutating func offer(_ point: NormalizedPoint) {
        pending = point
    }

    /// 通常の送信で送ってよい位置。未完了の送信があれば送らず、最新の位置だけ残す。
    public mutating func takeForSend() -> NormalizedPoint? {
        guard inFlightCount == 0, let point = pending else { return nil }
        pending = nil
        inFlightCount += 1
        return point
    }

    /// 押下・解放・スクロール・キー・ディスプレイ切り替えの前に、最後の位置を必ず送るための取り出し。
    /// 未完了の送信があっても順序を保つため送る (その分は送信待ちに並ぶが、押す・離すなどの回数だけに限られる)。
    public mutating func takeForFlush() -> NormalizedPoint? {
        guard let point = pending else { return nil }
        pending = nil
        inFlightCount += 1
        return point
    }

    /// 送っていた移動の送信が完了した。未完了が 0 件になったときだけ、残っている最新の位置を次に送る。
    public mutating func sendCompleted() -> NormalizedPoint? {
        if inFlightCount > 0 {
            inFlightCount -= 1
        }
        guard inFlightCount == 0 else { return nil }
        return takeForSend()
    }

    /// 未送信の位置だけを捨てる。生きている接続での取り消し (解放など) に使う。
    /// 未完了の送信の件数は保ち、その完了で 1 件ずつ減らす。
    public mutating func discardPending() {
        pending = nil
    }

    /// 未送信の位置も未完了の件数も捨てる。接続を手放す・張り替えるときだけに使う。
    public mutating func reset() {
        pending = nil
        inFlightCount = 0
    }
}

/// メニューのショートカットとして届いたキーの扱い。
public enum ViewerKeyEquivalentAction: Equatable, Sendable {
    /// 相手へ送る。解放は keyUp で届く (イベントタップがあるとき)。
    case forward
    /// 押下の直後に解放も送る。タップがないと ⌘ を押している間の keyUp が届かず、
    /// 同じショートカットの2回目が重複として捨てられるため。
    case forwardAndRelease
    /// 見る側のウィンドウを閉じるだけにする (Host 自体は終了させない)。
    case closeViewer
    /// 手元で通常どおり処理する。
    case passThrough

    public static func decide(
        keyCode: UInt16,
        rawFlags: UInt64,
        captureEnabled: Bool,
        canSendInput: Bool,
        tapActive: Bool
    ) -> ViewerKeyEquivalentAction {
        let flags = ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags)
        let isCommandOnly = flags == .command
        if captureEnabled, canSendInput {
            return tapActive ? .forward : .forwardAndRelease
        }
        // ⌘Q で常駐の Host を終了させない。見る側が前面のときはウィンドウを閉じるだけ
        if keyCode == 0x0C, isCommandOnly {
            return .closeViewer
        }
        return .passThrough
    }
}

/// 接続先を選ぶウィンドウでの ⌘Q の扱い。
/// 常駐の Host 自体を終了させず、選ぶウィンドウを閉じるだけにする
/// (メニューの「終了」は今までどおり終了する)。
public enum ViewerPickerKeyEquivalent {
    public static func shouldClosePicker(keyCode: UInt16, rawFlags: UInt64) -> Bool {
        keyCode == 0x0C && ViewerModifierTracker.keyModifiers(fromRawFlags: rawFlags) == .command
    }
}
