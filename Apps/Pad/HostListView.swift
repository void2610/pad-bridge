import SwiftUI

struct HostListView: View {
    let model: AppModel
    @State private var isAddingAddress = false
    @State private var addressText = ""

    var body: some View {
        NavigationStack {
            List {
                Section("同じネットワークの Mac") {
                    if model.isLocalNetworkDenied {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("ローカルネットワークを使えません", systemImage: "network.slash")
                                .font(.headline)
                            Text("Mac を検索するには、iPad の設定で PadBridge に「ローカルネットワーク」へのアクセスを許可してください。")
                                .foregroundStyle(.secondary)
                            Button("設定を開く") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(url)
                                }
                            }
                        }
                    } else if model.hosts.isEmpty {
                        Label("Mac が見つかりません。Mac で PadBridge Host を起動し、この iPad と同じネットワークに接続してください。", systemImage: "laptopcomputer.slash")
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
                    Text("アドレスで接続する Mac")
                } footer: {
                    Text("Tailscale など、別のネットワークにある Mac に接続します。Tailscale の端末名 (MagicDNS) か 100.x.y.z のアドレスを入力してください。")
                }
            }
            .navigationTitle("PadBridge")
            .alert("Mac のアドレス", isPresented: $isAddingAddress) {
                TextField("m5mac または 100.x.y.z", text: $addressText)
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
