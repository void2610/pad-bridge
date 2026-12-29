import Foundation

/// パネルと固定バーで同じショートカットを使う。保存するのは操作の識別子だけ。
public enum WorkShortcut: String, CaseIterable, Sendable {
    case undo, redo, cut, copy, paste, selectAll, find, save, newDocument
    case back, forward, reload, address, newTab, previousTab, nextTab, reopenTab, zoomIn, zoomOut, actualSize
    case escape, tab, shiftTab, enter, up, down, left, right, home, end, pageUp, pageDown
    case switchApp, search, fit, dock, overview, windows, previousSpace, nextSpace

    public var swipe: TouchInterpreter.SwipeDirection? {
        switch self {
        case .overview: .up
        case .windows: .down
        case .previousSpace: .right
        case .nextSpace: .left
        default: nil
        }
    }

    public static let defaults: [Self] = [.escape, .tab, .undo, .copy, .paste, .find, .save, .switchApp]
    public static let maxPinned = 12

    public static func pinned(_ string: String) -> [Self] {
        var seen = Set<Self>()
        let items = string.split(separator: ",").compactMap { Self(rawValue: String($0)) }.filter { seen.insert($0).inserted }
        return items.isEmpty ? defaults : Array(items.prefix(maxPinned))
    }

    public static func stored(_ items: [Self]) -> String {
        items.map(\.rawValue).joined(separator: ",")
    }

    /// 端末の画面操作は nil。Windows の編集系には Ctrl を使い、戻る・進むだけは Alt を使う。
    public func key(windows: Bool) -> (usage: Int, modifiers: KeyModifiers)? {
        let command: KeyModifiers = windows ? .control : .command
        switch self {
        case .undo: return (0x1D, command)
        case .redo: return windows ? (0x1C, command) : (0x1D, [.command, .shift])
        case .cut: return (0x1B, command)
        case .copy: return (0x06, command)
        case .paste: return (0x19, command)
        case .selectAll: return (0x04, command)
        case .find: return (0x09, command)
        case .save: return (0x16, command)
        case .newDocument: return (0x11, command)
        case .back: return windows ? (0x50, .option) : (0x2F, .command)
        case .forward: return windows ? (0x4F, .option) : (0x30, .command)
        case .reload: return (0x15, command)
        case .address: return (0x0F, command)
        case .newTab: return (0x17, command)
        case .previousTab: return (0x2B, [.control, .shift])
        case .nextTab: return (0x2B, .control)
        case .reopenTab: return (0x17, command.union(.shift))
        case .zoomIn: return (0x2E, command)
        case .zoomOut: return (0x2D, command)
        case .actualSize: return (0x27, command)
        case .escape: return (0x29, [])
        case .tab: return (0x2B, [])
        case .shiftTab: return (0x2B, .shift)
        case .enter: return (0x28, [])
        case .up: return (0x52, [])
        case .down: return (0x51, [])
        case .left: return (0x50, [])
        case .right: return (0x4F, [])
        case .home: return (0x4A, [])
        case .end: return (0x4D, [])
        case .pageUp: return (0x4B, [])
        case .pageDown: return (0x4E, [])
        case .search: return windows ? (0x16, .command) : (0x2C, .command)
        case .switchApp, .fit, .dock, .overview, .windows, .previousSpace, .nextSpace: return nil
        }
    }
}
