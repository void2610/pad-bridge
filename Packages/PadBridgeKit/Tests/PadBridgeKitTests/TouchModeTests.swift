import CoreGraphics
@testable import PadBridgeKit
import Testing

struct TouchModeTests {
    let start = CGPoint(x: 66, y: 121)
    let end = CGPoint(x: 114, y: 198)

    @Test func dragStartsAtContactAndCancelReleasesOnce() {
        var input = TouchInterpreter(mode: .drag)
        #expect(input.began(touch: 10, at: start, time: 0).isEmpty)
        #expect(input.moved(touch: 10, to: end, time: 0.1) == [
            .move(start), .press(.left, isDown: true, at: start), .move(end),
        ])
        #expect(input.cancelAll() == [.press(.left, isDown: false, at: end)])
        #expect(input.cancelled(touch: 10).isEmpty)
        #expect(input.ended(touch: 10, at: start, time: 0.3).isEmpty)
        #expect(!input.isWaitingForLongPress)
    }

    @Test(arguments: TouchInterpreter.Mode.allCases)
    func letterboxDoesNotClickEdgesAndStillAcceptsDockSwipe(_ mode: TouchInterpreter.Mode) {
        var input = TouchInterpreter(mode: mode)
        input.directContent = CGRect(x: 0, y: 200, width: 400, height: 240)
        input.bottomEdge = 780
        _ = input.began(touch: 1, at: start, time: 0)
        let actions = input.ended(touch: 1, at: start, time: 0.06)
        #expect(actions.isEmpty == (mode != .trackpad))
        _ = input.began(touch: 1, at: start, time: 0.1)
        #expect(input.longPressTimerFired().isEmpty == (mode != .trackpad))
        #expect(input.moved(touch: 1, to: end, time: 0.7).isEmpty == (mode != .trackpad))
        _ = input.cancelAll()
        _ = input.began(touch: 2, at: CGPoint(x: 150, y: 770), time: 1)
        #expect(input.moved(touch: 2, to: CGPoint(x: 150, y: 680), time: 1.2) == [.bottomEdgeSwipe])
    }

    @Test(arguments: TouchInterpreter.Mode.allCases)
    func interruptedDragDoesNotReleaseTwice(_ mode: TouchInterpreter.Mode) {
        var input = TouchInterpreter(mode: mode)
        _ = input.began(touch: 1, at: start, time: 0)
        _ = input.longPressTimerFired()
        let drag = input.moved(touch: 1, to: end, time: 0.65)
        #expect(drag.contains(.press(.left, isDown: true, at: start)))
        _ = input.began(touch: 2, at: start, time: 0.67)
        #expect(input.cancelled(touch: 2).isEmpty)
        #expect(input.cancelAll() == [.press(.left, isDown: false, at: end)])
        #expect(input.cancelAll().isEmpty)
        #expect(input.ended(touch: 1, at: end, time: 0.75).isEmpty)
        #expect(input.cancelled(touch: 1).isEmpty)
    }

    @Test(arguments: TouchInterpreter.Mode.allCases)
    func shortPinchAndParallelMovementAreDistinct(_ mode: TouchInterpreter.Mode) {
        var input = TouchInterpreter(mode: mode)
        _ = input.began(touch: 1, at: CGPoint(x: 100, y: 100), time: 0)
        _ = input.began(touch: 2, at: CGPoint(x: 140, y: 100), time: 0.01)
        var scroll = input
        #expect(input.moved(touch: 1, to: CGPoint(x: 92, y: 100), time: 0.1).isEmpty)
        let actions = input.moved(touch: 2, to: CGPoint(x: 148, y: 100), time: 0.1)
        #expect(actions == [.zoom(scale: 1.4, center: CGPoint(x: 120, y: 100), translation: .zero)])
        #expect(scroll.moved(touch: 1, to: CGPoint(x: 84, y: 100), time: 0.1).isEmpty)
        let movement = scroll.moved(touch: 2, to: CGPoint(x: 124, y: 100), time: 0.1)
        #expect(movement == [.move(CGPoint(x: 120, y: 100)), .scroll(dx: -16, dy: 0)])
    }

    @Test func quickDragAndQuickSwipeDoNotClick() {
        var drag = TouchInterpreter(mode: .drag)
        _ = drag.began(touch: 1, at: start, time: 0)
        #expect(drag.ended(touch: 1, at: end, time: 0.02) == [
            .move(start), .press(.left, isDown: true, at: start), .move(end), .press(.left, isDown: false, at: end),
        ])
        var pad = TouchInterpreter(mode: .trackpad)
        _ = pad.began(touch: 1, at: start, time: 0)
        #expect(pad.ended(touch: 1, at: end, time: 0.02) == [.relativeMove(dx: 48, dy: 77, interval: 0.02)])
    }

    @Test func trackpadDeltasRestartAtEachContact() {
        var pad = TouchInterpreter(mode: .trackpad)
        _ = pad.began(touch: 1, at: start, time: 0)
        #expect(pad.moved(touch: 1, to: end, time: 0.125) == [.relativeMove(dx: 48, dy: 77, interval: 0.125)])
        #expect(pad.ended(touch: 1, at: end, time: 0.25).isEmpty)
        _ = pad.began(touch: 3, at: .zero, time: 1)
        #expect(pad.moved(touch: 3, to: CGPoint(x: 0, y: 5), time: 1.125) == [.relativeMove(dx: 0, dy: 5, interval: 0.125)])
        #expect(pad.cancelAll().isEmpty)
    }

    @Test func trackpadLongPressDragsUntilLift() {
        var pad = TouchInterpreter(mode: .trackpad)
        _ = pad.began(touch: 1, at: start, time: 0)
        #expect(pad.longPressTimerFired() == [.longPressRecognized])
        #expect(pad.moved(touch: 1, to: end, time: 0.625) == [
            .move(start), .press(.left, isDown: true, at: start), .relativeMove(dx: 48, dy: 77, interval: 0.5),
        ])
        #expect(pad.ended(touch: 1, at: end, time: 0.75) == [.press(.left, isDown: false, at: end)])
    }

    @Test(arguments: TouchInterpreter.Mode.allCases)
    func twoFingersStillScrollAndBottomSwipeShowsDock(_ mode: TouchInterpreter.Mode) {
        var input = TouchInterpreter(mode: mode)
        _ = input.began(touch: 1, at: start, time: 0)
        _ = input.began(touch: 2, at: CGPoint(x: 176, y: 121), time: 0.015)
        let actions = input.moved(touch: 1, to: CGPoint(x: 66, y: 151), time: 0.1)
        #expect(actions == [.move(CGPoint(x: 121, y: 121)), .scroll(dx: 0, dy: 15)])
        #expect(input.cancelAll() == [.scrollEnded(velocityX: 0, velocityY: 0)])
        input.bottomEdge = end.y + 1
        _ = input.began(touch: 3, at: end, time: 1)
        #expect(input.moved(touch: 3, to: start, time: 1.15) == [.bottomEdgeSwipe])
        #expect(input.ended(touch: 3, at: start, time: 1.3).isEmpty)
    }

    @Test func pointerRemembersAbsolutePositionAndClampsToVisiblePixels() {
        var pointer = TouchPointer()
        let view = CGRect(x: 0, y: 0, width: 400, height: 600)
        let video = CGRect(x: -200, y: -300, width: 800, height: 1200)
        #expect(pointer.place(at: CGPoint(x: 120, y: 60), video: video) == NormalizedPoint(x: 0.4, y: 0.3))
        #expect(pointer.move(dx: -9000, dy: 9000, interval: 0.2, video: video, area: view) == NormalizedPoint(x: 0.25, y: 0.75))
        #expect(pointer.move(dx: 5000, dy: -5000, interval: 0, video: video, area: view) == NormalizedPoint(x: 0.75, y: 0.25))
        #expect(pointer.move(dx: .nan, dy: 0, interval: 0, video: video, area: view) == NormalizedPoint(x: 0.75, y: 0.25))
    }

    @Test func pointerSpeedAllowsPreciseAdjustmentAndLongSwipes() {
        let area = CGRect(x: 0, y: 0, width: 340, height: 620)
        var pointer = TouchPointer()
        let slow = pointer.move(dx: 20, dy: 0, interval: 0.5, video: area, area: area)
        let fast = pointer.move(dx: 20, dy: 0, interval: 0.02, video: area, area: area)
        #expect((slow.x - 0.5) * 340 < 20)
        #expect((fast.x - slow.x) * 340 > 30)
    }

    @Test(arguments: [0.01, 0.4, 0.8, 0.99])
    func keyboardKeepsTextSizeAndFieldVisible(_ y: Double) {
        let screen = CGRect(x: 0, y: 0, width: 390, height: 700)
        let visible = CGRect(x: 0, y: 0, width: 390, height: 400)
        let fit = CGRect(x: 84, y: 0, width: 390 * 4.0 / 7, height: 400)
        let original = ScreenZoom()
        let typing = original.typing(at: NormalizedPoint(x: 0.5, y: y), original: screen, fitted: fit, area: visible)
        let shown = typing.rect(fitted: fit, in: visible)
        #expect(abs(shown.width - screen.width) < 0.01)
        #expect(visible.contains(CGPoint(x: shown.midX, y: shown.minY + y * shown.height)))
        #expect(original.rect(fitted: screen, in: screen) == screen)
    }
}
