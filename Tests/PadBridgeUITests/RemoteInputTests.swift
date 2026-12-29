import PadBridgeKit
import XCTest

@MainActor
final class RemoteInputTests: XCTestCase {
    private var app: XCUIApplication { XCUIApplication() }
    private var screen: XCUIElement { app.descendants(matching: .any)["remote-screen"] }
    private var mode: XCUIElement { app.buttons["touch-mode"] }
    private var more: XCUIElement { app.buttons["session-menu"] }

    private func start(_ host: LoopbackHost, automatic: Bool = true) throws {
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
                               "-touchMode", "scroll",
                               "-automaticKeyboard", automatic ? "YES" : "NO",
                               "-keepsInputVisible", "YES", "-playsMacAudio", "NO"]
        app.launch()
        let button = app.buttons[address]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        button.tap()
        XCTAssertTrue(screen.waitForExistence(timeout: 5))
        XCTAssertTrue(mode.waitForExistence(timeout: 4))
        XCTAssertTrue(more.isHittable)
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
    private func tap(_ name: String) {
        let element = app.descendants(matching: .any)[name].firstMatch
        XCTAssertTrue(element.waitForExistence(timeout: 4), name)
        // 新規シミュレーターの QuickPath 初回案内がキーの前に出ることがある。
        if name == "keyboard-edit", app.buttons["Continue"].exists,
           app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "sliding your finger")).firstMatch.exists {
            app.buttons["Continue"].tap()
        }
        element.tap()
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
        XCTAssertTrue(app.buttons["Safari"].isHittable)
        app.buttons["Safari"].tap()
        XCTAssertTrue(host.events.contains(.phoneDock(.activate(id: "test.Safari"))))
        let tapField = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
        tapField.tap()
        let dismiss = app.buttons["keyboard-dismiss"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 5))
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
        let smaller = try field(in: photo("typing"))
        XCTAssertLessThan(smaller.width, original.width - 10)
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 4))
        end.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 4))
        dismiss.tap()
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
