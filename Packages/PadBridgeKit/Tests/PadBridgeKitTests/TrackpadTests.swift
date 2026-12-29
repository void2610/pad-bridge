import CoreGraphics
import Foundation
@testable import PadBridgeKit
import Testing

struct TrackpadTests {
    @Test func olderHostsDoNotOptIn() throws {
        let data = Data(#"{"canCaptureScreen":true,"canControlInput":true,"typelessCannotReadPadMicrophone":false,"typelessUsesOtherMicrophone":false,"canRelayMicrophone":true}"#.utf8)
        #expect(try JSONDecoder().decode(HostStatus.self, from: data).supportsTrackpad == nil)
    }

    @Test func wireRoundTripsAndApprovalBlocksInput() throws {
        let point = NormalizedPoint(x: 0.65, y: 0.31)
        let events: [TrackpadEvent] = [
            .observe(true), .observe(false), .motion(dx: -0.21, dy: 0.35, within: .full),
            .scroll(dx: 0, dy: 0.03, within: .full), .button(.left, isDown: true, within: .full),
            .button(.right, isDown: false, within: .full), .position(point), .position(nil), .outsideView, .focus(point), .focus(nil),
        ]
        for event in events {
            let message = ControlMessage.trackpad(displayID: 42, event: event)
            let bytes = try JSONEncoder().encode(message)
            #expect(try JSONDecoder().decode(ControlMessage.self, from: bytes) == message)
            #expect(message.allowedDuringTransferApproval == (event == .observe(false)))
        }
    }

    @Test func cursorUsesTheVisibleRectangleWithoutTheVideoMargin() throws {
        let region = try #require(VideoRegion.interactive(video: CGRect(x: -20, y: -10, width: 200, height: 100),
                                                          area: CGRect(x: 0, y: 0, width: 100, height: 80)))
        #expect(region == VideoRegion(x: 0.1, y: 0.1, width: 0.5, height: 0.8))
        #expect(!region.includes(NormalizedPoint(x: 0.8, y: 0.2)))
        #expect(region.includes(NormalizedPoint(x: 0.2, y: 0.3)))
        #expect(region.movingCursor(from: nil, dx: 0, dy: 0) == nil)
        #expect(region.movingCursor(from: nil, dx: .nan, dy: 1) == nil)
        #expect(region.movingCursor(from: nil, dx: 0.5, dy: -0.5) == NormalizedPoint(x: 0.6, y: 0.1))
        #expect(region.movingCursor(from: NormalizedPoint(x: 0.8, y: 0.75), dx: -0.1, dy: 0.25) == NormalizedPoint(x: 0.5, y: 0.9))
        #expect(VideoRegion.interactive(video: .zero, area: .zero) == nil)
    }

    @Test func sliderAffectsOnlyRelativeMotion() {
        let delta = TouchPointer.delta(dx: 3, dy: -2, interval: 0.04)
        let doubled = TouchPointer.delta(dx: 3, dy: -2, interval: 0.04, sensitivity: 2)
        #expect(doubled.dx == delta.dx * 2 && doubled.dy == delta.dy * 2)
        var cursor = TouchPointer()
        let video = CGRect(x: 30, y: 60, width: 300, height: 600)
        let start = cursor.place(at: CGPoint(x: 60, y: 240), video: video)
        #expect(start == NormalizedPoint(x: 0.1, y: 0.3))
        let end = cursor.move(dx: 3, dy: -2, interval: 0.04, video: video, area: video, sensitivity: 2)
        #expect(abs(end.x - start.x - doubled.dx / 300) < 0.00001)
        #expect(abs(end.y - start.y - doubled.dy / 600) < 0.00001)
    }

    @Test func trackpadCarriesHeldModifiersUntilRelease() {
        let down = ControlMessage.trackpad(displayID: 6, event: .button(.left, isDown: true, within: .full))
        let up = ControlMessage.trackpad(displayID: 6, event: .button(.left, isDown: false, within: .full))
        var latch = PointerModifierHold()
        let start = latch.wrap([down], modifiers: .shift)
        let end = latch.wrap([up], modifiers: [])
        #expect(start.didUseModifiers)
        #expect(start.messages + end.messages == RemoteKeys.withModifiers(.shift, [down, up]))
    }

    @Test func pinOrderAndLimits() {
        #expect(WorkShortcut.pinned("save,undo,save,notKnown") == [.save, .undo])
        #expect(WorkShortcut.pinned("") == WorkShortcut.defaults)
        #expect(WorkShortcut.pinned(WorkShortcut.stored(WorkShortcut.allCases)) == Array(WorkShortcut.allCases.prefix(12)))
    }

    @Test func shortcutsUseHostKeyboard() throws {
        #expect(WorkShortcut.overview.swipe == .up && WorkShortcut.windows.swipe == .down)
        #expect(WorkShortcut.nextSpace.swipe.map { DesktopAction(swipe: $0) } == .switchSpace(toRight: true))
        #expect(WorkShortcut.previousSpace.swipe.map { DesktopAction(swipe: $0) } == .switchSpace(toRight: false))
        for action in WorkShortcut.allCases where action.swipe == nil && ![.fit, .switchApp, .dock].contains(action) {
            let key = try #require(action.key(windows: false))
            #expect(KeyboardMapping.macVirtualKeyCode(forHIDUsage: key.usage) != nil)
            #expect(action.key(windows: true) != nil)
        }
        #expect(WorkShortcut.save.key(windows: false)?.modifiers == .command)
        #expect(WorkShortcut.save.key(windows: true)?.modifiers == .control)
        #expect(WorkShortcut.redo.key(windows: false)?.modifiers == [.command, .shift])
        #expect(WorkShortcut.redo.key(windows: true)?.usage == 0x1C)
        #expect(WorkShortcut.shiftTab.key(windows: false)?.modifiers == .shift)
        #expect(WorkShortcut.fit.key(windows: true) == nil)
    }
}
