import AVFoundation
import PadBridgeKit
import SwiftUI
import UIKit

struct RemoteScreenView: UIViewRepresentable {
    let session: HostSession
    @AppStorage("trackpadSpeed") private var pointerSpeed = 1.0
    @AppStorage("scrollSpeed") private var scrollSpeed = 1.0
    @AppStorage("reverseScroll") private var reverseScroll = false
    @AppStorage("cursorRing") private var cursorRing = true
    @AppStorage("tapFeedback") private var tapFeedback = false

    func makeUIView(context _: Context) -> RemoteScreenUIView {
        let view = RemoteScreenUIView(displayLayer: session.renderer.displayLayer)
        view.send = { [weak session] message in session?.sendHardwareKey(message) }
        view.sendPointer = { [weak session] messages in session?.sendPointer(messages) }
        view.cancelPendingClick = { [weak session] in session?.cancelPendingClick() }
        view.onThreeFingerSwipe = { [weak session] direction in session?.swipeDesktop(direction) }
        view.onBottomEdgeSwipe = { [weak session] in session?.showDock() }
        view.onRegionRequest = { [weak session] region in session?.requestVideoRegion(region) }
        return view
    }

    func updateUIView(_ view: RemoteScreenUIView, context _: Context) {
        view.videoSize = session.videoSize
        view.isVideoShown = session.acceptsScreenTouches
        view.shownRegion = session.videoRegion
        view.displayID = session.shownDisplayID
        view.canvas = session.requestedCanvas
        view.touchMode = session.touchMode
        view.cursorDisplay = session.usesHostCursor ? session.shownDisplayID : nil
        view.hostCursor = session.hostCursor
        view.pointerSpeed = pointerSpeed
        view.scrollMultiplier = (reverseScroll ? -1 : 1) * min(2.5, max(0.25, scrollSpeed))
        view.showsCursorRing = cursorRing
        view.tapFeedback = tapFeedback
        view.zoomReset = session.zoomReset
        view.inputPoint = session.keepsInputVisible ? session.inputPoint : nil
        view.accessibilityLabel = session.isWindows ? "Windows の画面" : "Mac の画面"
        view.accessibilityValue = session.touchMode.title
    }
}

/// Mac のディスプレイを表示し、指・ポインタ・ハードウェアキーボードの操作を Mac の操作に変換する。対応表は README を参照。
final class RemoteScreenUIView: UIView {
    var send: ((ControlMessage) -> Void)?
    var sendPointer: (([ControlMessage]) -> Void)?
    var cancelPendingClick: (() -> Void)?
    var onThreeFingerSwipe: ((TouchInterpreter.SwipeDirection) -> Void)?
    var onBottomEdgeSwipe: (() -> Void)?
    var onRegionRequest: ((VideoRegion) -> Void)?
    /// 受信している映像に写っている Mac のディスプレイの範囲。拡大中は表示範囲だけが高解像度で届く。
    var shownRegion = VideoRegion.full {
        didSet {
            if shownRegion != oldValue { setNeedsLayout() }
        }
    }
    private var regionRequestTimer: Timer?
    private var lastScreenArea = CGRect.null
    var videoSize = CGSize.zero {
        // ディスプレイを切り替えると、切り替え通知で一度配置し直したあとに新しいディスプレイのサイズが届く。そのときも配置し直さないと、映像が前のディスプレイの縦横比の枠に縮んで描かれ、タッチ位置とずれる
        didSet {
            if videoSize != oldValue {
                refreshTypingZoom()
                setNeedsLayout()
            }
        }
    }
    /// 映像を表示しているか。表示していない間は Mac のポインタも見えないので、iPad のポインタを隠さない。
    var isVideoShown = false {
        didSet {
            if isVideoShown != oldValue {
                pointerInteraction?.invalidate()
                if !isVideoShown { cancelAllInput() }
                setNeedsLayout()
            }
        }
    }
    /// 表示している Mac のディスプレイ。別のディスプレイに切り替わったら、拡大を戻す。
    var displayID: UInt32? {
        didSet {
            guard oldValue != nil, displayID != oldValue else { return }
            cancelAllInput()
            pointer = TouchPointer()
            typingZoom = nil
            regionRequestTimer?.invalidate()
            zoom = ScreenZoom()
            setNeedsLayout()
            // 切り替え前に待機していた拡大範囲の要求が先に送られていても、全体に戻させる
            onRegionRequest?(.full)
        }
    }

