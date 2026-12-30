import PadBridgeKit
import SwiftUI

/// Mac のディスプレイを全面に表示し、操作は隅に浮かぶパネルとキーボード上部のバーにまとめる。
struct SessionView: View {
    let model: AppModel
    let session: HostSession
    @State private var isTyping = false
    @State private var isComposing = false
    @State private var showsPanel = false
    @AppStorage("showPinnedActions") private var showsPinned = false
    @Environment(\.scenePhase) private var scenePhase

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
                            FloatingControls(model: model, session: session, isTyping: $isTyping, openPanel: openPanel,
                                             docked: true, controlsAbove: hasSpace)
                                .frame(height: 62)
                        } else {
                            // 画面生成中にはアプリ一覧を要求しない。高さは Dock と同じに保つ。
                            HStack {
                                ProgressView()
                                Text("Mac に専用画面を準備中…").font(.callout)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 62)
                            .background(.regularMaterial)
                        }
                    }
                }
                .ignoresSafeArea(.container, edges: top > 0 && canIgnoreStatusBarInset ? .top : [])
                // 上端の余白に 44pt のボタンが左右とも収まる端末だけ。横画面では Dock に戻す。
                if hasSpace, session.showsDock, session.phoneReady {
                    HStack {
                        RemoteKeyboardButton(isTyping: $isTyping)
                            .background(.white.opacity(0.15), in: Circle())
                        Spacer()
                        TouchModeButton(session: session, showTitle: true)
                            .background(.white.opacity(0.15), in: Capsule())
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(height: top)
                    .offset(y: -top)
                }
            }
            // キーボードが出入りするたびに Mac のディスプレイを作り直さない。
            .ignoresSafeArea((session.phoneMode && session.supportsWorkspace) || showsPinned ? .keyboard : .all)
            statusOverlay
            if !session.showsDock || !session.phoneReady {
                FloatingControls(model: model, session: session, isTyping: $isTyping, openPanel: openPanel)
                    .padding(.bottom, isTyping ? 0 : (session.showsDock ? 62 : 0) + (showsPinned ? 48 : 0))
            }
            DirectTypingField(session: session, isActive: $isTyping, isComposing: $isComposing, openPanel: openPanel)
                .frame(width: 1, height: 1)
                .opacity(0)
                .allowsHitTesting(false)
        }
        .sheet(isPresented: $showsPanel, onDismiss: {
            NotificationCenter.default.post(name: DirectTypingUIView.didEndTyping, object: nil)
        }) {
            ControlPanel(session: session)
        }
        .sheet(isPresented: $isComposing, onDismiss: {
            // 下書きシートで外れたハードウェアキーの受け取り先も戻す。
            NotificationCenter.default.post(name: DirectTypingUIView.didEndTyping, object: nil)
        }) {
            LocalTextComposer(session: session)
        }
        .onChange(of: isTyping) { _, active in
            // すでに手で閉じていたら、その前のクリックの判定が遅れて返っても開き直さない。
            if !active { session.resetInputPoint() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { isComposing = false; showsPanel = false }
        }
        .onChange(of: session.shownDisplayID) { _, _ in isComposing = false }
        .onChange(of: session.isMacScreenLocked) { _, locked in
            if locked { isComposing = false; showsPanel = false }
        }
        .onChange(of: session.keyboardRequest) { _, _ in
            if !session.transfer.isBusy, !isComposing, !showsPanel { isTyping = true }
        }
        .onChange(of: session.supportsWorkspace) { _, available in
            if !available { isTyping = false }
        }
        .onChange(of: session.phase) { _, phase in
            if phase != .connected {
                showsPanel = false
                isTyping = false
                isComposing = false
            }
        }
        .onChange(of: session.dock.frontmost) { previous, selected in
            if previous != nil, previous != selected {
                isTyping = false
                isComposing = false
            }
        }
        .persistentSystemOverlays(.hidden)
        // 画面端を触ったときに、Mac の操作より先に iPadOS のジェスチャーが反応しないようにする
        .defersSystemGestures(on: .all)
        .statusBarHidden()
    }

    private func openPanel() {
        session.resetInputPoint()
        isTyping = false
        showsPanel = true
    }

    // ロック中は macOS が画面キャプチャとロック画面への合成を制限するので、黒いまま止まっている理由を表示する
    private var lockNotice: String? {
        session.isMacScreenLocked
            ? (session.isWindows
                ? "PC の画面がロックされています。ロック中は映像が止まり、iPad からの入力が反映されないことがあります。"
                : "Mac の画面がロックされています。ロック中は映像が止まり、iPad からの入力が反映されないことがあります。")
            : nil
    }

    @ViewBuilder
    private var statusOverlay: some View {
        VStack {
            ForEach([permissionNotice, relayNotice, session.isWindows ? nil : session.microphoneNotice, lockNotice].compactMap(\.self), id: \.self) { notice in
                Label(notice, systemImage: "exclamationmark.triangle.fill")
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
            }
            ForEach(session.notices) { notice in
                Label(notice.text, systemImage: notice.systemImage)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .transition(.opacity)
            }
            Spacer()
        }
        .padding()
        .animation(.easeInOut(duration: 0.2), value: session.notices)
        .allowsHitTesting(false)
        switch session.phase {
        case .connecting:
            connectingView("\(session.host.name) に接続中…")
        case .reconnecting:
            connectingView("\(session.host.name) に再接続中…")
        case .connected:
            if session.isRecoveringVideo, !session.isMacScreenLocked, session.hostStatus?.canCaptureScreen == true {
                ProgressView("映像を再取得中…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .allowsHitTesting(false)
            }
        }
    }

    private func connectingView(_ title: String) -> some View {
        VStack(spacing: 10) {
            ProgressView(title)
            if session.isHostBusy || session.isUnreachable {
                Text(session.isHostBusy
                    ? busyMessage
                    : "接続先に接続できません。接続先がスリープしていないか、接続先で PadBridge Host が起動しているかを確認してください。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                if session.isHostBusy, session.busyDeviceName != nil {
                    Button("この端末に切り替える") { session.takeOver() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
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
            return "iPad のマイクを Mac で使うには、Mac で「PadBridge Host」に「システムオーディオの録音」を許可してください。"
        }
        if status.typelessUsesOtherMicrophone {
            return "Typeless が iPad 以外のマイクで音声入力していました。Typeless のマイク設定が「自動検出」の場合は、この音声入力のあと Mac が「PadBridge iPad マイク」に切り替えます (Typeless で選択したマイクは変更しません)。"
        }
        if status.typelessCannotReadPadMicrophone {
            return "Typeless が iPad のマイクを使用できません。Mac で「画面とシステムオーディオの録音」の設定を開いたので、下の「システムオーディオ録音のみ」の「＋」から Typeless を追加してください。"
        }
        return nil
    }
}
