import PadBridgeKit
import SwiftUI

struct HostListView: View {
    let model: AppModel
    @State private var showsSettings = false
    @AppStorage("startInPhoneMode") private var startInPhoneMode = false
    private struct EditorRequest: Identifiable {
        let id = UUID()
        let host: DiscoveredHost?
    }

    @State private var editor: EditorRequest?

    var body: some View {
        List {
            Section {
                HStack(spacing: 13) {
                    BridgeMark()
                    Text("PadBridge")
                        .font(.largeTitle.bold().width(.condensed))
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    Button {
                        model.pauseAutoConnect()
                        showsSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.title3.weight(.medium))
                            .frame(width: 44, height: 44)
                            .background(BridgeStyle.surface, in: Circle())
                    }
                    .accessibilityLabel("操作設定")
                    .accessibilityIdentifier("connection-settings")
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 8)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            if !model.addressedHosts.isEmpty {
                Section("保存した接続先") {
                    ForEach(model.addressedHosts) { host in
                        hostRow(host)
                    }
                    .onDelete { model.removeAddressedHosts(at: $0) }
                }
            }

            Section("同じネットワーク") {
                if model.isLocalNetworkDenied {
                    discoveryNotice(denied: true)
                } else if model.hosts.isEmpty {
                    discoveryNotice(denied: false)
                } else {
                    ForEach(model.hosts) { host in hostRow(host) }
                }
            }

            Section {
                Button {
                    edit(nil)
                } label: {
                    Label("アドレスを追加", systemImage: "plus")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(BridgeStyle.accent, in: .rect(cornerRadius: 18))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .accessibilityIdentifier("add-address")
            } footer: {
                Text("Tailscale でも端末名や IP アドレスで接続できます。")
            }

            Section {
                Picker("接続時の画面", selection: Binding(
                    get: { startInPhoneMode },
                    set: { model.pauseAutoConnect(); startInPhoneMode = $0 }
                )) {
                    Text("ミラーリング").tag(false)
                    Text("スマホモード").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("initial-display")
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } header: {
                Text("接続時の画面")
            } footer: {
                Text(startInPhoneMode
                     ? "対応する Mac に、この端末の縦横に合わせた専用画面を作ります。Windows PC ではミラーリングになります。"
                     : "Mac や Windows PC の画面をそのまま表示します。")
            }
        }
        .listSectionSpacing(22)
        .scrollContentBackground(.hidden)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
        .background {
            Color(uiColor: .systemGroupedBackground)
                .overlay(alignment: .top) {
                    LinearGradient(colors: [.indigo.opacity(0.11), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 280)
                }
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showsSettings) { ControlPanel() }
        .sheet(item: $editor) { request in
            AddressEditor(model: model, original: request.host)
        }
    }

    private func edit(_ host: DiscoveredHost?) {
        model.pauseAutoConnect()
        editor = EditorRequest(host: host)
    }

    private func hostRow(_ host: DiscoveredHost) -> some View {
        HStack(spacing: 8) {
            Button {
                model.select(host)
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: host.isAddressed ? "network" : "desktopcomputer")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(BridgeStyle.tint)
                        .frame(width: 44, height: 44)
                        .background(.indigo.opacity(0.1), in: .rect(cornerRadius: 13))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.displayName)
                            .font(.headline)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        if !host.nickname.isEmpty {
                            Text(host.name).font(.subheadline).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 0)
                    if !host.isAddressed {
                        Image(systemName: "arrow.up.forward").foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(host.displayName)
            .accessibilityValue(host.nickname.isEmpty ? "" : host.name)
            .accessibilityHint("この端末に接続します")
            if host.isAddressed {
                Button { edit(host) } label: {
                    Image(systemName: "pencil")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(host.displayName) を編集")
            }
        }
        .buttonStyle(.plain)
    }

    private func discoveryNotice(denied: Bool) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(denied ? "検索が許可されていません" : "接続先を探しています",
                  systemImage: denied ? "network.slash" : "antenna.radiowaves.left.and.right")
                .font(.headline)
            Text(denied
                 ? "設定で PadBridge の「ローカルネットワーク」を許可してください。"
                 : "Mac または Windows PC で PadBridge Host を開き、この端末と同じネットワークに接続してください。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if denied, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("設定を開く", destination: url).frame(minHeight: 44)
            }
        }
        .padding(.vertical, 10)
    }
}

private struct AddressEditor: View {
    let model: AppModel
    let original: DiscoveredHost?
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var address: String
    @State private var nickname: String

    init(model: AppModel, original: DiscoveredHost?) {
        self.model = model
        self.original = original
        _address = State(initialValue: original?.name ?? "")
        _nickname = State(initialValue: original?.nickname ?? "")
    }

    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var validationError: String? {
        if trimmed.isEmpty { return nil }
        guard let parsed = HostAddress.parse(trimmed) else {
            return "アドレスを確認してください。ポートは 1〜65535 の数字で指定できます。"
        }
        if model.containsAddress(parsed, excluding: original) {
            return "このアドレスは保存済みです。"
        }
        return nil
    }

    private var valid: Bool { !trimmed.isEmpty && validationError == nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("例  my-mac または 100.64.0.2", text: $address)
                        .focused($focused)
                        .accessibilityIdentifier("host-address")
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit { save(connect: true) }
                } header: {
                    Text("端末名または IP アドレス")
                } footer: {
                    if let validationError {
                        Label(validationError, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("address-error")
                    } else {
                        Text("ポートは通常 39610 です。変更する場合は my-mac:39611 のように入力します。")
                    }
                }
                Section("表示名（任意）") {
                    TextField("例  自宅の Mac", text: $nickname)
                        .accessibilityIdentifier("host-nickname")
                }
                Section {
                    Button("保存して接続") { save(connect: true) }
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .disabled(!valid)
                        .accessibilityIdentifier("connect-address")
                }
            }
            .navigationTitle(original == nil ? "アドレスを追加" : "接続先を編集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル", systemImage: "xmark", role: .cancel) { dismiss() }
                        .accessibilityIdentifier("cancel-address")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save(connect: false) }
                        .disabled(!valid)
                        .accessibilityIdentifier("save-address")
                }
            }
            .onAppear { focused = original == nil }
        }
    }

    private func save(connect: Bool) {
        guard valid else { return }
        dismiss()
        model.saveAddress(trimmed, nickname: nickname, replacing: original, connectNow: connect)
    }
}
