import Foundation
import Network

/// 接続先の Host。Bonjour で見つけたものと、アドレスを入力したものの両方を表す。
public struct DiscoveredHost: Identifiable, Hashable, Sendable {
    public let name: String
    public let endpoint: NWEndpoint
    /// Bonjour で見つけたのではなく、アドレスを入力した接続先か。Tailscale など Bonjour の届かない経路で使う。
    public var isAddressed: Bool
    public var nickname: String
    public var displayName: String { nickname.isEmpty ? name : nickname }

    public var id: String { isAddressed ? "address:\(name)" : name }

    public init(name: String, endpoint: NWEndpoint, isAddressed: Bool = false, nickname: String = "") {
        self.name = name
        self.endpoint = endpoint
        self.isAddressed = isAddressed
        self.nickname = nickname
    }

    /// 「アドレス」または「アドレス:ポート」。ポートを省略したら既定の 39610
    /// (Windows では既定のポートが使えず別のポートになることがある)。
    public nonisolated static func addressed(_ address: String) -> DiscoveredHost {
        let parsed = HostAddress.parse(address) ?? HostAddress(host: address, port: 39610)
        let port = NWEndpoint.Port(rawValue: parsed.port) ?? PadBridgeService.port
        return DiscoveredHost(name: address, endpoint: .hostPort(host: NWEndpoint.Host(parsed.host), port: port), isAddressed: true)
    }
}
