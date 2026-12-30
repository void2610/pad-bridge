/// クリック直後から同じ場所を複数回調べる。ボタンを押しても以前の入力欄が
/// フォーカスを保つアプリがある。いったん外れてから入力欄に移った場合は開く。
public struct ClickFocus: Sendable {
    public enum Target: Sendable {
        case editor
        case nonEditingControl
        case other
    }

    private var observedNoEditor = false

    public init() {}

    public mutating func shouldOpenKeyboard(target: Target, editorFocused: Bool) -> Bool {
        if target == .editor { return true }
        guard editorFocused else {
            observedNoEditor = true
            return false
        }
        return target != .nonEditingControl || observedNoEditor
    }
}
