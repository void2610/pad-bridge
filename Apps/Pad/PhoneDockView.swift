import ImageIO
import PadBridgeKit
import SwiftUI
import UniformTypeIdentifiers

@Observable
@MainActor
final class PadPhoneDock {
    var send: (PhoneDockMessage) -> Void = { _ in }
    private(set) var running: [PhoneDockApp] = []
    private(set) var frontmost: String?
    private(set) var catalog: [PhoneDockApp] = []
    private(set) var loading = false
    private(set) var icons: [String: UIImage] = [:]
    var launchError: String?

    private var hasCatalog = false
    private var pending: Set<String> = []
    private var queued: [String] = []

    func reset() {
        running.removeAll()
        frontmost = nil
        catalog.removeAll()
        loading = false
        hasCatalog = false
        icons.removeAll()
        pending.removeAll()
        queued.removeAll()
        launchError = nil
    }

    func receive(_ message: PhoneDockMessage) {
        switch message {
        case let .running(apps, active):
            guard apps.count <= PhoneDockMessage.maxRunning else { return }
            let ids = Set(apps.map(\.id))
            guard ids.count == apps.count else { return }
            running = apps
            frontmost = active.flatMap { ids.contains($0) ? $0 : nil }
            // セッションが長くても、終了したカタログ外のアプリの画像を保持し続けない。
            let known = ids.union(catalog.map(\.id))
            icons = icons.filter { known.contains($0.key) }
        case let .catalog(apps, offset, hasMore):
            guard loading, offset == catalog.count, apps.count <= PhoneDockMessage.pageSize,
                  !hasMore || apps.count == PhoneDockMessage.pageSize,
                  catalog.count + apps.count <= PhoneDockMessage.maxApps
            else { return }
            catalog.append(contentsOf: apps)
            if hasMore && catalog.count < PhoneDockMessage.maxApps {
                send(.requestCatalog(offset: catalog.count))
            } else {
                hasCatalog = true
                loading = false
            }
        case let .icon(id, data):
            guard pending.remove(id) != nil else { return }
            if let data, let image = Self.icon(from: data) {
                icons[id] = image
            }
            requestNextIcons()
        case let .launchFailed(id):
            if let app = (running + catalog).first(where: { $0.id == id }) {
                launchError = "Mac で「\(app.name)」を開けませんでした。"
            }
        default:
            break
        }
    }

    func loadCatalog() {
        guard !hasCatalog, !loading else { return }
        loading = true
        send(.requestCatalog(offset: 0))
    }

    func loadIcon(_ id: String) {
        guard icons[id] == nil, !pending.contains(id), !queued.contains(id) else { return }
        queued.append(id)
        requestNextIcons()
    }

    func cancelQueuedIcon(_ id: String) {
        queued.removeAll { $0 == id }
    }

    // 検索結果を一気にスクロールしても、見えているアイコンを 3 件ずつ要求する。
    private func requestNextIcons() {
        while pending.count < 3, !queued.isEmpty {
            let id = queued.removeFirst()
            pending.insert(id)
            send(.requestIcon(id: id))
        }
    }

    private static func icon(from data: Data) -> UIImage? {
        guard data.count <= PhoneDockMessage.maxIconBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              let attributes = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              attributes[kCGImagePropertyPixelWidth] as? Int == PhoneDockMessage.iconPixels,
              attributes[kCGImagePropertyPixelHeight] as? Int == PhoneDockMessage.iconPixels,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return UIImage(cgImage: image)
    }
}

struct PhoneDockView: View {
    let dock: PadPhoneDock
    @State private var isShowingApps = false

    var body: some View {
        HStack(spacing: 6) {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 4) {
                        ForEach(dock.running) { app in
                            let active = app.id == dock.frontmost
                            Button {
                                dock.send(.activate(id: app.id))
                            } label: {
                                PhoneDockIcon(dock: dock, app: app)
                                    .frame(width: 48, height: 48)
                                    .background(.primary.opacity(active ? 0.15 : 0), in: .rect(cornerRadius: 13))
                                    .overlay(alignment: .bottom) {
                                        if active {
                                            Capsule().frame(width: 12, height: 3).offset(y: 3)
                                        }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(app.name)
                            .accessibilityAddTraits(active ? .isSelected : [])
                            .id(app.id)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .scrollIndicators(.hidden)
                .onChange(of: dock.frontmost, initial: true) { _, id in
                    if let id { reader.scrollTo(id) }
                }
            }
            Divider().frame(height: 34)
            Button {
                dock.loadCatalog()
                isShowingApps = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(.primary.opacity(0.09), in: Circle())
            }
            .accessibilityLabel("Mac のアプリを検索")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
        .frame(height: 62)
        .background(.regularMaterial)
        .sheet(isPresented: $isShowingApps) {
            PhoneAppSearch(dock: dock)
        }
        .alert("アプリを開けません", isPresented: Binding(get: { dock.launchError != nil }, set: { if !$0 { dock.launchError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(dock.launchError ?? "")
        }
    }
}

private struct PhoneDockIcon: View {
    let dock: PadPhoneDock
    let app: PhoneDockApp

    var body: some View {
        Group {
            if let image = dock.icons[app.id] {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Text(String(app.name.prefix(1)))
                    .font(.headline)
                    .frame(width: 36, height: 36)
                    .background(.quaternary, in: .rect(cornerRadius: 10))
            }
        }
        .frame(width: 44, height: 44)
        .accessibilityHidden(true)
        .onAppear { dock.loadIcon(app.id) }
        .onDisappear { dock.cancelQueuedIcon(app.id) }
    }
}

private struct PhoneAppSearch: View {
    let dock: PadPhoneDock
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let running = dock.running.filter { $0.matches(search) }
        var seen = Set(dock.running.map(\.id))
        let available = dock.catalog.filter { seen.insert($0.id).inserted && $0.matches(search) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        NavigationStack {
            List {
                if !running.isEmpty {
                    Section("起動中") { rows(running) }
                }
                if !available.isEmpty {
                    Section("アプリケーション") { rows(available) }
                }
                if dock.loading {
                    ProgressView("Mac のアプリを読み込み中…")
                }
            }
            .overlay {
                if !dock.loading, running.isEmpty, available.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Mac のアプリ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる", systemImage: "xmark") { dismiss() }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "アプリ名を検索")
            .searchFocused($focused)
            .onAppear { focused = true }
            .onSubmit(of: .search) {
                if let app = running.first ?? available.first { open(app) }
            }
        }
    }

    private func rows(_ apps: [PhoneDockApp]) -> some View {
        ForEach(apps) { app in
            Button {
                open(app)
            } label: {
                HStack {
                    PhoneDockIcon(dock: dock, app: app)
                    Text(app.name)
                    Spacer()
                    if app.id == dock.frontmost {
                        Image(systemName: "checkmark").accessibilityLabel("最前面")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func open(_ app: PhoneDockApp) {
        dismiss()
        dock.send(.activate(id: app.id))
    }
}
