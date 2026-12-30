import SwiftUI

/// 端末の日本語変換・絵文字・音声入力をそのまま利用する。挿入ボタンを押すまで接続先へ何も送らない。
struct LocalTextComposer: View {
    let session: HostSession
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft = ""
    @State private var inserted = false

    private var tooLong: Bool { draft.utf8.count > 1024 * 1024 }

    private var canInsert: Bool {
        session.phase == .connected && !session.isMacScreenLocked && !session.transfer.isBusy &&
            !draft.isEmpty && !inserted && !tooLong
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextEditor(text: $draft)
                    .focused($focused)
                    .textInputAutocapitalization(.never)
                    .scrollContentBackground(.hidden)
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("ここで変換した文字や絵文字を挿入")
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(10)
                    .background(BridgeStyle.surface, in: .rect(cornerRadius: 18))
                    .font(.body)
                    .accessibilityLabel("挿入するテキスト")
                    .accessibilityIdentifier("local-draft")
                    .privacySensitive()
                if tooLong {
                    Text("テキストを 1 MiB 以下に短くしてください。")
                        .foregroundStyle(.red)
                } else {
                    Text(session.isWindows ? "挿入を押すと PC のカーソル位置に入力します。" : "挿入を押すと Mac のカーソル位置に入力します。")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.footnote)
            .padding(.horizontal)
            .padding(.bottom, 8)
            .padding(.top, 6)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("端末で入力")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル", role: .cancel) { dismiss() }
                        .accessibilityIdentifier("local-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("挿入") {
                        guard canInsert else { return }
                        inserted = true
                        session.send(.insertText(draft))
                        dismiss()
                    }
                    .disabled(!canInsert)
                    .accessibilityIdentifier("local-insert")
                }
            }
            .onAppear { focused = true }
        }
        .tint(.indigo)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
