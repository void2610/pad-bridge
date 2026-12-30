import PadBridgeKit
import SwiftUI

private enum ShortcutGroup: String, CaseIterable {
    case keys, edit, apps, browser, navigation

    var label: (title: String, symbol: String) {
        switch self {
        case .keys: ("キー", "keyboard")
        case .edit: ("編集", "scissors")
        case .apps: ("アプリ", "macwindow")
        case .browser: ("ブラウザ", "safari")
        case .navigation: ("移動", "arrowkeys")
        }
    }

    var actions: [WorkShortcut] {
        switch self {
        case .keys: [.escape, .tab, .shiftTab, .enter, .switchApp, .fit]
        case .edit: [.undo, .redo, .save, .cut, .copy, .paste, .selectAll, .find, .newDocument]
        case .apps: [.overview, .windows, .dock, .previousSpace, .nextSpace, .search]
        case .browser: [.back, .forward, .reload, .address, .newTab, .reopenTab, .previousTab, .nextTab]
        case .navigation: [.home, .up, .end, .left, .down, .right, .pageUp, .pageDown, .zoomIn, .zoomOut, .actualSize]
        }
    }
}

extension WorkShortcut {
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

/// プレビューと実際のバーはどちらも端までボタン単位でスクロールする。
private struct ShortcutStrip: View {
    let session: HostSession?
    let keys: [WorkShortcut]
    let editing: Bool
    let action: (WorkShortcut) -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { geometry in
            let minimum: CGFloat = typeSize >= .xxLarge ? 124 : (editing ? 96 : 78)
            let slots = max(1, Int((geometry.size.width + 4) / (minimum + 4)))
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(keys, id: \.self) { key in
                            chip(key)
                                .containerRelativeFrame(.horizontal, count: slots, spacing: 4)
                                .id(key)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                .modifier(BarScrollPosition(color: editing ? .primary : .white))
                .onChange(of: keys) { old, new in
                    if editing, new.count > old.count, let last = new.last { reader.scrollTo(last) }
                }
            }
        }
        .frame(height: 44)
    }

    private func chip(_ key: WorkShortcut) -> some View {
        let title = key.title(for: session)
        return Button { action(key) } label: {
            HStack(spacing: 4) {
                if editing {
                    Text(title)
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Label(title, systemImage: key.label.image).fixedSize()
                        Text(title)
                    }
                }
            }
            .font(.footnote.weight(.semibold))
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, minHeight: 36)
            .background((editing ? Color.primary : .white).opacity(0.1), in: .rect(cornerRadius: 11))
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(editing && keys.count == 1)
        .accessibilityLabel(editing ? "\(title) を外す" : title)
        .accessibilityIdentifier((editing ? "unpin-" : "pinned-") + key.rawValue)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: key.label.image) }
    }
}

/// 元の映像には重ねず、タップのたびに閉じない。
struct PinnedShortcuts: View {
    let session: HostSession
    @AppStorage("pinnedActions") private var saved = ""
    @AppStorage("showPinnedActions") private var visible = false

    var body: some View {
        HStack(spacing: 0) {
            ShortcutStrip(session: session, keys: WorkShortcut.pinned(saved), editing: false, action: session.performShortcut)
                .padding(.horizontal, 8)
            Rectangle().fill(.white.opacity(0.18)).frame(width: 1, height: 24)
            Button { visible = false } label: {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("固定バーを隠す")
            .accessibilityIdentifier("hide-pinned")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(BridgeStyle.chrome)
        .frame(height: 44)
    }
}

struct WorkShortcutGrid: View {
    let session: HostSession?
    var customizing: Bool
    var perform: (WorkShortcut) -> Void
    @AppStorage("pinnedActions") private var saved = ""
    @AppStorage("showPinnedActions") private var visible = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var group: ShortcutGroup = .keys
    private var pinned: [WorkShortcut] { WorkShortcut.pinned(saved) }

    private var columns: [GridItem] {
        if typeSize.isAccessibilitySize { return [GridItem(.adaptive(minimum: 240), spacing: 8)] }
        if group == .browser { return [GridItem(.adaptive(minimum: 108), spacing: 8)] }
        // iPad のシートでも 6 キーを 3 個ずつ並べ、方向キーは「上へ」の真下に「下へ」を置く。
        return Array(repeating: GridItem(.flexible(), spacing: 8), count: 3)
    }

    var body: some View {
        if customizing {
            pinEditor
        }
        Section {
            VStack(spacing: 12) {
                categories
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(group.actions, id: \.self) { key in
                        tile(key)
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }

    @ViewBuilder private var categories: some View {
        if typeSize >= .xxLarge {
            Picker("ショートカット", selection: $group) {
                ForEach(ShortcutGroup.allCases, id: \.self) { item in
                    Label(item.label.title, systemImage: item.label.symbol).tag(item)
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, minHeight: 44)
        } else {
            HStack(spacing: 2) {
                ForEach(ShortcutGroup.allCases, id: \.self) { item in
                    let selected = item == group
                    Button {
                        group = item
                    } label: {
                        VStack(spacing: 5) {
                            Image(systemName: item.label.symbol)
                                .font(.body.weight(.medium))
                                .frame(height: 20)
                            Text(item.label.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .foregroundStyle(selected ? BridgeStyle.tint : .secondary)
                        .background(selected ? Color.indigo.opacity(0.12) : .clear, in: .rect(cornerRadius: 14))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.label.title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("shortcut-group-\(item.rawValue)")
                }
            }
        }
    }

    private var pinEditor: some View {
        Section {
            Toggle("固定バーを表示", isOn: $visible)
                .accessibilityIdentifier("show-pinned")
            ShortcutStrip(session: session, keys: pinned, editing: true, action: toggle)
            NavigationLink {
                List {
                    ForEach(pinned, id: \.self) { key in
                        Label(key.title(for: session), systemImage: key.label.image)
                    }
                    .onMove { indices, index in
                        var updated = pinned
                        updated.move(fromOffsets: indices, toOffset: index)
                        saved = WorkShortcut.stored(updated)
                    }
                }
                .environment(\.editMode, .constant(.active))
                .navigationTitle("並べ替え")
            } label: {
                SettingsLabel(title: "並べ替え", symbol: "arrow.up.arrow.down")
            }
            .accessibilityIdentifier("reorder-pinned")
            Button("初期の並びに戻す") { saved = "" }
                .accessibilityIdentifier("reset-pinned")
        } header: {
            Text("固定する操作  \(pinned.count) / \(WorkShortcut.maxPinned)")
        } footer: {
            Text("下のボタンで追加・解除できます。追加すると固定バーが表示されます。")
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
                    .foregroundStyle(selected ? .white : BridgeStyle.tint)
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .frame(minHeight: 24)
                Text(key.title(for: session)).font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .minimumScaleFactor(0.82)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 76)
            .foregroundStyle(selected ? .white : Color.primary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 17).fill(BridgeStyle.accent)
                } else {
                    RoundedRectangle(cornerRadius: 17).fill(BridgeStyle.surface)
                }
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark").font(.caption2.bold())
                        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                        .foregroundStyle(.white).padding(7)
                }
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
