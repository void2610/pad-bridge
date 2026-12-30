import PadBridgeKit
import SwiftUI

enum SessionSheet: Identifiable {
    case controls, composer, apps, guide, stats, transfer
    var id: Self { self }
}

/// Mac の映像と操作バーを表示し、端末のシートとリモート入力のフォーカスを切り替える。
struct SessionView: View {
    let model: AppModel
    let session: HostSession
    @State private var isTyping = false
    @State private var sheet: SessionSheet?
    @State private var switchingFrom: String?
    // ロックや専用画面への切り替えでバー自体が一旦消えても、同じ接続では折り畳みを維持する。
    @State private var collapsed = false
    @AppStorage("showPinnedActions") private var showsPinned = false
    @AppStorage("showMicrophoneControl") private var showMicrophone = true
    @Environment(\.scenePhase) private var scenePhase

    private var showsVoiceControl: Bool {
        !session.isWindows && (showMicrophone || session.isVoiceInputActive)
    }

    // SE と iPad では、ステータスバーを隠した後も最初の回転まで上の余白だけが残る。
    // 切り欠きのある iPhone とウィンドウ表示の iPad では安全領域をそのまま使う。
    private var canIgnoreStatusBarInset: Bool {
        let scenes = UIApplication.shared.connectedScenes
        guard let scene = scenes.first(where: { $0.session.role == .windowApplication }) as? UIWindowScene,
              let window = scene.keyWindow, window.bounds.size == scene.screen.bounds.size,
              scene.statusBarManager?.isStatusBarHidden == true else { return false }
        return UIDevice.current.userInterfaceIdiom == .pad || window.safeAreaInsets.bottom == 0
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()
            // キーボード分は RemoteScreenView が UIKit のキーボードの位置から自分で縮める
            GeometryReader { proxy in
                let top = proxy.safeAreaInsets.top
                let hasSpace = UIDevice.current.userInterfaceIdiom == .phone && top >= 48 &&
                    proxy.size.width >= 360 && proxy.size.height > proxy.size.width
                VStack(spacing: 0) {
                    RemoteScreenView(session: session)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onGeometryChange(for: CGSize.self) { $0.size } action: { session.setViewport($0) }
                    if showsPinned, session.phase == .connected, !session.isMacScreenLocked {
                        PinnedShortcuts(session: session)
                    }
                    if session.showsDock {
                        if session.phoneReady {
                            FloatingControls(model: model, session: session, isTyping: $isTyping, collapsed: $collapsed,
                                             present: present, showsVoiceControl: showsVoiceControl, docked: true)
                                .frame(height: BridgeStyle.dockHeight)
                        } else {
                            // 画面生成中にはアプリ一覧を要求しない。高さは Dock と同じに保つ。
                            HStack {
                                ProgressView()
                                Text("Mac に専用画面を準備中…").font(.callout)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: BridgeStyle.dockHeight)
                            .foregroundStyle(.white)
                            .tint(.white)
                            .background(BridgeStyle.chrome)
                        }
                    }
                }
                .ignoresSafeArea(.container, edges: top > 0 && canIgnoreStatusBarInset ? .top : [])
                // 切り欠きの左右は状態表示のみ。端末を持ち替えずに操作できるようにボタンは Dock に置く。
                if hasSpace, session.showsDock, session.phoneReady {
                    PhoneStatus(session: session)
                        .frame(height: top)
                        .offset(y: -top)
                }
            }
            // キーボードが出入りするたびに Mac のディスプレイを作り直さない。
            .ignoresSafeArea((session.phoneMode && session.supportsWorkspace) || showsPinned ? .keyboard : .all)
            statusOverlay
            if session.phase == .connected, !session.isMacScreenLocked, !session.showsDock || !session.phoneReady {
                FloatingControls(model: model, session: session, isTyping: $isTyping, collapsed: $collapsed,
                                 present: present, showsVoiceControl: showsVoiceControl)
                    .padding(.bottom, isTyping ? 0 : (session.showsDock ? BridgeStyle.dockHeight : 0) + (showsPinned ? 48 : 0))
            }
            DirectTypingField(session: session, isActive: $isTyping, present: present)
                .frame(width: 1, height: 1)
                .opacity(0)
                .allowsHitTesting(false)
        }
        .sheet(item: $sheet, onDismiss: {
            // シートの検索欄などで外れたハードウェアキーの受け取り先を戻す。
            NotificationCenter.default.post(name: DirectTypingUIView.didEndTyping, object: nil)
        }) { sheet in
            switch sheet {
            case .controls: ControlPanel(session: session)
            case .composer: LocalTextComposer(session: session)
            case .apps: PhoneAppSearch(dock: session.dock)
            case .guide: GestureGuideView(isWindows: session.isWindows)
            case .stats: ConnectionStatsView(session: session)
            case .transfer: TransferView(transfer: session.transfer)
            }
        }
        .onChange(of: isTyping) { _, active in
            // すでに手で閉じていたら、その前のクリックの判定が遅れて返っても開き直さない。
            if !active { session.resetInputPoint() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                switchingFrom = nil
                if sheet != .transfer { sheet = nil }
            }
        }
        .onChange(of: session.busyDeviceName) { _, _ in switchingFrom = nil }
        .onChange(of: session.shownDisplayID) { _, _ in
            if sheet == .composer { sheet = nil }
        }
        .onChange(of: session.showsDock) { _, visible in
            if !visible, sheet == .apps { sheet = nil }
        }
        .onChange(of: session.isMacScreenLocked) { _, locked in
            if locked { isTyping = false; sheet = nil }
        }
        .onChange(of: session.keyboardRequest) { _, _ in
            if session.phase == .connected, !session.isMacScreenLocked, !session.transfer.isBusy, sheet == nil {
                isTyping = true
            }
        }
        .onChange(of: session.supportsWorkspace) { _, available in
            if !available {
                isTyping = false
                if sheet == .transfer { sheet = nil }
            }
        }
        .onChange(of: session.phase) { _, phase in
            if phase != .connected {
                isTyping = false
                sheet = nil
            }
        }
        .onChange(of: session.dock.frontmost) { previous, selected in
            if previous != nil, previous != selected {
                isTyping = false
                if sheet == .composer { sheet = nil }
            }
        }
        .persistentSystemOverlays(.hidden)
        // 画面端を触ったときに、Mac の操作より先に iPadOS のジェスチャーが反応しないようにする
        .defersSystemGestures(on: .all)
        .statusBarHidden()
    }

    private func present(_ destination: SessionSheet) {
        guard sheet == nil, session.phase == .connected, !session.isMacScreenLocked else { return }
        if destination == .composer, session.activeInputGeneration == nil || session.transfer.isBusy { return }
        // タップ直後に検索などを開いたとき、遅れて届く Mac の入力欄判定でフォーカスを奪わない。
        session.resetInputPoint()
        isTyping = false
        if destination == .apps { session.dock.loadCatalog() }
        sheet = destination
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch session.phase {
        case .connecting:
            connectingView("接続中…")
        case .reconnecting:
            connectingView("再接続中…")
        case .connected:
            if session.isMacScreenLocked {
                Color.black.ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 12) {
                        Image(systemName: "lock.fill").font(.largeTitle)
                        Text(session.isWindows ? "PC がロックされています" : "Mac がロックされています")
                            .font(.headline)
                        Text("接続先でロックを解除すると再開します。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button("切断", action: model.disconnect)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .tint(BridgeStyle.highlight)
                    }
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding()
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(.center, for: .alignment)
                .environment(\.colorScheme, .dark)
            } else {
                VStack {
                    let voiceWarnings = showsVoiceControl ? [relayNotice, session.microphoneNotice] : []
                    ForEach(([permissionNotice] + voiceWarnings).compactMap(\.self), id: \.self) { notice in
                        banner(notice, symbol: "exclamationmark.triangle.fill", warning: true)
                    }
                    ForEach(session.notices) { notice in
                        banner(notice.text, symbol: notice.systemImage)
                    }
                    Spacer()
                }
                .padding()
                .animation(.easeInOut(duration: 0.2), value: session.notices)
                .allowsHitTesting(false)
                if session.isRecoveringVideo || session.isWaitingForCursorDisplay, session.hostStatus?.canCaptureScreen == true {
                    HStack(spacing: 10) {
                        ProgressView().tint(BridgeStyle.highlight)
                        Text(session.isRecoveringVideo ? "映像を再取得中…" : "操作する画面を確認中…")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding()
                    .background(BridgeStyle.chrome.opacity(0.96), in: .rect(cornerRadius: 16))
                    .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.white.opacity(0.18)) }
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func banner(_ text: String, symbol: String, warning: Bool = false) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(warning ? .yellow : BridgeStyle.highlight)
                .accessibilityHidden(true)
            Text(text).font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .foregroundStyle(.white)
        .background(BridgeStyle.chrome.opacity(0.96), in: .rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.15)) }
        .frame(maxWidth: 540)
        .transition(.opacity)
    }

    private func connectingView(_ title: String) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                BridgeMark()
                Text(session.host.displayName)
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.middle)
                HStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text(session.isHostBusy ? "ほかの端末が使用中です" : title)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if session.isHostBusy || session.isUnreachable {
                    Text(session.isHostBusy
                        ? busyMessage
                        : "接続先の電源とネットワーク、PadBridge Host が起動しているかを確認してください。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if session.isHostBusy, let name = session.busyDeviceName {
                        Button("この端末に切り替える") { switchingFrom = name }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .accessibilityIdentifier("switch-device")
                    }
                }
                Button("接続先一覧に戻る", action: model.disconnect)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .tint(BridgeStyle.highlight)
                    .accessibilityIdentifier("cancel-connection")
            }
            .padding(24)
            .frame(maxWidth: 380)
            .background(BridgeStyle.chrome, in: .rect(cornerRadius: 28))
            .overlay { RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.14)) }
            .frame(maxWidth: .infinity)
            .padding()
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .alert("この端末に切り替えますか？", isPresented: Binding(
            get: { switchingFrom != nil }, set: { if !$0 { switchingFrom = nil } }
        ), presenting: switchingFrom) { name in
            Button("切り替える", role: .destructive) { session.takeOver(from: name) }
            Button("キャンセル", role: .cancel) {}
        } message: { name in
            Text("「\(name)」の接続が切れます。")
        }
    }

    private var busyMessage: String {
        guard let name = session.busyDeviceName else {
            return "別の端末が接続中です。その端末で PadBridge を切断すると、接続できます。"
        }
        return "\(name) が接続中です。\n切り替えると、\(name) は切断されます。"
    }

    private var permissionNotice: String? {
        // Windows の Host には Mac のような画面収録・アクセシビリティの許可がない
        guard let status = session.hostStatus, !session.isWindows else { return nil }
        var missing: [String] = []
        if !status.canCaptureScreen { missing.append("画面収録") }
        if !status.canControlInput { missing.append("アクセシビリティ") }
        guard !missing.isEmpty else { return nil }
        return "Mac の PadBridge Host で「\(missing.joined(separator: "」と「"))」を許可してください。"
    }

    private var relayNotice: String? {
        // マイクと Typeless の案内は Windows では出さない
        guard let status = session.hostStatus, !session.isWindows else { return nil }
        if !status.canRelayMicrophone {
            return "この端末のマイクを Mac で使うには、Mac で「PadBridge Host」に「システムオーディオの録音」を許可してください。"
        }
        if status.typelessUsesOtherMicrophone {
            return "Typeless が別のマイクで音声入力していました。Typeless のマイク設定が「自動検出」の場合は、この音声入力のあと Mac が「PadBridge iPad マイク」に切り替えます (Typeless で選択したマイクは変更しません)。"
        }
        if status.typelessCannotReadPadMicrophone {
            return "Typeless がこの端末のマイクを使用できません。Mac で「画面とシステムオーディオの録音」の設定を開いたので、下の「システムオーディオ録音のみ」の「＋」から Typeless を追加してください。"
        }
        return nil
    }
}

private struct PhoneStatus: View {
    let session: HostSession

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if let app = session.dock.running.first(where: { $0.id == session.dock.frontmost }) {
                    Text(app.name).fontWeight(.semibold).truncationMode(.tail)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: 156)
            Group {
                if let delay = session.videoStats?.roundTripMillis {
                    Label("\(delay) ms", systemImage: "waveform.path.ecg")
                        .monospacedDigit()
                        .accessibilityLabel("往復遅延 \(delay) ミリ秒")
                } else {
                    Label("専用画面", systemImage: "iphone")
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.caption)
        .foregroundStyle(.white.opacity(0.86))
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .padding(.horizontal, 24)
        .allowsHitTesting(false)
    }
}
