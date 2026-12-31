import AppKit
import PadBridgeKit
import SwiftUI

/// 相手の映像を表示し、マウスとキーボードの入力を受けるビュー。
/// 映像の上では手元のカーソルを隠す (相手のカーソルが映像に写るため)。
@MainActor
final class ViewerScreenView: NSView {
    weak var controller: ViewerWindowController?
    var session: ViewerSession? {
        didSet {
            if oldValue !== session {
                oldValue?.renderer.displayLayer.removeFromSuperlayer()
                if let session {
                    layer?.addSublayer(session.renderer.displayLayer)
                }
                needsLayout = true
                refreshCursor()
            }
        }
    }

    private var pressedButtons: Set<MouseButton> = []
    private var isCursorHidden = false

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        guard let session else { return }
        let rect = ViewerGeometry.aspectFitRect(videoSize: session.videoSize, in: bounds)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        session.renderer.displayLayer.frame = rect
        session.renderer.displayLayer.contentsGravity = .resize
        CATransaction.commit()
    }

    /// 映像が表示されている矩形。黒い余白を除く。
    var videoRect: CGRect {
        guard let session else { return .zero }
        return ViewerGeometry.aspectFitRect(videoSize: session.videoSize, in: bounds)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self
        ))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            showCursor()
        }
    }

    // MARK: - カーソル

    /// 映像の上では手元のカーソルを隠し、外れたら必ず戻す。
    func refreshCursor(at point: NSPoint? = nil) {
        let point = point ?? window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
        let shouldHide = window?.isKeyWindow == true
            && session?.phase == .connected
            && session?.isVideoShown == true
            && videoRect.contains(point)
        if shouldHide, !isCursorHidden {
            NSCursor.hide()
            isCursorHidden = true
        } else if !shouldHide {
            showCursor()
        }
    }

    func showCursor() {
        guard isCursorHidden else { return }
        NSCursor.unhide()
        isCursorHidden = false
    }

    // MARK: - マウス

    override func mouseEntered(with event: NSEvent) {
        refreshCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        showCursor()
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        refreshCursor(at: point)
        guard let normalized = ViewerGeometry.normalizedPoint(point, in: videoRect) else { return }
        session?.sendMouseMove(normalized)
    }

    override func mouseDown(with event: NSEvent) {
        press(.left, isDown: true, event: event)
    }

    override func mouseUp(with event: NSEvent) {
        press(.left, isDown: false, event: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        press(.right, isDown: true, event: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        press(.right, isDown: false, event: event)
    }

    override func mouseDragged(with event: NSEvent) {
        drag(event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        drag(event)
    }

    private func press(_ button: MouseButton, isDown: Bool, event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if isDown {
            // 黒い余白は押さない
            guard let normalized = ViewerGeometry.normalizedPoint(point, in: videoRect) else { return }
            pressedButtons.insert(button)
            session?.sendMouseButton(button, isDown: true, at: normalized)
        } else {
            guard pressedButtons.remove(button) != nil,
                  let normalized = ViewerGeometry.normalizedPoint(point, in: videoRect, clamp: true) else { return }
            session?.sendMouseButton(button, isDown: false, at: normalized)
        }
        refreshCursor(at: point)
    }

    private func drag(_ event: NSEvent) {
        guard !pressedButtons.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        // 外へ出ても端に丸めてドラッグを続ける
        guard let normalized = ViewerGeometry.normalizedPoint(point, in: videoRect, clamp: true) else { return }
        session?.sendMouseMove(normalized)
        refreshCursor(at: point)
    }

    override func scrollWheel(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let normalized = ViewerGeometry.normalizedPoint(point, in: videoRect),
              let fraction = ViewerScroll.fraction(
                  deltaX: event.scrollingDeltaX,
                  deltaY: event.scrollingDeltaY,
                  hasPreciseDeltas: event.hasPreciseScrollingDeltas,
                  videoRectSize: videoRect.size
              ) else { return }
        // スクロール先が相手のカーソル位置になるよう、先に移動を送る
        session?.sendMouseMove(normalized)
        session?.sendScroll(dx: fraction.dx, dy: fraction.dy)
    }

    // MARK: - キーボード

    // 手元の IME には渡さず、キーとしてそのまま相手へ送る (相手の IME で変換する)。
    // 英数・かなもキーとして送る。
    override func keyDown(with event: NSEvent) {
        controller?.handleKeyDown(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue), isRepeat: event.isARepeat)
    }

    override func keyUp(with event: NSEvent) {
        controller?.handleKeyUp(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue))
    }

    override func flagsChanged(with event: NSEvent) {
        controller?.handleFlagsChanged(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let controller else { return super.performKeyEquivalent(with: event) }
        // 送信が有効なら ⌘W なども相手へ送る。⌘Q で常駐の Host を終了させず、
        // 送れないときは見る側のウィンドウを閉じるだけにする
        switch ViewerKeyEquivalentAction.decide(
            keyCode: event.keyCode,
            rawFlags: UInt64(event.modifierFlags.rawValue),
            captureEnabled: controller.captureEnabled,
            canSendInput: session?.canSendInput == true,
            tapActive: controller.isTapActive
        ) {
        case .forward:
            controller.handleKeyDown(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue), isRepeat: event.isARepeat)
            return true
        case .forwardAndRelease:
            // タップがないと ⌘ を押している間の keyUp が届かない。押下の直後に解放も送り、
            // ⌘ を押したまま同じショートカットを続けても2回目が重複として捨てられないようにする
            controller.handleKeyDown(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue), isRepeat: event.isARepeat)
            if !event.isARepeat {
                controller.handleKeyUp(keyCode: event.keyCode, rawFlags: UInt64(event.modifierFlags.rawValue))
            }
            return true
        case .closeViewer:
            window?.close()
            return true
        case .passThrough:
            return super.performKeyEquivalent(with: event)
        }
    }

}

struct ViewerScreenViewRepresentable: NSViewRepresentable {
    let controller: ViewerWindowController
    let session: ViewerSession

    func makeNSView(context: Context) -> ViewerScreenView {
        let view = ViewerScreenView()
        view.controller = controller
        view.session = session
        controller.screenView = view
        return view
    }

    func updateNSView(_ view: ViewerScreenView, context: Context) {
        view.controller = controller
        if view.session !== session {
            view.session = session
        }
        view.needsLayout = true
        view.refreshCursor()
    }
}
