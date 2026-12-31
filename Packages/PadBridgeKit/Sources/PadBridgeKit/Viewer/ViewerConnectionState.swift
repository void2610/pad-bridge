import Foundation

/// 別の Host への接続の状態遷移。再接続の間隔、使用中、使われていないことによる切断をここで決める。
/// 実際の接続とタイマーは `ViewerSession` が行い、ここは判断だけを持つ。
public struct ViewerConnectionState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case connecting
        case connected
        /// 別の端末が使用中。名前が届いていれば確認して切り替えられる。
        case busy(deviceName: String?)
        case reconnecting
        /// 使われていないため Host に手放された。自動では再接続しない。
        case idleStopped
        case closed
    }

    public enum Action: Equatable, Sendable {
        case connect(takeOver: Bool)
        case scheduleReconnect(after: Duration)
    }

    public private(set) var phase: Phase = .connecting
    /// 接続が開いたのに welcome の前に切られたか。Windows のサービス版が許可されていない端末を断るときの形。
    public private(set) var closedBeforeWelcome = false
    private var retryDelay: Duration = .milliseconds(500)
    private var pendingBusyName: String?
    private var reachedReady = false
    private var welcomed = false
    // 使用中の表示のまま空きを確認する接続を試みているか。その接続が切れたら次の確認を予約する
    private var isAttempting = false

    public init() {}

    public mutating func start() -> [Action] {
        phase = .connecting
        retryDelay = .milliseconds(500)
        closedBeforeWelcome = false
        return [.connect(takeOver: false)]
    }

    /// 接続の試みを始めた。welcome が届くまでは接続済みにしない。
    public mutating func attemptStarted() {
        reachedReady = false
        welcomed = false
        pendingBusyName = nil
        isAttempting = true
    }

    /// TCP が開いた。welcome の前に切られたら、相手に断られた可能性がある。
    public mutating func connectionReady() {
        reachedReady = true
    }

    public mutating func welcomeReceived() {
        isAttempting = false
        phase = .connected
        welcomed = true
        closedBeforeWelcome = false
        pendingBusyName = nil
        retryDelay = .milliseconds(500)
    }

    public mutating func hostBusyBy(deviceName: String) {
        pendingBusyName = deviceName
    }

    /// 使用中だった。勝手に奪わず、空くのを待って再接続を試みる。切り替えは確認してから。
    public mutating func hostBusy() -> [Action] {
        isAttempting = false
        phase = .busy(deviceName: pendingBusyName)
        return scheduleReconnect()
    }

    /// 使用中の端末から切り替える確認が取れた。
    public mutating func confirmTakeOver() -> [Action] {
        guard case .busy = phase else { return [] }
        phase = .connecting
        retryDelay = .milliseconds(500)
        closedBeforeWelcome = false
        return [.connect(takeOver: true)]
    }

    /// 使われていないため Host が手放した。自動で再接続し続けず、利用者の操作を待つ。
    public mutating func sessionIdleTimeout() {
        isAttempting = false
        phase = .idleStopped
    }

    /// 接続が切れた。使用中・手放された・閉じたあとの切断では再接続を予約しない。
    public mutating func disconnected() -> [Action] {
        switch phase {
        case .idleStopped, .closed:
            return []
        case .busy:
            // 使用中の表示のまま試みた接続が切れたら、空きの確認を続ける
            guard isAttempting else { return [] }
            isAttempting = false
            closedBeforeWelcome = reachedReady && !welcomed
            return scheduleReconnect()
        case .connecting, .connected, .reconnecting:
            isAttempting = false
            closedBeforeWelcome = reachedReady && !welcomed
            phase = .reconnecting
            return scheduleReconnect()
        }
    }

    /// 利用者が再接続を選んだ。
    public mutating func manualReconnect() -> [Action] {
        guard phase != .closed, phase != .connected else { return [] }
        phase = .connecting
        retryDelay = .milliseconds(500)
        closedBeforeWelcome = false
        return [.connect(takeOver: false)]
    }

    public mutating func close() {
        isAttempting = false
        phase = .closed
    }

    private mutating func scheduleReconnect() -> [Action] {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, .seconds(5))
        return [.scheduleReconnect(after: delay)]
    }
}
