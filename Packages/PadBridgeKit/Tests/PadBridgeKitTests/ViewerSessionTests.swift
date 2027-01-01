import Foundation
import Network
@testable import PadBridgeKit
import Synchronization
import Testing

/// 接続状態の遷移と、ループバックの偽 Host と実際の TCP でつないだ ViewerSession の確認。
@MainActor
struct ViewerSessionTests {
    // MARK: - 状態遷移

    @Test func reconnectDelayDoublesUpToFiveSeconds() {
        var state = ViewerConnectionState()
        #expect(state.start() == [.connect(takeOver: false)])
        var delays: [Duration] = []
        for _ in 0 ..< 6 {
            state.attemptStarted()
            state.connectionReady()
            let actions = state.disconnected()
            guard case let .scheduleReconnect(delay) = actions.first else { Issue.record("再接続が予約されていない"); return }
            delays.append(delay)
            #expect(state.phase == .reconnecting)
            #expect(state.closedBeforeWelcome)
        }
        #expect(delays == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(5), .seconds(5)])
        // welcome が届いたら間隔は戻る
        state.attemptStarted()
        state.welcomeReceived()
        #expect(state.phase == .connected)
        #expect(!state.closedBeforeWelcome)
        #expect(state.disconnected() == [.scheduleReconnect(after: .milliseconds(500))])
    }

    @Test func busyDoesNotTakeOverUntilConfirmed() {
        var state = ViewerConnectionState()
        _ = state.start()
        state.attemptStarted()
        state.connectionReady()
        state.hostBusyBy(deviceName: "iPad")
        // 使用中は自動で再試行しない。使っている端末の回線が一瞬切れた隙に奪わないため
        #expect(state.hostBusy() == [])
        #expect(state.phase == .busy(deviceName: "iPad"))
        #expect(state.disconnected() == [])
        #expect(state.phase == .busy(deviceName: "iPad"))
        // 「もう一度試す」は奪わずに試すだけ
        #expect(state.manualReconnect() == [.connect(takeOver: false)])
        #expect(state.phase == .connecting)
        state.attemptStarted()
        state.hostBusyBy(deviceName: "iPad")
        #expect(state.hostBusy() == [])
        // 確認してから切り替える
        #expect(state.confirmTakeOver() == [.connect(takeOver: true)])
        #expect(state.phase == .connecting)
    }

    @Test func neverConnectedFailuresAreCounted() {
        var state = ViewerConnectionState()
        _ = state.start()
        #expect(!state.hasConnectedOnce)
        for _ in 0 ..< 4 {
            state.attemptStarted()
            _ = state.disconnected()
        }
        #expect(!state.hasConnectedOnce)
        #expect(state.consecutiveFailures == 4)
        state.attemptStarted()
        state.welcomeReceived()
        #expect(state.hasConnectedOnce)
        #expect(state.consecutiveFailures == 0)
    }

    @Test func refusedSelfDoesNotReconnect() {
        var state = ViewerConnectionState()
        _ = state.start()
        state.attemptStarted()
        state.refuseSelf()
        #expect(state.phase == .refusedSelf)
        #expect(state.disconnected() == [])
        #expect(state.manualReconnect() == [])
        #expect(state.confirmTakeOver() == [])
    }

    @Test func idleTimeoutStopsAutomaticReconnect() {
        var state = ViewerConnectionState()
        _ = state.start()
        state.attemptStarted()
        state.welcomeReceived()
        state.sessionIdleTimeout()
        #expect(state.phase == .idleStopped)
        #expect(state.disconnected() == [])
        #expect(state.manualReconnect() == [.connect(takeOver: false)])
        #expect(state.phase == .connecting)
    }

    // MARK: - 偽 Host との接続

