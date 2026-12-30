import Foundation
import Network
import PadBridgeKit
import UIKit

/// UI テスト専用の接続先。実際の Mac には接続せず、127.0.0.1 で操作と映像の両チャネルを受ける。
nonisolated final class LoopbackHost: @unchecked Sendable {
    // シミュレーターには低遅延エンコーダがない。格子と入力位置を示す帯だけの H.264 静止画を使う。
    private struct Frame: Decodable {
        let width: Int
        let height: Int
        let sps: Data
        let pps: Data
        let frame: Data
    }

    // 受信と状態の変更はこのキューのみ。テストからの読み取りも同期する。
    private let queue = DispatchQueue(label: "padbridge.tests.loopback")
    private let frames: [String: Frame]
    private let icons: [String: Data]
    private let listener: NWListener
    private var connections: [MessageChannel] = []
    private var control: MessageChannel?
    private var video: MessageChannel?
    private var frame = "mirror"
    private var messages: [ControlMessage] = []
    private var observing = false
    private var dragInterruption: ControlMessage?
    private var interruptRepeats = false
    private var delayFocus = false
    private var ignoredCanvases = 0
    private var holdFrames = false
    private var holdNextStream = false
    private var skipWelcome = false
    private var delayDisplays = false
    private var busyDevice: String?
    private let windows: Bool
    private let tracksCursor: Bool
    private let numbersClicks: Bool
    private var delayedFocusReply: ControlMessage?
    private var cursor = NormalizedPoint(x: 0.21, y: 0.37)
    private var clicks: [NormalizedPoint] = []
    private let apps = ["Finder", "Safari", "Notes", "Settings", "Preview", "Mail"].compactMap {
        PhoneDockApp(id: "test." + $0, name: $0)
    }

    // 本物のアプリのアイコンを保存せず、Host と同じ寸法の透過 PNG を渡す。
    // Mail は画像が届かない場合の表示も検証するため、意図的に含めない。
    @MainActor private static func dockIcons() -> [String: Data] {
        let samples: [(String, String, UIColor)] = [
            ("Finder", "folder.fill", .systemBlue), ("Safari", "globe", .systemTeal),
            ("Notes", "note.text", .systemOrange), ("Settings", "gearshape.fill", .systemGray),
            ("Preview", "photo", .systemIndigo),
        ]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGFloat(PhoneDockMessage.iconPixels)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size), format: format)
        var icons: [String: Data] = [:]
        for (name, symbol, color) in samples {
            icons["test." + name] = renderer.pngData { context in
                color.setFill()
                UIBezierPath(roundedRect: context.format.bounds.insetBy(dx: 7, dy: 7), cornerRadius: 19).fill()
                let config = UIImage.SymbolConfiguration(pointSize: 37, weight: .medium)
                if let image = UIImage(systemName: symbol, withConfiguration: config)?.withTintColor(.white) {
                    image.draw(at: CGPoint(x: (size - image.size.width) / 2, y: (size - image.size.height) / 2))
                }
            }
        }
        return icons
    }

    @MainActor init(windows: Bool = false, tracksCursor: Bool = false, numbersClicks: Bool = false) throws {
        icons = Self.dockIcons()
        self.tracksCursor = tracksCursor
        self.numbersClicks = numbersClicks
        self.windows = windows
        let bundle = Bundle(for: LoopbackHost.self)
        guard let url = bundle.url(forResource: "TestFrames", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        frames = try JSONDecoder().decode([String: Frame].self, from: Data(contentsOf: url))
        let parameters = NWParameters.padBridge()
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
    }

    var address: String? {
        guard let port = listener.port, port.rawValue != 0 else { return nil }
        return "127.0.0.1:\(port.rawValue)"
    }
    var events: [ControlMessage] { queue.sync { messages } }
    var controlConnections: Int { events.filter { if case .hello(.control, _, _, _) = $0 { true } else { false } }.count }
    var videoConnections: Int { events.filter { if case .hello(.video, _, _, _) = $0 { true } else { false } }.count }
    var canvases: [PhoneCanvas] {
        events.compactMap { if case let .phoneDisplay(canvas) = $0 { canvas } else { nil } }
    }
    var cursorPosition: NormalizedPoint { queue.sync { cursor } }
    var cursorClicks: [NormalizedPoint] { queue.sync { clicks } }
    func moveMouse(to position: NormalizedPoint, display: UInt32 = 1) {
        queue.sync {
            cursor = position
            control?.send(.control(.trackpad(displayID: display, event: .position(position))))
        }
    }
    func clear() { queue.sync { messages.removeAll() } }
    func switchDisplayDuringNextDrag() {
        let second = RemoteDisplay(id: 3, name: "Second", placement: .main)
        queue.sync { dragInterruption = .displays([second], shownID: second.id) }
    }
    func lockDuringNextDrag() { queue.sync { dragInterruption = .macScreenLocked(true) } }
    func lockAfterNextKey() { queue.sync { interruptRepeats = true } }
    func delayNextFocus() { queue.sync { delayFocus = true } }
    func queueOldReply(_ reply: ControlMessage) { queue.sync { delayedFocusReply = reply } }
    func ignoreCanvases(_ count: Int) { queue.sync { ignoredCanvases = count } }
    func markBusy(by name: String) { queue.sync { busyDevice = name } }
    func disconnectControl(skipNextWelcome: Bool = false, delayNextDisplays: Bool = false) {
        queue.sync {
            skipWelcome = skipNextWelcome
            delayDisplays = delayNextDisplays
            control?.cancel()
            video?.cancel()
            control = nil
            video = nil
            observing = false
        }
    }
    func disconnectVideo() {
        queue.sync {
            video?.cancel()
            video = nil
            holdNextStream = true
        }
    }
    func stallVideoUntilReconnect() { queue.sync { holdFrames = true } }
    func switchApp(to id: String) { notify(.phoneDock(.running(apps, frontmost: "test." + id))) }

    func notify(_ event: ControlMessage) { queue.sync { control?.send(.control(event)) } }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        let channel = MessageChannel(connection: connection, queue: queue)
        connections.append(channel)
        channel.start(onStateChange: { _ in }, onMessage: { [weak self, weak channel] wire in
            guard let self, let channel, case let .control(message) = wire else { return }
            self.receive(message, on: channel)
        })
    }

    private func receive(_ message: ControlMessage, on channel: MessageChannel) {
        messages.append(message)
        switch message {
        case .hello(.control, _, _, _), .takeOver:
            control = channel
            if case .takeOver = message { busyDevice = nil }
            if let busyDevice {
                channel.send(.control(.hostBusyBy(deviceName: busyDevice)))
                channel.send(.control(.hostBusy))
                return
            }
            if skipWelcome {
                skipWelcome = false
                return
            }
            let status = HostStatus(canCaptureScreen: true, canControlInput: true,
                                    platform: windows ? .windows : nil, supportsWorkspace: !windows,
                                    supportsTrackpad: tracksCursor ? true : nil,
                                    supportsFocusSequence: numbersClicks ? true : nil)
            channel.send(.control(.welcome(hostName: "Test", status: status)))
            if delayDisplays {
                delayDisplays = false
                frame = "mirror"
                return
            }
            show(nil)
        case .hello(.video, _, _, _):
            video = channel
            holdFrames = holdNextStream
            holdNextStream = false
            sendFrame()
            holdFrames = false
        case .requestKeyFrame:
            sendFrame()
        case let .observeTextFocus(value):
            observing = value
        case let .textFocusSequence(number) where numbersClicks && observing:
            // 直前のクリックの判定がすでにネットワークに載っていた場合。
            if let delayedFocusReply {
                channel.send(.control(delayedFocusReply))
                self.delayedFocusReply = nil
            }
            channel.send(.control(.textFocusSequence(number)))
        case .key(_, false, _) where interruptRepeats:
            interruptRepeats = false
            channel.send(.control(.macScreenLocked(true)))
        case .mouseButton(.left, true, _) where dragInterruption != nil,
             .trackpad(_, .button(.left, true, _)) where dragInterruption != nil:
            guard let dragInterruption else { return }
            self.dragInterruption = nil
            channel.send(.control(dragInterruption))
            if case .displays = dragInterruption { sendFrame() }
        case let .mouseButton(.left, false, point) where observing:
            if delayFocus {
                delayFocus = false
                return
            }
            // 緑の帯の内側が編集可能な入力欄。値そのものは送らない。
            channel.send(.control(.editableFocus((0.74 ... 0.86).contains(point.y))))
        case let .trackpad(id, event) where tracksCursor:
            switch event {
            case .observe(true): break
            case let .motion(dx, dy, region):
                guard let point = region.movingCursor(from: cursor, dx: dx, dy: dy) else { return }
                cursor = point
            case let .button(.left, false, region) where region.includes(cursor):
                clicks.append(cursor)
                if observing {
                    let focus = (0.74 ... 0.86).contains(cursor.y) ? cursor : nil
                    channel.send(.control(.trackpad(displayID: id, event: .focus(focus))))
                }
            default: return
            }
            channel.send(.control(.trackpad(displayID: id, event: .position(cursor))))
        case let .phoneDisplay(canvas):
            if canvas != nil, ignoredCanvases > 0 {
                ignoredCanvases -= 1
                return
            }
            show(canvas)
        case let .phoneDock(.requestIcon(id)):
            channel.send(.control(.phoneDock(.icon(id: id, png: icons[id]))))
        case .phoneDock(.requestCatalog):
            channel.send(.control(.phoneDock(.catalog(apps, offset: 0, hasMore: false))))
        case let .phoneDock(.activate(id)):
            channel.send(.control(.phoneDock(.running(apps, frontmost: id))))
        default: break
        }
    }

    private func show(_ canvas: PhoneCanvas?) {
        var displays = [RemoteDisplay(id: 1, name: "Test", placement: .main)]
        if let canvas {
            let aspect = Double(canvas.width) / Double(canvas.height)
            frame = aspect < 0.68 ? "portrait" : aspect < 1 ? "pad" : aspect > 1.9 ? "landscape" : "mirror"
            displays.append(RemoteDisplay(id: 2, name: "Test phone", placement: .right))
            control?.send(.control(.phoneDisplayResult(canvas, available: true)))
            control?.send(.control(.phoneDock(.running(apps, frontmost: apps.first?.id))))
        } else {
            frame = "mirror"
        }
        control?.send(.control(.displays(displays, shownID: canvas == nil ? 1 : 2)))
        sendFrame()
    }

    private func sendFrame() {
        guard let video, let image = frames[frame] else { return }
        let format = VideoFormat(codec: .h264, width: image.width, height: image.height, parameterSets: [image.sps, image.pps])
        video.send(.videoFormat(format))
        if holdFrames { return }
        let time = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        video.send(.videoFrame(VideoFrame(isKeyFrame: true, presentationTimeMicros: time, data: image.frame)))
    }
}
