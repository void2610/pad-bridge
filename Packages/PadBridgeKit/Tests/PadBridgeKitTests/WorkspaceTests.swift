import Foundation
@testable import PadBridgeKit
import Testing

struct WorkspaceTests {
    @Test func phoneFollowsViewportRotation() throws {
        let portrait = try #require(PhoneCanvas(viewport: CGSize(width: 393, height: 720), moreSpace: false))
        let landscape = try #require(PhoneCanvas(viewport: CGSize(width: 720, height: 393), moreSpace: false))
        #expect(portrait.width == landscape.height)
        #expect(portrait.height == landscape.width)
        #expect(portrait.scale == 2)
        #expect(portrait.isSupported)
        let more = try #require(PhoneCanvas(viewport: CGSize(width: 393, height: 720), moreSpace: true))
        #expect(more.width == 788)
        #expect(more.height == 1443)
    }

    @Test func desktopModesForPhoneViewports() throws {
        let portrait = PhoneCanvas.desktopSize(width: 393, height: 697)
        #expect(portrait.width == 525)
        #expect(portrait.height == 931)
        let landscape = PhoneCanvas.desktopSize(width: 734, height: 311)
        #expect(landscape.width == 1239)
        #expect(landscape.height == 525)
        let larger = try #require(PhoneCanvas(viewport: CGSize(width: 734, height: 311), moreSpace: true))
        #expect(larger.width > landscape.width)
        #expect(larger.height > landscape.height)
        let pad = PhoneCanvas.desktopSize(width: 1180, height: 820)
        #expect(pad.width == 1180 && pad.height == 820)
        #expect(PhoneCanvas.desktopSize(width: 2048, height: 160).width == 2048)
    }

