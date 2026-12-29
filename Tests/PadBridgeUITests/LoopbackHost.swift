import Foundation
import Network
import PadBridgeKit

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
    private let listener: NWListener
    private var connections: [MessageChannel] = []
    private var control: MessageChannel?
    private var video: MessageChannel?
    private var frame = "mirror"
    private var messages: [ControlMessage] = []
    private var observing = false
    private var interruptDrag = false
    private var delayFocus = false
    private let windows: Bool
    private let tracksCursor: Bool
    private var cursor = NormalizedPoint(x: 0.21, y: 0.37)
    private var clicks: [NormalizedPoint] = []
    private let apps = ["Finder", "Safari", "Notes", "Settings", "Preview", "Mail"].compactMap {
        PhoneDockApp(id: "test." + $0, name: $0)
    }

    init(windows: Bool = false, tracksCursor: Bool = false) throws {
        self.tracksCursor = tracksCursor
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

    var address: String? { listener.port.map { "127.0.0.1:\($0.rawValue)" } }
    var events: [ControlMessage] { queue.sync { messages } }
    var cursorPosition: NormalizedPoint { queue.sync { cursor } }
    var cursorClicks: [NormalizedPoint] { queue.sync { clicks } }
    func moveMouse(to position: NormalizedPoint, display: UInt32 = 1) {
        queue.sync {
            cursor = position
            control?.send(.control(.trackpad(displayID: display, event: .position(position))))
        }
    }
    func clear() { queue.sync { messages.removeAll() } }
    func switchDisplayDuringNextDrag() { queue.sync { interruptDrag = true } }
    func delayNextFocus() { queue.sync { delayFocus = true } }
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
        case .hello(.control, _, _, _):
            control = channel
            let status = HostStatus(canCaptureScreen: true, canControlInput: true,
                                    platform: windows ? .windows : nil, supportsWorkspace: !windows,
                                    supportsTrackpad: tracksCursor ? true : nil)
            channel.send(.control(.welcome(hostName: "Test", status: status)))
            show(nil)
        case .hello(.video, _, _, _):
            video = channel
            sendFrame()
        case .requestKeyFrame:
            sendFrame()
        case let .observeTextFocus(value):
            observing = value
        case .mouseButton(.left, true, _) where interruptDrag,
             .trackpad(_, .button(.left, true, _)) where interruptDrag:
            interruptDrag = false
            let second = RemoteDisplay(id: 3, name: "Second", placement: .main)
            channel.send(.control(.displays([second], shownID: second.id)))
            sendFrame()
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
            show(canvas)
        case let .phoneDock(.requestIcon(id)):
            channel.send(.control(.phoneDock(.icon(id: id, png: nil))))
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
        let time = Int64(ProcessInfo.processInfo.systemUptime * 1_000_000)
        video.send(.videoFrame(VideoFrame(isKeyFrame: true, presentationTimeMicros: time, data: image.frame)))
    }
}
