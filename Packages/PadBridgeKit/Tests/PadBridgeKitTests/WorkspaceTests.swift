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
