import Foundation
@testable import PadBridgeKit
import Testing

struct HostPlatformTests {
    private func decodeStatus(platformJSON: String?) throws -> HostStatus {
        let platform = platformJSON.map { ",\"platform\":\($0)" } ?? ""
        let json = Data("""
        {"canCaptureScreen":true,"canControlInput":true,"canRelayMicrophone":true,\
        "typelessCannotReadPadMicrophone":false,"typelessUsesOtherMicrophone":false\(platform)}
        """.utf8)
        return try JSONDecoder().decode(HostStatus.self, from: json)
    }

    /// Windows の Host が送る "windows" を読み取ること。
    @Test func windowsPlatformIsDecoded() throws {
        let status = try decodeStatus(platformJSON: "\"windows\"")
        #expect(status.platform == .windows)
        #expect(status.isWindows)
    }

    /// 項目が無い古い Mac の Host は Mac として扱うこと。
    @Test func missingPlatformIsMac() throws {
        let status = try decodeStatus(platformJSON: nil)
        #expect(status.platform == nil)
        #expect(!status.isWindows)
    }

    /// null や未知の値でもデコードに失敗せず、Mac として扱うこと。
    @Test func nullAndUnknownPlatformsAreMac() throws {
        #expect(try !decodeStatus(platformJSON: "null").isWindows)
        #expect(try decodeStatus(platformJSON: "\"linux\"").platform == .mac)
        #expect(try !decodeStatus(platformJSON: "42").isWindows)
    }

    /// Mac の Host は今までどおり platform を送らないこと (古い iPad アプリとの組み合わせを変えない)。
    @Test func macStatusOmitsPlatform() throws {
        let status = HostStatus(canCaptureScreen: true, canControlInput: true)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any]
        #expect(json?["platform"] == nil)
        let windows = HostStatus(canCaptureScreen: true, canControlInput: true, platform: .windows)
        let windowsJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(windows)) as? [String: Any]
        #expect(windowsJSON?["platform"] as? String == "windows")
    }
}

struct CommandControlRemapperTests {
    /// Windows では ⌘C が Ctrl+C になり、⌘L が Win+L にならないこと。
    @Test func commandBecomesControlOnWindows() {
        var remapper = CommandControlRemapper()
        #expect(remapper.map(.key(usage: 0xE3, isDown: true, modifiers: [.command]), isWindows: true)
            == .key(usage: 0xE0, isDown: true, modifiers: [.control]))
        #expect(remapper.map(.key(usage: 0x06, isDown: true, modifiers: [.command]), isWindows: true)
            == .key(usage: 0x06, isDown: true, modifiers: [.control]))
        #expect(remapper.map(.key(usage: 0x0F, isDown: true, modifiers: [.command]), isWindows: true)
            == .key(usage: 0x0F, isDown: true, modifiers: [.control]))
        #expect(remapper.map(.key(usage: 0xE3, isDown: false, modifiers: []), isWindows: true)
            == .key(usage: 0xE0, isDown: false, modifiers: []))
    }

    /// 右の ⌘ も右の Ctrl になること。ほかの修飾キーはそのまま。
    @Test func rightCommandAndOtherModifiers() {
        var remapper = CommandControlRemapper()
        #expect(remapper.map(.key(usage: 0xE7, isDown: true, modifiers: [.command, .shift]), isWindows: true)
            == .key(usage: 0xE4, isDown: true, modifiers: [.control, .shift]))
        #expect(remapper.map(.key(usage: 0xE2, isDown: true, modifiers: [.option]), isWindows: true)
            == .key(usage: 0xE2, isDown: true, modifiers: [.option]))
    }

    /// Mac では今までどおり ⌘ のまま送ること。
    @Test func commandStaysCommandOnMac() {
        var remapper = CommandControlRemapper()
        let message = ControlMessage.key(usage: 0xE3, isDown: true, modifiers: [.command])
        #expect(remapper.map(message, isWindows: false) == message)
        #expect(remapper.map(.key(usage: 0x06, isDown: true, modifiers: [.command]), isWindows: false)
            == .key(usage: 0x06, isDown: true, modifiers: [.command]))
    }

    /// 押している間に接続先が変わっても、解放は押したときと同じキーで送ること。
    @Test func releaseUsesKeyFromPressTime() {
        var remapper = CommandControlRemapper()
        _ = remapper.map(.key(usage: 0xE3, isDown: true, modifiers: [.command]), isWindows: true)
        #expect(remapper.map(.key(usage: 0xE3, isDown: false, modifiers: []), isWindows: false)
            == .key(usage: 0xE0, isDown: false, modifiers: []))

        _ = remapper.map(.key(usage: 0xE3, isDown: true, modifiers: [.command]), isWindows: false)
        #expect(remapper.map(.key(usage: 0xE3, isDown: false, modifiers: []), isWindows: true)
            == .key(usage: 0xE3, isDown: false, modifiers: []))
    }

    /// 接続先が変わるときに、押したままのキーを離せること。
    @Test func releaseHeldCommandReleasesSentKey() {
        var remapper = CommandControlRemapper()
        _ = remapper.map(.key(usage: 0xE3, isDown: true, modifiers: [.command]), isWindows: true)
        #expect(remapper.releaseHeldCommand() == [.key(usage: 0xE0, isDown: false, modifiers: [.control])])
        #expect(remapper.releaseHeldCommand().isEmpty)
    }
}

