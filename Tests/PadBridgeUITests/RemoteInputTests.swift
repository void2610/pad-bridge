import PadBridgeKit
import XCTest

@MainActor
final class RemoteInputTests: XCTestCase {
    private var app: XCUIApplication { XCUIApplication() }
    private var screen: XCUIElement { app.descendants(matching: .any)["remote-screen"] }
    private var mode: XCUIElement { app.buttons["touch-mode"] }
    private var more: XCUIElement { app.buttons["session-menu"] }

    private func start(_ host: LoopbackHost, automatic: Bool = true, beforeConnect: (() -> Void)? = nil) throws {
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
                               "-keepsInputVisible", "YES", "-playsMacAudio", "NO"]
        if beforeConnect == nil {
            app.launchArguments += ["-touchMode", "scroll", "-startInPhoneMode", "NO", "-savesBandwidth", "NO"]
        } else {
            app.launchArguments += ["-directTouchMode", "scroll"]
        }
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
        let panel = app.buttons["control-panel"]
        if panel.exists {
            XCTAssertTrue(app.frame.insetBy(dx: -1, dy: -1).contains(panel.frame))
            panel.tap()
        } else {
            more.tap()
            tap("操作パネル")
        }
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
        XCTAssertTrue(waitUntil { host.videoConnections == 1 })
        XCTAssertEqual(host.controlConnections, 1)
        XCTAssertTrue(host.events.contains(.trackpad(displayID: 1, event: .observe(true))))
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertEqual(host.cursorClicks, [host.cursorPosition])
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
        XCTAssertTrue(app.buttons["Mac のアプリを検索"].waitForExistence(timeout: 4))
        host.clear()
        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(waitUntil { host.canvases == [original] }, "\(original) → \(host.canvases)")
        XCTAssertTrue(app.buttons["Mac のアプリを検索"].waitForExistence(timeout: 4))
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
        setSwitch("toggle-pinned", on: true)
        tap("panel-done")
        let undo = app.buttons["pinned-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 4))
        XCTAssertEqual(mode.value as? String, "トラックパッド")
        XCTAssertGreaterThanOrEqual(undo.frame.minY, screen.frame.maxY - 1)
        photo("bar")
        host.clear()
        undo.tap()
        XCTAssertTrue(host.events.contains(.key(usage: 0x1D, isDown: true, modifiers: .command)))
        XCTAssertTrue(undo.isHittable)
        tap("hide-pinned")
        XCTAssertTrue(undo.waitForNonExistence(timeout: 4))
        openPanel()
        tap("choose-direct")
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
        // 勢いを付けてスクロールすると、小さな画面では目的の行を飛び越してしまう。
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
        // 行の端だけが見えていると、isHittable でもスイッチの中央はまだ画面外にある。
        let visible = list.frame.intersection(app.frame)
        for _ in 0 ..< 8 {
            if element.exists, element.isHittable, visible.contains(element.frame) { return }
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .default, thenHoldForDuration: 0.2)
        }
        XCTAssertTrue(element.isHittable && visible.contains(element.frame))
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
        XCTAssertTrue(app.buttons["Mac のアプリを検索"].waitForExistence(timeout: 5))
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
        host.clear()
        item.tap()
        XCTAssertTrue(host.events.contains(.key(usage: RemoteKeys.tab, isDown: true, modifiers: .shift)))
        tap("hide-pinned")
        openPanel()
        app.segmentedControls.buttons["固定バー"].tap()
        reveal(app.buttons["reset-pinned"])
        tap("reset-pinned")
        app.segmentedControls.buttons["操作"].tap()
        let overview = app.buttons["action-overview"]
        reveal(overview)
        photo("window-actions")
        overview.tap()
        XCTAssertTrue(host.events.contains(.desktopSwipe(.up)))
        XCTAssertTrue(app.descendants(matching: .any)["panel-done"].firstMatch.waitForNonExistence(timeout: 4))
        XCTAssertFalse(item.exists)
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
        let search = app.buttons["Mac のアプリを検索"]
        XCTAssertTrue(search.waitForExistence(timeout: 4))
        XCTAssertTrue(search.isHittable)
        XCTAssertTrue(mode.frame.maxY <= screen.frame.minY + 1 || mode.frame.minY >= screen.frame.maxY - 1)
        let keyboard = app.buttons["remote-keyboard"]
        XCTAssertTrue(keyboard.isHittable)
        XCTAssertTrue(keyboard.frame.maxY <= screen.frame.minY + 1 || keyboard.frame.minY >= screen.frame.maxY - 1)
        XCTAssertGreaterThanOrEqual(more.frame.minY, screen.frame.maxY - 1)
        XCTAssertTrue(mode.isHittable)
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
        XCTAssertLessThanOrEqual(safari.frame.maxX, app.buttons["Mac のアプリを検索"].frame.minX + 1)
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
        more.tap()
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
        key.press(forDuration: 0.92)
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
        kana.tap()
        longVowel.tap()
        tap("英数")
        for usage in [0x90, 0x2D, 0x91] {
            XCTAssertTrue(host.events.contains(.key(usage: usage, isDown: true, modifiers: [])))
            XCTAssertTrue(host.events.contains(.key(usage: usage, isDown: false, modifiers: [])))
        }
        XCTAssertTrue(dismiss.isHittable)
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        more.tap()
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

    func testSearchAndLandscape() throws {
        let host = try LoopbackHost()
        defer { app.terminate(); host.stop(); XCUIDevice.shared.orientation = .portrait }
        try start(host)
        enterPhoneMode()
        tap("Mac のアプリを検索")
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
        XCTAssertTrue(app.buttons["Mac のアプリを検索"].isHittable)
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
        XCTAssertTrue(app.buttons["Mac のアプリを検索"].waitForNonExistence(timeout: 4))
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