    // 回転や表示サイズの変更では仮想画面の ID が同じなので、拡大を別途リセットする。
    var canvas: PhoneCanvas? {
        didSet {
            guard canvas != oldValue else { return }
            cancelAllInput()
            typingZoom = nil
            regionRequestTimer?.invalidate()
            zoom = ScreenZoom()
            setNeedsLayout()
        }
    }

    private let displayLayer: AVSampleBufferDisplayLayer
    private let emptyInputView = UIView(frame: .zero)
    // ビュー座標での、画面下端に付いたキーボードの上端。キーボードがなければ無限大
    private var keyboardTop = CGFloat.infinity
    private var interpreter = TouchInterpreter()
    private var zoom = ScreenZoom()
    private var typingZoom: ScreenZoom?
    private var activeZoom: ScreenZoom { typingZoom ?? zoom }
    var inputPoint: NormalizedPoint? {
        didSet {
            if inputPoint != oldValue { refreshTypingZoom() }
        }
    }
    private var pointer = TouchPointer()
    var pointerSpeed = 1.0
    var scrollMultiplier = 1.0
    var tapFeedback = false
    var showsCursorRing = true {
        didSet { if showsCursorRing != oldValue { updatePointerRing() } }
    }
    var cursorDisplay: UInt32? {
        didSet { if cursorDisplay != oldValue { setNeedsLayout() } }
    }
    var hostCursor: NormalizedPoint? {
        didSet { if hostCursor != oldValue { updatePointerRing() } }
    }
    var zoomReset = 0 {
        didSet {
            guard zoomReset != oldValue else { return }
            cancelAllInput()
            typingZoom = nil
            regionRequestTimer?.invalidate()
            zoom = ScreenZoom()
            setNeedsLayout()
        }
    }
    private let pointerRing = CAShapeLayer()
    var touchMode = TouchInterpreter.Mode.scroll {
        didSet {
            guard touchMode != oldValue else { return }
            cancelAllInput()
            interpreter = TouchInterpreter(mode: touchMode)
            setNeedsLayout()
        }
    }
    private var pointerInteraction: UIPointerInteraction?
    private var longPressTimer: DispatchWorkItem?
    // トラックパッドやマウスのクリックは、指と違って押した瞬間に押下として送る。押したボタンを指ごとに保持しておく
    private var pointerButtons: [ObjectIdentifier: MouseButton] = [:]
    // ペンやマウスのボタンを押している間に触れた指や手のひら。押したままのボタンに、指の位置への移動やクリックが割り込まないよう、離すまで無視する
    private var ignoredTouches: Set<ObjectIdentifier> = []
    private var lastScrollTranslation: CGPoint?

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        backgroundColor = .black
        // 拡大した映像がビューの外にはみ出して、操作パネルの下などに描画されないようにする
        clipsToBounds = true
        // 既定の false のままだと 2 本目の指が届かず、2 本指のスクロールが成立しない
        isMultipleTouchEnabled = true
        displayLayer.videoGravity = .resizeAspect
        layer.addSublayer(displayLayer)
        // 映像内のカーソルを見つけやすくする。対応する Mac では実際に報告された位置を使う。
        pointerRing.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        pointerRing.path = UIBezierPath(ovalIn: pointerRing.bounds.insetBy(dx: 1, dy: 1)).cgPath
        pointerRing.fillColor = UIColor.clear.cgColor
        pointerRing.strokeColor = UIColor.systemCyan.cgColor
        pointerRing.lineWidth = 2
        pointerRing.shadowColor = UIColor.black.cgColor
        pointerRing.shadowOpacity = 0.9
        pointerRing.shadowRadius = 1.5
        pointerRing.shadowOffset = .zero
        pointerRing.isHidden = true
        layer.addSublayer(pointerRing)
        isAccessibilityElement = true
        accessibilityIdentifier = "remote-screen"
        accessibilityLabel = "Mac の画面"
        // VoiceOver 中も、指の操作をそのまま Mac に届ける
        accessibilityTraits = .allowsDirectInteraction
        installGestureRecognizers()
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide), name: UIResponder.keyboardWillHideNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(directTypingDidEnd), name: DirectTypingUIView.didEndTyping, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cancelAllInput), name: UIApplication.willResignActiveNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var canBecomeFirstResponder: Bool {
        true
    }

    private lazy var shortcutCommands = HardwareKeys.priorityCommands(action: #selector(forwardShortcut(_:)))

    override var keyCommands: [UIKeyCommand]? {
        shortcutCommands
    }

    @objc private func forwardShortcut(_ command: UIKeyCommand) {
        // 一覧を表示している間にキーを渡すと、ここに届く (押したキーと同様に、Mac へは送らない)
        guard !isCovered else { return }
        HardwareKeys.forwardShortcut(command, send: send)
    }

    // テキスト入力を持たないビューでも、ファーストレスポンダのまま「…」のメニューを開くと iPadOS がソフトウェアキーボードを表示してメニューを隠すので、空の入力ビューに置き換える
    override var inputView: UIView? {
        emptyInputView
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            becomeFirstResponder()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 拡大中にキーボードの表示・非表示や回転で表示範囲が変わったら、表示範囲を要求し直す。前の範囲のままだと縁が黒くなる
        if screenArea != lastScreenArea {
            if !lastScreenArea.isNull, screenArea.width != lastScreenArea.width { cancelAllInput() }
            lastScreenArea = screenArea
            refreshTypingZoom()
            if activeZoom.isZoomed || !shownRegion.isFull { scheduleRegionRequest() }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 受信している映像は shownRegion の範囲だけなので、ディスプレイ全体の中でその範囲が占める位置に配置する
        displayLayer.frame = shownRegion.rect(in: videoRect)
        CATransaction.commit()
        updatePointerRing()
        // キーボードが表示されている間は、その上端は画面下端ではないので、下端からのスワイプを受けない
        interpreter.bottomEdge = isKeyboardShown ? .infinity : bounds.maxY
        interpreter.directContent = isVideoShown ? videoRect.intersection(screenArea) : .null
        // 拡大や回転で Mac のディスプレイの範囲が変わったので、ポインタを隠す範囲を再計算させる
        pointerInteraction?.invalidate()
    }

    // MARK: - キーボード

    // キーボード分は、SwiftUI の余白や keyboardLayoutGuide ではなく、キーボードの通知が伝える位置から決める。
    // キーボード上部のバーを付けた入力欄をプログラムから外すと、どちらもバーの高さ分を残したまま戻らない (通知は正しく画面外を伝える)
    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, let window else { return }
        let frame = window.screen.coordinateSpace.convert(end, to: self)
        // 画面下端に付いていない (フローティングの) キーボードは、映像に重ねるだけにする
        keyboardTop = frame.minY < bounds.maxY && frame.maxY >= bounds.maxY - 1 ? frame.minY : .infinity
        setNeedsLayout()
    }

    // キーボードを閉じたあと、画面に触れなくてもハードウェアキーボードのキーを Mac に届ける (ファーストレスポンダがないとキーは破棄される)
    @objc private func directTypingDidEnd(_: Notification) {
        guard window != nil, !isCovered, !isFirstResponder, !DirectTypingUIView.isTyping else { return }
        becomeFirstResponder()
    }

    @objc private func keyboardWillHide(_: Notification) {
        keyboardTop = .infinity
        setNeedsLayout()
    }

    private var isKeyboardShown: Bool {
        keyboardTop < bounds.maxY - 1
    }

    private func refreshTypingZoom() {
        let previous = typingZoom
        if let inputPoint, isKeyboardShown, DirectTypingUIView.isTyping,
           videoSize.width > 0, videoSize.height > 0, !bounds.isEmpty, !screenArea.isEmpty {
            let original = AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
            typingZoom = zoom.typing(at: inputPoint, original: original, fitted: fittedRect, area: screenArea)
        } else {
            typingZoom = nil
        }
        guard previous != typingZoom else { return }
        setNeedsLayout()
        scheduleRegionRequest()
    }

    /// Mac のディスプレイを表示する範囲。キーボードが表示されている間は、その上までに縮める。
    private var screenArea: CGRect {
        CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, min(keyboardTop, bounds.maxY) - bounds.minY))
    }

    // MARK: - 座標

    /// 等倍のときに映像を配置する位置。
    private var fittedRect: CGRect {
        guard videoSize.width > 0, videoSize.height > 0 else { return screenArea }
        return AVMakeRect(aspectRatio: videoSize, insideRect: screenArea)
    }

    /// 拡大を反映した、映像の配置位置。タッチ位置もここを基準に Mac の座標へ変換する。
    private var videoRect: CGRect {
        activeZoom.rect(fitted: fittedRect, in: screenArea)
    }

    private func normalized(_ location: CGPoint) -> NormalizedPoint {
        let point = pointer.place(at: location, video: videoRect)
        if interpreter.mode == .trackpad { updatePointerRing() }
        return point
    }

    private func updatePointerRing() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        pointerRing.isHidden = touchMode != .trackpad || !isVideoShown || videoRect.intersection(screenArea).isEmpty ||
            !showsCursorRing
        guard !pointerRing.isHidden else { return }
        if cursorDisplay != nil {
            guard let p = hostCursor, VideoRegion.interactive(video: videoRect, area: screenArea)?.includes(p) == true else {
                pointerRing.isHidden = true
                return
            }
            pointerRing.position = CGPoint(x: videoRect.minX + p.x * videoRect.width, y: videoRect.minY + p.y * videoRect.height)
            return
        }
        pointer.move(dx: 0, dy: 0, interval: 0, video: videoRect, area: screenArea)
        pointerRing.position = pointer.location(in: videoRect)
    }

    // MARK: - タッチ

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // 入力欄を触ったあとでも、画面に触れればハードウェアキーボードの入力を Mac に戻す。直接入力中はキーボードを閉じないよう奪わない
        if !isFirstResponder, !DirectTypingUIView.isTyping {
            becomeFirstResponder()
        }
        for touch in touches {
            guard isVideoShown else {
                ignoredTouches.insert(ObjectIdentifier(touch))
                continue
            }
            let location = touch.location(in: self)
            // Apple Pencil は Sidecar と同様に、触れた位置を押してそのまま動かすとドラッグにする (指のスワイプはスクロールのまま)
            if touch.type == .indirectPointer || touch.type == .pencil {
                guard interpreter.directContent.contains(location) else {
                    ignoredTouches.insert(ObjectIdentifier(touch))
                    continue
                }
                cancelFingerInput()
                let button: MouseButton = event?.buttonMask.contains(.secondary) == true ? .right : .left
                pointerButtons[ObjectIdentifier(touch)] = button
                let target = normalized(location)
                sendPointer?([.mouseMove(target), .mouseButton(button, isDown: true, at: target)])
            } else if !pointerButtons.isEmpty {
                ignoredTouches.insert(ObjectIdentifier(touch))
            } else {
                perform(interpreter.began(touch: Self.id(of: touch), at: location, time: touch.timestamp))
            }
        }
        scheduleLongPressIfNeeded()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with _: UIEvent?) {
        for touch in touches {
            let location = touch.location(in: self)
            if pointerButtons[ObjectIdentifier(touch)] != nil {
                sendPointer?([.mouseMove(normalized(location))])
            } else if !ignoredTouches.contains(ObjectIdentifier(touch)) {
                perform(interpreter.moved(touch: Self.id(of: touch), to: location, time: touch.timestamp))
            }
        }
        scheduleLongPressIfNeeded()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with _: UIEvent?) {
        for touch in touches {
            let location = touch.location(in: self)
            if let button = pointerButtons.removeValue(forKey: ObjectIdentifier(touch)) {
                sendPointer?([.mouseButton(button, isDown: false, at: normalized(location))])
            } else if ignoredTouches.remove(ObjectIdentifier(touch)) == nil {
                perform(interpreter.ended(touch: Self.id(of: touch), at: location, time: touch.timestamp))
            }
        }
        scheduleLongPressIfNeeded()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with _: UIEvent?) {
        cancelPendingClick?()
        for touch in touches {
            if let button = pointerButtons.removeValue(forKey: ObjectIdentifier(touch)) {
                sendPointer?([.mouseButton(button, isDown: false, at: normalized(touch.location(in: self)))])
            } else if ignoredTouches.remove(ObjectIdentifier(touch)) == nil {
                perform(interpreter.cancelled(touch: Self.id(of: touch)))
            }
        }
        scheduleLongPressIfNeeded()
    }

    private func scheduleLongPressIfNeeded() {
        guard interpreter.isWaitingForLongPress else {
            longPressTimer?.cancel()
            longPressTimer = nil
            return
        }
        guard longPressTimer == nil else { return }
        let timer = DispatchWorkItem { [weak self] in
            guard let self else { return }
            longPressTimer = nil
            perform(interpreter.longPressTimerFired())
        }
        longPressTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + TouchInterpreter.longPressDuration, execute: timer)
    }

    @objc private func cancelAllInput() {
        cancelPendingClick?()
        cancelFingerInput()
        lastScrollTranslation = nil
        if !pointerButtons.isEmpty {
            sendPointer?(pointerButtons.values.map { .mouseButton($0, isDown: false, at: pointer.position) })
            pointerButtons.removeAll()
        }
    }

    private func cancelFingerInput() {
        longPressTimer?.cancel()
        longPressTimer = nil
        perform(interpreter.cancelAll())
    }

    private func perform(_ actions: [TouchInterpreter.Action]) {
        guard !actions.isEmpty else { return }
        let rect = videoRect
        let visible = VideoRegion.interactive(video: rect, area: screenArea)
        var pointerMessages: [ControlMessage] = []
        defer {
            if !pointerMessages.isEmpty {
                sendPointer?(pointerMessages)
            }
        }
        for action in actions {
            switch action {
            case let .move(point):
                // クリックや 2 本指スクロールの前に、端末が記憶した位置へ戻さない。
                if cursorDisplay != nil { continue }
                pointerMessages.append(.mouseMove(interpreter.mode == .trackpad ? pointer.position : normalized(point)))
            case let .relativeMove(dx, dy, interval):
                if let id = cursorDisplay {
                    guard let visible else { continue }
                    let delta = TouchPointer.delta(dx: dx, dy: dy, interval: interval, sensitivity: pointerSpeed)
                    pointerMessages.append(.trackpad(displayID: id, event: .motion(
                        dx: delta.dx / rect.width, dy: delta.dy / rect.height, within: visible)))
                    continue
                }
                let target = pointer.move(dx: dx, dy: dy, interval: interval, video: rect, area: screenArea, sensitivity: pointerSpeed)
                updatePointerRing()
                pointerMessages.append(.mouseMove(target))
            case let .press(button, isDown, point):
                if isDown && tapFeedback { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                if let id = cursorDisplay {
                    guard !isDown || visible != nil else { continue }
                    pointerMessages.append(.trackpad(displayID: id, event: .button(button, isDown: isDown, within: visible ?? .full)))
                    continue
                }
                let target = interpreter.mode == .trackpad ? pointer.position : normalized(point)
                pointerMessages.append(.mouseButton(button, isDown: isDown, at: target))
            case let .scroll(dx, dy):
                guard let visible else { continue }
                let x = dx / rect.width * scrollMultiplier, y = dy / rect.height * scrollMultiplier
                if let id = cursorDisplay {
                    pointerMessages.append(.trackpad(displayID: id, event: .scroll(dx: x, dy: y, within: visible)))
                } else {
                    pointerMessages.append(.scroll(dx: x, dy: y))
                }
            case .scrollEnded:
                // 指を離したら止める。慣性スクロールさせると、映像の遅延の分だけ表示位置より先まで流れ、思った位置で止められない
                break
            case .longPressRecognized:
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case let .threeFingerSwipe(direction):
                onThreeFingerSwipe?(direction)
            case .bottomEdgeSwipe:
                onBottomEdgeSwipe?()
            case let .zoom(scale, center, translation):
                var changed = activeZoom
                changed.apply(scale: scale, center: center, translation: translation, fitted: fittedRect, area: screenArea)
                if typingZoom != nil { typingZoom = changed } else { zoom = changed }
                setNeedsLayout()
                scheduleRegionRequest()
            }
        }
    }

    /// 拡大が落ち着いたら、表示範囲を Mac に要求する。動かしている間に何度も要求しないよう、少し待つ。
    private func scheduleRegionRequest() {
        regionRequestTimer?.invalidate()
        regionRequestTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let region = self.activeZoom.isZoomed ? VideoRegion.visible(zoomed: self.videoRect, area: self.screenArea) : .full
                self.onRegionRequest?(region)
            }
        }
    }

    private static func id(of touch: UITouch) -> Int {
        ObjectIdentifier(touch).hashValue
    }

    // MARK: - ポインタのホバーとスクロール

    private func installGestureRecognizers() {
        // トラックパッドやマウスホイールのスクロールだけを受け、指のタッチは受けない
        let pointerScroll = UIPanGestureRecognizer(target: self, action: #selector(handlePointerScroll))
        pointerScroll.allowedScrollTypesMask = .all
        pointerScroll.allowedTouchTypes = []
        addGestureRecognizer(pointerScroll)
        addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(handleHover)))
        let pointerInteraction = UIPointerInteraction(delegate: self)
        addInteraction(pointerInteraction)
        self.pointerInteraction = pointerInteraction
    }

    @objc private func handlePointerScroll(_ recognizer: UIPanGestureRecognizer) {
        let rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return }
        switch recognizer.state {
        case .began:
            lastScrollTranslation = nil
            let location = recognizer.location(in: self)
            guard interpreter.directContent.contains(location) else { return }
            lastScrollTranslation = .zero
            sendPointer?([.mouseMove(normalized(location))])
        case .changed:
            guard let previous = lastScrollTranslation else { return }
            let translation = recognizer.translation(in: self)
            let dx = translation.x - previous.x
            let dy = translation.y - previous.y
            lastScrollTranslation = translation
            sendPointer?([.scroll(dx: dx / rect.width, dy: dy / rect.height)])
        default:
            lastScrollTranslation = nil
        }
    }

    @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        let location = recognizer.location(in: self)
        guard interpreter.directContent.contains(location) else { return }
        sendPointer?([.mouseMove(normalized(location))])
    }

    // MARK: - ハードウェアキーボード

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // 操作の一覧などを前面に表示している間は、ファーストレスポンダのままでもキーを Mac へ送らない (離したキーは、押したまま表示したときに残らないよう送る)
        if isCovered || !forward(presses, isDown: true) {
            super.pressesBegan(presses, with: event)
        }
    }

    private var isCovered: Bool {
        window?.rootViewController?.presentedViewController != nil
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, isDown: false) {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if !forward(presses, isDown: false) {
            super.pressesCancelled(presses, with: event)
        }
    }

    private func forward(_ presses: Set<UIPress>, isDown: Bool) -> Bool {
        HardwareKeys.forward(presses, isDown: isDown, send: send)
    }
}