struct HostAddressTests {
    @Test(arguments: [
        ("example-pc", HostAddress(host: "example-pc", port: 39610)),
        ("example-pc.example.ts.net", HostAddress(host: "example-pc.example.ts.net", port: 39610)),
        ("192.0.2.10", HostAddress(host: "192.0.2.10", port: 39610)),
        ("192.0.2.10:29610", HostAddress(host: "192.0.2.10", port: 29610)),
        ("example-pc:29610", HostAddress(host: "example-pc", port: 29610)),
        ("  example-pc:29610  ", HostAddress(host: "example-pc", port: 29610)),
        ("[2001:db8::1]:29610", HostAddress(host: "2001:db8::1", port: 29610)),
        ("[2001:db8::1]", HostAddress(host: "2001:db8::1", port: 39610)),
        // 角括弧のない IPv6 は、最後の区切りをポートと取り違えない
        ("2001:db8::1", HostAddress(host: "2001:db8::1", port: 39610)),
        ("fe80::1%en0", HostAddress(host: "fe80::1%en0", port: 39610)),
        ("[fe80::1%en0]:29610", HostAddress(host: "fe80::1%en0", port: 29610)),
    ])
    func parsesAddressAndPort(text: String, expected: HostAddress) {
        #expect(HostAddress.parse(text) == expected)
    }

    @Test(arguments: [
        "", "   ", "example-pc:", "example-pc:0", "example-pc:65536",
        "example-pc:abc", ":29610", "[2001:db8::1", "[example-pc]:29610",
        "exa mple-pc", "example-pc/path",
    ])
    func rejectsInvalid(text: String) {
        #expect(HostAddress.parse(text) == nil)
    }
}

struct WindowsAppSwitcherTests {
    /// Windows では Alt+Tab になり、確定で Alt を離すこと。
    @Test func altTabOnWindows() {
        var switcher = AppSwitcher()
        #expect(switcher.tap(at: 0, isWindows: true) == [
            .key(usage: 0xE2, isDown: true, modifiers: [.option]),
            .key(usage: 0x2B, isDown: true, modifiers: [.option]),
            .key(usage: 0x2B, isDown: false, modifiers: [.option]),
        ])
        #expect(switcher.tap(at: 0.5, isWindows: true) == RemoteKeys.tap(usage: 0x2B, modifiers: [.option]))
        #expect(switcher.commitIfDue(at: 1.5) == [.key(usage: 0xE2, isDown: false, modifiers: [])])
    }

    /// 切り替えの途中で接続先が変わっても、押したときの修飾キーを離すこと。
    @Test func commitReleasesPressedModifier() {
        var switcher = AppSwitcher()
        _ = switcher.tap(at: 0, isWindows: true)
        _ = switcher.tap(at: 0.5, isWindows: false)
        #expect(switcher.commit() == [.key(usage: 0xE2, isDown: false, modifiers: [])])
    }
}
