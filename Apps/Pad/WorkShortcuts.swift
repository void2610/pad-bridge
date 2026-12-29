import PadBridgeKit
import SwiftUI

extension WorkShortcut {
    static let groups: [(title: String, actions: [Self])] = [
        ("よく使うキー", [.escape, .tab, .shiftTab, .enter, .switchApp, .fit]),
        ("編集", [.undo, .redo, .save, .cut, .copy, .paste, .selectAll, .find, .newDocument]),
        ("アプリとウインドウ", [.overview, .windows, .dock, .previousSpace, .nextSpace, .search]),
        ("ブラウザ", [.back, .forward, .reload, .address, .newTab, .reopenTab, .previousTab, .nextTab]),
        ("移動と表示", [.home, .up, .end, .left, .down, .right, .pageUp, .pageDown, .zoomIn, .zoomOut, .actualSize]),
    ]

    var label: (title: String, image: String) {
        switch self {
        case .escape: ("Esc", "escape")
        case .tab: ("Tab", "arrow.right.to.line")
        case .shiftTab: ("逆 Tab", "arrow.left.to.line")
        case .enter: ("Enter", "return")
        case .switchApp: ("アプリ切替", "rectangle.2.swap")
        case .fit: ("全体を表示", "arrow.down.right.and.arrow.up.left")
        case .dock: ("Dock", "dock.rectangle")
        case .overview: ("Mission Control", "rectangle.3.group")
        case .windows: ("ウインドウ一覧", "macwindow.on.rectangle")
        case .previousSpace: ("左のスペース", "arrow.left.square")
        case .nextSpace: ("右のスペース", "arrow.right.square")
        case .undo: ("取り消す", "arrow.uturn.backward")
        case .redo: ("やり直す", "arrow.uturn.forward")
        case .save: ("保存", "square.and.arrow.down")
        case .cut: ("カット", "scissors")
        case .copy: ("コピー", "doc.on.doc")
        case .paste: ("ペースト", "clipboard")
        case .selectAll: ("すべて選択", "selection.pin.in.out")
        case .find: ("検索", "magnifyingglass")
        case .newDocument: ("新規", "doc.badge.plus")
        case .back: ("戻る", "chevron.backward")
        case .forward: ("進む", "chevron.forward")
        case .reload: ("再読み込み", "arrow.clockwise")
        case .address: ("アドレス", "link")
        case .newTab: ("新規タブ", "plus.square.on.square")
        case .reopenTab: ("タブを復元", "arrow.counterclockwise")
        case .previousTab: ("前のタブ", "rectangle.stack.badge.minus")
        case .nextTab: ("次のタブ", "rectangle.stack.badge.plus")
        case .search: ("端末を検索", "sparkle.magnifyingglass")
        case .home: ("Home", "arrow.up.left")
        case .end: ("End", "arrow.down.right")
        case .pageUp: ("前のページ", "arrow.up.to.line")
        case .pageDown: ("次のページ", "arrow.down.to.line")
        case .up: ("上へ", "arrow.up")
        case .down: ("下へ", "arrow.down")
        case .left: ("左へ", "arrow.left")
        case .right: ("右へ", "arrow.right")
        case .zoomIn: ("拡大", "plus.magnifyingglass")
        case .zoomOut: ("縮小", "minus.magnifyingglass")
        case .actualSize: ("標準サイズ", "1.magnifyingglass")
        }
    }

    func title(for session: HostSession?) -> String {
        if self == .search { return session?.isWindows == true ? "Windows 検索" : "Spotlight" }
        if session?.isWindows == true {
            switch self {
            case .dock: return "スタート"
            case .overview: return "タスクビュー"
            case .windows: return "デスクトップ"
            case .previousSpace: return "前のデスクトップ"
            case .nextSpace: return "次のデスクトップ"
            default: break
            }
        }
        return label.title
    }
}

extension HostSession {
    func performShortcut(_ key: WorkShortcut) {
        guard phase == .connected, !isMacScreenLocked else { return }
        switch key {
        case .fit: fitVideo()
        case .switchApp: switchApp()
        case .dock: showDock()
        default:
            if let swipe = key.swipe {
                swipeDesktop(swipe)
            } else if let stroke = key.key(windows: isWindows) {
                sendShortcut(usage: stroke.usage, modifiers: stroke.modifiers)
            }
        }
    }
}

