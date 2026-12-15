import Darwin
import Foundation
import Network

/// Host が接続を受け付ける相手のアドレス。認証をしないので、直接つながった LAN と Tailscale の相手だけに絞り、ルーターを越えて届いた接続は断る。
public enum PeerAddressPolicy {
    /// Mac のインターフェースに付いたアドレスと、そのネットワークの範囲。
    public struct LocalAddress: Equatable, Sendable {
        public let address: [UInt8]
        public let prefixLength: Int
        /// VPN などの 1 対 1 のインターフェースか。相手のいるネットワークを表さないので、範囲の判定に使わない。
        public let isPointToPoint: Bool

        public init(address: [UInt8], prefixLength: Int, isPointToPoint: Bool) {
            self.address = address
            self.prefixLength = prefixLength
            self.isPointToPoint = isPointToPoint
        }
    }

    // Tailscale が端末に割り当てる範囲 (https://tailscale.com/kb/1015/100.x-addresses)
    static let tailscaleIPv4 = (address: [UInt8]([100, 64, 0, 0]), prefixLength: 10)
    static let tailscaleIPv6 = (address: [UInt8]([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] + Array(repeating: 0, count: 10)), prefixLength: 48)

    public static func isAllowed(_ endpoint: NWEndpoint, localAddresses: [LocalAddress]) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case let .ipv4(address): return isAllowed(address: [UInt8](address.rawValue), localAddresses: localAddresses)
        case let .ipv6(address): return isAllowed(address: [UInt8](address.rawValue), localAddresses: localAddresses)
        default: return false
        }
    }

    /// TCP ポートは操作と映像で異なるため、接続元のアドレスだけを比べる。
    public static func isSamePeer(_ first: NWEndpoint, _ second: NWEndpoint) -> Bool {
        guard case let .hostPort(firstHost, _) = first,
              case let .hostPort(secondHost, _) = second
        else { return false }
        return firstHost == secondHost
    }

    public static func isAllowed(address rawAddress: [UInt8], localAddresses: [LocalAddress]) -> Bool {
        let address = unmapped(rawAddress)
        let isIPv4 = address.count == 4
        if isIPv4 ? matches(address, [127, 0, 0, 0], 8) : address == [UInt8](repeating: 0, count: 15) + [1] {
            return true
        }
        // リンクローカルはルーターを越えないので、直接つながった相手 (AWDL を含む) に限られる
        if isIPv4 ? matches(address, [169, 254, 0, 0], 16) : matches(address, [0xFE, 0x80] + Array(repeating: 0, count: 14), 10) {
            return true
        }
        // 100.64.0.0/10 は携帯回線の CGNAT にも使われるので、この Mac が Tailscale に入っているときだけ受け付ける
        if isTailscale(address), localAddresses.contains(where: { isTailscale($0.address) }) {
            return true
        }
        return localAddresses.contains { local in
            !local.isPointToPoint && local.address.count == address.count && matches(address, local.address, local.prefixLength)
        }
    }

    /// Mac のインターフェースに今付いているアドレス。
    public static func currentLocalAddresses() -> [LocalAddress] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        var result: [LocalAddress] = []
        for entry in sequence(first: head, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            guard let address = interface.ifa_addr, let mask = interface.ifa_netmask, interface.ifa_flags & UInt32(IFF_UP) != 0,
                  let bytes = addressBytes(address), let maskBytes = addressBytes(mask) else { continue }
            let prefix = maskBytes.reduce(0) { $0 + $1.nonzeroBitCount }
            result.append(LocalAddress(address: bytes, prefixLength: prefix, isPointToPoint: interface.ifa_flags & UInt32(IFF_POINTOPOINT) != 0))
        }
        return result
    }

    private static func addressBytes(_ address: UnsafeMutablePointer<sockaddr>) -> [UInt8]? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin_addr) { [UInt8]($0) }
            }
        case AF_INET6:
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                withUnsafeBytes(of: pointer.pointee.sin6_addr) { [UInt8]($0) }
            }
        default:
            return nil
        }
    }

    // 両対応で待ち受けると、IPv4 の相手が ::ffff:a.b.c.d の形で届く
    private static func unmapped(_ address: [UInt8]) -> [UInt8] {
        guard address.count == 16, address.prefix(12).elementsEqual([UInt8](repeating: 0, count: 10) + [0xFF, 0xFF]) else { return address }
        return Array(address.suffix(4))
    }

    private static func isTailscale(_ address: [UInt8]) -> Bool {
        matches(address, tailscaleIPv4.address, tailscaleIPv4.prefixLength) || matches(address, tailscaleIPv6.address, tailscaleIPv6.prefixLength)
    }

    static func matches(_ address: [UInt8], _ network: [UInt8], _ prefixLength: Int) -> Bool {
        guard address.count == network.count, prefixLength <= address.count * 8 else { return false }
        for bit in 0 ..< prefixLength {
            let byte = bit / 8, shift = 7 - bit % 8
            if (address[byte] >> shift) & 1 != (network[byte] >> shift) & 1 { return false }
        }
        return true
    }
}
