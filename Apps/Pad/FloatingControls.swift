import PadBridgeKit
import SwiftUI

/// ミラーリング中は隅へ移動できるパネル。スマホモードでは映像を覆わないよう Dock にまとめる。
struct FloatingControls: View {
    private enum Corner: String {
        case topLeading
        case topTrailing
        case bottomLeading
        case bottomTrailing

        var alignment: Alignment {
            switch self {
            case .topLeading: .topLeading
            case .topTrailing: .topTrailing
            case .bottomLeading: .bottomLeading
            case .bottomTrailing: .bottomTrailing
            }
        }
    }

    let model: AppModel
    let session: HostSession
    @Binding var isTyping: Bool
    @Binding var collapsed: Bool
    let present: (SessionSheet) -> Void
    let showsVoiceControl: Bool
    var docked = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("floatingControlsCorner") private var cornerName = Corner.bottomTrailing.rawValue
    @State private var dragOffset = CGSize.zero
    @GestureState private var isDragging = false

    var body: some View {
        GeometryReader { proxy in
            if docked {
                HStack(spacing: 0) {
                    PhoneDockView(dock: session.dock) { present(.apps) }
                    Rectangle().fill(.white.opacity(0.18))
                        .frame(width: 1, height: 30)
                        .padding(.horizontal, 4)
                    controls(width: proxy.size.width)
                        .fixedSize()
                }
                .padding(.horizontal, 5)
                .frame(height: BridgeStyle.dockHeight)
                .background(BridgeStyle.chrome.ignoresSafeArea(.container, edges: [.horizontal, .bottom]))
                .overlay(alignment: .top) { Divider().overlay(.white.opacity(0.12)) }
            } else {
                floatingPanel(in: proxy)
            }
        }
    }

