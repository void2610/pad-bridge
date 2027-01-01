import CoreGraphics
import Foundation
@testable import PadBridgeKit
import Testing

struct ViewerInputTests {
    // MARK: - 仮想キーコードから HID usage への逆引き

    @Test func reverseMappingRoundTrips() {
        // A、Return、Space、英数、かな、左右の Command
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x00) == 0x04)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x24) == 0x28)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x31) == 0x2C)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x66) == 0x91)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x68) == 0x90)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x37) == 0xE3)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x36) == 0xE7)
    }

    @Test func reverseMappingChoosesBackslashForDuplicatedKeyCode() {
        // 0x2A には \ (0x31) と非 US の # (0x32) の両方が対応する。Mac のキーボードにある \ の側を選ぶ
        #expect(KeyboardMapping.macVirtualKeyCode(forHIDUsage: 0x31) == 0x2A)
        #expect(KeyboardMapping.macVirtualKeyCode(forHIDUsage: 0x32) == 0x2A)
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x2A) == 0x31)
    }

    @Test func reverseMappingUnknownKeyCode() {
        // Fn (Globe) には HID usage がない
        #expect(KeyboardMapping.hidUsage(forMacVirtualKeyCode: 0x3F) == nil)
    }

    // MARK: - 映像の表示範囲と座標

    @Test func aspectFitKeepsRatioAndCenters() {
        let rect = ViewerGeometry.aspectFitRect(videoSize: CGSize(width: 1600, height: 900), in: CGRect(x: 0, y: 0, width: 800, height: 800))
        #expect(rect == CGRect(x: 0, y: 175, width: 800, height: 450))
    }

    @Test func normalizedPointFlipsY() {
        let rect = CGRect(x: 100, y: 50, width: 800, height: 400)
        // AppKit の左下原点では、映像の左上は y が大きい側
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: 100, y: 450), in: rect) == NormalizedPoint(x: 0, y: 0))
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: 900, y: 50), in: rect) == NormalizedPoint(x: 1, y: 1))
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: 500, y: 250), in: rect) == NormalizedPoint(x: 0.5, y: 0.5))
    }

    @Test func normalizedPointRejectsLetterboxAndClampsDrag() {
        let rect = CGRect(x: 0, y: 175, width: 800, height: 450)
        // 黒い余白は押さない
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: 400, y: 100), in: rect) == nil)
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: 400, y: 700), in: rect) == nil)
        // ドラッグ中は端に丸めて続く
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: -50, y: 700), in: rect, clamp: true) == NormalizedPoint(x: 0, y: 0))
        #expect(ViewerGeometry.normalizedPoint(CGPoint(x: 900, y: 0), in: rect, clamp: true) == NormalizedPoint(x: 1, y: 1))
    }

    // MARK: - スクロール

    @Test func scrollPreciseDeltasArePoints() {
        let fraction = ViewerScroll.fraction(deltaX: 0, deltaY: 40, hasPreciseDeltas: true, videoRectSize: CGSize(width: 800, height: 400))
        #expect(fraction?.dx == 0)
        #expect(fraction?.dy == 0.1)
    }

    @Test func scrollLineDeltasAreConverted() {
        // 行単位のホイールは 1 行を pointsPerLine ポイントとして送る。向きはそのまま
        let fraction = ViewerScroll.fraction(deltaX: -1, deltaY: -3, hasPreciseDeltas: false, videoRectSize: CGSize(width: 640, height: 960))
        #expect(fraction?.dx == -ViewerScroll.pointsPerLine / 640)
        #expect(fraction?.dy == -3 * ViewerScroll.pointsPerLine / 960)
    }

    @Test func scrollZeroIsNil() {
        #expect(ViewerScroll.fraction(deltaX: 0, deltaY: 0, hasPreciseDeltas: true, videoRectSize: CGSize(width: 800, height: 400)) == nil)
    }

    // MARK: - 修飾キー

    @Test func modifierLeftAndRightAreSeparate() {
        var tracker = ViewerModifierTracker()
        let commandFlag: UInt64 = 1 << 20
        // 左 Command 押下 (デバイス依存マスク 0x8)
        #expect(tracker.flagsChanged(keyCode: 0x37, rawFlags: commandFlag | 0x8) == [.key(usage: 0xE3, isDown: true, modifiers: [.command])])
        // 右 Command も押す
        #expect(tracker.flagsChanged(keyCode: 0x36, rawFlags: commandFlag | 0x18) == [.key(usage: 0xE7, isDown: true, modifiers: [.command])])
        // 左だけ離す。右が残っているので modifiers には Command が残る
        #expect(tracker.flagsChanged(keyCode: 0x37, rawFlags: commandFlag | 0x10) == [.key(usage: 0xE3, isDown: false, modifiers: [.command])])
        // 右も離す
        #expect(tracker.flagsChanged(keyCode: 0x36, rawFlags: 0) == [.key(usage: 0xE7, isDown: false, modifiers: [])])
        // 離したあとの解放は送らない
        #expect(tracker.flagsChanged(keyCode: 0x36, rawFlags: 0) == [])
    }

    @Test func modifierSynchronizeSendsHeldKeys() {
        var tracker = ViewerModifierTracker()
        // Shift と Control を押したままウィンドウがキーになった
        let flags: UInt64 = (1 << 17) | (1 << 18) | 0x2 | 0x1
        let messages = tracker.synchronize(rawFlags: flags)
        #expect(messages == [
            .key(usage: 0xE1, isDown: true, modifiers: [.shift, .control]),
            .key(usage: 0xE0, isDown: true, modifiers: [.shift, .control]),
        ])
        // 何も押していなければ解放を送る
        let released = tracker.synchronize(rawFlags: 0)
        #expect(released.count == 2)
        #expect(released.allSatisfy { if case .key(_, false, _) = $0 { true } else { false } })
    }

    @Test func capsLockTapsOnEachChange() {
        var tracker = ViewerModifierTracker()
        let messages = tracker.flagsChanged(keyCode: 0x39, rawFlags: 1 << 16)
        #expect(messages == [.key(usage: 0x39, isDown: true, modifiers: []), .key(usage: 0x39, isDown: false, modifiers: [])])
    }

    @Test func escapeComboNeedsControlAndOption() {
        let controlOption: UInt64 = (1 << 18) | (1 << 19) | 0x1 | 0x20
        #expect(ViewerEscapeCombo.matches(keyCode: 0x35, rawFlags: controlOption))
        #expect(!ViewerEscapeCombo.matches(keyCode: 0x35, rawFlags: 1 << 18))
        #expect(!ViewerEscapeCombo.matches(keyCode: 0x00, rawFlags: controlOption))
        #expect(!ViewerEscapeCombo.matches(keyCode: 0x35, rawFlags: controlOption | (1 << 20)))
    }

    // MARK: - 押しっぱなしの記録

    @Test func heldInputIgnoresLateReleaseAndDuplicates() {
        var tracker = HeldInputTracker()
        let firstDown = tracker.recordKey(usage: 0x04, isDown: true)
        let duplicateDown = tracker.recordKey(usage: 0x04, isDown: true)
        let buttonDown = tracker.recordButton(.left, isDown: true)
        #expect(firstDown)
        #expect(!duplicateDown)
        #expect(buttonDown)
        // releaseHeldInput で相手側を解放したら、遅れて届いた解放は送らない
        tracker.removeAll()
        let lateKeyUp = tracker.recordKey(usage: 0x04, isDown: false)
        let lateButtonUp = tracker.recordButton(.left, isDown: false)
        #expect(!lateKeyUp)
        #expect(!lateButtonUp)
        #expect(tracker.isEmpty)
    }

    // MARK: - 保存した接続先と自分自身の判定

    private var selfIdentity: ViewerSelfIdentity {
        ViewerSelfIdentity(bonjourName: "この Mac", names: ["この Mac", "mac.local"], addresses: ["192.168.1.10"], port: 39610)
    }

    @Test func selfBonjourIsExcluded() {
        #expect(selfIdentity.isSelfBonjour(name: "この Mac"))
        #expect(selfIdentity.isSelfBonjour(name: "この Mac (2)"))
        #expect(!selfIdentity.isSelfBonjour(name: "別の Mac"))
    }

    @Test func selfAddressIsRefusedWithReason() {
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "localhost", port: 39610)) != nil)
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "127.0.0.1", port: 39610)) != nil)
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "192.168.1.10", port: 39610)) != nil)
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "mac", port: 39610)) != nil)
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "MAC.local", port: 39610)) != nil)
        // 別のポートは別の Host の可能性があるので断らない
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "127.0.0.1", port: 39611)) == nil)
        #expect(selfIdentity.refusalReason(for: HostAddress(host: "192.168.1.11", port: 39610)) == nil)
    }

    @Test func savedHostValidation() {
        let existing = [SavedViewerHost(name: "仕事用", address: "192.168.1.20")]
        #expect(ViewerHostValidation.validate(name: "", address: "192.168.1.21", existing: existing, excludingID: nil, selfIdentity: selfIdentity) == nil)
        #expect(ViewerHostValidation.validate(name: "", address: "192.168.1.20:39610", existing: existing, excludingID: nil, selfIdentity: selfIdentity) != nil)
        #expect(ViewerHostValidation.validate(name: "", address: "192.168.1.20", existing: existing, excludingID: existing[0].id, selfIdentity: selfIdentity) == nil)
        #expect(ViewerHostValidation.validate(name: "", address: "アドレスではない!", existing: existing, excludingID: nil, selfIdentity: selfIdentity) != nil)
        #expect(ViewerHostValidation.validate(name: "", address: "localhost", existing: existing, excludingID: nil, selfIdentity: selfIdentity) != nil)
    }

    @Test func savedHostStoreRoundTrips() throws {
        let defaults = try #require(UserDefaults(suiteName: "viewer-test-\(UUID().uuidString)"))
        let store = ViewerSavedHostStore(defaults: defaults)
        #expect(store.load().isEmpty)
        let hosts = [SavedViewerHost(name: "仕事用", address: "host.example:39611"), SavedViewerHost(name: "", address: "192.168.1.20")]
        store.save(hosts)
        #expect(store.load() == hosts)
        #expect(hosts[0].displayName == "仕事用")
        #expect(hosts[1].displayName == "192.168.1.20")
        #expect(hosts[0].discoveredHost.nickname == "仕事用")
    }

    @Test func captureGateRequiresSendableInput() {
        let all = ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: true, captureEnabled: true, isConnected: true,
            isLocked: false, canControlInput: true, isVideoShown: true, tapAvailable: true
        )
        #expect(all)
        // ロック中・操作の許可がない・映像がまだ出ていないときはタップを残さない
        #expect(!ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: true, captureEnabled: true, isConnected: true,
            isLocked: true, canControlInput: true, isVideoShown: true, tapAvailable: true
        ))
        #expect(!ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: true, captureEnabled: true, isConnected: true,
            isLocked: false, canControlInput: false, isVideoShown: true, tapAvailable: true
        ))
        #expect(!ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: true, captureEnabled: true, isConnected: true,
            isLocked: false, canControlInput: true, isVideoShown: false, tapAvailable: true
        ))
        #expect(!ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: false, captureEnabled: true, isConnected: true,
            isLocked: false, canControlInput: true, isVideoShown: true, tapAvailable: true
        ))
        #expect(!ViewerCaptureGate.shouldInstallTap(
            isKeyWindow: true, captureEnabled: false, isConnected: true,
            isLocked: false, canControlInput: true, isVideoShown: true, tapAvailable: true
        ))
    }

    @Test func tapEventGateChecksArrivalTime() {
        #expect(ViewerCaptureGate.shouldHandleTapEvent(isKeyWindow: true, captureEnabled: true, isConnected: true))
        // キーウィンドウでなくなった後に届いた押下は処理しない
        #expect(!ViewerCaptureGate.shouldHandleTapEvent(isKeyWindow: false, captureEnabled: true, isConnected: true))
        #expect(!ViewerCaptureGate.shouldHandleTapEvent(isKeyWindow: true, captureEnabled: false, isConnected: true))
        #expect(!ViewerCaptureGate.shouldHandleTapEvent(isKeyWindow: true, captureEnabled: true, isConnected: false))
    }

    @Test func videoVisibilityNeedsOcclusionVisibleAndNotMiniaturized() {
        #expect(ViewerVideoVisibility.isVisible(occlusionVisible: true, isMiniaturized: false))
        #expect(!ViewerVideoVisibility.isVisible(occlusionVisible: false, isMiniaturized: false))
        #expect(!ViewerVideoVisibility.isVisible(occlusionVisible: true, isMiniaturized: true))
        #expect(!ViewerVideoVisibility.isVisible(occlusionVisible: false, isMiniaturized: true))
    }

    @Test func pressedKeysReleaseOnCommandRelease() {
        var pressed = ViewerPressedKeys()
        pressed.keyDown(0x08) // C
        pressed.keyDown(0x09) // V
        pressed.keyUp(0x09)
        // ⌘ を離したときに残っている C だけを離す
        #expect(pressed.commandReleased() == [0x08])
        #expect(pressed.commandReleased().isEmpty)
    }

    // MARK: - 送信待ちのマウス移動のまとめ

    @Test func mouseMovesCoalesceToLatestWhileSending() {
        // 遅い送信路のまね: 1 件目の送信が完了する前に 100 件の移動が来る
        var coalescer = ViewerMouseMoveCoalescer()
        var sent: [NormalizedPoint] = []
        for index in 0 ..< 100 {
            coalescer.offer(NormalizedPoint(x: Double(index) / 100, y: 0.5))
            if let point = coalescer.takeForSend() {
                sent.append(point)
            }
        }
        // 送れたのは最初の 1 件だけで、残りは最新の位置だけが残っている
        #expect(sent == [NormalizedPoint(x: 0, y: 0.5)])
        #expect(coalescer.pending == NormalizedPoint(x: 0.99, y: 0.5))
        // 送信が完了したら最新の位置だけを送り、それ以上は残らない
        #expect(coalescer.sendCompleted() == NormalizedPoint(x: 0.99, y: 0.5))
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.pending == nil)
    }

    @Test func mouseMoveFlushSendsLatestBeforePressAndRelease() {
        var coalescer = ViewerMouseMoveCoalescer()
        let start = NormalizedPoint(x: 0.1, y: 0.1)
        let pressPoint = NormalizedPoint(x: 0.2, y: 0.2)
        let dragPoint = NormalizedPoint(x: 0.3, y: 0.3)
        let releasePoint = NormalizedPoint(x: 0.4, y: 0.4)
        // ドラッグの始点: 送信中でも押下の前の最後の位置は必ず送る
        coalescer.offer(start)
        #expect(coalescer.takeForSend() == start)
        coalescer.offer(pressPoint)
        #expect(coalescer.takeForSend() == nil)
        #expect(coalescer.takeForFlush() == pressPoint)
        // ドラッグ中は最新の位置だけ残り、解放の前に必ず送る
        coalescer.offer(dragPoint)
        coalescer.offer(releasePoint)
        #expect(coalescer.takeForSend() == nil)
        #expect(coalescer.takeForFlush() == releasePoint)
        #expect(coalescer.pending == nil)
        // 完了が届いても、もう送るものはない
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.sendCompleted() == nil)
    }

    @Test func mouseMoveFlushWhileSendingWaitsForAllCompletions() {
        var coalescer = ViewerMouseMoveCoalescer()
        let a = NormalizedPoint(x: 0.1, y: 0.1)
        let b = NormalizedPoint(x: 0.2, y: 0.2)
        let c = NormalizedPoint(x: 0.3, y: 0.3)
        let d = NormalizedPoint(x: 0.4, y: 0.4)
        // A を送信中に、押下などの前の flush で B も送る。未完了は 2 件
        coalescer.offer(a)
        #expect(coalescer.takeForSend() == a)
        coalescer.offer(b)
        #expect(coalescer.takeForFlush() == b)
        #expect(coalescer.inFlightCount == 2)
        // その間に来た移動は最新の 1 件だけ残る
        coalescer.offer(c)
        coalescer.offer(d)
        #expect(coalescer.takeForSend() == nil)
        // A の完了だけでは次を送らない (B がまだ未完了)
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.inFlightCount == 1)
        #expect(coalescer.pending == d)
        // B の完了で最新だけを送る
        #expect(coalescer.sendCompleted() == d)
        #expect(coalescer.inFlightCount == 1)
        #expect(coalescer.pending == nil)
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.inFlightCount == 0)
    }

    @Test func mouseMoveDiscardPendingKeepsInFlightCount() {
        var coalescer = ViewerMouseMoveCoalescer()
        let a = NormalizedPoint(x: 0.1, y: 0.1)
        let b = NormalizedPoint(x: 0.2, y: 0.2)
        let c = NormalizedPoint(x: 0.3, y: 0.3)
        let d = NormalizedPoint(x: 0.4, y: 0.4)
        let e = NormalizedPoint(x: 0.5, y: 0.5)
        coalescer.offer(a)
        #expect(coalescer.takeForSend() == a)
        coalescer.offer(b)
        #expect(coalescer.takeForFlush() == b)
        // 生きている接続での取り消し: 未送信の C だけ捨て、未完了 2 件は保つ
        coalescer.offer(c)
        coalescer.discardPending()
        #expect(coalescer.pending == nil)
        #expect(coalescer.inFlightCount == 2)
        // 取り消しのあとに来た移動も、未完了が全部終わるまでは送らない
        coalescer.offer(d)
        #expect(coalescer.takeForSend() == nil)
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.sendCompleted() == d)
        #expect(coalescer.sendCompleted() == nil)
        // 余分な完了が来ても件数は負にならず、次の移動はそのまま送れる
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.inFlightCount == 0)
        coalescer.offer(e)
        #expect(coalescer.takeForSend() == e)
    }

    @Test func mouseMoveCoalescerResetDropsPending() {
        var coalescer = ViewerMouseMoveCoalescer()
        coalescer.offer(NormalizedPoint(x: 0.1, y: 0.1))
        #expect(coalescer.takeForSend() == NormalizedPoint(x: 0.1, y: 0.1))
        coalescer.offer(NormalizedPoint(x: 0.2, y: 0.2))
        coalescer.reset()
        #expect(coalescer.pending == nil)
        #expect(coalescer.inFlightCount == 0)
        #expect(coalescer.sendCompleted() == nil)
        #expect(coalescer.inFlightCount == 0)
        // 切断後の新しい移動はそのまま送れる
        coalescer.offer(NormalizedPoint(x: 0.3, y: 0.3))
        #expect(coalescer.takeForSend() == NormalizedPoint(x: 0.3, y: 0.3))
    }

    @Test func keyEquivalentDecisions() {
        let command: UInt64 = 0x100000 // NSEvent.ModifierFlags.command
        // 送信が有効なら ⌘W も ⌘Q も相手へ送る
        #expect(ViewerKeyEquivalentAction.decide(keyCode: 0x0D, rawFlags: command, captureEnabled: true, canSendInput: true, tapActive: true) == .forward)
        #expect(ViewerKeyEquivalentAction.decide(keyCode: 0x0C, rawFlags: command, captureEnabled: true, canSendInput: true, tapActive: true) == .forward)
        // 送信を止めている・送れないときの ⌘Q はウィンドウを閉じるだけ (Host を終了させない)
        #expect(ViewerKeyEquivalentAction.decide(keyCode: 0x0C, rawFlags: command, captureEnabled: false, canSendInput: true, tapActive: false) == .closeViewer)
        #expect(ViewerKeyEquivalentAction.decide(keyCode: 0x0C, rawFlags: command, captureEnabled: true, canSendInput: false, tapActive: true) == .closeViewer)
        // タップがないときは押下の直後に解放も送る (⌘Z ⌘Z の2回目を捨てない)
        #expect(ViewerKeyEquivalentAction.decide(keyCode: 0x06, rawFlags: command, captureEnabled: true, canSendInput: true, tapActive: false) == .forwardAndRelease)
        // それ以外は手元で処理する
        #expect(ViewerKeyEquivalentAction.decide(keyCode: 0x0D, rawFlags: command, captureEnabled: false, canSendInput: false, tapActive: false) == .passThrough)
    }

    @Test func pickerCommandQClosesPickerOnly() {
        let command: UInt64 = 0x100000
        let commandShift: UInt64 = 0x120000
        #expect(ViewerPickerKeyEquivalent.shouldClosePicker(keyCode: 0x0C, rawFlags: command))
        #expect(!ViewerPickerKeyEquivalent.shouldClosePicker(keyCode: 0x0C, rawFlags: commandShift))
        #expect(!ViewerPickerKeyEquivalent.shouldClosePicker(keyCode: 0x0D, rawFlags: command))
        #expect(!ViewerPickerKeyEquivalent.shouldClosePicker(keyCode: 0x0C, rawFlags: 0))
    }

    @Test func selfPeerAddressRefusal() {
        let identity = ViewerSelfIdentity(
            bonjourName: "書斎の Mac",
            names: ["書斎の Mac"],
            addresses: ["192.168.1.20", "fd00::20"],
            port: 39610
        )
        #expect(identity.refusalReason(forPeerAddress: "192.168.1.20", peerPort: 39610) != nil)
        #expect(identity.refusalReason(forPeerAddress: "::ffff:192.168.1.20", peerPort: 39610) != nil)
        #expect(identity.refusalReason(forPeerAddress: "fd00::20%en0", peerPort: 39610) != nil)
        #expect(identity.refusalReason(forPeerAddress: "127.0.0.1", peerPort: 39610) != nil)
        // 違うポートは別の Host の可能性があるので断らない
        #expect(identity.refusalReason(forPeerAddress: "192.168.1.20", peerPort: 39699) == nil)
        #expect(identity.refusalReason(forPeerAddress: "192.168.1.21", peerPort: 39610) == nil)
    }
}
