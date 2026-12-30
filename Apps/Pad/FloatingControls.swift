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
    let openPanel: () -> Void
    var docked = false
    var controlsAbove = false
    @AppStorage("floatingControlsCorner") private var cornerName = Corner.bottomTrailing.rawValue
    @State private var dragOffset = CGSize.zero
    @GestureState private var isDragging = false
    @State private var isShowingGuide = false
    @State private var isShowingStats = false
    @State private var isShowingTransfer = false

    var body: some View {
        GeometryReader { proxy in
            if docked {
                HStack(spacing: 4) {
                    PhoneDockView(dock: session.dock)
                    Divider().frame(height: 30)
                    controls(compact: proxy.size.width < 620, width: proxy.size.width)
                        .fixedSize()
                }
                .padding(.trailing, 6)
                .frame(height: 62)
                .background(.regularMaterial)
            } else {
                floatingPanel(in: proxy)
            }
        }
    }

    private func floatingPanel(in proxy: GeometryProxy) -> some View {
        controls(compact: proxy.size.width < 360 || proxy.size.height < 180, width: proxy.size.width)
            .padding(4)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            .padding(.horizontal, min(Self.margin, max(0, (proxy.size.width - 292) / 2)))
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
                        withAnimation(.spring(duration: 0.3)) {
                            cornerName = (isTop ? (isLeading ? Corner.topLeading : .topTrailing) : (isLeading ? .bottomLeading : .bottomTrailing)).rawValue
                            dragOffset = .zero
                        }
                    }
            )
            // コントロールセンターを引き出すなどでシステムにドラッグを奪われると onEnded が呼ばれず、ずらしたまま残るので元の隅へ戻す
            .onChange(of: isDragging) { _, isDragging in
                guard !isDragging, dragOffset != .zero else { return }
                withAnimation(.spring(duration: 0.3)) { dragOffset = .zero }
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
    // ボタン 44pt と上下の余白 4pt ずつ
    private static let panelHeight: CGFloat = 52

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

    private func controls(compact: Bool, width: CGFloat) -> some View {
        // 検索ボタンの左に少なくとも 2 個のアプリアイコンを残す。
        let showPanel = docked ? (controlsAbove || width >= 420) : width >= 280
        // 7 個のボタンとモード名、ボタン間の余白、カプセル両端の余白まで確保する。
        let showSwitcher = !compact && (docked || width >= 410)
        return HStack(spacing: 4) {
            // Typeless で話したあとにそのまま送れるよう、キーボードを出さなくても押せる場所に置く
            if !compact {
                PanelButton(title: "Enter", systemImage: "return", isActive: false) {
                    session.tapKey(usage: HIDUsage.returnKey)
                }
            }
            // マイクと Typeless は Windows の Host が対応していないので出さない
            if !session.isWindows {
                TypelessButton(session: session)
                    .frame(width: 44, height: 44)
            }
            if !controlsAbove {
                RemoteKeyboardButton(isTyping: $isTyping)
                TouchModeButton(session: session, showTitle: docked ? width >= 680 : width >= 360)
            }
            if showSwitcher {
                PanelButton(title: "アプリ切替", systemImage: "rectangle.2.swap", isActive: false, action: session.switchApp)
            }
            if showPanel {
                PanelButton(title: "操作パネル", systemImage: "slider.horizontal.3", isActive: false, action: openPanel)
                    .accessibilityIdentifier("control-panel")
            }
            Menu {
                if !showPanel {
                    Button("操作パネル", systemImage: "slider.horizontal.3", action: openPanel)
                }
                if compact {
                    Button("Enter", systemImage: "return") { session.tapKey(usage: HIDUsage.returnKey) }
                }
                if !showSwitcher {
                    Button("アプリ切替", systemImage: "rectangle.2.swap", action: session.switchApp)
                }
                Menu("指の操作", systemImage: session.touchMode.symbol) { TouchModePicker(session: session) }
                if session.supportsWorkspace {
                    Section {
                        Toggle("スマホモード", systemImage: "iphone", isOn: Binding(get: { session.phoneMode }, set: { session.setPhoneMode($0) }))
                        if session.phoneMode {
                            Toggle("作業領域を広げる", systemImage: "arrow.up.left.and.arrow.down.right", isOn: Binding(get: { session.moreSpace }, set: { session.setMoreSpace($0) }))
                        }
                        Toggle("入力欄でキーボードを開く", systemImage: "keyboard", isOn: Binding(get: { session.automaticKeyboard }, set: { session.setAutomaticKeyboard($0) }))
                        Toggle("入力中も文字の大きさを保つ", systemImage: "text.magnifyingglass", isOn: Binding(get: { session.keepsInputVisible }, set: { session.setKeepsInputVisible($0) }))
                        Button("クリップボードとファイル", systemImage: "arrow.left.arrow.right") {
                            isTyping = false
                            isShowingTransfer = true
                        }
                    }
                }
                if session.displays.count > 1 && !(session.supportsWorkspace && session.phoneMode) {
                    Section("表示するディスプレイ") {
                        Picker("表示するディスプレイ", selection: Binding(get: { session.shownDisplayID ?? 0 }, set: { session.selectDisplay($0) })) {
                            ForEach(session.displays) { display in
                                Text(display.label).tag(display.id)
                            }
                        }
                        .pickerStyle(.inline)
                        // ディスプレイをまたいでドラッグできない代わりに、最前面のウィンドウを選んだディスプレイへ移す
                        Menu("最前面のウィンドウを移動", systemImage: "macwindow") {
                            ForEach(session.displays) { display in
                                Button(display.label) { session.moveFrontWindow(to: display.id) }
                            }
                        }
                    }
                }
                if session.isWindows {
                    Menu("Windows のショートカット", systemImage: "command") {
                        Button("スタート") { session.showDock() }
                        ForEach(Self.windowsShortcuts, id: \.title) { shortcut in
                            Button(shortcut.title) { session.sendShortcut(usage: shortcut.usage, modifiers: shortcut.modifiers) }
                        }
                    }
                } else {
                    Toggle("Mac の音をこの端末で再生", systemImage: "speaker.wave.2", isOn: Binding(get: { session.playsMacAudio }, set: { session.setPlaysMacAudio($0) }))
                    // ハードウェアキーボードで押しても iPadOS が受け取ってしまい、Mac に届かないもの
                    Menu("Mac のショートカット", systemImage: "command") {
                        ForEach(Self.reservedShortcuts, id: \.title) { shortcut in
                            Button(shortcut.title) { session.sendShortcut(usage: shortcut.usage, modifiers: .command) }
                        }
                    }
                }
                Button("操作一覧", systemImage: "hand.tap") { isShowingGuide = true }
                Button("接続状況", systemImage: "gauge.with.dots.needle.33percent") { isShowingStats = true }
                Button("切断", systemImage: "xmark.circle", role: .destructive, action: model.disconnect)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            // Dock から開くとき、メニューのアニメーションを背後のマテリアルと分ける。
            .compositingGroup()
            .accessibilityLabel("その他")
            .accessibilityIdentifier("session-menu")
            .sheet(isPresented: $isShowingTransfer) {
                TransferView(transfer: session.transfer)
            }
            .onChange(of: session.supportsWorkspace) { _, available in
                if !available { isShowingTransfer = false }
            }
            .sheet(isPresented: $isShowingGuide) {
                GestureGuideView(isWindows: session.isWindows)
            }
            .sheet(isPresented: $isShowingStats) {
                ConnectionStatsView(session: session)
            }
        }
        .foregroundStyle(.primary)
    }
}

private struct PanelButton: View {
    let title: String
    let systemImage: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(isActive ? Color.accentColor.opacity(0.3) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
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
    var showTitle = false

    var body: some View {
        Menu {
            TouchModePicker(session: session)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: session.touchMode.symbol).font(.body.weight(.semibold))
                if showTitle {
                    Text(session.touchMode == .trackpad ? "パッド" : "直接")
                        .font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            .frame(width: showTitle ? 78 : 44, height: 44)
            .background(session.touchMode == .trackpad ? Color.accentColor.opacity(0.28) : .clear, in: Capsule())
            .contentShape(Capsule())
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

struct RemoteKeyboardButton: View {
    @Binding var isTyping: Bool

    var body: some View {
        PanelButton(title: isTyping ? "キーボードを閉じる" : "キーボード",
                    systemImage: isTyping ? "keyboard.chevron.compact.down" : "keyboard", isActive: isTyping) {
            isTyping.toggle()
        }
        .accessibilityIdentifier("remote-keyboard")
    }
}
