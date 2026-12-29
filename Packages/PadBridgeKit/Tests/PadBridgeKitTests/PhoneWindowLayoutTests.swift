import CoreGraphics
@testable import PadBridgeKit
import Testing

struct PhoneWindowLayoutTests {
    private let main = CGRect(x: 0, y: 24, width: 1440, height: 850)
    private let phone = CGRect(x: 1440, y: 24, width: 480, height: 920)
    private let external = CGRect(x: -1920, y: 24, width: 1920, height: 1056)
    private let original = CGRect(x: -1400, y: 56, width: 1200, height: 800)

    @Test func rejectsInvalidOrUnboundedDimensions() {
        #expect(PhoneWindowLayout.supports(width: 480, height: 920, scale: 2))
        #expect(PhoneWindowLayout.supports(width: 920, height: 480, scale: 2))
        #expect(!PhoneWindowLayout.supports(width: Int.max, height: 480, scale: 2))
        #expect(!PhoneWindowLayout.supports(width: 480, height: -1, scale: 2))
        #expect(!PhoneWindowLayout.supports(width: 480, height: 920, scale: 3))
    }

    @Test func centersSmallWindowsAndKeepsOversizedTitleBarVisible() {
        #expect(PhoneWindowLayout.centeredOrigin(size: CGSize(width: 380, height: 700), in: phone) == CGPoint(x: 1490, y: 134))
        #expect(PhoneWindowLayout.centeredOrigin(size: CGSize(width: 700, height: 1024), in: phone) == phone.origin)
    }

    @Test func restoresAfterRotationButLeavesManuallyMovedWindowsAlone() {
        let areas: [UInt32: CGRect] = [1: main, 2: phone, 3: external]
        let saved = PhoneWindowLayout(window: original, usableAreas: areas)
        let rotated = CGRect(x: 1440, y: 24, width: 920, height: 480)
        let changed: [UInt32: CGRect] = [1: main, 2: rotated, 3: external]
        #expect(saved.restore(current: rotated, phoneID: 2, mainID: 1, usableAreas: changed) == original)
        #expect(saved.restore(current: main, phoneID: 2, mainID: 1, usableAreas: changed) == nil)
    }

    @Test func restoresWideWindowEvenWhenItOverflowsOntoAnotherMonitor() {
        let narrow = CGRect(x: -400, y: 24, width: 400, height: 740)
        let areas: [UInt32: CGRect] = [1: main, 2: narrow]
        let saved = PhoneWindowLayout(window: main, usableAreas: areas)
        let oversized = CGRect(origin: narrow.origin, size: CGSize(width: 960, height: 740))
        #expect(saved.restore(current: oversized, phoneID: 2, mainID: 1, usableAreas: areas) == main)
    }

    @Test func recoversWindowsFromDisconnectedMonitorAndNewPhoneWindows() {
        let areas: [UInt32: CGRect] = [1: main, 2: phone, 3: external]
        for frame in [original, phone] {
            let saved = PhoneWindowLayout(window: frame, usableAreas: areas)
            let target = saved.restore(current: phone, phoneID: 2, mainID: 1, usableAreas: [1: main, 2: phone])
            #expect(main.contains(target ?? .null))
            #expect(saved.restore(current: phone, phoneID: 2, mainID: 2, usableAreas: [2: phone]) == nil)
        }
    }
}
