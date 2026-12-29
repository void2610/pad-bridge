import AppKit
import ApplicationServices
import PadBridgeKit

/// スマートフォンを接続している間だけ起動中のアプリを監視する。
@MainActor
final class HostPhoneDock {
    var send: (PhoneDockMessage) -> Void = { _ in }
    private var observers: [any NSObjectProtocol] = []
    private var running: [String: NSRunningApplication] = [:]
    private var lastSnapshot: PhoneDockMessage?
    private var catalogTask: Task<Void, Never>?
    private var catalog: [PhoneDockApp]?
    private var installed: [String: URL] = [:]

    func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateRunning() }
            })
        }
        updateRunning()
    }

    func reset() {
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        catalogTask?.cancel()
        catalogTask = nil
        catalog = nil
        installed.removeAll()
        running.removeAll()
        lastSnapshot = nil
    }

    isolated deinit {
        reset()
    }

    func receive(_ message: PhoneDockMessage) {
        guard !observers.isEmpty else { return }
        switch message {
        case let .requestCatalog(offset):
            if let catalog {
                if let page = PhoneDockMessage.catalogPage(catalog, offset: offset) { send(page) }
            } else if offset == 0, catalogTask == nil {
                catalogTask = Task { [weak self] in
                    let apps = await Self.scanApplications()
                    guard !Task.isCancelled, let self else { return }
                    catalog = apps.map(\.app)
                    installed = Dictionary(uniqueKeysWithValues: apps.map { ($0.app.id, $0.url) })
                    catalogTask = nil
                    receive(.requestCatalog(offset: 0))
                }
            }
        case let .requestIcon(id):
            guard PhoneDockApp.validID(id) else { return }
            // アイコンの取得は一覧の生成とは分け、端末に表示されたものだけ縮小して送る。
            let icon = running[id]?.icon ?? installed[id].map { NSWorkspace.shared.icon(forFile: $0.path) }
            send(.icon(id: id, png: icon.flatMap(Self.iconPNG)))
        case let .activate(id):
            guard PhoneDockApp.validID(id) else { return }
            activate(id)
        default:
            break
        }
    }

    private func updateRunning() {
        guard !observers.isEmpty else { return }
        let workspace = NSWorkspace.shared
        let active = workspace.frontmostApplication?.bundleIdentifier
        var apps: [PhoneDockApp] = []
        running.removeAll(keepingCapacity: true)
        for process in workspace.runningApplications where process.activationPolicy == .regular && !process.isTerminated {
            guard let id = process.bundleIdentifier, let name = process.localizedName,
                  let app = PhoneDockApp(id: id, name: name)
            else { continue }
            if running[id] == nil {
                apps.append(app)
                running[id] = process
            } else if process.isActive {
                running[id] = process
            }
            if apps.count >= PhoneDockMessage.maxRunning { break }
        }
        let snapshot = PhoneDockMessage.running(apps, frontmost: active.flatMap { running[$0] == nil ? nil : $0 })
        guard lastSnapshot != snapshot else { return }
        lastSnapshot = snapshot
        send(snapshot)
    }

    /// 起動済みならそのプロセスを選ぶ。起動するときも、Mac で列挙したアプリ以外を開かない。
    private func activate(_ id: String) {
        if let app = running[id], !app.isTerminated, app.activate(options: []) { return }
        guard let url = installed[id], Self.installedApp(at: url)?.id == id else {
            send(.launchFailed(id: id))
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            guard error != nil else { return }
            Task { @MainActor in
                guard let self, self.installed[id] == url else { return }
                self.send(.launchFailed(id: id))
            }
        }
    }

    /// 標準のアプリケーションフォルダとその下のユーティリティ等を対象にし、アプリ内のヘルパーは除く。
    @concurrent
    private static func scanApplications() async -> [(app: PhoneDockApp, url: URL)] {
        let manager = FileManager.default
        var apps: [(app: PhoneDockApp, url: URL)] = []
        var seen: Set<String> = []
        for root in manager.urls(for: .applicationDirectory, in: [.systemDomainMask, .localDomainMask, .userDomainMask]) {
            guard let files = manager.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            while let url = files.nextObject() as? URL {
                if Task.isCancelled { return [] }
                guard let app = installedApp(at: url), seen.insert(app.id).inserted else { continue }
                apps.append((app, url))
                if apps.count == PhoneDockMessage.maxApps { return apps }
            }
        }
        return apps
    }

    private nonisolated static func installedApp(at url: URL) -> PhoneDockApp? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
              let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
              bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
              bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true
        else { return nil }
        let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        return PhoneDockApp(id: id, name: name)
    }

    private static func iconPNG(_ icon: NSImage) -> Data? {
        let pixels = PhoneDockMessage.iconPixels
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        icon.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels), from: .zero, operation: .copy, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        guard let data = bitmap.representation(using: .png, properties: [:]), data.count <= PhoneDockMessage.maxIconBytes else { return nil }
        return data
    }

    /// 文字の内容や選択範囲は読まず、フォーカス中の要素に文字を書き込めるかだけを調べる。
    nonisolated static func hasEditableFocus() -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return false }
        let element = unsafeDowncast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.1)
        func isWritable(_ attribute: String) -> Bool {
            var writable: DarwinBoolean = false
            return AXUIElementIsAttributeSettable(element, attribute as CFString, &writable) == .success && writable.boolValue
        }
        if isWritable(kAXSelectedTextAttribute) { return true }
        // パスワード欄などは選択文字列を扱えない。スライダー等の値も変更できるのでロールを確認する。
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let role = role as? String, [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
        else { return false }
        return isWritable(kAXValueAttribute)
    }
}
