import PadBridgeKit
import SwiftUI

/// 接続前は設定を保存し、接続中は同じ画面からすぐに反映する。
struct ControlPanel: View {
    let session: HostSession?
    @Environment(\.dismiss) private var dismiss
    @State private var section: SectionID = .actions
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage("showPinnedActions") private var pinned = false
    @AppStorage("touchMode") private var savedMode = TouchInterpreter.Mode.scroll.rawValue
    @AppStorage("directTouchMode") private var directMode = TouchInterpreter.Mode.scroll.rawValue
    @AppStorage("trackpadSpeed") private var pointerSpeed = 1.0
    @AppStorage("scrollSpeed") private var scrollSpeed = 1.0
    @AppStorage("reverseScroll") private var reverseScroll = false
    @AppStorage("tapFeedback") private var tapFeedback = false
    @AppStorage("cursorRing") private var cursorRing = true
    @AppStorage("automaticKeyboard") private var automaticKeyboard = true
    @AppStorage("keepsInputVisible") private var keepsInputVisible = true
    @AppStorage("savesBandwidth") private var savesBandwidth = false
    @AppStorage("playsMacAudio") private var playsAudio = false
    @AppStorage("autoConnect") private var autoConnect = true
    @AppStorage("startInPhoneMode") private var startInPhoneMode = false
    @AppStorage("showModeHint") private var showHint = true
    @AppStorage("showMicrophoneControl") private var showMicrophone = true

    private enum SectionID: String, CaseIterable {
        case actions = "操作"
        case settings = "設定"
        case bar = "固定バー"
    }

    init(session: HostSession? = nil) {
        self.session = session
        _section = State(initialValue: session == nil ? .settings : .actions)
    }

    private var mode: TouchInterpreter.Mode {
        session?.touchMode ?? TouchInterpreter.Mode(rawValue: savedMode) ?? .scroll
    }

    private var direct: TouchInterpreter.Mode {
        mode == .trackpad ? (directMode == "drag" ? .drag : .scroll) : mode
    }

    private func select(_ next: TouchInterpreter.Mode) {
        if next != .trackpad { directMode = next.rawValue }
        if let session {
            session.setTouchMode(next, showHint: false)
        } else {
            if next == .trackpad, mode != .trackpad { directMode = mode.rawValue }
            savedMode = next.rawValue
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("操作パネル", selection: $section) {
                    ForEach(SectionID.allCases, id: \.self) { item in
                        if item != .actions || session != nil { Text(item.rawValue).tag(item) }
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                Form {
                    if section == .actions || (section == .settings && session == nil) { touchSelector }
                    switch section {
                    case .actions:
                        if let session {
                            Section {
                                Toggle(isOn: $pinned) { SettingsLabel(title: "固定バーを表示", symbol: "pin") }
                                    .accessibilityIdentifier("toggle-pinned")
                                if session.supportsWorkspace {
                                    Toggle(isOn: Binding(get: { session.phoneMode }, set: { session.setPhoneMode($0) })) {
                                        SettingsLabel(title: "スマホモード", symbol: "iphone")
                                    }
                                    .accessibilityIdentifier("panel-phone")
                                }
                            }
                            WorkShortcutGrid(session: session, customizing: false) { action in
                                session.performShortcut(action)
                                dismiss()
                            }
                        }
                    case .settings:
                        inputSettings
                        displaySettings
                    case .bar:
                        WorkShortcutGrid(session: session, customizing: true) { _ in }
                    }
                }
                .id(section)
                .listSectionSpacing(18)
                .contentMargins(.top, 12, for: .scrollContent)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(session == nil ? "操作設定" : "操作パネル")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { dismiss() }.accessibilityIdentifier("panel-done")
                }
            }
        }
        .presentationDragIndicator(.visible)
    }

    private var touchSelector: some View {
        Section {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                modeButton(trackpad: false)
                modeButton(trackpad: true)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } footer: {
            Text(mode == .trackpad
                 ? "指でポインタを動かし、どこをタップしてもその位置でクリック。2 本指でスクロール。"
                 : (direct == .drag ? "タップした位置でクリック。1 本指でドラッグ、2 本指でスクロール。" : "タップした位置でクリック。1 本指でスクロール、長押しでドラッグ。"))
        }
    }

