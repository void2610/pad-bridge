import PadBridgeKit
import SwiftUI

/// 接続先選び。Bonjour で見つけた Host と、保存したアドレスを一覧にする。
struct ViewerPickerView: View {
    let controller: ViewerWindowController
    @State private var editing: SavedViewerHost?
    @State private var isAdding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("別の Host を操作").font(.headline)
            Text("別の Mac や Windows PC の Host の画面をこの Mac のウィンドウに表示して、マウスとキーボードで操作します。")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let session = controller.session {
                HStack {
                    Label(session.statusText, systemImage: "display")
                    Spacer()
                    Button("表示") { controller.showViewer() }
                }
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }

            if let error = controller.pickerError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }

            GroupBox("同じネットワークの Host") {
                if controller.discoveredHosts.isEmpty {
                    Text(controller.isLocalNetworkDenied
                        ? "ローカルネットワークが許可されていないため、Host を探せません。システム設定で PadBridge Host を許可してください。"
                        : "見つかりません。相手の Host が起動しているか確認するか、アドレスを保存して接続してください。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VStack(spacing: 4) {
                        ForEach(controller.discoveredHosts) { host in
                            HStack {
                                Label(host.name, systemImage: "display")
                                Spacer()
                                Button("接続") { controller.connect(to: host) }
                            }
                        }
                    }
                }
            }

            GroupBox("保存したアドレス") {
                VStack(spacing: 4) {
                    if controller.savedHosts.isEmpty {
                        Text("Tailscale など、Bonjour の届かない相手はアドレスを保存して接続できます。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(controller.savedHosts) { host in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.displayName)
                                if !host.name.isEmpty {
                                    Text(host.address).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("接続") { controller.connect(to: host.discoveredHost) }
                            Button {
                                editing = host
                            } label: {
                                Image(systemName: "pencil")
                            }
                            .help("編集")
                            Button(role: .destructive) {
                                controller.deleteSavedHost(host)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .help("削除")
                        }
                    }
                    HStack {
                        Spacer()
                        Button("アドレスを追加…") { isAdding = true }
                    }
                }
            }

            Text("Windows のサービス版の Host には、許可された端末からだけ接続できます。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(16)
        .frame(minWidth: 480, minHeight: 480)
        .sheet(isPresented: $isAdding) {
            ViewerHostFormView(controller: controller, host: SavedViewerHost(name: "", address: ""), isNew: true)
        }
        .sheet(item: $editing) { host in
            ViewerHostFormView(controller: controller, host: host, isNew: false)
        }
    }
}

/// 保存する接続先の追加・編集。
private struct ViewerHostFormView: View {
    let controller: ViewerWindowController
    let isNew: Bool
    @State private var host: SavedViewerHost
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(controller: ViewerWindowController, host: SavedViewerHost, isNew: Bool) {
        self.controller = controller
        self.isNew = isNew
        _host = State(initialValue: host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "アドレスを追加" : "アドレスを編集").font(.headline)
            TextField("表示名 (省略可)", text: $host.name)
            TextField("アドレス または アドレス:ポート", text: $host.address)
                .autocorrectionDisabled()
            Text("Tailscale の端末名や 100.x.y.z のアドレスも使えます。ポートを省略すると 39610 になります。")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
            }
            HStack {
                Button("キャンセル") { dismiss() }
                Spacer()
                Button("保存") { save(connectNow: false) }
                Button("保存して接続") { save(connectNow: true) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 420)
    }

    private func save(connectNow: Bool) {
        if let error = controller.saveSavedHost(host, isNew: isNew) {
            self.error = error
            return
        }
        dismiss()
        if connectNow {
            controller.connect(to: host.discoveredHost)
        }
    }
}

/// 見る側のウィンドウの中身。状態表示、映像、キーの送信の切り替え。
struct ViewerRootView: View {
    let controller: ViewerWindowController

    var body: some View {
        if let session = controller.session {
            content(session: session)
                .onChange(of: session.phase) { _, _ in
                    controller.sessionStateChanged()
                }
                .onChange(of: session.isLocked) { _, _ in
                    controller.sessionStateChanged()
                }
                .onChange(of: session.hostStatus) { _, _ in
                    controller.sessionStateChanged()
                }
                .onChange(of: session.isVideoShown) { _, _ in
                    controller.sessionStateChanged()
                }
        } else {
            Text("接続先が選ばれていません")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func content(session: ViewerSession) -> some View {
        VStack(spacing: 0) {
            statusBar(session: session)
            Divider()
            ZStack {
                ViewerScreenViewRepresentable(controller: controller, session: session)
                overlay(session: session)
            }
            Divider()
            hintBar(session: session)
        }
        .frame(minWidth: 480, minHeight: 360)
    }

    private func statusBar(session: ViewerSession) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(session.phase == .connected && !session.isLocked ? Color.green : Color.orange)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.statusText).font(.callout)
                if let note = session.statusNote {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if session.displays.count > 1 {
                Menu {
                    ForEach(session.displays) { display in
                        Button {
                            session.selectDisplay(display.id)
                        } label: {
                            if display.id == session.shownDisplayID {
                                Label(display.label, systemImage: "checkmark")
                            } else {
                                Text(display.label)
                            }
                        }
                    }
                } label: {
                    Label("ディスプレイ", systemImage: "display.2")
                }
                .fixedSize()
            }
            Toggle("キーを送る", isOn: Binding(
                get: { controller.captureEnabled },
                set: { controller.setCaptureEnabled($0) }
            ))
            .toggleStyle(.switch)
            .help("キーボードを相手へ送ります。⌃⌥Esc でも止められます")
            Button("接続先…") { controller.showPicker() }
            Button("切断") { controller.disconnect() }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func overlay(session: ViewerSession) -> some View {
        if case .busy = session.phase {
            VStack(spacing: 12) {
                Image(systemName: "person.2.fill").font(.largeTitle)
                Text(session.statusText).font(.headline)
                Text("切り替えると、いま使っている端末の接続が切れます。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                // Return の既定動作にはしない。入力中に切り替わると、打っていた Return で奪い返してしまう。
                // 自動でも再試行しない (使っている端末の回線が一瞬切れた隙に奪わないため)
                HStack {
                    Button("もう一度試す") { session.reconnect() }
                    Button("この Mac に切り替える") { session.confirmTakeOver() }
                    Button("やめる") { controller.disconnect() }
                }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        } else if session.phase == .idleStopped {
            VStack(spacing: 12) {
                Image(systemName: "moon.zzz.fill").font(.largeTitle)
                Text(session.statusText).font(.headline)
                Button("再接続") { session.reconnect() }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        } else if session.phase != .connected || session.isLocked || !session.isVideoShown {
            VStack(spacing: 10) {
                if session.phase == .connecting || session.phase == .reconnecting {
                    ProgressView()
                } else {
                    Image(systemName: session.isLocked ? "lock.fill" : "display.trianglebadge.exclamationmark")
                        .font(.largeTitle)
                }
                Text(session.statusText).font(.headline)
                if let note = session.statusNote {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .allowsHitTesting(false)
        }
    }

    private func hintBar(session: ViewerSession) -> some View {
        HStack(spacing: 12) {
            if controller.captureEnabled {
                Text("⌃⌥Esc: キーの送信を止めて手元へ戻る")
            } else {
                Text("キーは手元で処理しています。⌃⌥Esc か「キーを送る」で再開")
            }
            Spacer()
            if !controller.tapAvailable {
                Text("アクセシビリティの許可がないため、⌘Tab などのシステムキーは送れません")
                    .foregroundStyle(.orange)
                Button("設定を開く") { controller.openAccessibilitySettings() }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}
