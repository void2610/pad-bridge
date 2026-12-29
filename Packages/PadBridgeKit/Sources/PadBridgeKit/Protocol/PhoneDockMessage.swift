import Foundation

/// 端末にはアプリ名とバンドル ID だけを渡す。起動先のパスは Mac だけが持つ。
public struct PhoneDockApp: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String

    public init?(id: String, name: String) {
        guard Self.validID(id), !name.isEmpty, name.utf8.count <= 256, name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.id = id
        self.name = name
    }

    public static func validID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 255, !id.hasPrefix("."), !id.hasSuffix("."), !id.contains("..") else { return false }
        return id.utf8.allSatisfy {
            switch $0 {
            case 48 ... 57, 65 ... 90, 97 ... 122, 45, 46, 95: true
            default: false
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard let app = try Self(id: fields.decode(String.self, forKey: .id), name: fields.decode(String.self, forKey: .name)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid Dock app"))
        }
        self = app
    }

    public func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query) || id.localizedStandardContains(query)
    }
}

public enum PhoneDockMessage: Codable, Sendable, Equatable {
    case running([PhoneDockApp], frontmost: String?)
    case requestCatalog(offset: Int)
    case catalog([PhoneDockApp], offset: Int, hasMore: Bool)
    case requestIcon(id: String)
    case icon(id: String, png: Data?)
    case activate(id: String)
    case launchFailed(id: String)

    /// アプリ一覧は検索シートを開いたときだけ、操作の通信を長く塞がないように分割して送る。
    public static let pageSize = 64
    public static let maxApps = 1024
    public static let maxRunning = 128
    public static let iconPixels = 88
    public static let maxIconBytes = 36 * 1024

    public static func catalogPage(_ apps: [PhoneDockApp], offset: Int) -> Self? {
        let count = min(apps.count, maxApps)
        guard offset >= 0, offset < maxApps, offset <= count, offset.isMultiple(of: pageSize) else { return nil }
        let end = min(offset + pageSize, count)
        return .catalog(Array(apps[offset ..< end]), offset: offset, hasMore: end < count)
    }
}