    private func modeButton(trackpad: Bool) -> some View {
        let selected = (mode == .trackpad) == trackpad
        let name = trackpad ? "トラックパッド" : "直接タップ"
        return Button {
            select(trackpad ? .trackpad : direct)
        } label: {
            VStack(spacing: 7) {
                Image(systemName: trackpad ? "cursorarrow" : direct.symbol)
                    .font(.title2.weight(.medium))
                Text(name)
                    .font(.subheadline.bold())
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 80)
            .foregroundStyle(selected ? Color.white : .primary)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 20).fill(BridgeStyle.accent)
                } else {
                    RoundedRectangle(cornerRadius: 20).fill(BridgeStyle.surface)
                }
            }
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.subheadline).dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .foregroundStyle(.white).padding(10)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(trackpad ? "choose-trackpad" : "choose-direct")
    }

    @ViewBuilder private var inputSettings: some View {
        Section("指の操作") {
            Picker("直接タップ時のスライド", selection: Binding(
                get: { direct },
                set: { next in
                    directMode = next.rawValue
                    if mode != .trackpad { select(next) }
                }
            )) {
                Text("スクロール").tag(TouchInterpreter.Mode.scroll)
                Text("ドラッグ").tag(TouchInterpreter.Mode.drag)
            }
            .accessibilityIdentifier("direct-slide")
            speed("ポインタの速さ", symbol: "cursorarrow", value: $pointerSpeed, id: "trackpad-speed")
            speed("スクロールの速さ", symbol: "arrow.up.and.down", value: $scrollSpeed, id: "scroll-speed")
            Toggle("スクロール方向を反転", isOn: $reverseScroll).accessibilityIdentifier("flip-scroll")
            Button("速さと方向を標準に戻す") {
                pointerSpeed = 1
                scrollSpeed = 1
                reverseScroll = false
            }
            .accessibilityIdentifier("reset-speeds")
        }
        Section("操作のフィードバック") {
            Toggle("カーソルにリングを表示", isOn: $cursorRing)
            if UIDevice.current.userInterfaceIdiom == .phone { Toggle("クリック時に振動", isOn: $tapFeedback) }
            Toggle("切り替え時に操作方法を表示", isOn: $showHint)
        }
        if session == nil || session?.supportsWorkspace == true {
            Section("キーボード") {
                Toggle("入力欄で自動的に開く", isOn: session.map { target in
                    Binding(get: { target.automaticKeyboard }, set: { target.setAutomaticKeyboard($0) })
                } ?? $automaticKeyboard)
                Toggle("入力中も文字の大きさを保つ", isOn: session.map { target in
                    Binding(get: { target.keepsInputVisible }, set: { target.setKeepsInputVisible($0) })
                } ?? $keepsInputVisible)
            }
        }
    }

    @ViewBuilder private var displaySettings: some View {
        if session?.isWindows != true {
            Section {
                Toggle("マイクを表示", isOn: $showMicrophone)
                    .accessibilityIdentifier("show-microphone")
            } header: {
                Text("操作バー")
            } footer: {
                Text("Typeless を使わないときは、マイクを隠すと Dock にアプリを多く表示できます。音声入力中は停止ボタンが表示されます。")
            }
        }
        Section {
            if let session, session.supportsWorkspace && session.phoneMode {
                Toggle("作業領域を広げる", isOn: Binding(get: { session.moreSpace }, set: { session.setMoreSpace($0) }))
            }
            Toggle("フレームレートを 30 fps に制限", isOn: session.map { target in
                Binding(get: { target.savesBandwidth }, set: { target.setSavesBandwidth($0) })
            } ?? $savesBandwidth)
            .accessibilityIdentifier("limit-fps")
            if session?.isWindows != true {
                Toggle("Mac の音をこの端末で再生", isOn: session.map { target in
                    Binding(get: { target.playsMacAudio }, set: { target.setPlaysMacAudio($0) })
                } ?? $playsAudio)
            }
        } header: {
            Text("画面とサウンド")
        } footer: {
            Text("通常は最大 60 fps です。省電力モードや発熱時は自動で下げます。")
        }
        Section {
            Toggle("接続先が 1 台なら自動接続", isOn: $autoConnect)
                .accessibilityIdentifier("auto-connect")
            if session == nil || session?.supportsWorkspace == true {
                Toggle("スマホモードで接続", isOn: $startInPhoneMode)
                    .accessibilityIdentifier("start-in-phone-mode")
            }
        } header: {
            Text("接続時の動作")
        }
    }

    private func speed(_ name: String, symbol: String, value: Binding<Double>, id: String) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 6) {
            layout {
                SettingsLabel(title: name, symbol: symbol)
                if !typeSize.isAccessibilitySize { Spacer() }
                Text(value.wrappedValue, format: .percent.precision(.fractionLength(0)))
                    .font(.callout.bold())
                    .foregroundStyle(BridgeStyle.tint).monospacedDigit()
            }
            Slider(value: value, in: 0.25 ... 2.5, step: 0.05)
                .accessibilityLabel(name)
                .accessibilityIdentifier(id)
        }
        .padding(.vertical, 5)
    }
}
