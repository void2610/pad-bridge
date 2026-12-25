import Foundation

/// Mac 側で、3 本指スワイプの向きをトラックパッドと同じ操作に変換したもの。
public enum DesktopAction: Equatable, Sendable {
    /// スペースを右隣 (true) か左隣 (false) へ切り替える。
    case switchSpace(toRight: Bool)
    /// Control+矢印のショートカット。上は Mission Control、下はアプリケーションウインドウ。
    case controlArrow(usage: Int)

    /// トラックパッドと同じく、左へスワイプすると右隣のスペースへ移る。
    public init(swipe direction: TouchInterpreter.SwipeDirection) {
        switch direction {
        case .left: self = .switchSpace(toRight: true)
        case .right: self = .switchSpace(toRight: false)
        case .up: self = .controlArrow(usage: KeyboardMapping.ArrowUsage.up)
        case .down: self = .controlArrow(usage: KeyboardMapping.ArrowUsage.down)
        }
    }
}

/// iPad のボタンやジェスチャーから Mac へ送る、キー操作の並び。
public enum RemoteKeys {
    public static let leftControl = 0xE0
    public static let leftOption = 0xE2
    public static let leftCommand = 0xE3
    public static let tab = 0x2B
    public static let f3 = 0x3C

    public static func tap(usage: Int, modifiers: KeyModifiers = []) -> [ControlMessage] {
        [.key(usage: usage, isDown: true, modifiers: modifiers), .key(usage: usage, isDown: false, modifiers: modifiers)]
    }

    /// Control を押したまま矢印キーを押す。トラックパッドの 3 本指スワイプと同じく、デスクトップの切り替えや Mission Control になる。
    public static func controlArrow(usage: Int) -> [ControlMessage] {
        withControl(tap(usage: usage, modifiers: [.control]))
    }

    /// macOS の「Dock にフォーカスを移動」(既定は Control+F3)。Dock を自動的に隠していても表示される。
    /// iPad の指ではカーソルをディスプレイの下端に置いたままにできず、Dock を表示できないため、こちらで表示する。
    public static func focusDock() -> [ControlMessage] {
        withControl(tap(usage: f3, modifiers: [.control]))
    }

    private static func withControl(_ messages: [ControlMessage]) -> [ControlMessage] {
        [.key(usage: leftControl, isDown: true, modifiers: [.control])]
            + messages
            + [.key(usage: leftControl, isDown: false, modifiers: [])]
    }
}

/// Command+Tab (Windows では Alt+Tab) のアプリ切り替え。タップのたびに修飾キーを押したまま Tab を送り、一定時間タップがなければ修飾キーを離して確定する。
/// iPadOS がハードウェアキーボードの Command+Tab を先に処理してしまうため、ボタンで代替する。
public struct AppSwitcher: Sendable {
    public static let commitDelay: TimeInterval = 1
    private var lastTap: TimeInterval?
    // 押したままの修飾キー。切り替えの途中で接続先が変わっても、押したときのキーを離す
    private var held: (usage: Int, modifier: KeyModifiers)?

    public init() {}

    public var isSwitching: Bool { lastTap != nil }

    public mutating func tap(at time: TimeInterval, isWindows: Bool = false) -> [ControlMessage] {
        if held == nil {
            held = isWindows ? (RemoteKeys.leftOption, .option) : (RemoteKeys.leftCommand, .command)
        }
        let held = held!
        let pressModifier: [ControlMessage] = lastTap == nil ? [.key(usage: held.usage, isDown: true, modifiers: [held.modifier])] : []
        lastTap = time
        return pressModifier + RemoteKeys.tap(usage: RemoteKeys.tab, modifiers: [held.modifier])
    }

    /// 最後のタップから確定までの時間が過ぎていれば修飾キーを離す。
    public mutating func commitIfDue(at time: TimeInterval) -> [ControlMessage] {
        guard let lastTap, time - lastTap >= Self.commitDelay else { return [] }
        return commit()
    }

    /// バックグラウンドに移るときなど、待たずに確定させる。
    public mutating func commit() -> [ControlMessage] {
        guard lastTap != nil, let held else { return [] }
        lastTap = nil
        self.held = nil
        return [.key(usage: held.usage, isDown: false, modifiers: [])]
    }
}

/// Mac で合成する/// Mac で合成するキーイベント 1 つ分。修飾キーは押下ではなく修飾状態の変化として送らないと、アプリが Command などを認識しない。
public struct MacKeyEvent: Equatable, Sendable {
    public var keyCode: UInt16
    public var isDown: Bool
    public var isFlagsChanged: Bool
    public var flags: UInt64

    public init?(usage: Int, isDown: Bool, modifiers: KeyModifiers) {
        guard let keyCode = KeyboardMapping.macVirtualKeyCode(forHIDUsage: usage) else { return nil }
        self.keyCode = keyCode
        self.isDown = isDown
        isFlagsChanged = KeyboardMapping.isModifier(macVirtualKeyCode: keyCode)
        flags = KeyboardMapping.eventFlags(modifiers: modifiers, macVirtualKeyCode: keyCode)
    }
}