    private func floatingPanel(in proxy: GeometryProxy) -> some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { collapsed.toggle() }
            } label: {
                Image(systemName: collapsed ? "slider.horizontal.3" : "chevron.compact.backward")
                    .font(.title3.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxLarge)
                    .foregroundStyle(.white.opacity(collapsed ? 1 : 0.7))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(collapsed ? "操作バーを表示" : "操作バーを畳む")
            .accessibilityIdentifier(collapsed ? "expand-controls" : "collapse-controls")
            if !collapsed {
                controls(width: proxy.size.width)
            } else if showsVoiceControl, session.isVoiceInputActive {
                // 操作バーを畳んでも、音声入力だけはその場で停止できる。
                TypelessButton(session: session)
                    .frame(width: 44, height: 44)
            }
        }
        .fixedSize()
        .padding(6)
        .background(BridgeStyle.chrome.opacity(0.96), in: .rect(cornerRadius: 23))
        .overlay { RoundedRectangle(cornerRadius: 23).strokeBorder(.white.opacity(0.18)) }
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .padding(.horizontal, min(Self.margin, max(0, (proxy.size.width - 276) / 2)))
        .padding(.vertical, verticalMargin(in: proxy))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: corner.alignment)
        .offset(dragOffset)
        .gesture(
            DragGesture(minimumDistance: 12, coordinateSpace: .local)
                .updating($isDragging) { _, state, _ in state = true }
                .onChanged { dragOffset = $0.translation }
                .onEnded { value in
                    // 指を離した位置に近い隅へ吸い付かせる
                    let isLeading = value.location.x < proxy.size.width / 2
                    let isTop = value.location.y < proxy.size.height / 2
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) {
                        cornerName = (isTop ? (isLeading ? Corner.topLeading : .topTrailing) : (isLeading ? .bottomLeading : .bottomTrailing)).rawValue
                        dragOffset = .zero
                    }
                }
        )
        // コントロールセンターを引き出すなどでシステムにドラッグを奪われると onEnded が呼ばれず、ずらしたまま残るので元の隅へ戻す
        .onChange(of: isDragging) { _, isDragging in
            guard !isDragging, dragOffset != .zero else { return }
            withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) { dragOffset = .zero }
        }
    }

    private static let reservedShortcuts: [(title: String, usage: Int)] = [
        ("⌘Space (Spotlight)", 0x2C),
        ("⌘N (新規)", 0x11),
        ("⌘O (開く)", 0x12),
        ("⌘R (再読み込み)", 0x15),
        ("⌘M (しまう)", 0x10),
        ("⌘H (隠す)", 0x0B),
        ("⌘Q (終了)", 0x14),
    ]

    // Windows 用の最小限のショートカット。Win+L のように iPad から戻せなくなるものは入れない。
    // modifiers の .command は Windows の Host で Win キーになる
    private static let windowsShortcuts: [(title: String, usage: Int, modifiers: KeyModifiers)] = [
        ("Win+E (エクスプローラー)", 0x08, .command),
        ("Win+D (デスクトップの表示)", 0x07, .command),
        ("Win+Tab (タスクビュー)", 0x2B, .command),
        ("Win+Shift+S (スクリーンショット)", 0x16, [.command, .shift]),
    ]

    private var corner: Corner {
        Corner(rawValue: cornerName) ?? .bottomTrailing
    }

    private static let margin: CGFloat = 16
    // ボタン 44pt と上下の余白 6pt ずつ
    private static let panelHeight: CGFloat = 56

    /// Mac の画面が iPad より横長だと、上下に黒い帯ができる (16:9 の外部ディスプレイなら横向きで 78pt)。
    /// パネルが帯に収まるなら、Mac の画面の端に重ならないよう帯の中に置く。
    private func verticalMargin(in proxy: GeometryProxy) -> CGFloat {
        let video = session.videoSize
        let insets = proxy.safeAreaInsets
        let edgeInset = corner.alignment.vertical == .top ? insets.top : insets.bottom
        guard !isTyping, video.width > 0, video.height > 0 else { return Self.margin }
        let screen = CGSize(width: proxy.size.width + insets.leading + insets.trailing, height: proxy.size.height + insets.top + insets.bottom)
        let band = (screen.height - min(screen.height, screen.width * video.height / video.width)) / 2
        guard band >= Self.panelHeight + 8 else { return Self.margin }
        // 画面の端からの距離で決め、Mac のディスプレイを表示する範囲と同じく安全領域を無視する
        return min(Self.margin + edgeInset, (band - Self.panelHeight) / 2) - edgeInset
    }

    // 「指の操作」と同じくタップで実行、長押しでメニューを開く。
    // 映像に重ねたボタンをプレビューのために別のビュー階層へ移さない。
    private var keyboardButton: some View {
        Menu {
            Button("端末で入力", systemImage: "square.and.pencil") { present(.composer) }
            if session.supportsWorkspace { keyboardSettings }
        } label: {
            RemoteControlLabel(title: isTyping ? "閉じる" : "入力",
                               symbol: isTyping ? "keyboard.chevron.compact.down" : "keyboard",
                               highlighted: isTyping)
        } primaryAction: {
            isTyping.toggle()
        }
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .compositingGroup()
        .accessibilityLabel(isTyping ? "キーボードを閉じる" : "キーボード")
        .accessibilityHint("長押しでこの端末の日本語入力や絵文字が使えます。")
        .accessibilityIdentifier("remote-keyboard")
    }

    @ViewBuilder private var keyboardSettings: some View {
        Toggle("入力欄でキーボードを開く", systemImage: "keyboard", isOn: Binding(
            get: { session.automaticKeyboard }, set: { session.setAutomaticKeyboard($0) }
        ))
        Toggle("入力中も文字の大きさを保つ", systemImage: "text.magnifyingglass", isOn: Binding(
            get: { session.keepsInputVisible }, set: { session.setKeepsInputVisible($0) }
        ))
    }

    @ViewBuilder private var displayMenu: some View {
        let multiple = session.displays.count > 1 && !(session.supportsWorkspace && session.phoneMode)
        if !session.isWindows || multiple {
            Menu(session.isWindows ? "画面" : "画面と音声", systemImage: "display") {
                if session.supportsWorkspace && session.phoneMode {
                    Toggle("作業領域を広げる", systemImage: "arrow.up.left.and.arrow.down.right", isOn: Binding(
                        get: { session.moreSpace }, set: { session.setMoreSpace($0) }
                    ))
                }
                if !session.isWindows {
                    Toggle("Mac の音をこの端末で再生", systemImage: "speaker.wave.2", isOn: Binding(
                        get: { session.playsMacAudio }, set: { session.setPlaysMacAudio($0) }
                    ))
                }
                if multiple {
                    Section("表示するディスプレイ") {
                        Picker("表示するディスプレイ", selection: Binding(
                            get: { session.shownDisplayID ?? 0 }, set: { session.selectDisplay($0) }
                        )) {
                            ForEach(session.displays) { display in
                                Text(display.label).tag(display.id)
                            }
                        }
                        .pickerStyle(.inline)
                        Menu("最前面のウィンドウを移動", systemImage: "macwindow") {
                            ForEach(session.displays) { display in
                                Button(display.label) { session.moveFrontWindow(to: display.id) }
                            }
                        }
                    }
                }
            }
        }
    }

    private var keyMenu: some View {
        Menu("ショートカット", systemImage: "keyboard") {
            Menu("指の操作", systemImage: session.touchMode.symbol) { TouchModePicker(session: session) }
            if session.isWindows {
                Section("Windows のショートカット") {
                    Button("スタート") { session.showDock() }
                    ForEach(Self.windowsShortcuts, id: \.title) { shortcut in
                        Button(shortcut.title) { session.sendShortcut(usage: shortcut.usage, modifiers: shortcut.modifiers) }
                    }
                }
            } else {
                // ハードウェアキーボードでは iPadOS が受け取ってしまうキーを送る。
                Section("Mac のショートカット") {
                    ForEach(Self.reservedShortcuts, id: \.title) { shortcut in
                        Button(shortcut.title) { session.sendShortcut(usage: shortcut.usage, modifiers: .command) }
                    }
                }
            }
        }
    }

    private func controls(width: CGFloat) -> some View {
        // Dock ではアプリ二つと検索の 132pt、区切りと外側の 19pt を先に確保する。
        let space = width - (docked ? 151 : 88) // 浮動時は開閉ボタンと内外の余白
        let slots = Int(space / 44) + (showsVoiceControl ? 0 : 1)
        let showPanel = slots >= 5
        let showEnter = slots >= (docked ? 10 : 6)
        let showSwitcher = slots >= (docked ? 11 : 7)
        return HStack(spacing: 0) {
            if showEnter {
                PanelButton(title: "Enter", caption: "Enter", systemImage: "return") {
                    session.tapKey(usage: HIDUsage.returnKey)
                }
            }
            if showsVoiceControl {
                TypelessButton(session: session)
                    .frame(width: 44, height: 44)
            }
            keyboardButton
            TouchModeButton(session: session)
            if showSwitcher {
                PanelButton(title: "アプリ切替", caption: "切替", systemImage: "rectangle.2.swap", action: session.switchApp)
            }
            if showPanel {
                PanelButton(title: "操作パネル", caption: "操作", systemImage: "slider.horizontal.3") { present(.controls) }
                    .accessibilityIdentifier("control-panel")
            }
            Menu {
                if !showPanel {
                    Button("操作パネル", systemImage: "slider.horizontal.3") { present(.controls) }
                }
                if !showSwitcher {
                    ControlGroup {
                        Button("Enter", systemImage: "return") { session.tapKey(usage: HIDUsage.returnKey) }
                        Button("アプリ切替", systemImage: "rectangle.2.swap", action: session.switchApp)
                        Button("全体を表示", systemImage: WorkShortcut.fit.label.image) { session.performShortcut(.fit) }
                    }
                    .controlGroupStyle(.compactMenu)
                }
                if session.supportsWorkspace {
                    Toggle("スマホモード", systemImage: "iphone", isOn: Binding(
                        get: { session.phoneMode }, set: { session.setPhoneMode($0) }
                    ))
                    Button("クリップボードとファイル", systemImage: "arrow.left.arrow.right") {
                        present(.transfer)
                    }
                }
                displayMenu
                keyMenu
                Divider()
                Button("操作一覧", systemImage: "hand.tap") { present(.guide) }
                Button("接続状況", systemImage: "gauge.with.dots.needle.33percent") { present(.stats) }
                Button("切断", systemImage: "xmark.circle", role: .destructive, action: model.disconnect)
            } label: {
                RemoteControlLabel(title: "その他", symbol: "ellipsis")
            }
            .menuOrder(.fixed)
            // Dock から開くとき、メニューのアニメーションを背後のマテリアルと分ける。
            .compositingGroup()
            .accessibilityLabel("その他")
            .accessibilityIdentifier("session-menu")
        }
    }
}

