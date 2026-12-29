import Foundation
import Observation

/// 同時に転送できるのは 1 件だけ。受信側の要求ごとに 1 ブロックだけ返し、操作用の接続に大量の送信を積まない。
public enum TransferMessage: Codable, Sendable, Equatable {
    case request(UUID, file: Bool)
    /// name が nil なら UTF-8 のクリップボード。ファイル名は表示用で、保存先のパスは送らない。
    case offer(UUID, name: String?, count: Int)
    case next(UUID, offset: Int)
    case chunk(UUID, offset: Int, bytes: Data)
    case saved(UUID)
    case failed(UUID, TransferFailure)

    public var id: UUID {
        switch self {
        case let .request(id, _), let .offer(id, _, _), let .next(id, _), let .chunk(id, _, _), let .saved(id), let .failed(id, _): id
        }
    }
}

public enum TransferFailure: String, Error, Codable, Sendable {
    case cancelled, busy, timeout, invalid, size, emptyClipboard, read, write

    public var message: String {
        switch self {
        case .cancelled: "転送をキャンセルしました。"
        case .busy: "別の転送が進行中です。"
        case .timeout: "応答がありません。Mac の確認画面と接続を確認してください。"
        case .invalid: "ファイル名または転送データが正しくありません。"
        case .size: "テキストは 1 MiB、ファイルは 64 MiB まで転送できます。"
        case .emptyClipboard: "クリップボードにテキストがありません。"
        case .read: "ファイルを読み込めません。通常のファイルを 1 つ選んでください。"
        case .write: "保存できませんでした。空き容量とアクセス権を確認してください。"
        }
    }
}

public struct TransferItem: Sendable, Equatable {
    static let fileLimit = 64 * 1024 * 1024
    static let textLimit = 1024 * 1024
    public let name: String?
    public let bytes: Data

    /// 拡張子の偽装につながる方向制御文字や、パスを含む名前も受け付けない。
    static func validate(name: String?, count: Int) throws {
        if let name {
            let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:")).union(.newlines)
            guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
                  name.rangeOfCharacter(from: unsafe) == nil,
                  name == name.trimmingCharacters(in: .whitespaces) else { throw TransferFailure.invalid }
        }
        if name == nil, count == 0 { throw TransferFailure.emptyClipboard }
        guard (0 ... (name == nil ? textLimit : fileLimit)).contains(count) else { throw TransferFailure.size }
    }

    init(name: String?, bytes: Data) throws {
        try Self.validate(name: name, count: bytes.count)
        if name == nil, String(data: bytes, encoding: .utf8) == nil { throw TransferFailure.invalid }
        self.name = name
        self.bytes = bytes
    }

    public init(clipboard: String?) throws {
        guard let clipboard, !clipboard.isEmpty else { throw TransferFailure.emptyClipboard }
        try Self.validate(name: nil, count: clipboard.utf8.count)
        name = nil
        bytes = Data(clipboard.utf8)
    }

    /// 読み込み中にサイズが変わっても上限を超えない。送信完了まで URL への権限やファイルを保持しない。
    @concurrent public static func read(_ url: URL) async throws -> Self {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL else { throw TransferFailure.read }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let count = properties.fileSize else { throw TransferFailure.read }
        try validate(name: url.lastPathComponent, count: count)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: count + 1) ?? Data()
        guard data.count == count else { throw TransferFailure.read }
        return try Self(name: url.lastPathComponent, bytes: data)
    }
}

/// 両端で使う転送手順。受信中のデータはメモリ内に限定し、切断・取消時には部分ファイルを残さない。
@MainActor @Observable
public final class TransferSession {
    public enum Approval: Equatable {
        case send(file: Bool)
        case receive(name: String?, count: Int)
    }

    private enum Phase: Equatable {
        case idle, requested(file: Bool), approving(Approval), sending, receiving, saving
    }

    static let blockSize = 64 * 1024
    private let host: Bool
    private var phase = Phase.idle
    public private(set) var id: UUID?
    public private(set) var progress: Double?
    public var isBusy: Bool { id != nil }

    @ObservationIgnored public var send: (TransferMessage) -> Void = { _ in }
    @ObservationIgnored public var approve: (UUID, Approval) -> Void = { _, _ in }
    @ObservationIgnored public var save: (UUID, TransferItem) -> Void = { _, _ in }
    @ObservationIgnored public var finished: (TransferFailure?) -> Void = { _ in }
    @ObservationIgnored private var name: String?
    @ObservationIgnored private var count = 0
    @ObservationIgnored private var offset = 0
    @ObservationIgnored private var data = Data()
    @ObservationIgnored private var timer: Task<Void, Never>?

