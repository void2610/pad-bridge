import Foundation
import Network

/// Bonjour で同じネットワークの Host を探す。iPad アプリと Mac の Host の「別の Host を操作」で共有する。
@MainActor
public final class HostBrowser {
    private let onHostsChanged: ([DiscoveredHost]) -> Void
    private let onLocalNetworkDeniedChanged: (Bool) -> Void
    private var browser: NWBrowser?
    private var restartTask: Task<Void, Never>?

    public init(
        onHostsChanged: @escaping ([DiscoveredHost]) -> Void,
        onLocalNetworkDeniedChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        self.onHostsChanged = onHostsChanged
        self.onLocalNetworkDeniedChanged = onLocalNetworkDeniedChanged
    }

    public func start() {
        guard browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: PadBridgeService.type, domain: nil), using: parameters)
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            let isDenied = LocalNetworkAccess.isDenied(state)
            MainActor.assumeIsolated {
                guard let self, let browser, browser === self.browser else { return }
                self.onLocalNetworkDeniedChanged(isDenied)
                // mDNSResponder が再起動したときなどに失敗する。そのままだと、アプリを再起動するまで接続先が見つからない
                if case .failed = state, !isDenied {
                    self.restart()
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
                self?.onHostsChanged(hosts.sorted { $0.name < $1.name })
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    public func stop() {
        restartTask?.cancel()
        restartTask = nil
        browser?.cancel()
        browser = nil
    }

    private func restart() {
        browser?.cancel()
        browser = nil
        restartTask?.cancel()
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, browser == nil else { return }
            start()
        }
    }
}
