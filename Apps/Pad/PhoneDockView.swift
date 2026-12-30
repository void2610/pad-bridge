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
    let openApps: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            GeometryReader { geometry in
                // 可視範囲を整数個に等分し、回転後もアプリアイコンの途中で切れないようにする。
                let count = max(1, Int(geometry.size.width / 44))
                let cell = geometry.size.width / CGFloat(count)
                ScrollViewReader { reader in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 0) {
                            ForEach(dock.running) { app in
                                appButton(app, width: cell)
                                    .id(app.id)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .accessibilityIdentifier("running-apps")
                    // 狭い Dock でもフリックの速さに合わせて先へ進み、アイコン単位で止める。
                    .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                    .modifier(BarScrollPosition())
                    .onChange(of: dock.frontmost, initial: true) { _, id in
                        if let id { reader.scrollTo(id) }
                    }
                    .onChange(of: geometry.size.width) { _, _ in
                        if let id = dock.frontmost { reader.scrollTo(id) }
                    }
                }
            }
            Button(action: openApps) {
                RemoteControlLabel(title: "アプリ", symbol: "magnifyingglass")
            }
            .accessibilityLabel("Mac のアプリを検索")
        }
        .buttonStyle(.plain)
        .frame(height: BridgeStyle.dockHeight)
        .alert("アプリを開けません", isPresented: Binding(get: { dock.launchError != nil }, set: { if !$0 { dock.launchError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(dock.launchError ?? "")
        }
    }

    private func appButton(_ app: PhoneDockApp, width: CGFloat) -> some View {
        let active = app.id == dock.frontmost
        return Button { dock.send(.activate(id: app.id)) } label: {
            PhoneDockIcon(dock: dock, app: app)
                .background(active ? BridgeStyle.highlight.opacity(0.18) : .clear, in: .rect(cornerRadius: 13))
                .overlay(alignment: .bottom) {
                    if active {
                        Capsule().fill(BridgeStyle.highlight).frame(width: 14, height: 3).offset(y: 5)
                    }
                }
                .frame(width: width, height: 54)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(app.name)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityShowsLargeContentViewer { Text(app.name) }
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
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(width: 36, height: 36)
                    .foregroundStyle(.white)
                    .background(BridgeStyle.accent, in: .rect(cornerRadius: 10))
            }
        }
        .frame(width: 44, height: 44)
        .accessibilityHidden(true)
        .onAppear { dock.loadIcon(app.id) }
        .onDisappear { dock.cancelQueuedIcon(app.id) }
    }
}

struct PhoneAppSearch: View {
    let dock: PadPhoneDock
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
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
                    Section("起動中") {
                        if search.isEmpty, !typeSize.isAccessibilitySize {
                            runningGrid(running)
                        } else {
                            rows(running)
                        }
                    }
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
                    ContentUnavailableView {
                        Label("アプリが見つかりません", systemImage: "magnifyingglass")
                    } description: {
                        Text("別のアプリ名で検索してください。")
                    } actions: {
                        if !query.isEmpty { Button("検索をクリア") { query = ""; focused = true } }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Mac のアプリ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                        .accessibilityIdentifier("app-search-close")
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "アプリ名を検索")
            .searchPresentationToolbarBehavior(.avoidHidingContent)
            .searchFocused($focused)
            // 文字を大きくした端末では、最初からキーボードを出すと起動中のアプリを選べない。
            .onAppear { focused = !typeSize.isAccessibilitySize }
            .onSubmit(of: .search) {
                if let app = running.first ?? available.first { open(app) }
            }
        }
    }

    private func runningGrid(_ apps: [PhoneDockApp]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 6)], spacing: 8) {
            ForEach(apps) { app in
                let active = app.id == dock.frontmost
                Button { open(app) } label: {
                    VStack(spacing: 3) {
                        PhoneDockIcon(dock: dock, app: app)
                        Text(app.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.caption.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 82)
                    .background(active ? Color.indigo.opacity(0.12) : BridgeStyle.surface, in: .rect(cornerRadius: 17))
                    .overlay(alignment: .topTrailing) {
                        if active {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.footnote).foregroundStyle(BridgeStyle.tint).padding(5)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(app.name)
                .accessibilityIdentifier("running-\(app.id)")
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    private func rows(_ apps: [PhoneDockApp]) -> some View {
        ForEach(apps) { app in
            Button {
                open(app)
            } label: {
                HStack {
                    PhoneDockIcon(dock: dock, app: app)
                    Text(app.name).font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if app.id == dock.frontmost {
                        if typeSize.isAccessibilitySize {
                            Image(systemName: "checkmark")
                                .font(.title3.weight(.semibold))
                                .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        } else {
                            Label("表示中", systemImage: "checkmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tint)
                                .fixedSize()
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(app.name)
            .accessibilityIdentifier("app-row-\(app.id)")
            .accessibilityAddTraits(app.id == dock.frontmost ? .isSelected : [])
        }
    }

    private func open(_ app: PhoneDockApp) {
        dismiss()
        dock.send(.activate(id: app.id))
    }
}