/// iPad のハードウェアキーボードのキーを、そのまま Mac のキーとして送る。
enum HardwareKeys {
    private static let shortcutInputs = "abcdefghijklmnopqrstuvwxyz0123456789,./;'[]-=`\\".map(String.init)
    private static let shortcutModifiers: [UIKeyModifierFlags] = [.command, [.command, .shift], [.command, .alternate], [.command, .control]]

    /// ⌘ との組み合わせを、iPadOS より先に受け取ると宣言するショートカット。
    /// 宣言しないと ⌘F・⌘B・⌘I・⌘E などは iPadOS のメニューや入力機構に取られ、押したキーが届かない。宣言すると押したキーがそのまま presses に届くので、
    /// `action` はそうならなかったときのフォールバックになる。
    static func priorityCommands(action: Selector) -> [UIKeyCommand] {
        shortcutModifiers.flatMap { modifiers in
            shortcutInputs.map { input in
                let command = UIKeyCommand(input: input, modifierFlags: modifiers, action: action)
                command.wantsPriorityOverSystemBehavior = true
                return command
            }
        }
    }

    /// 宣言したショートカットの動作として呼ばれたときに、そのキーを Mac へ送る。修飾キーは押したときに presses で送っている。
    static func forwardShortcut(_ command: UIKeyCommand, send: ((ControlMessage) -> Void)?) {
        guard let input = command.input else { return }
        RemoteKeys.shortcut(input, modifiers: modifiers(from: command.modifierFlags)).forEach { send?($0) }
    }

