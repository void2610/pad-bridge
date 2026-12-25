import Foundation

/// Windows につないでいる間、ハードウェアキーボードの ⌘ を Ctrl として送るための置き換え。
/// ⌘C・⌘V・⌘Z がそのまま使え、⌘L が Win+L になって PC がロックされるのを防ぐ。
/// 画面上のキーのバーの Win や Windows のショートカットは、ここを通さずに Win として送る。
public struct CommandControlRemapper: Sendable {
    // 押したときの ⌘ の usage に対して、実際に送った usage。
    // 押している間に接続先が変わっても、解放は押したときと同じキーで送って押しっぱなしにしない
    private var sentUsageByCommand: [Int: Int] = [:]

    public init() {}

    public mutating func map(_ message: ControlMessage, isWindows: Bool) -> ControlMessage {
        guard case let .key(usage, isDown, modifiers) = message else { return message }
        if usage == 0xE3 || usage == 0xE7 {
            let sentUsage: Int
            if isDown {
                sentUsage = isWindows ? usage - 0x03 : usage
                sentUsageByCommand[usage] = sentUsage
            } else {
                sentUsage = sentUsageByCommand.removeValue(forKey: usage) ?? (isWindows ? usage - 0x03 : usage)
            }
            return .key(usage: sentUsage, isDown: isDown, modifiers: remapped(modifiers, asControl: sentUsage != usage))
        }
        // ⌘ を Ctrl として押している間は、ほかのキーに付く修飾キーも Ctrl にする
        let asControl = isWindows || sentUsageByCommand.values.contains { $0 == 0xE0 || $0 == 0xE4 }
        return .key(usage: usage, isDown: isDown, modifiers: remapped(modifiers, asControl: asControl))
    }

    /// 接続先が変わるときに、押したままの ⌘ (または置き換えた Ctrl) を離す。
    public mutating func releaseHeldCommand() -> [ControlMessage] {
        let messages = sentUsageByCommand.sorted { $0.key < $1.key }.map { _, sentUsage in
            ControlMessage.key(usage: sentUsage, isDown: false, modifiers: sentUsage == 0xE3 || sentUsage == 0xE7 ? [.command] : [.control])
        }
        sentUsageByCommand = [:]
        return messages
    }

    /// 切断したときなど、Host 側で押しっぱなしが解除済みのときに記録だけ消す。
    public mutating func reset() {
        sentUsageByCommand = [:]
    }

    private func remapped(_ modifiers: KeyModifiers, asControl: Bool) -> KeyModifiers {
        guard asControl, modifiers.contains(.command) else { return modifiers }
        return modifiers.subtracting(.command).union(.control)
    }
}
