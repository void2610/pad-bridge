import Foundation
import Network
import Observation
import PadBridgeKit
import UIKit

struct DiscoveredHost: Identifiable, Hashable {
    let name: String
    let endpoint: NWEndpoint
    /// Bonjour で見つけたのではなく、アドレスを入力した接続先か。Tailscale など Bonjour の届かない経路で使う。
    var isAddressed = false
    var nickname = ""
    var displayName: String { nickname.isEmpty ? name : nickname }

    var id: String { isAddressed ? "address:\(name)" : name }

    /// 「アドレス」または「アドレス:ポート」。ポートを省略したら既定の 39610
    /// (Windows では既定のポートが使えず別のポートになることがある)。
    nonisolated static func addressed(_ address: String) -> DiscoveredHost {
        let parsed = HostAddress.parse(address) ?? HostAddress(host: address, port: 39610)
        let port = NWEndpoint.Port(rawValue: parsed.port) ?? PadBridgeService.port
        return DiscoveredHost(name: address, endpoint: .hostPort(host: NWEndpoint.Host(parsed.host), port: port), isAddressed: true)
    }
}

@Observable
final class AppModel {
    private(set) var hosts: [DiscoveredHost] = []
    /// アドレスを入力して保存した接続先。
    private(set) var addressedHosts: [DiscoveredHost]
    private(set) var session: HostSession?
    /// 端末の設定でこのアプリにローカルネットワークが許可されておらず、接続先を探索できない。
    private(set) var isLocalNetworkDenied = false

    private static let addressesKey = "hostAddresses"
    private static let namesKey = "hostNicknames"
    private var browser: NWBrowser?
    // ユーザーが自分で切断したあとは、見つかった接続先に勝手に再接続しない
    private var isAutoConnectSuppressed = false
    // 起動直後は Bonjour の結果が出そろうまで待つ。先に見つかった 1 台へ、ほかの候補を見せる前に接続しない
    private var isGatheringCandidates = true

    init() {
        let defaults = UserDefaults.standard
        let names = defaults.dictionary(forKey: Self.namesKey) as? [String: String] ?? [:]
        addressedHosts = (defaults.stringArray(forKey: Self.addressesKey) ?? []).map { address in
            var host = DiscoveredHost.addressed(address)
            host.nickname = names[address] ?? ""
            return host
        }
        startBrowsing()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            self?.isGatheringCandidates = false
            self?.autoConnectIfPossible()
        }
    }

    func select(_ host: DiscoveredHost) {
        connect(to: host)
    }

    // 接続先を選び始めたあとは、探索結果が遅れて届いても入力や設定を中断しない。
    func pauseAutoConnect() {
        isAutoConnectSuppressed = true
    }

    /// ポートの省略や端末名の大文字小文字だけが違うときも、同じ接続先を二重に保存しない。
    func containsAddress(_ parsed: HostAddress, excluding original: DiscoveredHost?) -> Bool {
        addressedHosts.contains { host in
            guard host.id != original?.id, let existing = HostAddress.parse(host.name) else { return false }
            return existing.port == parsed.port && existing.host.caseInsensitiveCompare(parsed.host) == .orderedSame
        }
    }

    func saveAddress(_ address: String, nickname: String, replacing original: DiscoveredHost?, connectNow: Bool) {
        guard let parsed = HostAddress.parse(address), !containsAddress(parsed, excluding: original) else { return }
        var host = DiscoveredHost.addressed(address)
        host.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if let original, let index = addressedHosts.firstIndex(where: { $0.id == original.id }) {
            addressedHosts[index] = host
        } else {
            addressedHosts.append(host)
        }
        saveAddresses()
        if connectNow { connect(to: host) }
    }

    func removeAddressedHosts(at offsets: IndexSet) {
        addressedHosts.remove(atOffsets: offsets)
        saveAddresses()
    }

    private func saveAddresses() {
        // 既存の保存形式を維持し、付けた名前だけをアドレスと対応させる。
        let defaults = UserDefaults.standard
        defaults.set(addressedHosts.map(\.name), forKey: Self.addressesKey)
        var names: [String: String] = [:]
        for host in addressedHosts where !host.nickname.isEmpty { names[host.name] = host.nickname }
        defaults.set(names, forKey: Self.namesKey)
    }

    func disconnect() {
        isAutoConnectSuppressed = true
        session?.close()
        session = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func setForeground(_ isForeground: Bool) {
        session?.setForeground(isForeground)
    }

    func resignActive() {
        session?.resignActive()
    }

    private func connect(to host: DiscoveredHost) {
        session?.close()
        isAutoConnectSuppressed = false
        let session = HostSession(host: host)
        self.session = session
        session.start()
        // 操作中に iPad が自動ロックされないようにする
        UIApplication.shared.isIdleTimerDisabled = true
    }

    /// 候補が 1 台だけなら接続する。2 台以上あれば毎回選んでもらい、選んでいる途中で 1 台に減っても勝手に接続しない。
    private func autoConnectIfPossible() {
        guard UserDefaults.standard.object(forKey: "autoConnect") == nil ||
                UserDefaults.standard.bool(forKey: "autoConnect") else { return }
        let candidates = hosts + addressedHosts
        if candidates.count >= 2 {
            isAutoConnectSuppressed = true
        }
        guard !isGatheringCandidates, session == nil, !isAutoConnectSuppressed, candidates.count == 1, let host = candidates.first else { return }
        connect(to: host)
    }

    private func startBrowsing() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: PadBridgeService.type, domain: nil), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            let isDenied = LocalNetworkAccess.isDenied(state)
            MainActor.assumeIsolated {
                self?.isLocalNetworkDenied = isDenied
                // mDNSResponder が再起動したときなどに失敗する。そのままだと、アプリを再起動するまで接続先が見つからない
                if case .failed = state, !isDenied, let self, let browser, browser === self.browser {
                    self.restartBrowsing()
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let hosts = results.compactMap { result -> DiscoveredHost? in
                guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                // サービスの endpoint は相手が知らせたポートで解決される。
                // Windows で既定のポートが使えず別のポートでも、そのポートにつながる
                return DiscoveredHost(name: name, endpoint: result.endpoint)
            }
            MainActor.assumeIsolated {
                self?.hosts = hosts.sorted { $0.name < $1.name }
                self?.autoConnectIfPossible()
                self?.followRenamedHost()
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func restartBrowsing() {
        browser?.cancel()
        browser = nil
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, browser == nil else { return }
            startBrowsing()
        }
    }

    /// 接続中の接続先の名前が消え、同名に「 (2)」が付いた別名が現れたら、そちらへ再接続する (前の Host の登録が残っている間に再起動すると名前が変わる)。
    private func followRenamedHost() {
        guard let session, !session.host.isAddressed, session.phase != .connected, !hosts.contains(where: { $0.name == session.host.name }) else { return }
        let base = PadBridgeService.baseName(session.host.name)
        guard let renamed = hosts.first(where: { PadBridgeService.baseName($0.name) == base }) else { return }
        connect(to: renamed)
    }
}
