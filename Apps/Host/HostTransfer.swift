import AppKit
import PadBridgeKit

/// 接続先からファイルのパスを指定させない。Mac のユーザーが毎回確認し、転送元・保存先を選ぶ。
@MainActor
final class HostTransfer: NSObject {
    var send: (TransferMessage) -> Void = { _ in }
    typealias ApprovalReady = @MainActor @Sendable (Bool) -> Void
    /// 確認前に、サーバーが入力待ちの操作をすべて処理するまで待つ。nil は確認終了。
    var approvalChanged: (ApprovalReady?) -> Void = { $0?(false) }
    private var approvalToken: UUID?
    private let session = TransferSession(host: true)
    private var alert: NSAlert?
    private var panel: NSSavePanel?
    private var destination: URL?
    private var fileTask: Task<Void, Never>?

    override init() {
        super.init()
        session.send = { [weak self] in self?.send($0) }
        session.approve = { [weak self] id, request in
            guard let self else { return }
            let token = UUID()
            approvalToken = token
            approvalChanged { [weak self] ready in
                guard let self, approvalToken == token, session.id == id else { return }
                guard ready else { return session.fail(.busy) }
                approve(id, request)
            }
        }
        session.save = { [weak self] in self?.save($0, $1) }
        session.finished = { [weak self] _ in self?.clear() }
    }

    func receive(_ message: TransferMessage) {
        session.receive(message)
    }

    func reset() {
        session.reset()
    }

    private func clear() {
        fileTask?.cancel()
        fileTask = nil
        destination = nil
        dismissPrompt()
    }

    private func dismissPrompt() {
        let previousPanel = panel
        panel = nil
        previousPanel?.cancel(nil)
        alert?.window.orderOut(nil)
        alert = nil
        if approvalToken != nil {
            approvalToken = nil
            approvalChanged(nil)
        }
    }

    private func approve(_ id: UUID, _ request: TransferSession.Approval) {
        NSApp.activate()
        switch request {
        case .send(file: true):
            let panel = NSOpenPanel()
            panel.message = "接続中の端末に送るファイルを選んでください。自分で要求した場合だけ送信してください。"
            panel.prompt = "送信"
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            self.panel = panel
            panel.begin { [weak self, weak panel] response in
                guard let self, let panel, session.id == id, panel === self.panel else { return }
                self.panel = nil
                guard response == .OK, let url = panel.url else { return session.fail(.cancelled) }
                dismissPrompt()
                fileTask = Task { [weak self] in
                    do {
                        let item = try await TransferItem.read(url)
                        guard !Task.isCancelled else { return }
                        self?.session.offer(item, approvalID: id)
                    } catch {
                        guard let self, !Task.isCancelled, session.id == id else { return }
                        session.fail(error as? TransferFailure ?? .read)
                    }
                }
            }
        case let .receive(.some(name), count):
            let panel = NSSavePanel()
            let size = ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
            panel.message = "接続中の端末からファイル（\(size)）を受け取ります。自分で要求した場合だけ保存してください。"
            panel.nameFieldStringValue = name
            panel.isExtensionHidden = false
            self.panel = panel
            panel.begin { [weak self, weak panel] response in
                guard let self, let panel, session.id == id, panel === self.panel else { return }
                self.panel = nil
                guard response == .OK, let url = panel.url else { return session.fail(.cancelled) }
                dismissPrompt()
                destination = url
                session.accept(id)
            }
        case .send(file: false), .receive(nil, _):
            let isSending = request == .send(file: false)
            let alert = NSAlert()
            alert.messageText = isSending ? "Mac のクリップボードのテキストを送信しますか？" : "Mac のクリップボードを上書きしますか？"
            alert.informativeText = "接続中の端末からの要求です。自分で要求した場合だけ許可してください。"
            alert.addButton(withTitle: "キャンセル")
            alert.addButton(withTitle: isSending ? "送信" : "受け取る")
            // モーダルループに入らず、切断や取り消しが届いたら直ちに閉じる。
            alert.layout()
            let window = alert.window
            for (index, button) in alert.buttons.enumerated() {
                button.target = self
                button.action = index == 0 ? #selector(decline) : (isSending ? #selector(sendText) : #selector(acceptText))
                button.keyEquivalent = index == 0 ? "\u{1b}" : ""
            }
            self.alert = alert
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func decline() {
        session.fail(.cancelled)
    }

    @objc private func sendText() {
        guard let id = session.id, alert != nil else { return }
        dismissPrompt()
        do {
            try session.offer(TransferItem(clipboard: NSPasteboard.general.string(forType: .string)), approvalID: id)
        } catch {
            session.fail(error as? TransferFailure ?? .read)
        }
    }

    @objc private func acceptText() {
        guard let id = session.id, alert != nil else { return }
        dismissPrompt()
        session.accept(id)
    }

    private func save(_ id: UUID, _ item: TransferItem) {
        if item.name == nil {
            let board = NSPasteboard.general
            board.clearContents()
            guard board.setString(String(decoding: item.bytes, as: UTF8.self), forType: .string) else { return session.fail(.write) }
            session.saved(id)
            return
        }
        guard let destination else { return session.fail(.write) }
        fileTask = Task { [weak self] in
            do {
                try await Self.write(item.bytes, to: destination)
                self?.session.saved(id)
            } catch {
                guard let self, !Task.isCancelled, session.id == id else { return }
                session.fail(.write)
            }
        }
    }

    @concurrent private static func write(_ data: Data, to url: URL) async throws {
        try Task.checkCancellation()
        try data.write(to: url, options: .atomic)
    }
}
