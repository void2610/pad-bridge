import PadBridgeKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class PadTransfer {
    @ObservationIgnored var send: (TransferMessage) -> Void = { _ in }
    @ObservationIgnored private var reading: Task<Void, Never>?
    private let session = TransferSession(host: false)
    private(set) var status = ""
    private(set) var isReading = false
    private(set) var export: TransferItem?
    var isExporting = false
    var isBusy: Bool { isReading || session.isBusy }
    var progress: Double? { session.progress }

    init() {
        session.send = { [weak self] in self?.send($0) }
        session.save = { [weak self] id, item in
            guard let self else { return }
            if item.name != nil {
                export = item
                isExporting = true
            } else {
                UIPasteboard.general.string = String(decoding: item.bytes, as: UTF8.self)
                session.saved(id)
            }
        }
        session.finished = { [weak self] failure in
            self?.isExporting = false
            self?.export = nil
            self?.status = failure?.message ?? "転送が完了しました。"
        }
    }

    func receive(_ message: TransferMessage) {
        session.receive(message)
    }

    func reset() {
        stopReading()
        session.reset()
        status = ""
    }

    func cancel() {
        stopReading()
        session.fail(.cancelled)
    }

    private func stopReading() {
        reading?.cancel()
        reading = nil
        if isReading { status = TransferFailure.cancelled.message }
        isReading = false
    }

    func request(file: Bool) {
        guard !isBusy else { return }
        session.request(file: file)
    }

    func sendText(_ text: String?) {
        guard !isBusy else { return }
        do {
            try session.offer(TransferItem(clipboard: text))
        } catch {
            status = (error as? TransferFailure ?? .read).message
        }
    }

    func importFile(_ result: Result<URL, any Error>) {
        guard !isBusy else { return }
        guard case let .success(url) = result else {
            status = TransferFailure.read.message
            return
        }
        isReading = true
        reading = Task { [weak self] in
            do {
                let item = try await TransferItem.read(url)
                guard let self, !Task.isCancelled else { return }
                isReading = false
                session.offer(item)
            } catch {
                guard let self, !Task.isCancelled else { return }
                isReading = false
                status = (error as? TransferFailure ?? .read).message
            }
        }
    }

    func exported(_ result: Result<URL, any Error>) {
        guard let id = session.id, export != nil else { return }
        switch result {
        case .success:
            session.saved(id)
        case .failure:
            session.fail(.write)
        }
    }
}

struct TransferView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var transfer: PadTransfer
    @State private var isImporting = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text("Mac に送る")
                        Spacer()
                        PasteButton(payloadType: String.self) { transfer.sendText($0.first) }
                    }
                    Button("Mac からこの端末にコピー", systemImage: "doc.on.clipboard") {
                        transfer.request(file: false)
                    }
                } header: {
                    Text("クリップボード")
                } footer: {
                    Text("テキストのみ（1 MiB まで）。受け取る側のクリップボードが置き換わります。")
                }
                .disabled(transfer.isBusy)
                Section {
                    Button("ファイルを選んで Mac に送る", systemImage: "arrow.up.doc") { isImporting = true }
                    Button("Mac でファイルを選んで受け取る", systemImage: "arrow.down.doc") {
                        transfer.request(file: true)
                    }
                } header: {
                    Text("ファイル")
                } footer: {
                    Text("1 回に 1 ファイル（64 MiB まで）。フォルダは圧縮してから送ってください。")
                }
                .disabled(transfer.isBusy)
                Section {
                    if transfer.isBusy {
                        if let progress = transfer.progress {
                            ProgressView(value: progress) {
                                Text(progress == 1 ? "保存を待っています…" : "転送中…")
                            }
                        } else {
                            HStack {
                                ProgressView()
                                Text(transfer.isReading ? "読み込み中…" : "Mac 本体で転送を許可してください。")
                            }
                        }
                        Button("キャンセル", role: .destructive) { transfer.cancel() }
                    } else if !transfer.status.isEmpty {
                        Text(transfer.status)
                    }
                } footer: {
                    Text("Mac 本体での確認が必要です。信頼できるネットワークでのみ使用してください。")
                }
            }
            .navigationTitle("クリップボードとファイル")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                        .disabled(transfer.isBusy)
                        .accessibilityIdentifier("transfer-close")
                }
            }
            .interactiveDismissDisabled(transfer.isBusy)
            .fileImporter(isPresented: $isImporting, allowedContentTypes: [.data]) { transfer.importFile($0) }
            .fileExporter(
                isPresented: $transfer.isExporting,
                item: transfer.export?.bytes,
                contentTypes: [.data],
                defaultFilename: transfer.export?.name,
                onCompletion: { transfer.exported($0) },
                onCancellation: { transfer.cancel() }
            )
        }
    }
}
