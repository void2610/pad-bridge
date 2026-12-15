import Network
@testable import PadBridgeKit
import Testing

struct PeerAddressPolicyTests {
    @Test func comparesPeerAddressNotPort() {
        let control = NWEndpoint.hostPort(host: "192.0.2.10", port: 50000)
        let sameDeviceVideo = NWEndpoint.hostPort(host: "192.0.2.10", port: 50001)
        let otherDeviceVideo = NWEndpoint.hostPort(host: "192.0.2.11", port: 50001)
        #expect(PeerAddressPolicy.isSamePeer(control, sameDeviceVideo))
        #expect(!PeerAddressPolicy.isSamePeer(control, otherDeviceVideo))
    }

    // この Mac の実際の構成に合わせた例: Wi-Fi 192.168.1.10/24、IPv6 の LAN 2400:1::10/64、Tailscale の utun 100.115.169.55/32
    static let local: [PeerAddressPolicy.LocalAddress] = [
        .init(address: [192, 168, 1, 10], prefixLength: 24, isPointToPoint: false),
        .init(address: [0x24, 0x00, 0, 1] + Array(repeating: 0, count: 11) + [0x10], prefixLength: 64, isPointToPoint: false),
        .init(address: [100, 115, 169, 55], prefixLength: 32, isPointToPoint: true),
    ]

    static func ipv4(_ text: String) -> [UInt8] { [UInt8](IPv4Address(text)!.rawValue) }
    static func ipv6(_ text: String) -> [UInt8] { [UInt8](IPv6Address(text)!.rawValue) }

    @Test(arguments: [
        ("192.168.1.20", true),
        ("127.0.0.1", true),
        ("169.254.3.4", true),
        ("100.114.84.56", true),
        ("192.168.2.20", false),
        ("10.0.0.5", false),
        ("8.8.8.8", false),
    ])
    func ipv4Peers(address: String, isAllowed: Bool) {
        #expect(PeerAddressPolicy.isAllowed(address: Self.ipv4(address), localAddresses: Self.local) == isAllowed)
    }

    @Test(arguments: [
        ("2400:1::abcd", true),
        ("::1", true),
        ("fe80::1234", true),
        ("fd7a:115c:a1e0::1", true),
        ("::ffff:192.168.1.20", true),
        ("::ffff:8.8.8.8", false),
        ("2400:2::abcd", false),
    ])
    func ipv6Peers(address: String, isAllowed: Bool) {
        #expect(PeerAddressPolicy.isAllowed(address: Self.ipv6(address), localAddresses: Self.local) == isAllowed)
    }

    /// Tailscale に入っていない Mac では、携帯回線の CGNAT と同じ範囲の相手を受け付けない。
    @Test func rejectsTailscaleRangeWithoutTailscale() {
        let withoutTailscale = Array(Self.local.prefix(2))
        #expect(!PeerAddressPolicy.isAllowed(address: Self.ipv4("100.114.84.56"), localAddresses: withoutTailscale))
    }

    /// 他の VPN の 1 対 1 のインターフェースは、範囲が広くても LAN として扱わない。
    @Test func ignoresPointToPointRanges() {
        let vpn = [PeerAddressPolicy.LocalAddress(address: [10, 8, 0, 2], prefixLength: 8, isPointToPoint: true)]
        #expect(!PeerAddressPolicy.isAllowed(address: Self.ipv4("10.1.2.3"), localAddresses: vpn))
    }

    @Test func readsThisMacsAddresses() {
        let addresses = PeerAddressPolicy.currentLocalAddresses()
        #expect(addresses.contains { $0.address == [127, 0, 0, 1] && $0.prefixLength == 8 })
    }
}
