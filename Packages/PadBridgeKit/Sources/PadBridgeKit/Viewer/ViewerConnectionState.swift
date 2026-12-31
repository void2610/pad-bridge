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
        /// 自分自身の Host だったため断った。自動では再接続しない。
        case refusedSelf
        case closed
    }

    public enum Action: Equatable, Sendable {
        case connect(takeOver: Bool)
        case scheduleReconnect(after: Duration)
    }

    public private(set) var phase: Phase = .connecting
    /// 接続が開いたのに welcome の前に切られたか。Windows のサービス版が許可されていない端末を断るときの形。
    public private(set) var closedBeforeWelcome = false
    /// 一度でも接続できたか。初回の失敗と切断後の再接続で表示を分ける。
    public private(set) var hasConnectedOnce = false
    /// 接続できていない試みの連続回数。長く続いたら確かめることを示す。
    public private(set) var consecutiveFailures = 0
    private var retryDelay: Duration = .milliseconds(500)
    private var pendingBusyName: String?
    private var reachedReady = false
    private var welcomed = false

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
    }

    /// TCP が開いた。welcome の前に切られたら、相手に断られた可能性がある。
    public mutating func connectionReady() {
        reachedReady = true
    }

    public mutating func welcomeReceived() {
        phase = .connected
        hasConnectedOnce = true
        consecutiveFailures = 0
        welcomed = true
        closedBeforeWelcome = false
        pendingBusyName = nil
        retryDelay = .milliseconds(500)
    }

    public mutating func hostBusyBy(deviceName: String) {
        pendingBusyName = deviceName
    }

    /// 使用中だった。勝手に奪わない。自動で再試行もしない
    /// (使っている端末の回線が一瞬切れた隙に奪ってしまうため)。
    /// 再試行と切り替えは、どちらも利用者のボタン操作でだけ行う。
    public mutating func hostBusy() -> [Action] {
        phase = .busy(deviceName: pendingBusyName)
        return []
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
        phase = .idleStopped
    }

    /// TCP がつながった相手が自分自身の Host だった。hello を送らずに断り、再接続もしない。
    public mutating func refuseSelf() {
        phase = .refusedSelf
    }

    /// 接続が切れた。使用中・手放された・閉じたあとの切断では再接続を予約しない。
    public mutating func disconnected() -> [Action] {
        switch phase {
        case .idleStopped, .refusedSelf, .closed, .busy:
            // 使用中は自動で再試行しない。手放された・断った・閉じたあとも同じ
            return []
        case .connecting, .connected, .reconnecting:
            closedBeforeWelcome = reachedReady && !welcomed
            if phase != .connected {
                consecutiveFailures += 1
            }
            phase = .reconnecting
            return scheduleReconnect()
        }
    }

    /// 利用者が再接続・もう一度試すを選んだ。使用中でも奪わずに試すだけ。
    public mutating func manualReconnect() -> [Action] {
        guard phase != .closed, phase != .connected, phase != .refusedSelf else { return [] }
        phase = .connecting
        retryDelay = .milliseconds(500)
        closedBeforeWelcome = false
        return [.connect(takeOver: false)]
    }

    public mutating func close() {
        phase = .closed
    }

    private mutating func scheduleReconnect() -> [Action] {
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, .seconds(5))
        return [.scheduleReconnect(after: delay)]
    }
}