    public init(host: Bool) {
        self.host = host
    }

    public func request(file: Bool) {
        guard !host, !isBusy else { return }
        let id = UUID()
        self.id = id
        phase = .requested(file: file)
        armTimeout()
        send(.request(id, file: file))
    }

    public func offer(_ item: TransferItem, approvalID: UUID? = nil) {
        if host {
            guard approvalID == id, phase == .approving(.send(file: item.name != nil)) else { return }
        } else {
            guard !isBusy else { return }
            id = UUID()
        }
        guard let id else { return }
        phase = .sending
        data = item.bytes
        count = data.count
        armTimeout()
        send(.offer(id, name: item.name, count: count))
    }

    public func accept(_ id: UUID) {
        guard id == self.id, case let .approving(.receive(name, count)) = phase else { return }
        beginReceiving(id, name: name, count: count)
    }

    private func beginReceiving(_ id: UUID, name: String?, count: Int) {
        phase = .receiving
        self.name = name
        self.count = count
        progress = 0
        armTimeout()
        send(.next(id, offset: 0))
    }

    public func receive(_ message: TransferMessage) {
        let id = message.id
        if self.id != id {
            // 端末側は自分から要求していないデータを受け付けない。
            guard host else { return }
            let request: Approval
            switch message {
            case let .request(_, file):
                request = .send(file: file)
            case let .offer(_, name, count):
                do { try TransferItem.validate(name: name, count: count) }
                catch {
                    send(.failed(id, error as? TransferFailure ?? .invalid))
                    return
                }
                request = .receive(name: name, count: count)
            default:
                return
            }
            guard !isBusy else { return send(.failed(id, .busy)) }
            self.id = id
            phase = .approving(request)
            armTimeout()
            approve(id, request)
            return
        }
        armTimeout()
        switch (phase, message) {
        case let (_, .failed(_, error)):
            reset(error)
        case let (.requested(file), .offer(_, name, count)) where file == (name != nil):
            do { try TransferItem.validate(name: name, count: count) }
            catch { return fail(error as? TransferFailure ?? .invalid) }
            beginReceiving(id, name: name, count: count)
        case let (.sending, .next(_, position)) where position == offset && (offset < count || progress == nil):
            offset = min(position + Self.blockSize, count)
            progress = fraction
            send(.chunk(id, offset: position, bytes: data.subdata(in: position ..< offset)))
        case let (.receiving, .chunk(_, position, bytes)) where position == offset && bytes.count == min(Self.blockSize, count - offset):
            data.append(bytes)
            offset += bytes.count
            progress = fraction
            if offset < count {
                send(.next(id, offset: offset))
            } else {
                guard let item = try? TransferItem(name: name, bytes: data) else { return fail(.invalid) }
                phase = .saving
                data = Data()
                save(id, item)
            }
        case (.sending, .saved) where offset == count && progress != nil:
            reset(nil)
        default:
            fail(.invalid)
        }
    }

    private var fraction: Double { count == 0 ? 1 : Double(offset) / Double(count) }

    public func saved(_ id: UUID) {
        guard self.id == id, phase == .saving else { return }
        send(.saved(id))
        reset(nil)
    }

    public func fail(_ error: TransferFailure) {
        guard let id else { return }
        send(.failed(id, error))
        reset(error)
    }

    /// 切断時は古い転送 ID を次の端末に通知しない。
    public func reset(_ error: TransferFailure? = .cancelled) {
        guard isBusy else { return }
        timer?.cancel()
        timer = nil
        id = nil
        phase = .idle
        name = nil
        offset = 0
        count = 0
        progress = nil
        data = Data()
        finished(error)
    }

    private func armTimeout() {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled else { return }
            self?.fail(.timeout)
        }
    }
}

extension ControlMessage {
    /// Mac 上に転送確認を表示している間は、リモート入力とアプリの起動を受け付けない。
    /// バックグラウンド移行に伴う停止や転送キャンセルは引き続き受け付ける。
    public var allowedDuringTransferApproval: Bool {
        switch self {
        case .phoneDock(.requestIcon), .phoneDock(.requestCatalog), .macAudio(false), .voiceInput(false), .trackpad(_, .observe(false)),
             .transfer, .requestKeyFrame, .videoRegion, .videoFrameRate, .releaseHeldInput, .phoneDisplay, .observeTextFocus:
            true
        default:
            false
        }
    }
}