/// 同じ並びとキャプションをミラーリングとスマホモードの両方で使う。
struct RemoteControlLabel: View {
    let title: String
    let symbol: String
    var highlighted = false

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(height: 20)
            Text(title)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .frame(width: 44, height: 44)
        .foregroundStyle(highlighted ? BridgeStyle.highlight : .white)
        .background(highlighted ? BridgeStyle.highlight.opacity(0.16) : .clear, in: .rect(cornerRadius: 12))
        .contentShape(Rectangle())
    }
}

private struct PanelButton: View {
    let title: String
    let caption: String
    let systemImage: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            RemoteControlLabel(title: caption, symbol: systemImage)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityShowsLargeContentViewer { Label(title, systemImage: systemImage) }
    }
}

private struct TouchModePicker: View {
    let session: HostSession

    var body: some View {
        Picker("指の操作", selection: Binding(get: { session.touchMode }, set: { session.setTouchMode($0) })) {
            ForEach(TouchInterpreter.Mode.allCases, id: \.self) { mode in
                Label(mode.title, systemImage: mode.symbol).tag(mode)
            }
        }
        .pickerStyle(.inline)
    }
}

struct TouchModeButton: View {
    let session: HostSession
    private var title: String {
        switch session.touchMode {
        case .scroll: "直接"
        case .drag: "ドラッグ"
        case .trackpad: "パッド"
        }
    }

    var body: some View {
        Menu {
            TouchModePicker(session: session)
        } label: {
            RemoteControlLabel(title: title, symbol: session.touchMode.symbol, highlighted: true)
        } primaryAction: {
            session.toggleTrackpad()
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("指の操作")
        .accessibilityValue(session.touchMode.title)
        .accessibilityHint("直接タップとトラックパッドを切り替えます。長押しで操作方法を選べます。")
        .accessibilityIdentifier("touch-mode")
        .sensoryFeedback(.selection, trigger: session.touchMode)
    }
}
