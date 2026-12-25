import Foundation

/// 接続先を手で入力するときの「アドレス」または「アドレス:ポート」。
/// Windows では既定のポートが OS に予約されていて別のポートになることがあるので、ポートも受け付ける。
/// IPv6 のアドレスは角括弧で囲んでも囲まなくてもよく、囲まない場合はポートを付けない
/// (最後の区切りをポートと取り違えてアドレスを壊さないため)。
public struct HostAddress: Equatable, Sendable {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    /// 解釈できない入力は nil。省略したポートは既定の 39610。
    public static func parse(_ text: String, defaultPort: UInt16 = 39610) -> HostAddress? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        // [IPv6] または [IPv6]:ポート
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex) ..< close])
            let rest = text[text.index(after: close)...]
            guard isIPv6(host) else { return nil }
            if rest.isEmpty {
                return HostAddress(host: host, port: defaultPort)
            }
            guard rest.hasPrefix(":"), let port = parsePort(String(rest.dropFirst())) else { return nil }
            return HostAddress(host: host, port: port)
        }

        let colons = text.filter { $0 == ":" }.count
        if colons == 0 {
            return isHostNameOrIPv4(text) ? HostAddress(host: text, port: defaultPort) : nil
        }
        if colons == 1 {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, isHostNameOrIPv4(String(parts[0])),
                  let port = parsePort(String(parts[1])) else { return nil }
            return HostAddress(host: String(parts[0]), port: port)
        }
        // 区切りが複数あれば IPv6 のアドレスそのもの。ポートは既定にする
        return isIPv6(text) ? HostAddress(host: text, port: defaultPort) : nil
    }

    private static func parsePort(_ text: String) -> UInt16? {
        guard !text.isEmpty, text.allSatisfy(\.isNumber), let value = Int(text),
              (1 ... 65535).contains(value) else { return nil }
        return UInt16(value)
    }

    /// Tailscale の端末名 (MagicDNS) のような名前と IPv4 アドレス。
    private static func isHostNameOrIPv4(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_" }
            && !text.hasPrefix(".") && !text.hasPrefix("-")
    }

    /// IPv6 アドレス。ゾーン識別子 (fe80::1%en0) もそのまま残す。
    private static func isIPv6(_ text: String) -> Bool {
        let parts = text.split(separator: "%", omittingEmptySubsequences: false)
        guard parts.count <= 2, parts[0].contains(":"),
              parts[0].allSatisfy({ $0.isHexDigit || $0 == ":" || $0 == "." }) else { return false }
        return parts.count == 1 || (!parts[1].isEmpty
            && parts[1].allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }
}