    @Test func connectsReceivesVideoAndSendsInputInOrder() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isVideoShown }
        #expect(session.videoSize == CGSize(width: 320, height: 200))
        #expect(session.displays.count == 2)
        #expect(session.shownDisplayID == 1)

        let first = NormalizedPoint(x: 0.1, y: 0.2)
        let second = NormalizedPoint(x: 0.3, y: 0.4)
        session.sendMouseMove(first)
        session.sendMouseMove(second)
        session.sendMouseButton(.left, isDown: true, at: second)
        session.sendMouseButton(.left, isDown: false, at: second)
        session.sendMouseButton(.right, isDown: true, at: second)
        session.sendMouseButton(.right, isDown: false, at: second)
        session.sendScroll(dx: 0.01, dy: -0.02)
        session.sendKey(usage: 0xE3, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [.command])
        session.sendKey(usage: 0xE3, isDown: false, modifiers: [])
        session.selectDisplay(2)

        try await waitUntil { fake.received.contains(.selectDisplay(id: 2)) }
        let input = fake.received.filter { message in
            switch message {
            case .mouseMove, .mouseButton, .scroll, .key, .selectDisplay: true
            default: false
            }
        }
        // 移動は最後の位置だけにまとめられ、押下より前に届く
        #expect(input == [
            .mouseMove(second),
            .mouseButton(.left, isDown: true, at: second),
            .mouseButton(.left, isDown: false, at: second),
            .mouseButton(.right, isDown: true, at: second),
            .mouseButton(.right, isDown: false, at: second),
            .scroll(dx: 0.01, dy: -0.02),
            .key(usage: 0xE3, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: false, modifiers: [.command]),
            .key(usage: 0xE3, isDown: false, modifiers: []),
            .selectDisplay(id: 2),
        ])
    }

    @Test func hundredMouseMovesCoalesceToLatestBeforeButton() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected }
        for index in 0 ..< 100 {
            session.sendMouseMove(NormalizedPoint(x: Double(index) / 100, y: 0.5))
        }
        let last = NormalizedPoint(x: 0.99, y: 0.5)
        session.sendMouseButton(.left, isDown: true, at: last)
        session.sendMouseButton(.left, isDown: false, at: last)
        try await waitUntil {
            fake.received.contains(.mouseButton(.left, isDown: false, at: last))
        }
        let input = fake.received.filter { message in
            switch message {
            case .mouseMove, .mouseButton: true
            default: false
            }
        }
        // 移動 100 件は最新の 1 件だけになり、押下・解放の順は保たれる
        #expect(input == [
            .mouseMove(last),
            .mouseButton(.left, isDown: true, at: last),
            .mouseButton(.left, isDown: false, at: last),
        ])
    }

    @Test func selectDisplayFlushesPendingMouseMoveFirst() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.shownDisplayID == 1 }
        // 未送信の位置を残したままディスプレイを切り替える
        let point = NormalizedPoint(x: 0.25, y: 0.75)
        session.sendMouseMove(point)
        session.selectDisplay(2)
        try await waitUntil { fake.received.contains(.selectDisplay(id: 2)) }
        let input = fake.received.filter { message in
            switch message {
            case .mouseMove, .selectDisplay: true
            default: false
            }
        }
        // 古い位置が新しいディスプレイに当たらないよう、移動が先に届く
        #expect(input == [.mouseMove(point), .selectDisplay(id: 2)])
    }

    @Test func releaseHeldInputIgnoresLateReleases() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected }
        session.sendKey(usage: 0x04, isDown: true, modifiers: [])
        session.sendMouseButton(.left, isDown: true, at: NormalizedPoint(x: 0.5, y: 0.5))
        session.releaseHeldInput()
        // 解放のあとに手元で離された分の解放は送らない
        session.sendKey(usage: 0x04, isDown: false, modifiers: [])
        session.sendMouseButton(.left, isDown: false, at: NormalizedPoint(x: 0.5, y: 0.5))
        try await waitUntil { fake.received.contains(.releaseHeldInput) }
        try await Task.sleep(for: .milliseconds(200))
        let afterRelease = fake.received.drop { $0 != .releaseHeldInput }
        #expect(!afterRelease.contains(.key(usage: 0x04, isDown: false, modifiers: [])))
        #expect(!afterRelease.contains { if case .mouseButton = $0 { true } else { false } })
    }

    @Test func busyShowsDeviceNameAndTakeOverConnects() async throws {
        let fake = try await FakeViewerHost(mode: .busy)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .busy(deviceName: "iPad") }
        #expect(session.statusText.contains("iPad"))
        // 勝手には奪わず、自動でも再試行しない
        try await Task.sleep(for: .milliseconds(1200))
        #expect(!fake.received.contains { if case .takeOver = $0 { true } else { false } })
        #expect(fake.received.filter { if case .hello = $0 { true } else { false } }.count == 1)
        // 「もう一度試す」は奪わずに試すだけ。また使用中になる
        session.reconnect()
        try await waitUntil { fake.received.filter { if case .hello = $0 { true } else { false } }.count == 2 }
        try await waitUntil { session.phase == .busy(deviceName: "iPad") }
        session.confirmTakeOver()
        try await waitUntil { session.phase == .connected }
        #expect(fake.received.contains(.takeOver(deviceName: "この Mac")))
    }

    @Test func selfHostIsRefusedBeforeHello() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        guard case let .hostPort(_, port) = fake.endpoint else {
            Issue.record("偽 Host のポートが取れない")
            return
        }
        // 名前の照合をすり抜けた別名でつないでも、相手アドレスが自分なら hello の前に断る
        let session = ViewerSession(
            host: DiscoveredHost(name: "別名の自分", endpoint: fake.endpoint),
            deviceName: "この Mac",
            selfIdentity: ViewerSelfIdentity(
                bonjourName: "書斎の Mac",
                names: ["書斎の Mac"],
                addresses: ["127.0.0.1"],
                port: port.rawValue
            ),
            maxVideoSize: { (3024, 1964) }
        )
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .refusedSelf }
        #expect(session.statusText.contains("この Mac 自身"))
        try await Task.sleep(for: .milliseconds(800))
        // hello を送らず、自動で再接続もしない
        #expect(fake.received.isEmpty)
        #expect(session.phase == .refusedSelf)
    }

    @Test func buildCommitIsNotSent() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected }
        try await Task.sleep(for: .milliseconds(300))
        #expect(!fake.received.contains { if case .buildCommit = $0 { true } else { false } })
    }

    @Test func lockedHostReleasesAndBlocksInput() async throws {
        let fake = try await FakeViewerHost(mode: .locked)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isLocked }
        #expect(session.statusText.contains("ロック"))
        session.sendKey(usage: 0x04, isDown: true, modifiers: [])
        session.sendMouseButton(.left, isDown: true, at: NormalizedPoint(x: 0.5, y: 0.5))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!fake.received.contains { if case .key = $0 { true } else { false } })
        // ロックが解けたら送れる
        fake.sendToControl(.macScreenLocked(false))
        try await waitUntil { !session.isLocked }
        session.sendKey(usage: 0x04, isDown: true, modifiers: [])
        session.sendKey(usage: 0x04, isDown: false, modifiers: [])
        try await waitUntil { fake.received.contains(.key(usage: 0x04, isDown: true, modifiers: [])) }
    }

    // ロック中に ⌘ を押すと押下は捨てられる。ロックが解けてから C を送るときは、
    // ⌘ の押下を先に送らないと、⌘ を離しても相手に ⌘ が残る
    @Test func modifierPressedWhileLockedIsSentBeforeKeyAndReleased() async throws {
        let fake = try await FakeViewerHost(mode: .locked)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isLocked }
        session.sendKey(usage: 0xE3, isDown: true, modifiers: [.command])
        fake.sendToControl(.macScreenLocked(false))
        try await waitUntil { !session.isLocked }
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [.command])
        session.sendKey(usage: 0xE3, isDown: false, modifiers: [])
        try await waitUntil { keyMessages(fake).count >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(keyMessages(fake) == [
            .key(usage: 0xE3, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: false, modifiers: [.command]),
            .key(usage: 0xE3, isDown: false, modifiers: []),
        ])
        #expect(heldKeyUsages(fake).isEmpty)
    }

    @Test func modifierPressedWhileLockedThenDisconnectReleases() async throws {
        let fake = try await FakeViewerHost(mode: .locked)
        defer { fake.stop() }
        let session = makeSession(fake)
        session.start()
        try await waitUntil { session.phase == .connected && session.isLocked }
        session.sendKey(usage: 0xE3, isDown: true, modifiers: [.command])
        fake.sendToControl(.macScreenLocked(false))
        try await waitUntil { !session.isLocked }
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        try await waitUntil { keyMessages(fake).count >= 2 }
        session.close()
        try await waitUntil { fake.received.contains(.releaseHeldInput) }
        #expect(keyMessages(fake) == [
            .key(usage: 0xE3, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: true, modifiers: [.command]),
        ])
        #expect(heldKeyUsages(fake).isEmpty)
    }

    @Test func modifierPressedWhileLockedThenReleaseHeldInput() async throws {
        let fake = try await FakeViewerHost(mode: .locked)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isLocked }
        session.sendKey(usage: 0xE3, isDown: true, modifiers: [.command])
        fake.sendToControl(.macScreenLocked(false))
        try await waitUntil { !session.isLocked }
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        try await waitUntil { keyMessages(fake).count >= 2 }
        session.releaseHeldInput()
        // 解放のあとに ⌘ を離しても、重複の解放は送らない
        session.sendKey(usage: 0xE3, isDown: false, modifiers: [])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [])
        try await waitUntil { fake.received.contains(.releaseHeldInput) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(keyMessages(fake) == [
            .key(usage: 0xE3, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: true, modifiers: [.command]),
        ])
        #expect(heldKeyUsages(fake).isEmpty)
    }

    // 修飾キー自身の通知が無く、普通のキーのフラグにだけ ⌘ が付いている場合も対にする
    @Test func flagOnlyModifierIsPaired() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected }
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [.command])
        try await waitUntil { keyMessages(fake).count >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(keyMessages(fake) == [
            .key(usage: 0xE3, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: false, modifiers: [.command]),
            .key(usage: 0xE3, isDown: false, modifiers: []),
        ])
        #expect(heldKeyUsages(fake).isEmpty)
    }

    @Test func flagOnlyModifierOnWindowsIsPairedAsControl() async throws {
        let fake = try await FakeViewerHost(mode: .windows)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isWindows }
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [.command])
        try await waitUntil { keyMessages(fake).count >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(keyMessages(fake) == [
            .key(usage: 0xE0, isDown: true, modifiers: [.control]),
            .key(usage: 0x06, isDown: true, modifiers: [.control]),
            .key(usage: 0x06, isDown: false, modifiers: [.control]),
            .key(usage: 0xE0, isDown: false, modifiers: []),
        ])
        #expect(heldKeyUsages(fake).isEmpty)
    }

    // 右 ⌘ の押下が捨てられた場合、代わりに送った左 ⌘ は右 ⌘ の解放で離す
    @Test func rightModifierPressedWhileLockedIsReleasedByItsOwnRelease() async throws {
        let fake = try await FakeViewerHost(mode: .locked)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isLocked }
        session.sendKey(usage: 0xE7, isDown: true, modifiers: [.command])
        fake.sendToControl(.macScreenLocked(false))
        try await waitUntil { !session.isLocked }
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0xE7, isDown: false, modifiers: [])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [])
        try await waitUntil { keyMessages(fake).count >= 4 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(keyMessages(fake) == [
            .key(usage: 0xE3, isDown: true, modifiers: [.command]),
            .key(usage: 0x06, isDown: true, modifiers: [.command]),
            .key(usage: 0xE3, isDown: false, modifiers: []),
            .key(usage: 0x06, isDown: false, modifiers: []),
        ])
        #expect(heldKeyUsages(fake).isEmpty)
    }

    @Test func idleTimeoutDoesNotReconnectAutomatically() async throws {
        let fake = try await FakeViewerHost(mode: .idle)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .idleStopped }
        try await Task.sleep(for: .milliseconds(1200))
        let hellos = fake.received.filter { if case .hello(.control, _, _, _) = $0 { true } else { false } }
        #expect(hellos.count == 1)
        session.reconnect()
        try await waitUntil { session.phase == .connected || session.phase == .idleStopped }
        let hellosAfter = fake.received.filter { if case .hello(.control, _, _, _) = $0 { true } else { false } }
        #expect(hellosAfter.count == 2)
    }

    @Test func closedBeforeWelcomeIsReported() async throws {
        let fake = try await FakeViewerHost(mode: .closeBeforeWelcome)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.closedBeforeWelcome }
        #expect(session.statusNote?.contains("Windows") == true)
    }

    @Test func disconnectReconnects() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isVideoShown }
        fake.closeAllChannels()
        try await waitUntil(timeout: .seconds(10)) {
            session.phase == .connected && session.isVideoShown &&
                fake.received.filter { if case .hello(.control, _, _, _) = $0 { true } else { false } }.count >= 2
        }
    }

    @Test func windowsHostRemapsCommandToControl() async throws {
        let fake = try await FakeViewerHost(mode: .windows)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.phase == .connected && session.isWindows }
        session.sendKey(usage: 0xE3, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: true, modifiers: [.command])
        session.sendKey(usage: 0x06, isDown: false, modifiers: [.command])
        session.sendKey(usage: 0xE3, isDown: false, modifiers: [])
        try await waitUntil { fake.received.contains(.key(usage: 0xE0, isDown: false, modifiers: [])) }
        let keys = fake.received.filter { if case .key = $0 { true } else { false } }
        #expect(keys == [
            .key(usage: 0xE0, isDown: true, modifiers: [.control]),
            .key(usage: 0x06, isDown: true, modifiers: [.control]),
            .key(usage: 0x06, isDown: false, modifiers: [.control]),
            .key(usage: 0xE0, isDown: false, modifiers: []),
        ])
    }

    @Test func hidingVideoStopsAndResumes() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        session.start()
        try await waitUntil { session.isVideoShown }
        session.setVideoVisible(false)
        #expect(!session.isVideoShown)
        session.setVideoVisible(true)
        try await waitUntil { session.isVideoShown }
        let videoHellos = fake.received.filter { if case .hello(.video, _, _, _) = $0 { true } else { false } }
        #expect(videoHellos.count == 2)
        // 要求する最大サイズは表示中の画面の画素数
        #expect(videoHellos.first == .hello(role: .video, deviceName: "", maxVideoWidth: 3024, maxVideoHeight: 1964))
    }

    @Test func videoHiddenBeforeStartDoesNotStartUntilShown() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        // 最初から完全に隠れている状態を、始める前に渡す
        session.setVideoVisible(false)
        session.start()
        try await waitUntil { session.phase == .connected }
        try await Task.sleep(for: .milliseconds(500))
        #expect(!session.isVideoShown)
        let hellosWhileHidden = fake.received.filter { if case .hello(.video, _, _, _) = $0 { true } else { false } }
        #expect(hellosWhileHidden.isEmpty)
        session.setVideoVisible(true)
        session.setVideoVisible(true)
        try await waitUntil { session.isVideoShown }
        let videoHellos = fake.received.filter { if case .hello(.video, _, _, _) = $0 { true } else { false } }
        #expect(videoHellos.count == 1)
    }

    @Test func videoVisibleBeforeStartStartsOnce() async throws {
        let fake = try await FakeViewerHost(mode: .normal)
        defer { fake.stop() }
        let session = makeSession(fake)
        defer { session.close() }
        // 見えている通常の開き方では、同じ状態を渡しても余分に張り直さない
        session.setVideoVisible(true)
        session.setVideoVisible(true)
        session.start()
        try await waitUntil { session.isVideoShown }
        session.setVideoVisible(true)
        try await Task.sleep(for: .milliseconds(300))
        let videoHellos = fake.received.filter { if case .hello(.video, _, _, _) = $0 { true } else { false } }
        #expect(videoHellos.count == 1)
    }

    private func keyMessages(_ fake: FakeViewerHost) -> [ControlMessage] {
        fake.received.filter { if case .key = $0 { true } else { false } }
    }

    /// 相手の Host が押したままにしているキーの再現。解放の指示で全部離れる
    private func heldKeyUsages(_ fake: FakeViewerHost) -> Set<Int> {
        var held: Set<Int> = []
        for message in fake.received {
            switch message {
            case let .key(usage, isDown, _):
                if isDown { held.insert(usage) } else { held.remove(usage) }
            case .releaseHeldInput:
                held = []
            default:
                break
            }
        }
        return held
    }

    private func makeSession(_ fake: FakeViewerHost) -> ViewerSession {
        ViewerSession(
            host: DiscoveredHost(name: "偽の Host", endpoint: fake.endpoint),
            deviceName: "この Mac",
            maxVideoSize: { (3024, 1964) }
        )
    }

    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("時間内に条件を満たさなかった")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// ループバックで ViewerSession の相手をする偽の Host。