    static func forward(_ presses: Set<UIPress>, isDown: Bool, send: ((ControlMessage) -> Void)?) -> Bool {
        let keys = presses.compactMap(\.key)
        for key in keys {
            send?(.key(usage: key.keyCode.rawValue, isDown: isDown, modifiers: modifiers(from: key.modifierFlags)))
        }
        return !keys.isEmpty
    }

    private static func modifiers(from flags: UIKeyModifierFlags) -> KeyModifiers {
        var modifiers: KeyModifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        return modifiers
    }
}

// Mac のディスプレイ上では iPad のポインタを隠し、映像に描かれた Mac のポインタだけを見せる。両方だと二重に見え、形 (I ビームなど) は Mac 側にしかない
extension RemoteScreenUIView: UIPointerInteractionDelegate {
    func pointerInteraction(_: UIPointerInteraction, regionFor request: UIPointerRegionRequest, defaultRegion _: UIPointerRegion) -> UIPointerRegion? {
        // 映像が届く前は映像の範囲がディスプレイ全体になるが、Mac のポインタはまだ見えない
        guard isVideoShown else { return nil }
        // 上下や左右の黒い帯と、拡大した映像がキーボードの下に回り込んだところでは、iPad のポインタを表示したままにする
        let screen = videoRect.intersection(screenArea)
        return screen.contains(request.location) ? UIPointerRegion(rect: screen) : nil
    }

    func pointerInteraction(_: UIPointerInteraction, styleFor _: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }
}
