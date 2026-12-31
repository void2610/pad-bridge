import PadBridgeKit
import XCTest

@MainActor
final class RemoteInputTests: XCTestCase {
    private var app: XCUIApplication { XCUIApplication() }
    private var screen: XCUIElement { app.descendants(matching: .any)["remote-screen"] }
    private var mode: XCUIElement { app.buttons["touch-mode"] }
    private var more: XCUIElement { app.buttons["session-menu"] }
    private var dock: XCUIElement { app.scrollViews["running-apps"] }

    private func start(_ host: LoopbackHost, automatic: Bool = true, textSize: UIContentSizeCategory? = nil,
                       arguments: [String] = [], beforeConnect: (() -> Void)? = nil) throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let deadline = Date().addingTimeInterval(4)
        while host.address == nil, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let address = try XCTUnwrap(host.address)
        let app = self.app
        // 候補を 2 台にして、Bonjour で見つかった実機へ自動接続させない。
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-hostAddresses", "(\"\(address)\", \"127.0.0.1:1\")",
                               "-automaticKeyboard", automatic ? "YES" : "NO",
                               "-keepsInputVisible", "YES", "-playsMacAudio", "NO", "-phoneMoreSpace", "NO"]
        if beforeConnect == nil {
            app.launchArguments += ["-touchMode", "scroll", "-startInPhoneMode", "NO", "-savesBandwidth", "NO"]
        } else {
            app.launchArguments += ["-directTouchMode", "scroll"]
        }
        app.launchArguments += arguments
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize.rawValue] }
        app.launch()
        let button = app.buttons[address]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        beforeConnect?()
        button.tap()
        XCTAssertTrue(screen.waitForExistence(timeout: 5))
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        XCTAssertTrue(more.isHittable)
        let bounds = app.frame.insetBy(dx: -1, dy: -1)
        for button in [mode, more, app.buttons["remote-keyboard"]] {
            XCTAssertTrue(bounds.contains(button.frame), "ボタンが画面外です \(button.frame) / \(bounds)")
        }
    }

    private func openPanel() {
        more.tap()
        tap("操作パネル")
        XCTAssertTrue(app.buttons["choose-direct"].waitForExistence(timeout: 4))
    }

    @discardableResult
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    func testBackgroundIdleTimeoutWaitsForForeground() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6))
        XCTAssertTrue(waitUntil { host.events.contains(.releaseHeldInput) })
        host.clear()
        host.notify(.sessionIdleTimeout)
        XCTAssertFalse(waitUntil(timeout: 2) { host.controlConnections > 0 })
        app.activate()
        // 操作用の接続に届くカーソル通知の要求と、映像用の接続開始は順不同。
        let observe = ControlMessage.trackpad(displayID: 1, event: .observe(true))
        XCTAssertTrue(waitUntil { host.videoConnections == 1 && host.events.contains(observe) })
        XCTAssertEqual(host.controlConnections, 1)
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertEqual(host.events.filter { $0 == observe }.count, 1)
        XCTAssertEqual(host.cursorClicks, [host.cursorPosition])
    }

    func testSwitchDeviceRequiresCurrentConfirmation() throws {
        // 127.0.0.1 のテスト用 Host だけに接続する。実機には切り替え要求を送らない。
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        host.clear()
        host.markBusy(by: "Studio")
        host.disconnectControl()
        let change = app.buttons["switch-device"]
        let alert = app.alerts.firstMatch
        func requests() -> Int { host.events.filter { if case .takeOver = $0 { return true }; return false }.count }
        XCTAssertTrue(change.waitForExistence(timeout: 5))
        XCTAssertFalse(mode.exists)
        change.tap()
        XCTAssertTrue(alert.staticTexts["「Studio」の接続が切れます。"].waitForExistence(timeout: 4))
        alert.buttons["キャンセル"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 4))
        XCTAssertEqual(requests(), 0)
        change.tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 4))
        host.markBusy(by: "Office")
        XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
        XCTAssertEqual(requests(), 0)
        change.tap()
        XCTAssertTrue(alert.staticTexts["「Office」の接続が切れます。"].waitForExistence(timeout: 4))
        photo("confirm-device")
        alert.buttons["切り替える"].tap()
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        XCTAssertEqual(requests(), 1)
        XCTAssertTrue(waitUntil { host.videoConnections == 1 })
    }

    func testTrackpadWaitsForDisplayWhenVideoArrivesFirst() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        let old = ControlMessage.trackpad(displayID: 1, event: .observe(true))
        XCTAssertTrue(waitUntil { host.events.contains(old) })
        host.clear()
        host.disconnectControl(delayNextDisplays: true)
        XCTAssertTrue(waitUntil { host.videoConnections == 1 })
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        let checking = app.staticTexts["操作する画面を確認中…"]
        XCTAssertTrue(checking.waitForExistence(timeout: 4))
        _ = try field(in: photo("video-before-display"))
        // 表示先がまだ分からない間、端末側の座標で移動やクリックを代行しない。
        let point = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        point.tap()
        let early = host.events.filter {
            switch $0 {
            case .mouseMove, .mouseButton, .trackpad: true
            default: false
            }
        }
        XCTAssertEqual(early, [])
        let display = RemoteDisplay(id: 3, name: "After reconnect", placement: .main)
        host.notify(.displays([display], shownID: display.id))
        let observe = ControlMessage.trackpad(displayID: display.id, event: .observe(true))
        XCTAssertTrue(waitUntil { host.events.contains(observe) })
        XCTAssertTrue(checking.waitForNonExistence(timeout: 4))
        point.tap()
        XCTAssertEqual(host.cursorClicks, [host.cursorPosition])
        XCTAssertEqual(host.events.filter { $0 == observe }.count, 1)
        XCTAssertFalse(host.events.contains(old))
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { return true }; return false })
    }

    func testShortAndLongAppSwitchesKeepOneControlConnection() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let center = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // 戻ってからもしばらく経って音声出力の起動が失敗する場合がある。
        // 長く離れた後も同じプロセス・接続で短い往復と入力を続ける。
        for seconds: TimeInterval in [0.3, 0.3, 6, 0.3, 0.3] {
            host.clear()
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6))
            XCTAssertTrue(waitUntil { host.events.contains(.releaseHeldInput) })
            XCTAssertFalse(waitUntil(timeout: seconds) { host.videoConnections > 0 })
            app.activate()
            XCTAssertTrue(waitUntil { host.videoConnections == 1 })
            XCTAssertTrue(mode.wait(for: \.isHittable, toEqual: true, timeout: 4))
            XCTAssertTrue(app.buttons["Safari"].isHittable)
            center.tap()
            XCTAssertEqual(host.controlConnections, 0)
            XCTAssertEqual(host.events.compactMap { event -> Bool? in
                if case let .mouseButton(.left, down, _) = event { return down }
                return nil
            }, [true, false])
        }
    }

    func testBackgroundNetworkLossResumesVideoOnlyInForeground() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6))
        XCTAssertTrue(waitUntil { host.events.contains(.releaseHeldInput) })
        host.clear()
        host.disconnectControl()
        // 通常の回線断では操作用の接続だけ維持する。映像と画面生成は前面に戻ってから。
        XCTAssertTrue(waitUntil { host.controlConnections == 1 })
        XCTAssertFalse(waitUntil(timeout: 1) { host.videoConnections > 0 || !host.canvases.isEmpty })
        app.activate()
        XCTAssertTrue(waitUntil { host.videoConnections == 1 && !host.canvases.isEmpty })
        XCTAssertTrue(app.buttons["Safari"].waitForExistence(timeout: 5))
        XCTAssertEqual(host.controlConnections, 1)
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertEqual(host.events.filter { if case .mouseButton = $0 { true } else { false } }.count, 2)
    }

    func testPhoneReconnectResetsInputAndRestoresDock() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        mode.tap()
        tap("remote-keyboard")
        let dismiss = app.buttons["keyboard-dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        tap("⌃")
        host.clear()
        host.disconnectControl()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        XCTAssertTrue(waitUntil { host.videoConnections == 1 && !host.canvases.isEmpty })
        XCTAssertTrue(app.buttons["Safari"].waitForExistence(timeout: 5))
        XCTAssertEqual(host.controlConnections, 1)
        XCTAssertTrue(host.events.contains(.observeTextFocus(true)))
        XCTAssertEqual(host.events.filter { $0 == .trackpad(displayID: 2, event: .observe(true)) }.count, 1)
        app.buttons["Safari"].tap()
        XCTAssertTrue(host.events.contains(.phoneDock(.activate(id: "test.Safari"))))
        host.moveMouse(to: NormalizedPoint(x: 0.45, y: 0.8), display: 2)
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.45)).tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        checkTypingAndTab(host)
    }

    /// 復帰後、バーのキーだけが届いて本文の先頭が欠ける場合も検出する。
    private func checkTypingAndTab(_ host: LoopbackHost) {
        dismissQuickPathIfNeeded()
        let text = "nihongo pad bridge kana"
        app.typeText(text)
        tap("⇥")
        let input = host.events.filter { event in
            switch event {
            case .key, .insertText: true
            default: false
            }
        }
        XCTAssertEqual(input, RemoteKeys.typed(text) + RemoteKeys.tap(usage: RemoteKeys.tab))
    }

    func testOldFocusReplyCannotConsumeTheNextClick() throws {
        let host = try LoopbackHost(tracksCursor: true, numbersClicks: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let dismiss = app.buttons["keyboard-dismiss"]
        let above = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let field = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        host.delayNextFocus()
        field.tap()
        host.queueOldReply(.editableFocus(true))
        above.tap()
        XCTAssertFalse(dismiss.waitForExistence(timeout: 1))
        host.delayNextFocus()
        above.tap()
        host.queueOldReply(.editableFocus(false))
        field.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))

        mode.tap()
        let pos = NormalizedPoint(x: 0.45, y: 0.8)
        host.moveMouse(to: NormalizedPoint(x: 0.5, y: 0.3), display: 2)
        host.queueOldReply(.trackpad(displayID: 2, event: .focus(pos)))
        field.tap()
        XCTAssertFalse(dismiss.waitForExistence(timeout: 1))
        host.moveMouse(to: pos, display: 2)
        host.queueOldReply(.trackpad(displayID: 2, event: .focus(nil)))
        above.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        let numbers = host.events.compactMap { if case let .textFocusSequence(n) = $0 { n } else { nil } }
        XCTAssertEqual(numbers, [1, 2, 3, 4, 5, 6])
    }

    func testOpeningSessionMenuCancelsDelayedKeyboard() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let field = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        host.delayNextFocus()
        field.tap()
        XCTAssertTrue(host.events.contains { if case .mouseButton(.left, false, _) = $0 { true } else { false } })
        more.tap()
        let searchAction = app.buttons["アプリを検索"]
        XCTAssertTrue(searchAction.waitForExistence(timeout: 4))
        host.notify(.editableFocus(true))
        XCTAssertFalse(app.buttons["keyboard-dismiss"].waitForExistence(timeout: 1))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertTrue(searchAction.isHittable)
        searchAction.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        search.typeText("Notes")
        XCTAssertEqual(search.value as? String, "Notes")
        XCTAssertFalse(host.events.contains { if case .key = $0 { return true }; return false })
    }

    func testAppSearchKeepsFocusWhenMacRepliesLate() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let field = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let remoteKeys = app.buttons["keyboard-dismiss"]
        host.delayNextFocus()
        field.tap()
        XCTAssertTrue(host.events.contains { if case .mouseButton(.left, false, _) = $0 { true } else { false } })
        openApps()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        host.notify(.editableFocus(true))
        XCTAssertFalse(remoteKeys.waitForExistence(timeout: 1))
        search.typeText("Mail")
        XCTAssertEqual(search.value as? String, "Mail")
        tap("app-search-close")
        XCTAssertTrue(search.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertFalse(host.events.contains { if case .key = $0 { return true }; return false })
        field.tap()
        XCTAssertTrue(remoteKeys.waitForExistence(timeout: 4))
        tap("keyboard-dismiss")
    }

    func testDockChangeCancelsDelayedKeyboard() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let dismiss = app.buttons["keyboard-dismiss"]
        host.delayNextFocus()
        let field = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        field.tap()
        XCTAssertTrue(host.events.contains { if case .mouseButton(.left, false, _) = $0 { true } else { false } })
        XCTAssertFalse(host.events.contains { if case .textFocusSequence = $0 { true } else { false } })
        host.switchApp(to: "Safari")
        XCTAssertTrue(app.buttons["Safari"].wait(for: \.isSelected, toEqual: true, timeout: 4))
        host.notify(.editableFocus(true))
        XCTAssertFalse(dismiss.waitForExistence(timeout: 1))
        field.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        field.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
    }

    func testPhoneCanvasMatchesSettledLayoutAndRecovers() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop(); XCUIDevice.shared.orientation = .portrait }
        try start(host)
        enterPhoneMode()
        XCTAssertEqual(host.canvases.count, 1, "\(host.canvases)")
        let original = try XCTUnwrap(host.canvases.first)
        let initialFrame = screen.frame
        XCTAssertEqual(original, PhoneCanvas(viewport: initialFrame.size, moreSpace: false))
        host.clear()
        host.ignoreCanvases(1)
        XCUIDevice.shared.orientation = .landscapeLeft
        // orientation の通知時点では UIKit が回転前の frame を返すことがある。
        XCTAssertTrue(waitUntil(timeout: 9) { host.canvases.count >= 2 })
        let landscape = try XCTUnwrap(PhoneCanvas(viewport: screen.frame.size, moreSpace: false))
        XCTAssertGreaterThan(landscape.width, landscape.height)
        XCTAssertEqual(host.canvases, [landscape, landscape])
        XCTAssertTrue(dock.waitForExistence(timeout: 4))
        host.clear()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil { host.canvases == [original] }, "\(original) → \(host.canvases)")
        XCTAssertTrue(dock.waitForExistence(timeout: 4))
        XCTAssertEqual(screen.frame, initialFrame)
        let area = try field(in: photo("restored-portrait"))
        XCTAssertGreaterThan(area.width, screen.frame.width * 0.7)
    }

    func testUnansweredCanvasFallsBackAndAllowsRetry() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        host.ignoreCanvases(2)
        more.tap()
        tap("スマホモード")
        XCTAssertTrue(waitUntil { !host.canvases.isEmpty })
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
        XCTAssertTrue(waitUntil(timeout: 12) { host.events.contains(.phoneDisplay(nil)) })
        XCTAssertEqual(host.canvases.count, 2)
        XCTAssertEqual(host.controlConnections, 1)
        enterPhoneMode()
        XCTAssertEqual(host.canvases.count, 3)
    }

    func testReconnectIfWelcomeNeverArrives() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        host.clear()
        host.disconnectControl(skipNextWelcome: true)
        XCTAssertTrue(waitUntil(timeout: 12) { host.videoConnections == 1 })
        XCTAssertEqual(host.controlConnections, 2)
        XCTAssertTrue(host.events.contains(.observeTextFocus(true)))
    }

    func testLandscapeSwitchWaitsForPhoneAndMirrorImages() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop(); XCUIDevice.shared.orientation = .portrait }
        try start(host)
        XCUIDevice.shared.orientation = .landscapeLeft
        // ミラーと専用画面が両方とも横長なら、向きだけでは新しい映像かどうか分からない。
        for enter in [true, false] {
            host.clear()
            host.stallVideoUntilReconnect()
            if enter {
                enterPhoneMode()
                XCTAssertTrue(host.canvases.contains { $0.width > $0.height })
            } else {
                more.tap()
                tap("スマホモード")
                XCTAssertTrue(waitUntil { host.events.contains(.phoneDisplay(nil)) })
            }
            let center = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            center.tap()
            XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
            XCTAssertTrue(waitUntil(timeout: 9) { host.videoConnections == 1 })
            XCTAssertEqual(host.controlConnections, 0)
            center.tap()
            XCTAssertEqual(host.events.filter { if case .mouseButton = $0 { true } else { false } }.count, 2)
        }
    }

    func testRotationWaitsForLandscapeVideoAndRecovers() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop(); XCUIDevice.shared.orientation = .portrait }
        try start(host)
        enterPhoneMode()
        host.clear()
        host.stallVideoUntilReconnect()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(waitUntil { host.canvases.contains { $0.width > $0.height } })
        let center = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
        let recovering = app.staticTexts["映像を再取得中…"]
        XCTAssertTrue(recovering.waitForExistence(timeout: 5))
        XCTAssertTrue(waitUntil(timeout: 9) { host.videoConnections == 1 })
        XCTAssertTrue(recovering.waitForNonExistence(timeout: 4))
        XCTAssertTrue(host.events.contains(.requestKeyFrame))
        XCTAssertEqual(host.controlConnections, 0)
        center.tap()
        XCTAssertEqual(host.events.filter { if case .mouseButton(.left, _, _) = $0 { true } else { false } }.count, 2)
    }

    func testVideoNeedsFrameBeforeAcceptingClicks() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        XCTAssertTrue(waitUntil { host.videoConnections == 1 })
        host.clear()
        host.disconnectVideo()
        XCTAssertTrue(waitUntil { host.videoConnections == 1 })
        let center = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
        XCTAssertTrue(waitUntil(timeout: 9) { host.videoConnections == 2 || host.events.contains(.requestKeyFrame) })
        XCTAssertEqual(host.controlConnections, 0)
        center.tap()
        XCTAssertEqual(host.events.filter { if case .mouseButton(.left, _, _) = $0 { true } else { false } }.count, 2)
    }

    func testPointerAndDirectTouch() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        let a = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.48))
        let b = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.46))
        host.clear()
        a.tap()
        b.tap()
        let positions = host.events.compactMap { event -> NormalizedPoint? in
            if case let .mouseButton(.left, false, point) = event { return point }
            return nil
        }
        XCTAssertEqual(positions.count, 2)
        for point in positions {
            XCTAssertEqual(point.x, 0.5, accuracy: 0.00001)
            XCTAssertEqual(point.y, 0.5, accuracy: 0.00001)
        }
        mode.tap()
        host.clear()
        a.tap()
        let press = try XCTUnwrap(host.events.first(where: { if case .mouseButton = $0 { true } else { false } }))
        guard case let .mouseButton(_, _, point) = press else { return XCTFail() }
        XCTAssertEqual(point.x, 0.2, accuracy: 0.02)
    }

    func testClickAtLiveCursorAndReturnToDirectTouch() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        let left = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
        let right = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.49))
        mode.tap()
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(true))))
        host.clear()
        right.tap()
        let initial = NormalizedPoint(x: 0.21, y: 0.37)
        XCTAssertEqual(host.cursorClicks, [initial])
        left.press(forDuration: 0.08, thenDragTo: right)
        let moved = host.cursorPosition
        XCTAssertGreaterThan(moved.x, initial.x + 0.3)
        left.tap()
        XCTAssertEqual(host.cursorClicks, [initial, moved])
        let external = NormalizedPoint(x: 0.3, y: 0.8)
        host.moveMouse(to: external)
        try checkPointerRing(at: external)
        right.tap()
        XCTAssertEqual(host.cursorClicks, [initial, moved, external])
        XCTAssertFalse(host.events.contains {
            switch $0 {
            case .mouseMove, .mouseButton: true
            default: false
            }
        })
        let dismiss = app.buttons["keyboard-dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        mode.tap()
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(false))))
        host.clear()
        right.tap()
        let position = try XCTUnwrap(host.events.compactMap { event -> NormalizedPoint? in
            if case let .mouseButton(.left, false, point) = event { return point }
            return nil
        }.last)
        XCTAssertEqual(position.x, 0.82, accuracy: 0.02)
    }

    /// ミラー映像は 320 × 200。テスト用 Host が動かした位置にリング自体が描かれることも確認する。
    private func checkPointerRing(at point: NormalizedPoint) throws {
        let frame = screen.frame
        let expected = CGPoint(x: frame.minX + frame.width * point.x, y: frame.midY + frame.width * (200.0 / 320.0) * (point.y - 0.5))
        let deadline = Date().addingTimeInterval(2)
        repeat {
            let shot = XCUIScreen.main.screenshot()
            let image = shot.image
            let crop = CGRect(x: expected.x - 15, y: expected.y - 15, width: 30, height: 30)
                .applying(CGAffineTransform(scaleX: image.scale, y: image.scale))
            let region = try XCTUnwrap(image.cgImage?.cropping(to: crop))
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 30, height: 30, bitsPerComponent: 8, bytesPerRow: 120,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(region, in: CGRect(x: 0, y: 0, width: 30, height: 30))
            let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
            let cyan = stride(from: 0, to: 3600, by: 4).filter { pixels[$0] < 140 && pixels[$0 + 1] > 130 && pixels[$0 + 2] > 208 }
            if cyan.count > 45 {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = "trackpad"
                attachment.lifetime = .keepAlways
                add(attachment)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        XCTFail("接続先のカーソルの位置にリングが見つかりません")
    }

    func testBackgroundAndReturnToTrackpad() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        host.clear()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 6))
        let untilRelease = Date().addingTimeInterval(3)
        while !host.events.contains(.releaseHeldInput), Date() < untilRelease {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(host.events.contains(.releaseHeldInput))
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(false))))
        host.clear()
        app.activate()
        XCTAssertTrue(mode.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(true))))
        func videoResumed() -> Bool {
            host.events.contains { if case .hello(.video, _, _, _) = $0 { true } else { false } }
        }
        let untilVideo = Date().addingTimeInterval(4)
        while !videoResumed(), Date() < untilVideo { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(videoResumed())
        let target = NormalizedPoint(x: 0.68, y: 0.4)
        host.moveMouse(to: target)
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.49)).tap()
        XCTAssertEqual(host.cursorClicks, [target])
    }

    func testLiveCursorDragInterruptedByDisplayChange() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        host.clear()
        host.switchDisplayDuringNextDrag()
        let start = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        let end = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5))
        start.press(forDuration: 0.7, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        XCTAssertEqual(host.events.compactMap { event -> Bool? in
            if case let .trackpad(_, .button(.left, down, _)) = event { return down }
            return nil
        }, [true, false])
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(false))))
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 3, event: .observe(true))))
        XCTAssertFalse(host.events.contains { if case .trackpad(3, .motion) = $0 { true } else { false } })
        XCTAssertFalse(app.buttons["keyboard-dismiss"].exists)
    }

    private func setSwitch(_ name: String, on: Bool) {
        let toggle = app.switches[name].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 4), name)
        let expected = on ? "1" : "0"
        // 前の試行で設定が残った場合も、意図した値になってから次の操作へ進む。
        if toggle.value as? String != expected {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        }
        XCTAssertTrue(waitUntil { toggle.value as? String == expected }, name)
    }

    func testControlPanelAndPinnedShortcuts() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        openPanel()
        tap("choose-trackpad")
        photo("controls")
        // 幅広のシートで最初の 5 個が横に並び、最後の 1 個だけが下段に残らないこと。
        let tabKey = app.buttons["action-tab"]
        let switcher = app.buttons["action-switchApp"]
        XCTAssertEqual(tabKey.frame.midX, switcher.frame.midX, accuracy: 1)
        XCTAssertGreaterThan(switcher.frame.minY, tabKey.frame.maxY)
        setSwitch("toggle-pinned", on: true)
        tap("panel-done")
        let undo = app.buttons["pinned-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        XCTAssertGreaterThanOrEqual(undo.frame.minY, screen.frame.maxY - 1)
        photo("bar")
        let leading = app.buttons["pinned-escape"]
        let tab = app.buttons["pinned-tab"]
        XCTAssertTrue(leading.isHittable && tab.isHittable)
        XCTAssertEqual(leading.frame.width, undo.frame.width, accuracy: 1)
        XCTAssertGreaterThanOrEqual(undo.frame.height, 44)
        XCTAssertLessThanOrEqual(undo.frame.maxX, app.buttons["hide-pinned"].frame.minX)
        host.clear()
        undo.tap()
        XCTAssertTrue(host.events.contains(.key(usage: 0x1D, isDown: true, modifiers: .command)))
        XCTAssertTrue(undo.isHittable)
        tap("hide-pinned")
        XCTAssertTrue(undo.waitForNonExistence(timeout: 4))
        openPanel()
        tap("choose-direct")
        tap("shortcut-group-edit")
        let copy = app.buttons["action-copy"]
        reveal(copy)
        copy.tap()
        XCTAssertTrue(app.descendants(matching: .any)["panel-done"].firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertTrue(host.events.contains(.key(usage: 0x06, isDown: true, modifiers: .command)))
        XCTAssertNotEqual(mode.value as? String, "トラックパッド")
    }

    private func reveal(_ element: XCUIElement) {
        // iPad の接続前は、設定シートの背後にある接続先一覧も検索結果に含まれる。
        guard let list = app.collectionViews.allElementsBoundByIndex.first(where: \.isHittable) else {
            return XCTFail("操作パネルの一覧が見つかりません")
        }
        // 大きな文字では、行の端だけ見えている状態から勢いよく払うと行を飛び越す。
        // 一部が見えたら小さくゆっくり動かし、上端を通り過ぎた場合には逆に戻す。
        let visible = list.frame.intersection(app.frame)
        for _ in 0 ..< 8 {
            let frame = element.exists ? element.frame : .null
            if !frame.isEmpty, visible.contains(frame), element.isHittable { return }
            let near = frame.intersects(visible)
            let direction: CGFloat = !frame.isEmpty && frame.midY < visible.midY ? -1 : 1
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5 + direction * (near ? 0.18 : 0.28)))
            let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: near ? 0.5 : 0.5 - direction * 0.22))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: near ? .slow : .default, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(element.isHittable && visible.contains(element.frame))
    }

    func testConnectWithSelectedDisplayFromAddressEditor() throws {
        let host = try LoopbackHost()
        let app = self.app
        defer { app.terminate(); host.stop() }
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil { host.address != nil })
        let address = try XCTUnwrap(host.address)
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-hostAddresses", "()", "-autoConnect", "NO", "-playsMacAudio", "NO"]
        app.launch()
        let picker = app.segmentedControls["initial-display"]
        XCTAssertTrue(picker.waitForExistence(timeout: 4))
        let phone = picker.buttons["スマホモード"]
        if !phone.isHittable { reveal(picker) }
        phone.tap()
        XCTAssertTrue(phone.isSelected)
        tap("add-address")
        let field = app.textFields["host-address"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        field.typeText(address)
        tap("connect-address")
        XCTAssertTrue(dock.waitForExistence(timeout: 6))
        XCTAssertTrue(waitUntil { host.canvases.count == 1 })
        XCTAssertEqual(host.controlConnections, 1)
        more.tap()
        tap("切断")
        XCTAssertTrue(app.buttons[address].waitForExistence(timeout: 4))
        XCTAssertFalse(screen.exists)
        XCTAssertTrue(phone.isSelected)
        picker.buttons["ミラーリング"].tap()
        XCTAssertFalse(phone.isSelected)
    }

    func testSaveEditAndCancelConnection() throws {
        continueAfterFailure = false
        let app = self.app
        defer { app.terminate() }
        XCUIDevice.shared.orientation = .portrait
        // 初回だけ従来形式の保存アドレスを渡す。再起動時はアプリが保存した値を読む。
        let base = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP", "-autoConnect", "NO"]
        app.launchArguments = base + ["-hostAddresses", "(\"127.0.0.1:1\")"]
        app.launch()
        let add = app.buttons["add-address"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["127.0.0.1:1"].exists)
        let display = app.segmentedControls["initial-display"]
        let phone = display.buttons["スマホモード"]
        if !phone.isHittable { reveal(display) }
        phone.tap()
        XCTAssertTrue(phone.isSelected)
        display.buttons["ミラーリング"].tap()
        XCTAssertTrue(display.buttons["ミラーリング"].isSelected)
        add.tap()
        let field = app.textFields["host-address"]
        let save = app.buttons["save-address"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        XCTAssertFalse(save.isEnabled)
        field.typeText("127.0.0.1:0")
        XCTAssertFalse(save.isEnabled)
        photo("invalid-address")
        field.typeText(XCUIKeyboardKey.delete.rawValue + "1")
        XCTAssertFalse(save.isEnabled)
        field.typeText("1")
        XCTAssertTrue(save.isEnabled)
        let nickname = app.textFields["host-nickname"]
        nickname.tap()
        nickname.typeText("Studio")
        save.tap()
        XCTAssertTrue(app.buttons["Studio"].waitForExistence(timeout: 4))
        XCTAssertFalse(screen.exists)
        app.terminate()
        app.launchArguments = base
        app.launch()
        let edit = app.buttons["Studio を編集"]
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        edit.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "127.0.0.1:11")
        XCTAssertEqual(nickname.value as? String, "Studio")
        photo("edit-address")
        nickname.tap()
        nickname.typeText(" Mac")
        save.tap()
        XCTAssertTrue(app.buttons["Studio Mac"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Studio"].exists)
        app.buttons["Studio Mac"].tap()
        let cancel = app.buttons["cancel-connection"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 4))
        XCTAssertFalse(mode.exists)
        photo("connecting")
        cancel.tap()
        XCTAssertTrue(add.waitForExistence(timeout: 4))
        XCTAssertFalse(screen.exists)
    }

    func testLargeTextModeSelection() throws {
        continueAfterFailure = false
        let app = self.app
        defer { app.terminate() }
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP",
                               "-hostAddresses", "()", "-autoConnect", "NO",
                               "-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityMedium.rawValue]
        app.launch()
        tap("connection-settings")
        let direct = app.buttons["choose-direct"]
        let pad = app.buttons["choose-trackpad"]
        XCTAssertTrue(pad.waitForExistence(timeout: 5))
        photo("large-text")
        XCTAssertGreaterThanOrEqual(pad.frame.minY, direct.frame.maxY)
        pad.tap()
        XCTAssertTrue(pad.isSelected)
        direct.tap()
        XCTAssertTrue(direct.isSelected)
        tap("panel-done")
    }

    func testSavedSettingsBeforeConnecting() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host, beforeConnect: {
            self.tap("connection-settings")
            self.tap("choose-trackpad")
            self.reveal(self.app.switches["start-in-phone-mode"].firstMatch)
            self.setSwitch("start-in-phone-mode", on: true)
            self.setSwitch("limit-fps", on: true)
            self.photo("preferences")
            self.tap("panel-done")
        })
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        XCTAssertTrue(dock.waitForExistence(timeout: 5))
        let initial = try XCTUnwrap(PhoneCanvas(viewport: screen.frame.size, moreSpace: false))
        XCTAssertEqual(host.canvases, [initial])
        XCTAssertTrue(host.events.contains(.videoFrameRate(30)))
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 2, event: .observe(true))))
        openPanel()
        tap("choose-direct")
        app.segmentedControls.buttons["設定"].tap()
        reveal(app.switches["start-in-phone-mode"].firstMatch)
        setSwitch("start-in-phone-mode", on: false)
        setSwitch("limit-fps", on: false)
        tap("panel-done")
        XCTAssertEqual(mode.value as? String, "直接タップ・スクロール")
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 2, event: .observe(false))))
    }

    func testCustomizeBarAndKeyboardPanel() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        tap("remote-keyboard")
        tap("keyboard-edit")
        tap("操作パネルを開く")
        XCTAssertTrue(app.descendants(matching: .any)["panel-done"].firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["keyboard-dismiss"].waitForNonExistence(timeout: 4))
        app.segmentedControls.buttons["固定バー"].tap()
        reveal(app.buttons["reset-pinned"])
        tap("reset-pinned")
        let pin = app.buttons["pin-shiftTab"]
        reveal(pin)
        pin.tap()
        XCTAssertTrue(pin.isSelected)
        photo("customize")
        tap("panel-done")
        let item = app.buttons["pinned-shiftTab"]
        XCTAssertTrue(item.waitForExistence(timeout: 4))
        if !item.isHittable { app.buttons["pinned-undo"].swipeLeft(velocity: .fast) }
        XCTAssertTrue(item.isHittable)
        XCTAssertLessThanOrEqual(item.frame.maxX, app.buttons["hide-pinned"].frame.minX + 1)
        host.clear()
        item.tap()
        XCTAssertTrue(host.events.contains(.key(usage: RemoteKeys.tab, isDown: true, modifiers: .shift)))
        tap("hide-pinned")
        openPanel()
        app.segmentedControls.buttons["固定バー"].tap()
        reveal(app.buttons["reset-pinned"])
        tap("reset-pinned")
        app.segmentedControls.buttons["操作"].tap()
        tap("shortcut-group-browser")
        XCTAssertTrue(app.buttons["action-reload"].waitForExistence(timeout: 3))
        tap("shortcut-group-navigation")
        XCTAssertTrue(app.buttons["action-home"].waitForExistence(timeout: 3))
        tap("shortcut-group-apps")
        let overview = app.buttons["action-overview"]
        reveal(overview)
        photo("window-actions")
        overview.tap()
        XCTAssertTrue(host.events.contains(.desktopSwipe(.up)))
        XCTAssertTrue(app.descendants(matching: .any)["panel-done"].firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertFalse(item.exists)
    }

    func testReorderAndReusePinnedKeys() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        openPanel()
        app.segmentedControls.buttons["固定バー"].tap()
        tap("reset-pinned")
        setSwitch("show-pinned", on: true)
        tap("reorder-pinned")
        let navigation = app.navigationBars["並べ替え"]
        XCTAssertTrue(navigation.waitForExistence(timeout: 4))
        let esc = app.cells.containing(.staticText, identifier: "Esc").firstMatch
        let tab = app.cells.containing(.staticText, identifier: "Tab").firstMatch
        photo("reorder")
        XCTAssertTrue(esc.waitForExistence(timeout: 4))
        XCTAssertTrue(tab.exists)
        XCTAssertLessThan(esc.frame.minY, tab.frame.minY)
        let top = esc.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.15)).withOffset(CGVector(dx: -24, dy: 0))
        let handle = tab.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -24, dy: 0))
        handle.press(forDuration: 0.5, thenDragTo: top, withVelocity: .slow, thenHoldForDuration: 0.4)
        XCTAssertTrue(waitUntil { tab.frame.minY < esc.frame.minY })
        navigation.buttons.firstMatch.tap()
        tap("panel-done")
        let first = app.buttons["pinned-tab"]
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        XCTAssertLessThan(first.frame.minX, app.buttons["pinned-escape"].frame.minX)
        host.clear()
        first.tap()
        XCTAssertEqual(host.events.filter { if case .key = $0 { return true }; return false }, RemoteKeys.tap(usage: RemoteKeys.tab))
        tap("hide-pinned")
        openPanel()
        app.segmentedControls.buttons["固定バー"].tap()
        tap("reset-pinned")
        tap("panel-done")
    }

    func testTrackpadOutsideAndSecondaryClick() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        screen.twoFingerTap()
        let buttons = host.events.compactMap { event -> Bool? in
            if case let .trackpad(1, .button(.right, down, _)) = event { return down }
            return nil
        }
        XCTAssertEqual(buttons, [true, false])
        XCTAssertTrue(host.cursorClicks.isEmpty)
        host.notify(.trackpad(displayID: 1, event: .outsideView))
        XCTAssertTrue(app.staticTexts["カーソルが画面外です。指を滑らせると戻ります。"].waitForExistence(timeout: 3))
        host.notify(.macScreenLocked(true))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "ロックされています")).firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(mode.exists)
        XCTAssertFalse(app.buttons["remote-keyboard"].exists)
        photo("locked")
        host.clear()
        host.notify(.macScreenLocked(false))
        XCTAssertTrue(mode.wait(for: \.isHittable, toEqual: true, timeout: 4))
        screen.tap()
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(true))))
        XCTAssertEqual(host.cursorClicks, [host.cursorPosition])
    }

    func testSettingsAndScrollDirection() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        let a = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.52))
        let b = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.42))
        func scroll() throws -> Double {
            host.clear()
            a.press(forDuration: 0.08, thenDragTo: b)
            return try XCTUnwrap(host.events.compactMap { event -> Double? in
                if case let .scroll(_, dy) = event, dy != 0 { return dy }
                return nil
            }.first)
        }
        // 失敗した試行の設定が端末に残っていても、毎回標準の向き・速さから比べる。
        openPanel()
        app.segmentedControls.buttons["設定"].tap()
        reveal(app.buttons["reset-speeds"])
        tap("reset-speeds")
        tap("panel-done")
        let normal = try scroll()
        openPanel()
        app.segmentedControls.buttons["設定"].tap()
        let slider = app.sliders["trackpad-speed"]
        XCTAssertTrue(slider.waitForExistence(timeout: 4))
        let original = slider.value as? String
        slider.adjust(toNormalizedSliderPosition: 0.8)
        XCTAssertNotEqual(slider.value as? String, original)
        setSwitch("flip-scroll", on: true)
        photo("settings")
        tap("panel-done")
        XCTAssertLessThan(try scroll() * normal, 0)
        openPanel()
        app.segmentedControls.buttons["設定"].tap()
        XCTAssertNotEqual(slider.value as? String, original)
        reveal(app.buttons["reset-speeds"])
        tap("reset-speeds")
        if !slider.exists || !slider.isHittable { app.collectionViews.firstMatch.swipeDown() }
        XCTAssertEqual(slider.value as? String, original)
        tap("panel-done")
        XCTAssertGreaterThan(try scroll() * normal, 0)
    }

    private func tap(_ name: String) {
        let element = app.descendants(matching: .any)[name].firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 4), name)
        if name.hasPrefix("keyboard-") { dismissQuickPathIfNeeded() }
        element.tap()
    }

    // 新規シミュレーターでキーボードを遮る QuickPath 初回案内だけを閉じる。
    private func dismissQuickPathIfNeeded() {
        let button = app.buttons["Continue"]
        guard button.exists,
              app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "sliding your finger")).firstMatch.exists
        else { return }
        // キーボードの切り替え中は、案内が一瞬だけ現れて位置が決まる前に消えることもある。
        if button.wait(for: \.isHittable, toEqual: true, timeout: 2) {
            button.tap()
        }
        XCTAssertTrue(button.waitForNonExistence(timeout: 4))
    }

    @discardableResult private func photo(_ name: String) -> UIImage {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return screenshot.image
    }

    /// 実際にデコード・描画された入力欄の範囲をポイントで測る。レイアウト計算が正しくても
    /// 映像そのものが欠けたり縮小されたりする不具合を検出する。
    private func field(in image: UIImage) throws -> CGRect {
        let width = Int(image.size.width), height = Int(image.size.height)
        let rgba = CGImageAlphaInfo.premultipliedLast.rawValue
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: rgba))
        context.draw(try XCTUnwrap(image.cgImage), in: CGRect(origin: .zero, size: image.size))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var bounds = CGRect.null
        for y in 0 ..< height {
            let row = pixels.advanced(by: y * width * 4)
            func green(_ x: Int) -> Bool {
                row[x*4] < 120 && row[x*4+1] > 165 && row[x*4+2] > 120 && row[x*4+2] < 205
            }
            guard green(width / 2), let start = (0 ..< width).first(where: green),
                  let end = (0 ..< width).last(where: green), end - start > width / 4 else { continue }
            bounds = bounds.union(CGRect(x: start, y: y, width: end - start + 1, height: 1))
        }
        XCTAssertFalse(bounds.isNull)
        return bounds
    }

    private func enterPhoneMode() {
        more.tap()
        tap("スマホモード")
        XCTAssertTrue(dock.waitForExistence(timeout: 4))
        XCTAssertTrue(dock.isHittable)
        let keyboard = app.buttons["remote-keyboard"]
        let actions = [keyboard, mode, more]
        let bounds = app.frame.insetBy(dx: -1, dy: -1)
        for action in actions {
            XCTAssertTrue(action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.width, 44)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertTrue(bounds.contains(action.frame))
            XCTAssertFalse(screen.frame.insetBy(dx: 1, dy: 1).intersects(action.frame))
            XCTAssertFalse(dock.frame.insetBy(dx: 1, dy: 1).intersects(action.frame))
        }
        XCTAssertGreaterThanOrEqual(more.frame.minY, screen.frame.maxY - 1)
        if keyboard.frame.maxY <= screen.frame.minY + 1 {
            XCTAssertLessThanOrEqual(mode.frame.maxY, screen.frame.minY + 1)
            XCTAssertLessThanOrEqual(keyboard.frame.maxX, bounds.midX - 78)
            XCTAssertGreaterThanOrEqual(mode.frame.minX, bounds.midX + 78)
        } else {
            XCTAssertGreaterThanOrEqual(keyboard.frame.minY, screen.frame.maxY - 1)
            XCTAssertGreaterThanOrEqual(mode.frame.minY, screen.frame.maxY - 1)
            XCTAssertLessThanOrEqual(mode.frame.maxX, more.frame.minX + 1)
        }
        XCTAssertLessThanOrEqual(keyboard.frame.maxX, mode.frame.minX + 1)
    }

    private func openApps() {
        more.tap()
        tap("アプリを検索")
    }

    func testCompactDockKeepsOnlyPrimaryControlsAfterRotation() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop(); XCUIDevice.shared.orientation = .portrait }
        try start(host, arguments: ["-showPinnedActions", "NO", "-showMicrophoneControl", "YES"])
        let mic = app.buttons["Typeless"]
        let keyboard = app.buttons["remote-keyboard"]
        let actions = [mic, keyboard, mode, more]
        XCTAssertTrue(mic.waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons.allElementsBoundByIndex.filter(\.isHittable).count, 5)
        enterPhoneMode()
        host.clear()

        func checkDock(_ name: String) throws {
            XCTAssertTrue(dock.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertTrue(app.buttons["Finder"].wait(for: \.isSelected, toEqual: true, timeout: 4))
            let video = screen.frame
            let strip = dock.frame
            let above = video.minY >= 48 && video.height > video.width
            let slots = above || video.width >= 480 ? 3 : 2
            let expected = Array(["Finder", "Safari", "Notes"].prefix(slots))
            // 枠外のアプリも isHittable になるので、余白は描画と実際のタップでも確かめる。
            let apps = dock.buttons.allElementsBoundByIndex
            let names = Set(apps.map(\.label))
            let controls = app.buttons.allElementsBoundByIndex.filter { $0.isHittable && !names.contains($0.label) }
            XCTAssertEqual(controls.map(\.label).sorted(), actions.map(\.label).sorted(), name)
            XCTAssertEqual(controls.filter { $0.frame.midY > video.maxY }.count, above ? 2 : 4, name)
            let icons = apps.filter {
                $0.frame.intersects(strip.insetBy(dx: 1, dy: 1))
            }
            XCTAssertEqual(icons.map(\.label), expected, name)
            for icon in icons {
                XCTAssertTrue(strip.insetBy(dx: -1, dy: -1).contains(icon.frame))
            }
            let image = photo(name)
            let gap = CGRect(x: strip.maxX, y: mic.frame.minY, width: mic.frame.minX - strip.maxX, height: 44)
            XCTAssertGreaterThanOrEqual(gap.width, 8)
            XCTAssertLessThan(try brightnessRange(of: gap.insetBy(dx: 3, dy: 6), in: image), 12, name)
            if gap.width >= 24 {
                let origin = app.coordinate(withNormalizedOffset: .zero)
                for distance in [CGFloat(5), min(gap.width / 2, 30)] {
                    origin.withOffset(CGVector(dx: gap.minX + distance, dy: gap.midY)).tap()
                }
                XCTAssertTrue(app.buttons["Finder"].isSelected)
                XCTAssertFalse(host.events.contains { if case .phoneDock(.activate) = $0 { return true }; return false })
            }
            var frames: [CGRect] = []
            for item in icons + actions {
                let rect = item.frame
                XCTAssertTrue(item.isHittable)
                XCTAssertFalse(item.label.isEmpty)
                XCTAssertGreaterThanOrEqual(min(rect.width, rect.height), 44)
                XCTAssertFalse(video.insetBy(dx: 1, dy: 1).intersects(rect))
                XCTAssertFalse(frames.contains { $0.insetBy(dx: 1, dy: 1).intersects(rect) })
                frames.append(rect)
            }
            XCTAssertEqual(keyboard.frame.maxY <= video.minY + 1, above)
            XCTAssertEqual(mode.frame.maxY <= video.minY + 1, above)
            XCTAssertFalse(app.buttons["アプリを検索"].exists)
            XCTAssertFalse(app.buttons["操作パネル"].exists)
        }

        try checkDock("compact-portrait")
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(waitUntil { self.screen.frame.width > self.screen.frame.height })
        try checkDock("compact-landscape")
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil { self.screen.frame.width < self.screen.frame.height })
        try checkDock("compact-restored")
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { return true }; return false })
        more.tap()
        XCTAssertTrue(app.buttons["アプリを検索"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["操作パネル"].isHittable)
        photo("compact-menu")
        tap("Enter")
        XCTAssertTrue(waitUntil {
            host.events.filter { if case .key = $0 { return true }; return false } == RemoteKeys.tap(usage: 0x28)
        })
    }

    func testHidingMicrophoneExpandsDockAndKeepsVoiceStop() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let mic = app.buttons["Typeless"]
        let apps = app.scrollViews["running-apps"]
        func setMicrophone(_ visible: Bool) {
            openPanel()
            app.segmentedControls.buttons["設定"].tap()
            reveal(app.switches["show-microphone"].firstMatch)
            setSwitch("show-microphone", on: visible)
            tap("panel-done")
            XCTAssertTrue(more.wait(for: \.isHittable, toEqual: true, timeout: 4))
        }
        if !mic.exists { setMicrophone(true) }
        XCTAssertTrue(mic.isHittable)
        let initialWidth = apps.frame.width
        let third = app.buttons["Notes"]
        let showsThird = third.exists && apps.frame.insetBy(dx: -1, dy: -1).contains(third.frame)
        host.clear()
        setMicrophone(false)
        XCTAssertFalse(mic.exists)
        XCTAssertGreaterThanOrEqual(apps.frame.width, initialWidth + 43)
        let extra = showsThird ? app.buttons["Settings"] : third
        XCTAssertTrue(extra.isHittable)
        XCTAssertTrue(apps.frame.insetBy(dx: -1, dy: -1).contains(extra.frame))
        photo("wide-dock")
        extra.tap()
        XCTAssertTrue(extra.wait(for: \.isSelected, toEqual: true, timeout: 4))
        host.notify(.voiceInputState(isActive: true))
        XCTAssertTrue(mic.waitForExistence(timeout: 4))
        XCTAssertTrue(mic.isHittable)
        host.notify(.voiceInputState(isActive: false))
        XCTAssertTrue(mic.waitForNonExistence(timeout: 4))
        XCTAssertTrue(extra.isHittable)
        setMicrophone(true)
        XCTAssertTrue(mic.isHittable)
        XCTAssertEqual(apps.frame.width, initialWidth, accuracy: 1)
        XCTAssertTrue(extra.isHittable)
        XCTAssertTrue(extra.isSelected)
        XCTAssertTrue(apps.frame.insetBy(dx: -1, dy: -1).contains(extra.frame))
        XCTAssertFalse(host.events.contains { if case .voiceInput = $0 { return true }; return false })
        XCTAssertTrue(host.canvases.isEmpty)
    }

    func testMoveCollapsedBarWithoutDraggingOnMac() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        tap("collapse-controls")
        let expand = app.buttons["expand-controls"]
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        host.clear()
        let original = expand.frame
        let left = original.midX < app.frame.midX
        let top = original.midY < app.frame.midY
        for (toLeft, toTop) in [(!left, !top), (left, top)] {
            let target = app.coordinate(withNormalizedOffset: CGVector(dx: toLeft ? 0.2 : 0.8, dy: toTop ? 0.2 : 0.8))
            expand.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.15, thenDragTo: target)
            XCTAssertEqual(expand.frame.midX < app.frame.midX, toLeft)
            XCTAssertEqual(expand.frame.midY < app.frame.midY, toTop)
            XCTAssertTrue(expand.isHittable)
        }
        // 隅に吸い付くスプリングの途中では、終点を数ポイント通り過ぎる。
        XCTAssertTrue(waitUntil(timeout: 2) {
            let current = expand.frame
            return abs(current.midX - original.midX) <= 1 && abs(current.midY - original.midY) <= 1
        })
        expand.tap()
        XCTAssertTrue(more.isHittable)
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { return true }; return false })
    }

    func testRemoteVoiceInputRevealsStopButtonWithoutStartingMic() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        tap("collapse-controls")
        let mic = app.buttons["Typeless"]
        XCTAssertTrue(mic.waitForNonExistence(timeout: 4))
        host.clear()
        // 接続先で開始したときは停止ボタンを見せる。端末のマイクにはアクセスしない。
        host.notify(.voiceInputState(isActive: true))
        XCTAssertTrue(mic.waitForExistence(timeout: 4))
        XCTAssertEqual(mic.value as? String, "音声入力中")
        XCTAssertTrue(mic.isHittable)
        XCTAssertTrue(app.buttons["expand-controls"].isHittable)
        XCTAssertFalse(mode.exists)
        host.notify(.macScreenLocked(true))
        XCTAssertTrue(mic.waitForNonExistence(timeout: 4))
        XCTAssertFalse(host.events.contains { if case .voiceInput = $0 { return true }; return false })
        host.notify(.macScreenLocked(false))
        XCTAssertTrue(mic.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["expand-controls"].isHittable)
        XCTAssertFalse(mode.exists)
        mic.tap()
        XCTAssertTrue(mic.waitForNonExistence(timeout: 4))
        XCTAssertEqual(host.events.filter { if case .voiceInput = $0 { return true }; return false },
                       [.voiceInput(isActive: false)])
        tap("expand-controls")
        enterPhoneMode()
        tap("remote-keyboard")
        let dismiss = app.buttons["keyboard-dismiss"]
        let stop = app.buttons["keyboard-stop-voice"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        XCTAssertFalse(stop.exists)
        host.clear()
        host.notify(.voiceInputState(isActive: true))
        XCTAssertTrue(stop.waitForExistence(timeout: 4))
        XCTAssertTrue(stop.isHittable)
        XCTAssertTrue(app.buttons["⇥"].isHittable)
        photo("voice-stop")
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 4))
        XCTAssertEqual(host.events.filter { if case .voiceInput = $0 { return true }; return false },
                       [.voiceInput(isActive: false)])
        XCTAssertTrue(dismiss.isHittable)
        dismiss.tap()
    }

    func testCollapseControlsAndScrollDock() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        tap("collapse-controls")
        let expand = app.buttons["expand-controls"]
        XCTAssertTrue(expand.waitForExistence(timeout: 3))
        XCTAssertFalse(mode.exists)
        XCTAssertTrue(expand.isHittable)
        photo("folded")
        expand.tap()
        XCTAssertTrue(mode.waitForExistence(timeout: 3))
        XCTAssertTrue(more.isHittable)
        enterPhoneMode()
        let apps = app.scrollViews["running-apps"]
        let mail = app.buttons["Mail"]
        XCTAssertTrue(apps.isHittable)
        if !mail.isHittable { apps.swipeLeft(velocity: .fast) }
        XCTAssertTrue(mail.isHittable)
        XCTAssertTrue(apps.frame.insetBy(dx: -1, dy: -1).contains(mail.frame))
        host.clear()
        mail.tap()
        XCTAssertTrue(mail.wait(for: \.isSelected, toEqual: true, timeout: 4))
        XCTAssertEqual(host.events.filter { $0 == .phoneDock(.activate(id: "test.Mail")) }.count, 1)
        photo("mail-selected")
        host.switchApp(to: "Finder")
        let finder = app.buttons["Finder"]
        XCTAssertTrue(finder.wait(for: \.isSelected, toEqual: true, timeout: 4))
        XCTAssertTrue(finder.isHittable)
        XCTAssertTrue(apps.frame.insetBy(dx: -1, dy: -1).contains(finder.frame))
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { return true }; return false })
    }

    func testDockAndKeyboard() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        photo("mirror")
        enterPhoneMode()
        let original = try field(in: photo("phone"))
        mode.tap()
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        mode.tap()
        XCTAssertNotEqual(mode.value as? String, "トラックパッド")
        let safari = app.buttons["Safari"]
        XCTAssertTrue(safari.isHittable)
        XCTAssertLessThanOrEqual(safari.frame.maxX, dock.frame.maxX + 1)
        app.buttons["Safari"].tap()
        XCTAssertTrue(host.events.contains(.phoneDock(.activate(id: "test.Safari"))))
        let tapField = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        tapField.tap()
        let dismiss = app.buttons["keyboard-dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
        dismissQuickPathIfNeeded()
        XCTAssertTrue(dismiss.isHittable)
        let typing = try field(in: photo("typing"))
        XCTAssertEqual(typing.width, original.width, accuracy: 3)
        XCTAssertEqual(typing.height, original.height, accuracy: 3)
        XCTAssertLessThan(typing.maxY, dismiss.frame.minY)
        XCTAssertLessThan(typing.minY, original.minY)
        tap("⇥")
        XCTAssertTrue(host.events.contains(.key(usage: RemoteKeys.tab, isDown: true, modifiers: [])))
        XCTAssertTrue(dismiss.isHittable)
        tap("keyboard-edit")
        tap("コピー")
        XCTAssertTrue(host.events.contains(.key(usage: 0x06, isDown: true, modifiers: .command)))
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        let restored = try field(in: photo("dismissed"))
        XCTAssertEqual(restored.minY, original.minY, accuracy: 3)
        XCTAssertEqual(restored.width, original.width, accuracy: 3)
        XCTAssertTrue(more.isHittable)
    }

    func testDragIntoFieldAndManualDismiss() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        app.buttons["remote-keyboard"].press(forDuration: 0.8)
        tap("入力中も文字の大きさを保つ")
        let original = try field(in: photo("phone"))
        let start = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.4))
        let end = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        let dismiss = app.buttons["keyboard-dismiss"]
        host.clear()
        start.press(forDuration: 0.66, thenDragTo: end)
        let drag = host.events.compactMap { event -> Bool? in
            if case let .mouseButton(.left, down, _) = event { return down }
            return nil
        }
        XCTAssertEqual(drag, [true, false])
        XCTAssertFalse(dismiss.waitForExistence(timeout: 1.2))
        end.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        let smaller = try field(in: photo("typing"))
        XCTAssertLessThan(smaller.width, original.width - 10)
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        end.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        dismiss.tap()
    }

    func testLockDuringModifiedDragReleasesInputOnce() throws {
        let host = try LoopbackHost(tracksCursor: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        func inputEvents() -> [String] {
            host.events.compactMap { event -> String? in
                switch event {
                case .key(RemoteKeys.leftControl, let down, _): down ? "ctrl↓" : "ctrl↑"
                case .key: "unexpectedKey"
                case let .mouseButton(.left, down, _): down ? "direct↓" : "direct↑"
                case let .trackpad(_, .button(.left, down, _)): down ? "pad↓" : "pad↑"
                case .releaseHeldInput: "release"
                default: nil
                }
            }
        }
        for trackpad in [false, true] {
            let button = trackpad ? "pad" : "direct"
            if trackpad { mode.tap() }
            tap("remote-keyboard")
            let dismiss = app.buttons["keyboard-dismiss"]
            XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
            dismissQuickPathIfNeeded()
            tap("⌃")
            let y = (dismiss.frame.minY - screen.frame.minY) / (2 * screen.frame.height)
            let a = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: y))
            let b = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: y))
            host.clear()
            host.lockDuringNextDrag()
            a.press(forDuration: 0.7, thenDragTo: b, withVelocity: .slow, thenHoldForDuration: 0.3)
            XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
            // Host は releaseHeldInput でボタンとキーを両方離す。その後の指の解放では再送しない。
            XCTAssertEqual(inputEvents(), ["ctrl↓", button + "↓", "release"])
            host.clear()
            host.notify(.macScreenLocked(false))
            XCTAssertTrue(waitUntil { host.events.contains(.observeTextFocus(true)) })
            screen.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.5)).tap()
            XCTAssertTrue(waitUntil { inputEvents().count >= 2 })
            XCTAssertEqual(inputEvents(), [button + "↓", button + "↑"])
        }
    }

    func testKeyRepeatStopsOnLockAndTabSurvivesUnlock() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        let dismiss = app.buttons["keyboard-dismiss"]
        func openKeys() {
            tap("remote-keyboard")
            XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
            dismissQuickPathIfNeeded()
        }
        openKeys()
        let key = app.descendants(matching: .any)["ー"].firstMatch
        for _ in 0 ..< 3 where !key.isHittable {
            app.scrollViews["keyboard-keys"].swipeLeft(velocity: .fast)
        }
        XCTAssertTrue(key.isHittable)
        host.clear()
        // 横に払った直後、iOS が長押しをスクロールバーのドラッグとして奪っていた位置。
        key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82)).press(forDuration: 0.92)
        let repeats = host.events.filter { if case .key = $0 { true } else { false } }
        XCTAssertGreaterThanOrEqual(repeats.count, 4)
        XCTAssertEqual(repeats, (0 ..< repeats.count / 2).flatMap { _ in RemoteKeys.tap(usage: 0x2D) })
        host.clear()
        host.lockAfterNextKey()
        key.press(forDuration: 1.4)
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        XCTAssertEqual(host.events.filter { if case .key = $0 { true } else { false } }, RemoteKeys.tap(usage: 0x2D))
        host.clear()
        host.notify(.macScreenLocked(false))
        XCTAssertTrue(waitUntil { host.events.contains(.observeTextFocus(true)) })
        openKeys()
        for _ in 0 ..< 3 where !app.buttons["⇥"].isHittable {
            app.scrollViews["keyboard-keys"].swipeRight(velocity: .fast)
        }
        checkTypingAndTab(host)
    }

    func testManualKeyboardAndJIS() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host, automatic: false)
        enterPhoneMode()
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        let dismiss = app.buttons["keyboard-dismiss"]
        XCTAssertFalse(dismiss.waitForExistence(timeout: 1.2))
        XCTAssertFalse(host.events.contains(.observeTextFocus(true)))
        tap("remote-keyboard")
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        let kana = app.descendants(matching: .any)["かな"].firstMatch
        let longVowel = app.descendants(matching: .any)["ー"].firstMatch
        host.clear()
        for _ in 0 ..< 3 where !longVowel.isHittable {
            app.scrollViews["keyboard-keys"].swipeLeft(velocity: .fast)
        }
        XCTAssertFalse(host.events.contains { if case .key = $0 { true } else { false } })
        XCTAssertTrue(kana.isHittable)
        for button in ["esc", "⇥", "keyboard-edit", "keyboard-dismiss"] {
            let key = app.buttons[button]
            XCTAssertTrue(key.isHittable, button)
            XCTAssertGreaterThanOrEqual(key.frame.height, 44)
            XCTAssertGreaterThanOrEqual(key.frame.width, 44)
        }
        photo("jis-accessory")
        kana.tap()
        longVowel.tap()
        tap("英数")
        for usage in [0x90, 0x2D, 0x91] {
            XCTAssertTrue(host.events.contains(.key(usage: usage, isDown: true, modifiers: [])))
            XCTAssertTrue(host.events.contains(.key(usage: usage, isDown: false, modifiers: [])))
        }
        XCTAssertTrue(dismiss.isHittable)
        host.clear()
        tap("⇥")
        XCTAssertEqual(host.events.filter { if case .key = $0 { return true }; return false }, RemoteKeys.tap(usage: RemoteKeys.tab))
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        app.buttons["remote-keyboard"].press(forDuration: 0.8)
        tap("入力欄でキーボードを開く")
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        XCTAssertTrue(host.events.contains(.observeTextFocus(true)))
        dismiss.tap()
    }

    func testDirectDragAndModeChange() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.press(forDuration: 0.7)
        tap("直接タップ・ドラッグ")
        XCTAssertEqual(mode.value as? String, "直接タップ・ドラッグ")
        let a = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let b = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
        host.clear()
        a.press(forDuration: 0.08, thenDragTo: b)
        let drag = host.events.compactMap { event -> Bool? in
            if case let .mouseButton(.left, down, _) = event { return down }
            return nil
        }
        XCTAssertEqual(drag, [true, false])
        XCTAssertFalse(host.events.contains { if case .scroll = $0 { true } else { false } })
        mode.tap()
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        host.clear()
        a.press(forDuration: 0.08, thenDragTo: b)
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
        XCTAssertTrue(host.events.contains { if case let .mouseMove(p) = $0 { p.x > 0.75 } else { false } })
        let last = try XCTUnwrap(host.events.compactMap { event -> NormalizedPoint? in
            if case let .mouseMove(point) = event { return point }
            return nil
        }.last)
        host.clear()
        a.tap()
        XCTAssertTrue(host.events.contains(.mouseButton(.left, isDown: false, at: last)))
        XCTAssertFalse(host.events.contains { if case let .mouseMove(p) = $0 { p != last } else { false } })
        mode.tap()
        XCTAssertEqual(mode.value as? String, "直接タップ・ドラッグ")
    }

    func testComposeFromKeyboardLongPress() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        host.clear()
        let input = app.buttons["remote-keyboard"]
        input.press(forDuration: 0.8)
        let compose = app.buttons["端末で入力"]
        XCTAssertTrue(compose.waitForExistence(timeout: 4))
        photo("input-options")
        compose.tap()
        let editor = app.textViews["local-draft"]
        XCTAssertTrue(editor.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["keyboard-dismiss"].exists)
        editor.typeText("かな 😀")
        XCTAssertFalse(host.events.contains { if case .insertText = $0 { return true }; return false })
        tap("local-insert")
        XCTAssertTrue(editor.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertEqual(host.events.filter { if case .insertText = $0 { return true }; return false }, [.insertText("かな 😀")])
        XCTAssertFalse(host.events.contains { if case .key = $0 { return true }; return false })
        input.tap()
        tap("keyboard-dismiss")
        XCTAssertTrue(input.isHittable)
    }

    func testLocalCompositionAndCancel() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let editor = app.textViews["local-draft"]
        let insert = app.buttons["local-insert"]
        for cancel in [true, false] {
            tap("remote-keyboard")
            tap("keyboard-edit")
            tap("端末で入力")
            XCTAssertTrue(editor.waitForExistence(timeout: 4))
            XCTAssertFalse(insert.isEnabled)
            host.clear()
            let text = cancel ? "discard" : "日本語と PadBridge"
            editor.typeText(text)
            XCTAssertTrue(insert.isEnabled)
            XCTAssertFalse(host.events.contains { if case .insertText = $0 { true } else { false } })
            XCTAssertFalse(host.events.contains { if case .key = $0 { true } else { false } })
            if cancel {
                tap("local-cancel")
            } else {
                photo("edit")
                insert.tap()
            }
            XCTAssertTrue(editor.waitForNonExistence(timeout: 4))
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
            XCTAssertFalse(app.buttons["keyboard-dismiss"].exists)
            let received = host.events.compactMap { event -> String? in
                if case let .insertText(text) = event { return text }
                return nil
            }
            XCTAssertEqual(received, cancel ? [] : [text])
        }
    }

    /// アクセシビリティ上は読めても、バーの白い文字色が明るいシートに漏れると本文が消える。
    /// ラベルの描画範囲内で、上位と下位 1% の外れ値を除いた明度の差を調べる。
    private func checkTextContrast(_ element: XCUIElement, in image: UIImage, file: StaticString = #filePath, line: UInt = #line) throws {
        let range = try brightnessRange(of: element.frame.insetBy(dx: 2, dy: 2), in: image)
        XCTAssertGreaterThan(range, 70, "背景と本文を見分けられません \(element.label)", file: file, line: line)
    }

    private func brightnessRange(of frame: CGRect, in image: UIImage) throws -> Int {
        // 横向きのスクリーンショットも CGImage の生データは縦長。表示方向に合わせて切り出す。
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: frame.size, format: format)
        let sample = try XCTUnwrap(renderer.image { _ in
            image.draw(at: CGPoint(x: -frame.minX, y: -frame.minY))
        }.cgImage)
        let gray = try XCTUnwrap(CGContext(data: nil, width: sample.width, height: sample.height, bitsPerComponent: 8,
                                           bytesPerRow: sample.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        gray.draw(sample, in: CGRect(x: 0, y: 0, width: sample.width, height: sample.height))
        let pixels = try XCTUnwrap(gray.data).assumingMemoryBound(to: UInt8.self)
        let sorted = UnsafeBufferPointer(start: pixels, count: sample.width * sample.height).sorted()
        let margin = sorted.count / 100
        return Int(sorted[sorted.count - 1 - margin]) - Int(sorted[margin])
    }

    func testSessionMenuCommandsAndWorkspaceSize() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        let viewport = screen.frame.size
        let initial = try XCTUnwrap(PhoneCanvas(viewport: viewport, moreSpace: false))
        let larger = try XCTUnwrap(PhoneCanvas(viewport: viewport, moreSpace: true))
        XCTAssertEqual(host.canvases, [initial])
        more.tap()
        let display = app.buttons["画面と音声"]
        XCTAssertTrue(display.waitForExistence(timeout: 4))
        photo("session-actions")
        display.tap()
        tap("作業領域を広げる")
        XCTAssertTrue(waitUntil { host.canvases == [initial, larger] })
        more.tap()
        tap("画面と音声")
        tap("作業領域を広げる")
        XCTAssertTrue(waitUntil { host.canvases == [initial, larger, initial] })
        host.clear()
        more.tap()
        tap("ショートカット")
        tap("⌘R (再読み込み)")
        let strokes = host.events.filter { if case .key = $0 { return true }; return false }
        XCTAssertEqual(strokes, RemoteKeys.withModifiers(.command, RemoteKeys.tap(usage: 0x15)))
        XCTAssertTrue(mode.isHittable)
    }

    func testOpenTransferWithoutSending() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        host.clear()
        more.tap()
        let transfer = app.buttons["クリップボードとファイル"]
        XCTAssertTrue(transfer.waitForExistence(timeout: 3))
        photo("more-menu")
        transfer.tap()
        let field = app.staticTexts["Mac に送る"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        XCTAssertTrue(app.descendants(matching: .any)["transfer-close"].firstMatch.waitForExistence(timeout: 3))
        try checkTextContrast(field, in: photo("transfer"))
        tap("transfer-close")
        XCTAssertTrue(field.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["remote-keyboard"].isHittable)
        XCTAssertFalse(host.events.contains { if case .transfer = $0 { return true }; return false })
    }

    func testLargestTextKeepsAppsReachableBeforeSearching() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host, textSize: .accessibilityExtraExtraExtraLarge)
        enterPhoneMode()
        photo("large-dock")
        openPanel()
        reveal(app.buttons["action-escape"])
        photo("large-shortcuts")
        app.segmentedControls.buttons["設定"].tap()
        reveal(app.sliders["scroll-speed"])
        photo("large-speed")
        tap("panel-done")
        host.clear()
        openApps()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        let safari = app.buttons["app-row-test.Safari"]
        XCTAssertTrue(safari.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["app-row-test.Finder"].isSelected)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertTrue(safari.isHittable)
        photo("large-apps")
        safari.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 4))
        openApps()
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        search.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        search.typeText("mail\n")
        XCTAssertTrue(search.waitForNonExistence(timeout: 4))
        let actions = host.events.filter { if case .phoneDock(.activate) = $0 { true } else { false } }
        XCTAssertEqual(actions, [.phoneDock(.activate(id: "test.Safari")), .phoneDock(.activate(id: "test.Mail"))])
        XCTAssertFalse(host.events.contains { if case .key = $0 { true } else { false } })
    }

    func testRunningAppsAndEmptySearch() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        enterPhoneMode()
        host.clear()
        openApps()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["app-search-close"].isHittable)
        let finder = app.buttons["running-test.Finder"]
        XCTAssertTrue(finder.waitForExistence(timeout: 4))
        XCTAssertTrue(finder.isSelected)
        photo("running-grid")
        search.typeText("zzzz")
        let clear = app.buttons["検索をクリア"]
        XCTAssertTrue(clear.waitForExistence(timeout: 4))
        clear.tap()
        let notes = app.buttons["running-test.Notes"]
        XCTAssertTrue(notes.waitForExistence(timeout: 4))
        notes.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Notes"].wait(for: \.isSelected, toEqual: true, timeout: 4))
        XCTAssertEqual(host.events.filter { $0 == .phoneDock(.activate(id: "test.Notes")) }.count, 1)
        XCTAssertFalse(host.events.contains { if case .key = $0 { return true }; return false })
    }

    func testGuideSearchAndConnectionMetrics() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        host.clear()
        more.tap()
        tap("操作一覧")
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        search.tap()
        search.typeText("Tab")
        let matching = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Esc と Tab")).firstMatch
        XCTAssertTrue(matching.waitForExistence(timeout: 4))
        try checkTextContrast(matching, in: photo("guide"))
        let close = app.buttons["guide-close"]
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(search.waitForNonExistence(timeout: 4))
        XCTAssertFalse(host.events.contains { if case .key = $0 { return true }; return false })
        more.tap()
        tap("接続状況")
        let done = app.buttons["stats-close"]
        XCTAssertTrue(done.waitForExistence(timeout: 4))
        host.notify(.videoStats(VideoStats(codec: .h264, width: 1280, height: 720,
                                           bitRate: 7_000_000, maximumBitRate: 7_000_000,
                                           roundTripMillis: 21, frameRate: 60)))
        let format = app.descendants(matching: .any)["stats-format"].firstMatch
        XCTAssertTrue(format.waitForExistence(timeout: 4))
        XCTAssertTrue((format.label + (format.value as? String ?? "")).contains("H.264・1280×720"))
        let delay = app.descendants(matching: .any)["stats-latency"].firstMatch
        XCTAssertEqual(delay.value as? String, "21 ms")
        try checkTextContrast(format, in: photo("stats"))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 4))
        XCTAssertTrue(mode.isHittable)
    }

    func testSearchAndLandscape() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop(); XCUIDevice.shared.orientation = .portrait }
        try start(host)
        enterPhoneMode()
        openApps()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        search.typeText("mail")
        photo("search")
        search.typeText("\n")
        XCTAssertTrue(search.waitForNonExistence(timeout: 4))
        XCTAssertTrue(host.events.contains(.phoneDock(.activate(id: "test.Mail"))))
        XCTAssertFalse(host.events.contains { if case .key = $0 { true } else { false } })
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        XCTAssertGreaterThan(screen.frame.width, screen.frame.height)
        XCTAssertTrue(mode.isHittable)
        XCTAssertTrue(dock.isHittable)
        photo("landscape")
        tap("remote-keyboard")
        let esc = app.descendants(matching: .any)["esc"].firstMatch
        XCTAssertTrue(esc.waitForExistence(timeout: 4))
        XCTAssertTrue(esc.isHittable)
        photo("landtyping")
        esc.tap()
        tap("⇥")
        XCTAssertTrue(host.events.contains(.key(usage: 0x29, isDown: true, modifiers: [])))
        XCTAssertTrue(host.events.contains(.key(usage: RemoteKeys.tab, isDown: true, modifiers: [])))
        XCUIDevice.shared.orientation = .portrait
        tap("keyboard-dismiss")
        XCTAssertLessThan(screen.frame.width, screen.frame.height)
        XCTAssertTrue(more.isHittable)
        more.tap()
        tap("スマホモード")
        XCTAssertTrue(dock.waitForNonExistence(timeout: 4))
        XCTAssertTrue(host.events.contains(.phoneDisplay(nil)))
    }

    func testDragInterruptedByDisplayChange() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        mode.tap()
        let a = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.50))
        let b = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.50))
        host.clear()
        host.switchDisplayDuringNextDrag()
        a.press(forDuration: 0.7, thenDragTo: b, withVelocity: .slow, thenHoldForDuration: 0.2)
        let buttons = host.events.compactMap { event -> Bool? in
            if case let .mouseButton(.left, down, _) = event { return down }
            return nil
        }
        XCTAssertTrue(host.events.contains(.videoRegion(.full)))
        XCTAssertEqual(buttons, [true, false])
        let end = try XCTUnwrap(host.events.firstIndex { if case .mouseButton(.left, false, _) = $0 { true } else { false } })
        XCTAssertFalse(host.events.dropFirst(end + 1).contains { if case .mouseMove = $0 { true } else { false } })
        XCTAssertFalse(app.buttons["keyboard-dismiss"].exists)
        host.clear()
        b.tap()
        let click = try XCTUnwrap(host.events.compactMap { event -> NormalizedPoint? in
            if case let .mouseButton(.left, false, point) = event { return point }
            return nil
        }.last)
        XCTAssertEqual(click.x, 0.5, accuracy: 0.00001)
        XCTAssertEqual(click.y, 0.5, accuracy: 0.00001)
    }

    func testLetterboxScrollAndRightClick() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        let outside = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.17))
        let center = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        host.clear()
        outside.tap()
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
        center.press(forDuration: 0.08, thenDragTo: end)
        XCTAssertTrue(host.events.contains { if case .scroll = $0 { true } else { false } })
        mode.tap()
        host.clear()
        outside.tap()
        let click = try XCTUnwrap(host.events.compactMap { event -> NormalizedPoint? in
            if case let .mouseButton(.left, false, point) = event { return point }
            return nil
        }.last)
        host.clear()
        screen.twoFingerTap()
        XCTAssertTrue(host.events.contains(.mouseButton(.right, isDown: false, at: click)))
        XCTAssertFalse(host.events.contains { if case .mouseButton(.left, _, _) = $0 { true } else { false } })
        // 横長の映像を縦に表示すると上下全体が見える限り Host へは全体を要求する。
        // ここでは実際に描かれた帯の高さで拡大を判定する。
        let original = try field(in: photo("mirror"))
        screen.pinch(withScale: 1.7, velocity: 1.2)
        let enlarged = try field(in: photo("zoom"))
        XCTAssertGreaterThan(enlarged.height, original.height * 1.2)
        // 専用画面は両軸を画面外まで拡大できるので配信範囲の変更も検査する。
        enterPhoneMode()
        host.clear()
        screen.pinch(withScale: 2.0, velocity: 1.2)
        // 高解像度領域の要求は最後にピンチしてから 0.2 秒後。
        let deadline = Date().addingTimeInterval(2)
        func zoomed() -> Bool {
            host.events.contains { if case let .videoRegion(region) = $0 { !region.isFull } else { false } }
        }
        while !zoomed(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertTrue(zoomed(), "pinch events: \(host.events)")
        XCTAssertFalse(host.events.contains { if case .mouseButton = $0 { true } else { false } })
    }

    func testDismissBeforeFocusReplyAndLockDuringLocalInput() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop() }
        try start(host)
        tap("remote-keyboard")
        let dismiss = app.buttons["keyboard-dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismissQuickPathIfNeeded()
        host.clear()
        host.delayNextFocus()
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.3)).tap()
        XCTAssertTrue(host.events.contains { if case .mouseButton(.left, false, _) = $0 { true } else { false } })
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        host.notify(.editableFocus(true))
        XCTAssertFalse(dismiss.waitForExistence(timeout: 1.2))
        tap("remote-keyboard")
        tap("keyboard-edit")
        tap("端末で入力")
        let editor = app.textViews["local-draft"]
        XCTAssertTrue(editor.waitForExistence(timeout: 4))
        editor.typeText("discard on lock")
        host.notify(.macScreenLocked(true))
        XCTAssertTrue(editor.waitForNonExistence(timeout: 4))
        host.notify(.macScreenLocked(false))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertFalse(dismiss.exists)
        XCTAssertFalse(host.events.contains { if case .insertText = $0 { true } else { false } })
        XCTAssertFalse(host.events.contains { if case .key = $0 { true } else { false } })
        XCTAssertTrue(mode.wait(for: \.isHittable, toEqual: true, timeout: 4))
        mode.tap()
        XCTAssertEqual(mode.value as? String, "トラックパッド")
    }

    func testWindowsEditShortcuts() throws {
        let host = try LoopbackHost(windows: true)
        defer { app.terminate(); host.stop() }
        try start(host)
        tap("remote-keyboard")
        tap("keyboard-edit")
        tap("コピー")
        XCTAssertTrue(host.events.contains(.key(usage: 0x06, isDown: true, modifiers: .control)))
        tap("keyboard-edit")
        tap("やり直す")
        XCTAssertTrue(host.events.contains(.key(usage: 0x1C, isDown: true, modifiers: .control)))
        XCTAssertFalse(host.events.contains { if case .phoneDisplay = $0 { true } else { false } })
        tap("keyboard-dismiss")
    }
}