/// 映像は合成した 320x200 の灰色 1 フレーム (H.264 キーフレーム) を送る。
private final class FakeViewerHost: @unchecked Sendable {
    enum Mode {
        case normal
        case busy
        case idle
        case closeBeforeWelcome
        case locked
        case windows
    }

    private(set) var endpoint: NWEndpoint = .hostPort(host: "127.0.0.1", port: 1)
    private let listener: NWListener
    private let mode: Mode
    private let channels = Mutex<[MessageChannel]>([])
    private let controlChannel = Mutex<MessageChannel?>(nil)
    private let receivedMessages = Mutex<[ControlMessage]>([])

    var received: [ControlMessage] {
        receivedMessages.withLock { $0 }
    }

    init(mode: Mode) async throws {
        self.mode = mode
        let listener = try NWListener(using: .padBridge(), on: .any)
        self.listener = listener
        let ready = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { ready.continuation.yield($0) }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let channel = MessageChannel(connection: connection, queue: .global())
            channels.withLock { $0.append(channel) }
            channel.start(
                onStateChange: { _ in _ = channel },
                onMessage: { [weak self, weak channel] message in
                    guard let self, let channel else { return }
                    handle(message, on: channel)
                }
            )
        }
        listener.start(queue: .global())
        for await state in ready.stream {
            if case .ready = state { break }
            if case let .failed(error) = state { throw error }
        }
        endpoint = .hostPort(host: "127.0.0.1", port: listener.port!)
    }

    func stop() {
        closeAllChannels()
        listener.cancel()
    }

    func closeAllChannels() {
        channels.withLock { $0 }.forEach { $0.cancel() }
    }

    func sendToControl(_ message: ControlMessage) {
        controlChannel.withLock { $0 }?.send(.control(message))
    }

    private func handle(_ message: WireMessage, on channel: MessageChannel) {
        guard case let .control(message) = message else { return }
        receivedMessages.withLock { $0.append(message) }
        switch message {
        case let .hello(role, _, _, _):
            switch role {
            case .control:
                controlChannel.withLock { $0 = channel }
                switch mode {
                case .busy:
                    channel.send(.control(.hostBusyBy(deviceName: "iPad")))
                    channel.send(.control(.hostBusy))
                case .closeBeforeWelcome:
                    channel.cancel()
                case .normal, .idle, .locked, .windows:
                    sendWelcome(on: channel)
                    if mode == .idle {
                        channel.send(.control(.sessionIdleTimeout))
                    }
                }
            case .video:
                channel.send(.control(.acknowledgeVideoFrames))
                channel.send(.videoFormat(Self.format))
                channel.send(.videoFrame(Self.frame))
            }
        case .takeOver:
            controlChannel.withLock { $0 = channel }
            sendWelcome(on: channel)
        case .requestKeyFrame:
            channels.withLock { $0 }.forEach { $0.send(.videoFrame(Self.frame)) }
        default:
            break
        }
    }

    private func sendWelcome(on channel: MessageChannel) {
        let status = HostStatus(
            canCaptureScreen: true,
            canControlInput: true,
            platform: mode == .windows ? .windows : nil,
            supportsWorkspace: mode == .windows ? nil : true,
            supportsTrackpad: mode == .windows ? nil : true,
            supportsFocusSequence: mode == .windows ? nil : true
        )
        channel.send(.control(.welcome(hostName: "偽の Host", status: status)))
        channel.send(.control(.displays([
            RemoteDisplay(id: 1, name: "内蔵ディスプレイ", placement: .main),
            RemoteDisplay(id: 2, name: "外部ディスプレイ", placement: .right),
        ], shownID: 1)))
        if mode == .locked {
            channel.send(.control(.macScreenLocked(true)))
        }
    }

    // VideoEncoder で合成した灰色 320x200 の H.264 キーフレーム
    private static let format = VideoFormat(
        codec: .h264, width: 320, height: 200,
        parameterSets: [Data(base64Encoded: "J2QMDawTFCgUG/lmoEBAQPCAQio=")!, Data(base64Encoded: "KO48sA==")!]
    )
    private static let frame = VideoFrame(
        isKeyFrame: true, presentationTimeMicros: 0,
        data: Data(base64Encoded: "AAAANCW4AEAA/94I5Uz/j//U29aMJX9j84xN5uwb0AHItWxXfPIuvdlgDDAADZiTXrghMprxYf0=")!
    )
}