/// 元の映像には重ねず、タップのたびに閉じない。狭い画面では横にスクロールする。
struct PinnedShortcuts: View {
    let session: HostSession
    @AppStorage("pinnedActions") private var saved = ""
    @AppStorage("showPinnedActions") private var visible = false

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    ForEach(WorkShortcut.pinned(saved), id: \.self) { key in
                        Button { session.performShortcut(key) } label: {
                            Label(key.title(for: session), systemImage: key.label.image)
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, minHeight: 34)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("pinned-\(key.rawValue)")
                    }
                }
                .padding(.horizontal, 8)
            }
            .scrollIndicators(.hidden)
            Divider().frame(height: 24)
            Button { visible = false } label: {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("固定バーを隠す")
            .accessibilityIdentifier("hide-pinned")
        }
        .buttonStyle(.plain)
        .background(.regularMaterial)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct WorkShortcutGrid: View {
    let session: HostSession?
    var customizing: Bool
    var perform: (WorkShortcut) -> Void
    @AppStorage("pinnedActions") private var saved = ""
    @AppStorage("showPinnedActions") private var visible = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass
    private var pinned: [WorkShortcut] { WorkShortcut.pinned(saved) }

    private func columns(for count: Int) -> [GridItem] {
        // iPad のシートは 5 列だと「よく使うキー」の 6 個目が 1 つだけ次の段に残る。
        let width: CGFloat = widthClass == .regular ? (count.isMultiple(of: 3) ? 148 : 120) : 94
        return [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? max(width, 150) : width), spacing: 8)]
    }

    var body: some View {
        if customizing {
            Section {
                Toggle("固定バーを表示", isOn: $visible)
                    .accessibilityIdentifier("show-pinned")
                if !pinned.isEmpty {
                    ForEach(pinned, id: \.self) { key in
                        HStack {
                            Label(key.title(for: session), systemImage: key.label.image)
                            Spacer()
                            Button { toggle(key) } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                                    .frame(width: 44, height: 40)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(key.title(for: session)) を外す")
                            .disabled(pinned.count == 1)
                        }
                    }
                    .onMove { indices, index in
                        var updated = pinned
                        updated.move(fromOffsets: indices, toOffset: index)
                        saved = WorkShortcut.stored(updated)
                    }
                }
                Button("初期の並びに戻す") { saved = "" }.accessibilityIdentifier("reset-pinned")
            } header: {
                HStack {
                    Text("よく使う操作  \(pinned.count) / \(WorkShortcut.maxPinned)")
                    Spacer()
                    EditButton().font(.subheadline)
                }
            } footer: {
                Text("下のボタンで追加・解除できます。「編集」で順番を変えられます。")
            }
        }
        ForEach(WorkShortcut.groups, id: \.title) { group in
            Section(group.title) {
                LazyVGrid(columns: columns(for: group.actions.count), spacing: 8) {
                    ForEach(group.actions, id: \.self) { key in
                        tile(key)
                    }
                }
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                .listRowBackground(Color.clear)
            }
        }
    }

    private func tile(_ key: WorkShortcut) -> some View {
        let selected = customizing && pinned.contains(key)
        let limit = selected ? pinned.count == 1 : pinned.count >= WorkShortcut.maxPinned
        return Button {
            if customizing { toggle(key) } else { perform(key) }
        } label: {
            VStack(spacing: 7) {
                Image(systemName: key.label.image).font(.title3.weight(.medium))
                    .foregroundStyle(selected ? .white : Color.accentColor)
                    .frame(height: 24)
                Text(key.title(for: session)).font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.82)
            }
            .frame(maxWidth: .infinity, minHeight: 72)
            .foregroundStyle(selected ? .white : Color.primary)
            .background(selected ? Color.accentColor : Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 15))
            .overlay(alignment: .topTrailing) {
                if selected { Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(.white).padding(7) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(customizing && limit)
        .accessibilityLabel(key.title(for: session))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier((customizing ? "pin-" : "action-") + key.rawValue)
    }

    private func toggle(_ key: WorkShortcut) {
        var updated = pinned
        if updated.contains(key) {
            guard updated.count > 1 else { return }
            updated.removeAll { $0 == key }
        } else {
            guard updated.count < WorkShortcut.maxPinned else { return }
            updated.append(key)
            visible = true
        }
        saved = WorkShortcut.stored(updated)
    }
}
