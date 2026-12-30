import AppKit
import ApplicationServices
import Foundation
import PadBridgeKit

/// リモートからのクリック後にフォーカスだけを調べる。入力内容や選択範囲は取得しない。
nonisolated enum TextFocus {
    static func sample(at point: CGPoint) -> (target: ClickFocus.Target, editorFocused: Bool) {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        // フォーカスだけでは、直前の入力欄にカーソルが残ったボタン操作と区別できない。
        // パスワード補完がフォーカスを取っても、直接押した編集可能な欄は優先する。
        let target = hitTest(point, in: system)
        let focused = target != .editor && focusedElement(in: system).map(acceptsText) == true
        return (target, focused)
    }

    private static func hitTest(_ point: CGPoint, in system: AXUIElement) -> ClickFocus.Target {
        var target: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &target) == .success,
              let target else { return .other }
        if acceptsText(target) { return .editor }
        switch attribute(target, kAXRoleAttribute) as? String {
        case kAXButtonRole, kAXRadioButtonRole, kAXCheckBoxRole, kAXPopUpButtonRole, kAXMenuButtonRole,
             kAXMenuItemRole, kAXTextFieldRole, kAXTextAreaRole, "AXLink":
            return .nonEditingControl
        default:
            // WebKit などは、入力欄の子要素を返す。最終判断にはフォーカスも使う。
            return .other
        }
    }

    private static func acceptsText(_ element: AXUIElement) -> Bool {
        AXUIElementSetMessagingTimeout(element, 0.1)

        func isWritable(_ attribute: String) -> Bool {
            var writable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(element, attribute as CFString, &writable) == .success && writable.boolValue
        }
        guard let role = attribute(element, kAXRoleAttribute) as? String,
              attribute(element, kAXEnabledAttribute) as? Bool != false,
              attribute(element, "AXReadOnly") as? Bool != true else { return false }
        let editable = attribute(element, "AXEditable") as? Bool
        if editable == false { return false }
        if role == kAXTextFieldRole {
            // WebKit は readonly の input でも選択文字列に書き込み可能と答える。
            // 一方パスワード欄では、編集可能でも選択文字列を扱えない。
            return isWritable(kAXValueAttribute) || editable == true
                || attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole
        }
        if role == kAXTextAreaRole || role == kAXComboBoxRole {
            if isWritable(kAXValueAttribute) || editable == true { return true }
            // WebKit の readonly な textarea でも AXSelectedText は書き込み可能になる。
            // 端末だけは、表示内容が読み取り専用でもキー入力を受け取れる。
            if role == kAXTextAreaRole { return isTerminal(element) }
        }
        return isWritable(kAXSelectedTextAttribute)
    }

    private static func isTerminal(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success,
              let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return ["com.mitchellh.ghostty", "com.apple.Terminal", "com.googlecode.iterm2"].contains(id)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func focusedElement(in system: AXUIElement) -> AXUIElement? {
        func asElement(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeDowncast(value, to: AXUIElement.self)
        }
        if let focused = asElement(attribute(system, kAXFocusedUIElementAttribute)) { return focused }
        guard let app = asElement(attribute(system, kAXFocusedApplicationAttribute)) else { return nil }
        AXUIElementSetMessagingTimeout(app, 0.1)
        return asElement(attribute(app, kAXFocusedUIElementAttribute))
    }
}
