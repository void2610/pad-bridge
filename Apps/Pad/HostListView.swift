import SwiftUI

struct HostListView: View {
    let model: AppModel
    @State private var isAddingAddress = false
    @State private var addressText = ""
    @State private var showsSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section("同じネットワークの接続先") {
                    if model.isLocalNetworkDenied {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("ローカルネットワークを使えません", systemImage: "network.slash")
                                .font(.headline)
                            Text("接続先を検索するには、iPad の設定で PadBridge に「ローカルネットワーク」へのアクセスを許可してください。")
                                .foregroundStyle(.secondary)
                            Button("設定を開く") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                        }
                    } else if model.hosts.isEmpty {
                        Label("接続先が見つかりません。Mac または Windows PC で PadBridge Host を起動し、この iPad と同じネットワークに接続してください。", systemImage: "laptopcomputer.slash")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.hosts) { host in
                            hostButton(host)
                        }
                    }
                }
                Section {
                    ForEach(model.addressedHosts) { host in
                        hostButton(host)
                    }
                    .onDelete { model.removeAddressedHosts(at: $0) }
                    Button {
                        addressText = ""
                        isAddingAddress = true
                    } label: {
                        Label("アドレスを追加", systemImage: "plus")
                    }
                } header: {
                    Text("アドレスで追加した接続先")
                } footer: {
                    Text("Tailscale など、別のネットワークにある Mac や Windows PC に接続します。Tailscale の端末名 (MagicDNS) か 100.x.y.z のアドレスを入力してください。ポートが既定の 39610 と違う場合は「アドレス:ポート」の形で入力してください。")
                }
            }
            .navigationTitle("PadBridge")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("操作設定", systemImage: "gearshape") {
                        model.editingPreferences = true
                        showsSettings = true
                    }
                    .accessibilityIdentifier("connection-settings")
                }
            }
            .sheet(isPresented: $showsSettings, onDismiss: { model.editingPreferences = false }) {
                ControlPanel()
            }
            .alert("接続先のアドレス", isPresented: $isAddingAddress) {
                TextField("端末名またはアドレス:ポート", text: $addressText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("接続") { model.addAddress(addressText) }
                Button("キャンセル", role: .cancel) {}
            }
        }
    }

    private func hostButton(_ host: DiscoveredHost) -> some View {
        Button {
            model.select(host)
        } label: {
            Label(host.name, systemImage: host.isAddressed ? "network" : "laptopcomputer")
        }
    }
}
