import AppKit
import PadBridgeKit

/// スマートフォンを接続している間だけ起動中のアプリを監視する。
@MainActor
final class HostPhoneDock {
    var send: (PhoneDockMessage) -> Void = { _ in }
    var prepareWindow: (pid_t, CGRect) async -> Bool = { _, _ in true }
    var didOpen: (NSRunningApplication) -> Void = { _ in }
    private var activation: Task<Void, Never>?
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
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // 通知の時点では frontmostApplication が切り替わる前のことがある。
                let selected = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                let activated = note.name == NSWorkspace.didActivateApplicationNotification ? selected : nil
                MainActor.assumeIsolated { self?.updateRunning(activated: activated) }
            })
        }
        updateRunning()
    }

    func reset() {
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        activation?.cancel()
        activation = nil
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

    func updateRunning(activated: String? = nil) {
        guard !observers.isEmpty else { return }
        let workspace = NSWorkspace.shared
        let active = activated ?? workspace.frontmostApplication?.bundleIdentifier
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

    nonisolated struct VisibleWindow: Sendable {
        let owner: pid_t
        let id: CGWindowID
        let frame: CGRect
    }

    /// タイトルや内容は保持しない。Finder のデスクトップやメニューバーは除く。
    nonisolated static func visibleWindows(of pid: pid_t? = nil) -> [VisibleWindow] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        return windows.compactMap { window in
            guard let owner = window[kCGWindowOwnerPID as String] as? pid_t, pid == nil || pid == owner,
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  window[kCGWindowLayer as String] as? Int == 0,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let raw = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: raw), !frame.isEmpty else { return nil }
            return VisibleWindow(owner: owner, id: id, frame: frame)
        }
    }

    static func frontWindow(of pid: pid_t) -> CGRect? {
        visibleWindows(of: pid).first?.frame
    }

    /// ウィンドウがあるときはそのプロセスを選択し、すべて閉じたときだけ再オープンする。
    /// Finder など検索対象外の起動済みアプリは、実行中のプロセスから URL を取得する。
    private func activate(_ id: String) {
        activation?.cancel()
        let url: URL
        if let app = running[id], !app.isTerminated, app.bundleIdentifier == id,
           let bundleURL = app.bundleURL, bundleURL.isFileURL, Bundle(url: bundleURL)?.bundleIdentifier == id {
            if app.isHidden { app.unhide() }
            if let frame = Self.frontWindow(of: app.processIdentifier) {
                activation = Task { [weak self] in
                    guard let self, !Task.isCancelled, !observers.isEmpty else { return }
                    // Unity Editor は前面に出るとプロジェクト更新で AX が待たされる。
                    // Finder などはウィンドウを先に動かすとデスクトップが選択される。
                    if !app.isActive, id.hasPrefix("com.unity3d.UnityEditor") {
                        guard await prepareWindow(app.processIdentifier, frame), !Task.isCancelled else { return }
                    }
                    guard !app.isTerminated, app.isActive || app.activate(options: []) else {
                        send(.launchFailed(id: id))
                        return
                    }
                    didOpen(app)
                }
                return
            }
            url = bundleURL
        } else if let catalogURL = installed[id], Self.installedApp(at: catalogURL)?.id == id {
            url = catalogURL
        } else {
            send(.launchFailed(id: id))
            return
        }
        activation = Task { [weak self] in
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.createsNewApplicationInstance = false
            configuration.addsToRecentItems = false
            let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            guard !Task.isCancelled, let self, !observers.isEmpty else { return }
            guard let app, !app.isTerminated, app.bundleIdentifier == id else {
                send(.launchFailed(id: id))
                return
            }
            updateRunning()
            didOpen(app)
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
}
