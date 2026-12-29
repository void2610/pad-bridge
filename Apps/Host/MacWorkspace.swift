import AppKit
import os
import PadBridgeKit

/// 操作用の接続ごとに作成する。AppKit とディスプレイの寿命はメインスレッドで管理する。
@MainActor
final class MacWorkspace {
    private static let logger = Logger(subsystem: "dev.void2610.padbridge.host", category: "phone-display")
    private let phone = PhoneDisplay()
    private let dock = HostPhoneDock()
    let transfer = HostTransfer()
    private var canvas: PhoneCanvas?
    private var configureTask: Task<Void, Never>?
    private var fitTask: Task<Void, Never>?
    private var verificationTask: Task<Void, Never>?
    private var streaming = false
    private var approving = false
    private let send: (ControlMessage) -> Void
    private let select: (CGDirectDisplayID?) -> Void

    init(send: @escaping (ControlMessage) -> Void,
         select: @escaping (CGDirectDisplayID?) -> Void,
         approval: @escaping (HostTransfer.ApprovalReady?) -> Void) {
        self.send = send
        self.select = select
        dock.send = { send(.phoneDock($0)) }
        transfer.send = { send(.transfer($0)) }
        transfer.approvalChanged = { [weak self] value in
            self?.approving = value != nil
            if value != nil {
                self?.fitTask?.cancel()
                self?.phone.pauseFitting()
            } else {
                self?.scheduleFit()
            }
            approval(value)
        }
        phone.onFullScreenChange = { send(.phoneFullScreen($0)) }
    }

    func setStreaming(_ enabled: Bool) {
        streaming = enabled
        if enabled {
            if canvas != nil, configureTask == nil { scheduleFit() }
        } else {
            fitTask?.cancel()
            phone.pauseFitting()
        }
    }

    func scheduleFit() {
        guard streaming, !approving, canvas != nil, phone.displayID != nil else { return }
        fitTask?.cancel()
        fitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, !approving else { return }
            phone.fitFrontWindow()
        }
    }

    func receiveDock(_ message: PhoneDockMessage) {
        if case .activate = message, approving { return }
        dock.receive(message)
        if case .activate = message { scheduleFit() }
    }

    func verifyDisplay(_ id: CGDirectDisplayID) {
        guard phone.displayID == id, configureTask == nil, verificationTask == nil else { return }
        verificationTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            verificationTask = nil
            if phone.isReady, DisplayCatalog.current().displays.contains(where: { $0.id == id }) {
                select(id)
            } else {
                failDisplay()
            }
        }
    }

    func configure(_ requested: PhoneCanvas?) {
        verificationTask?.cancel()
        verificationTask = nil
        configureTask?.cancel()
        fitTask?.cancel()
        guard let requested else {
            configureTask = nil
            canvas = nil
            dock.reset()
            phone.stop()
            select(nil)
            return
        }
        canvas = requested
        configureTask = Task { [weak self] in
            // 回転・ウィンドウサイズ変更の途中で連続生成しない。
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            do {
                let trusted = AXIsProcessTrusted()
                let capture = CGPreflightScreenCaptureAccess()
                guard requested.isSupported, trusted, capture else {
                    Self.logger.error("Phone display unavailable: supported=\(requested.isSupported), accessibility=\(trusted), capture=\(capture)")
                    failDisplay()
                    return
                }
                try phone.configure(width: requested.width, height: requested.height, scale: requested.scale)
                // CG の登録から NSScreen の反映までは非同期。反映前には切り替えない。
                for _ in 0 ..< 25 {
                    try await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    if let id = phone.displayID, phone.prepareForStreaming(), DisplayCatalog.current().usableAreas[id] != nil {
                        configureTask = nil
                        select(id)
                        send(.phoneDisplayResult(requested, available: true))
                        dock.start()
                        scheduleFit()
                        return
                    }
                }
                phone.logTimeout()
            } catch {
                if Task.isCancelled { return }
                Self.logger.error("Phone display failed for \(requested.width)x\(requested.height): \(String(describing: error), privacy: .public)")
            }
            failDisplay()
        }
    }

    func failDisplay() {
        guard let canvas else { return }
        configure(nil)
        send(.phoneDisplayResult(canvas, available: false))
    }

    func reset() {
        transfer.reset()
        configure(nil)
    }
}
