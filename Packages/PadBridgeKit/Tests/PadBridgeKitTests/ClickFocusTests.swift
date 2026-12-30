import Foundation
import PadBridgeKit
import Testing

struct ClickFocusTests {
    @Test func clickNumbersRequireOptInAndRoundTrip() throws {
        let previous = HostStatus(canCaptureScreen: true, canControlInput: true, supportsWorkspace: true)
        let data = try JSONEncoder().encode(previous)
        #expect(try JSONDecoder().decode(HostStatus.self, from: data).supportsFocusSequence == nil)
        let message = ControlMessage.textFocusSequence(UInt64.max)
        let bytes = try JSONEncoder().encode(message)
        #expect(try JSONDecoder().decode(ControlMessage.self, from: bytes) == message)
        #expect(!message.allowedDuringTransferApproval)
    }

    @Test func aButtonThatKeepsTheOldEditorFocusedDoesNotOpenTheKeyboard() {
        var click = ClickFocus()
        let decisions = (0 ..< 4).map { _ in
            click.shouldOpenKeyboard(target: .nonEditingControl, editorFocused: true)
        }
        #expect(decisions == [false, false, false, false])
    }

    @Test func aButtonCanFocusAnEditorAfterAnAnimation() {
        var click = ClickFocus()
        let decisions = [true, false, true].map {
            click.shouldOpenKeyboard(target: .nonEditingControl, editorFocused: $0)
        }
        #expect(decisions == [false, false, true])
    }

    @Test func acceptsPasswordFieldsAndEditorsWithNestedContent() {
        var click = ClickFocus()
        let password = click.shouldOpenKeyboard(target: .editor, editorFocused: false)
        let child = click.shouldOpenKeyboard(target: .other, editorFocused: true)
        let label = click.shouldOpenKeyboard(target: .other, editorFocused: false)
        #expect(password && child && !label)
    }
}
