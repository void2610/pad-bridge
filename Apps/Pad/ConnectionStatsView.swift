import PadBridgeKit
import SwiftUI

/// 表示中の接続先と、直近に受信した映像の状態。「その他」から開く。
struct ConnectionStatsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let session: HostSession

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let stats = session.videoStats {
                        let layout = typeSize >= .xxLarge
                            ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                        layout {
                            metric("往復遅延", value: stats.roundTripMillis.map { "\($0) ms" })
                                .accessibilityIdentifier("stats-latency")
                            metric("映像", value: session.receivedRate.map { String(format: "%.0f fps", $0.framesPerSecond) })
                            metric("受信速度", value: session.receivedRate.map { String(format: "%.1f Mbps", $0.megabitsPerSecond) })
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    } else {
                        HStack {
                            ProgressView()
                            Text("映像の情報を待っています").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Label(session.host.displayName, systemImage: "desktopcomputer")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .textCase(nil)
                        .lineLimit(2)
                        .truncationMode(.middle)
                } footer: {
                    Text("2 秒ごとに更新。画面に変化がない間は 0 fps になります。往復遅延は映像の送信から受信確認までの時間です。")
                }

                if let stats = session.videoStats {
                    Section("映像") {
                        LabeledContent("形式", value: "\(stats.codec == .hevc ? "HEVC" : "H.264")・\(stats.width)×\(stats.height)")
                            .accessibilityIdentifier("stats-format")
                        LabeledContent("画質", value: Self.quality(stats))
                        if let frameRate = stats.frameRate {
                            LabeledContent("最大フレームレート", value: "\(frameRate) fps")
                            if frameRate < PreferredFrameRate.normal {
                                Text(session.savesBandwidth
                                     ? "設定でフレームレートを制限しています。"
                                     : "低電力モードまたは本体の温度に応じて制限しています。")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("接続") {
                    if let route = session.route {
                        LabeledContent("経路", value: route)
                    }
                    LabeledContent("この端末のビルド", value: BuildCommit.current() ?? "不明")
                    LabeledContent(session.isWindows ? "Windows のビルド" : "Mac のビルド", value: session.hostCommit ?? "不明")
                }
                if !session.isWindows {
                    Section("サウンド") {
                        LabeledContent("Mac のサウンド", value: session.playsMacAudio
                                       ? (BackgroundAudio.shared.macAudio.canDecodeOpus ? "Opus で再生中" : "非圧縮で再生中")
                                       : "再生していません")
                    }
                }
            }
            .navigationTitle("接続状況")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }.accessibilityIdentifier("stats-close")
                }
            }
        }
    }

    private func metric(_ title: String, value: String?) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(value ?? "計測中")
                .font(.headline.monospacedDigit())
                .foregroundStyle(BridgeStyle.tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(BridgeStyle.surface, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(value ?? "計測中")
    }

    private static func quality(_ stats: VideoStats) -> String {
        let current = String(format: "%.1f Mbps", Double(stats.bitRate) / 1_000_000)
        guard stats.bitRate < stats.maximumBitRate else { return current }
        return current + String(format: " (回線状況に合わせて低下中。最大 %.1f Mbps)", Double(stats.maximumBitRate) / 1_000_000)
    }
}