    @Test func systemSettingsFitsPortraitWithoutRepeatedGrowth() throws {
        let phone = try #require(PhoneCanvas(viewport: CGSize(width: 393, height: 697), moreSpace: false))
        let settings = CGSize(width: 715, height: 545)
        let size = try #require(phone.fittingDesktop(window: settings, usableArea: CGSize(width: 525, height: 906),
                                                     display: CGSize(width: 525, height: 931)))
        #expect(size.width >= 719)
        #expect(abs(size.height * phone.width - size.width * phone.height) <= max(phone.width, phone.height))
        let display = CGSize(width: size.width, height: size.height)
        let area = CGSize(width: display.width, height: display.height - 25)
        #expect(phone.fittingDesktop(window: settings, usableArea: area, display: display) == nil)
        #expect(phone.fittingDesktop(window: CGSize(width: area.width + 0.5, height: area.height + 1),
                                     usableArea: area, display: display) == nil)
    }

    @Test func finderAndSafariRespectUsableArea() throws {
        let phone = try #require(PhoneCanvas(viewport: CGSize(width: 734, height: 311), moreSpace: false))
        let display = CGSize(width: 1239, height: 525)
        let usable = CGSize(width: 1175, height: 500)
        // Finder と Safari のウィンドウを想定。左に 64 pt の Dock、上に 25 pt のメニューバー。
        let finder = CGSize(width: 680, height: 450)
        #expect(phone.fittingDesktop(window: finder, usableArea: usable, display: display) == nil)
        let safari = CGSize(width: 1200.5, height: 575.5)
        let next = try #require(phone.fittingDesktop(window: safari, usableArea: usable, display: display))
        #expect(next.width >= 1265 && next.height >= 601)
        #expect(abs(next.height * phone.width - next.width * phone.height) <= max(phone.width, phone.height))
        let wider = try #require(phone.fittingDesktop(window: CGSize(width: 1200, height: 480),
                                                      usableArea: usable, display: display))
        #expect(wider.width >= 1264 && wider.height >= 525)
    }

    @Test func largeWindowsPrioritizeContainmentAtDisplayLimit() throws {
        let phone = try #require(PhoneCanvas(viewport: CGSize(width: 393, height: 697), moreSpace: false))
        let display = CGSize(width: 525, height: 931)
        let area = CGSize(width: 525, height: 906)
        let unityHub = try #require(phone.fittingDesktop(window: CGSize(width: 1280, height: 720),
                                                        usableArea: area, display: display))
        #expect(unityHub.width >= 1280 && unityHub.width < 1300)
        #expect(unityHub.height == 2048)
        let full = try #require(phone.fittingDesktop(window: CGSize(width: 2048, height: 2023),
                                                    usableArea: area, display: display))
        #expect(full.width == 2048 && full.height == 2048)
        #expect(phone.fittingDesktop(window: CGSize(width: 1280, height: 2024), usableArea: area, display: display) == nil)
        #expect(phone.fittingDesktop(window: CGSize(width: 1280, height: CGFloat.nan), usableArea: area, display: display) == nil)
        #expect(phone.fittingDesktop(window: CGSize(width: 1280, height: 720), usableArea: .zero, display: display) == nil)
    }

    @Test func desktopFittingKeepsHiDPIFloorsAndExistingExpansion() throws {
        let phone = try #require(PhoneCanvas(viewport: CGSize(width: 393, height: 697), moreSpace: false))
        let small = try #require(phone.fittingDesktop(window: CGSize(width: 420, height: 450),
                                                     usableArea: CGSize(width: 393, height: 672),
                                                     display: CGSize(width: 393, height: 697)))
        #expect(small.width >= 525 && small.height >= 800)
        let expanded = try #require(phone.fittingDesktop(window: CGSize(width: 1290, height: 720),
                                                        usableArea: CGSize(width: 1284, height: 2023),
                                                        display: CGSize(width: 1284, height: 2048)))
        #expect(expanded.width >= 1290 && expanded.height == 2048)
    }

    @Test func clampsAtPhysicalLimitAndRejectsInvalidWireSizes() throws {
        let wide = try #require(PhoneCanvas(viewport: CGSize(width: 3000, height: 1500), moreSpace: true))
        #expect(wide.width == 2048)
        #expect(wide.height == 1024)
        #expect(PhoneCanvas(viewport: .zero, moreSpace: true) == nil)
        #expect(PhoneCanvas(viewport: CGSize(width: CGFloat.infinity, height: 800), moreSpace: false) == nil)
        let invalid = try JSONDecoder().decode(PhoneCanvas.self, from: Data(#"{"width":-1,"height":720,"scale":2}"#.utf8))
        #expect(!invalid.isSupported)
    }

    @Test func legacyAndWindowsHostsOmitFeatureFlag() throws {
        for platform: HostPlatform? in [nil, .windows] {
            let status = HostStatus(canCaptureScreen: true, canControlInput: true, platform: platform)
            let encoded = try JSONEncoder().encode(status)
            #expect(!String(decoding: encoded, as: UTF8.self).contains("supportsWorkspace"))
            #expect(try JSONDecoder().decode(HostStatus.self, from: encoded).supportsWorkspace == nil)
        }
    }

    @Test func localConfirmationBlocksOnlyRemoteActions() {
        let blocked: [ControlMessage] = [
            .mouseButton(.left, isDown: true, at: .init(x: 0.5, y: 0.5)),
            .key(usage: 40, isDown: true, modifiers: []), .insertText("test"),
            .voiceInput(isActive: true), .macAudio(isEnabled: true), .showDock,
            .phoneDock(.activate(id: "com.example.App")), .moveFrontWindow(toDisplay: 1),
        ]
        let allowed: [ControlMessage] = [
            .macAudio(isEnabled: false), .voiceInput(isActive: false), .releaseHeldInput,
            .transfer(.failed(UUID(), .cancelled)), .requestKeyFrame,
            .phoneDock(.requestCatalog(offset: 0)), .phoneDock(.requestIcon(id: "com.example.App")),
        ]
        for message in blocked { #expect(!message.allowedDuringTransferApproval) }
        for message in allowed { #expect(message.allowedDuringTransferApproval) }
    }

    @Test func workspaceControlWireRoundTrip() throws {
        let canvas = try #require(PhoneCanvas(viewport: CGSize(width: 390, height: 740), moreSpace: false))
        let messages: [ControlMessage] = [
            .welcome(hostName: "test", status: .init(canCaptureScreen: true, canControlInput: true, supportsWorkspace: true)),
            .phoneDisplay(canvas), .phoneDisplay(nil), .phoneDisplayResult(canvas, available: true),
            .phoneFullScreen(true), .observeTextFocus(true), .editableFocus(false),
            .phoneDock(.activate(id: "com.example.App")),
            .transfer(.chunk(UUID(), offset: 65536, bytes: Data(repeating: 0xA5, count: 65536))),
        ]
        for message in messages {
            let wire = WireMessage.control(message)
            let encoded = try wire.encoded()
            #expect(try WireMessage(type: encoded.type, payload: encoded.payload) == wire)
        }
    }
}
