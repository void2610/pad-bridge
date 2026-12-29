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
        dock.prepareWindow = { [weak self] pid, frame in
            guard let self, streaming, !approving, canvas != nil else { return false }
            if configureTask == nil { await phone.prepareWindow(pid: pid, frame: frame) }
            return streaming && !approving && canvas != nil
        }
        dock.didOpen = { [weak self] app in self?.scheduleFit(expectedPID: app.processIdentifier) }
        phone.onDesktopSizeChange = { [weak self] width, height in
            guard let self, let canvas, configureTask == nil, streaming, !approving else { return }
            configure(canvas, adjustedSize: (width, height))
        }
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

    func scheduleFit(expectedPID: pid_t? = nil) {
        guard streaming, !approving, canvas != nil, phone.displayID != nil, configureTask == nil else { return }
        fitTask?.cancel()
        fitTask = Task { [weak self] in
            for _ in 0 ..< 10 {
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, !Task.isCancelled, streaming, !approving else { return }
                if let expectedPID, NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedPID { continue }
                dock.updateRunning()
                guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { continue }
                phone.fitFrontWindow()
                // AX が移動成功を返したあと、アプリ自身が元の画面に戻す場合がある。
                // WindowServer でも表示位置を確認して、未反映の場合だけ再試行する。
                for _ in 0 ..< 4 {
                    try? await Task.sleep(for: .milliseconds(550))
                    guard !Task.isCancelled, streaming, !approving, let id = phone.displayID,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    dock.updateRunning()
                    if let frame = HostPhoneDock.frontWindow(of: pid),
                       CGDisplayBounds(id).insetBy(dx: -1, dy: -1).contains(frame) { return }
                    phone.fitFrontWindow()
                }
                return
            }
        }
    }

    func receiveDock(_ message: PhoneDockMessage) {
        if case .activate = message {
            guard !approving else { return }
            fitTask?.cancel()
            phone.pauseFitting()
        }
        dock.receive(message)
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

    func configure(_ requested: PhoneCanvas?, adjustedSize: (width: Int, height: Int)? = nil) {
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
        phone.pauseFitting()
        phone.canvas = requested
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
                let size = adjustedSize ?? (width: requested.width, height: requested.height)
                try phone.configure(width: size.width, height: size.height, scale: requested.scale)
                // CG の登録から NSScreen の反映までは非同期。反映前には切り替えない。
                for _ in 0 ..< 25 {
                    try await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    if let id = phone.displayID, phone.prepareForStreaming(), DisplayCatalog.current().usableAreas[id] != nil {
                        configureTask = nil
                        select(id)
                        if adjustedSize == nil {
                            send(.phoneDisplayResult(requested, available: true))
                            dock.start()
                        }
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
