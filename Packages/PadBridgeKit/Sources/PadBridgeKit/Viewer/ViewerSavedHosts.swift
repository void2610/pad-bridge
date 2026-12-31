import Foundation

/// 「別の Host を操作」で保存した接続先。表示名とアドレス (ポート付きも可) を持つ。
public struct SavedViewerHost: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var address: String

    public init(id: UUID = UUID(), name: String, address: String) {
        self.id = id
        self.name = name
        self.address = address
    }

    public var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? address : name
    }

    public var discoveredHost: DiscoveredHost {
        var host = DiscoveredHost.addressed(address)
        host.nickname = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return host
    }
}

/// 保存した接続先の読み書き。保存先は呼び出し側の UserDefaults (Host アプリ自身の設定)。
public struct ViewerSavedHostStore {
    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = "viewerSavedHosts") {
        self.defaults = defaults
        self.key = key
    }

    public func load() -> [SavedViewerHost] {
        guard let data = defaults.data(forKey: key),
              let hosts = try? JSONDecoder().decode([SavedViewerHost].self, from: data) else { return [] }
        return hosts
    }

    public func save(_ hosts: [SavedViewerHost]) {
        guard let data = try? JSONEncoder().encode(hosts) else { return }
        defaults.set(data, forKey: key)
    }
}

/// この Mac 自身を接続先に選ばないための判定。
/// 自分の Host につなぐと、自分の画面を自分のウィンドウに映す合わせ鏡になる。
public struct ViewerSelfIdentity: Sendable {
    /// Bonjour で自分が名乗っている名前 (Host が登録する名前)。
    public var bonjourName: String
    /// この Mac の名前 (コンピュータ名、ホスト名など)。大文字小文字と末尾の .local は区別しない。
    public var names: [String]
    /// この Mac のネットワークアドレス。
    public var addresses: [String]
    /// 自分の Host が待ち受けているポート。違うポートは別の Host の可能性があるので断らない。
    public var port: UInt16

    public init(bonjourName: String, names: [String], addresses: [String], port: UInt16) {
        self.bonjourName = bonjourName
        self.names = names
        self.addresses = addresses
        self.port = port
    }

    /// Bonjour の一覧から自分を除くか。名前の重複で「 (2)」が付いた自分の登録も除く。
    public func isSelfBonjour(name: String) -> Bool {
        PadBridgeService.baseName(name).caseInsensitiveCompare(PadBridgeService.baseName(bonjourName)) == .orderedSame
    }

    /// 入力されたアドレスがこの Mac 自身なら、断る理由を返す。そうでなければ nil。
    public func refusalReason(for address: HostAddress) -> String? {
        guard address.port == port else { return nil }
        let host = address.host.lowercased()
        let isLoopback = host == "localhost" || host.hasPrefix("127.") || host == "::1"
        let ownNames = Set(names.map { Self.normalizedName($0) })
        let isOwnName = ownNames.contains(Self.normalizedName(address.host))
        let isOwnAddress = addresses.contains { $0.caseInsensitiveCompare(address.host) == .orderedSame }
        guard isLoopback || isOwnName || isOwnAddress else { return nil }
        return "この Mac 自身のアドレスです。別の Host のアドレスを入力してください。"
    }

    /// TCP がつながった相手がこの Mac 自身の Host なら、断る理由を返す。
    /// MagicDNS の別名など、名前の照合をすり抜けた接続先でも、実際のアドレスで分かる。
    /// 自分の画面を操作するとマウス移動の注入が回り続けるので、hello の前に断る。
    public func refusalReason(forPeerAddress peerAddress: String, peerPort: UInt16) -> String? {
        guard peerPort == port else { return nil }
        let peer = Self.normalizedAddress(peerAddress)
        let isLoopback = peer == "::1" || peer.hasPrefix("127.")
        let isOwnAddress = addresses.contains { Self.normalizedAddress($0) == peer }
        guard isLoopback || isOwnAddress else { return nil }
        return "この Mac 自身の Host です。別の Host を選んでください。"
    }

    private static func normalizedAddress(_ address: String) -> String {
        var address = address.lowercased()
        if address.hasPrefix("["), address.hasSuffix("]") {
            address = String(address.dropFirst().dropLast())
        }
        // インターフェイス名の付いた IPv6 (fe80::1%en0 など) はアドレス部分だけ比べる
        if let percent = address.firstIndex(of: "%") {
            address = String(address[..<percent])
        }
        // IPv4 を包んだ IPv6 は IPv4 として比べる
        if address.hasPrefix("::ffff:") {
            address = String(address.dropFirst("::ffff:".count))
        }
        return address
    }

    private static func normalizedName(_ name: String) -> String {
        var name = name.lowercased()
        if name.hasSuffix(".local") { name = String(name.dropLast(".local".count)) }
        return name
    }
}

/// 保存する接続先の入力の確認。問題があれば理由を返す。
public enum ViewerHostValidation {
    public static func validate(
        name: String,
        address: String,
        existing: [SavedViewerHost],
        excludingID: UUID?,
        selfIdentity: ViewerSelfIdentity
    ) -> String? {
        guard let parsed = HostAddress.parse(address) else {
            return "アドレスを解釈できません。「アドレス」または「アドレス:ポート」の形で入力してください。"
        }
        if let reason = selfIdentity.refusalReason(for: parsed) {
            return reason
        }
        let isDuplicate = existing.contains { host in
            guard host.id != excludingID, let other = HostAddress.parse(host.address) else { return false }
            return other.port == parsed.port && other.host.caseInsensitiveCompare(parsed.host) == .orderedSame
        }
        if isDuplicate {
            return "同じアドレスがすでに保存されています。"
        }
        return nil
    }
}
