import Observation
import PadBridgeKit
import UIKit

/// キーボードの表示中だけ、そのすぐ上に表示されるキーボード上部のバー。ソフトウェアキーボードにない esc・修飾キー・矢印・英数/かな・長音を置く。
final class KeyAccessoryBar: UIInputView, UIInputViewAudioFeedback {
    private enum Key {
        case tap(String, usage: Int, repeats: Bool)
        case modifier(String, KeyModifiers)
        case gap
        case paste
    }

    private static let escapeUsage = 0x29
    private static let keys: [Key] = [
        .tap("esc", usage: escapeUsage, repeats: false),
        .tap("Tab", usage: RemoteKeys.tab, repeats: false),
        .modifier("⌃", .control),
        .modifier("⌥", .option),
        .modifier("⌘", .command),
        .modifier("⇧", .shift),
        .gap,
        .tap("←", usage: KeyboardMapping.ArrowUsage.left, repeats: true),
        .tap("↓", usage: KeyboardMapping.ArrowUsage.down, repeats: true),
        .tap("↑", usage: KeyboardMapping.ArrowUsage.up, repeats: true),
        .tap("→", usage: KeyboardMapping.ArrowUsage.right, repeats: true),
        .gap,
        .paste,
        .gap,
        // 右端までスワイプすると英数・かな・長音が一度に見える並びにする。
        .tap("英数", usage: 0x91, repeats: false),
        .tap("かな", usage: 0x90, repeats: false),
        // 英字配列のキーボードでは - が記号面にしかないので、かなモードで「ー」になる - のキーを置く
        .tap("ー", usage: 0x2D, repeats: true),
    ]

    private weak var session: HostSession?
    var dismissKeyboard: (() -> Void)?
    var composeText: (() -> Void)?
    var openPanel: (() -> Void)?
    private let editButton = KeyCapButton(title: "編集")
    private let stopVoice = UIButton(type: .system)
    private var modifierButtons: [(KeyModifiers, KeyCapButton)] = []
    // 英数・かなのキー。Mac の文字入力で有効な方を示す
    private var inputModeButtons: [(MacInputMode, KeyCapButton)] = []
    // iPad でコピーした文字を Mac に挿入する。システムのペーストボタンなら、iOS がペーストの許可を確認しない
    private let pasteControl: UIPasteControl = {
        var configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .medium
        // iOS が別に描画するのでバーのダーク外観に従わない。ほかのキー (ダークの灰色のボタン、実測 #262629) と同じ色を直接渡す
        configuration.baseBackgroundColor = UIColor(red: 0x26 / 255, green: 0x26 / 255, blue: 0x29 / 255, alpha: 1)
        configuration.baseForegroundColor = .white
        return UIPasteControl(configuration: configuration)
    }()

    /// ペーストボタンが押されたときに、コピーした文字を受け取るファーストレスポンダ。
    weak var pasteTarget: UIPasteConfigurationSupporting? {
        get { pasteControl.target }
        set { pasteControl.target = newValue }
    }

    init(session: HostSession) {
        self.session = session
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 52), inputViewStyle: .keyboard)
        // バーの背面は Mac のディスプレイ外の黒い背景なので、ライトモードの黒い文字だとキー上でほとんど読めない。常にダーク外観にする
        overrideUserInterfaceStyle = .dark
        allowsSelfSizing = true
        buildKeys()
        observeModifiers()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 52)
    }

    // キーを押したときに、iPad のキーボードと同じクリック音を再生できるようにする (設定の「キーボードのクリック」に従う)
    var enableInputClicksWhenVisible: Bool {
        true
    }

    private func buildKeys() {
        // 先頭の Esc / Tab は日本語入力や矢印までスクロールしても指の届く位置に固定する。
        let leadingKeys = UIStackView()
        leadingKeys.spacing = 2
        leadingKeys.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leadingKeys)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 2
        stack.alignment = .center
        for key in Self.keys {
            switch key {
            case let .tap(title, usage, repeats):
                // 1 回だけ有効な修飾キーは最初の 1 回で解除されるので、押し始めに有効だった修飾キーを保持してリピートにも使う (⇧ のあと ← を押し続けて選択を広げ続けられるように)
                var heldModifiers: KeyModifiers = []
                let button = RepeatingButton(title: title, repeats: repeats, session: session) { [weak self] isFirst in
                    guard let session = self?.session else { return }
                    if isFirst {
                        heldModifiers = session.modifierLatch.active
                        session.tapKey(usage: usage)
                    } else {
                        session.tapKey(usage: usage, modifiers: heldModifiers)
                    }
                }
                if let mode = Self.inputMode(ofUsage: usage) {
                    inputModeButtons.append((mode, button))
                }
                if usage == Self.escapeUsage || usage == RemoteKeys.tab {
                    button.widthAnchor.constraint(equalToConstant: 44).isActive = true
                    // 操作テストの識別子は従来のキー表記に保つ。
                    if usage == RemoteKeys.tab { button.accessibilityIdentifier = "⇥" }
                    leadingKeys.addArrangedSubview(button)
                } else {
                    stack.addArrangedSubview(button)
                }
            case let .modifier(title, modifier):
                let button = KeyCapButton(title: title)
                button.addAction(UIAction { [weak self] _ in self?.session?.toggleModifier(modifier) }, for: .primaryActionTriggered)
                modifierButtons.append((modifier, button))
                stack.addArrangedSubview(button)
            case .gap:
                let spacer = UIView()
                spacer.widthAnchor.constraint(equalToConstant: 2).isActive = true
                stack.addArrangedSubview(spacer)
            case .paste:
                pasteControl.widthAnchor.constraint(equalToConstant: 52).isActive = true
                pasteControl.heightAnchor.constraint(equalToConstant: 44).isActive = true
                stack.addArrangedSubview(pasteControl)
            }
        }

        // 縦向きなどで幅が足りなくても、全部のキーに横スクロールで届くようにする
        let scroll = KeyScrollView()
        scroll.accessibilityIdentifier = "keyboard-keys"
        // iOS のスクロールバーは横に払った直後の長押しをドラッグとして受け取る。
        scroll.showsHorizontalScrollIndicator = false
        // 既定ではスクロールかどうかの判定中にキーの押下が遅れ、短く押すと押下表示がほとんど出ない
        scroll.delaysContentTouches = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        addSubview(scroll)
        // 横スクロール中も閉じる操作と編集メニューには届くようにする。
        editButton.showsMenuAsPrimaryAction = true
        editButton.accessibilityLabel = "編集ショートカット"
        editButton.accessibilityIdentifier = "keyboard-edit"
        let dismiss = UIButton(type: .system)
        dismiss.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        dismiss.tintColor = .label
        dismiss.accessibilityLabel = "キーボードを閉じる"
        dismiss.accessibilityIdentifier = "keyboard-dismiss"
        dismiss.addAction(UIAction { [weak self] _ in self?.dismissKeyboard?() }, for: .touchUpInside)
        // スマホモードではキーボードに Dock が隠れる。音声入力中だけ停止ボタンを残す。
        stopVoice.setImage(UIImage(systemName: "stop.circle.fill"), for: .normal)
        stopVoice.setPreferredSymbolConfiguration(.init(pointSize: 24, weight: .medium), forImageIn: .normal)
        stopVoice.tintColor = .systemRed
        stopVoice.accessibilityLabel = "音声入力を停止"
        stopVoice.accessibilityIdentifier = "keyboard-stop-voice"
        stopVoice.addAction(UIAction { [weak self] _ in self?.session?.setVoiceInput(false) }, for: .touchUpInside)
        let fixed = UIStackView(arrangedSubviews: [stopVoice, editButton, dismiss])
        fixed.alignment = .center
        fixed.spacing = 2
        fixed.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fixed)
        NSLayoutConstraint.activate([
            leadingKeys.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 4),
            leadingKeys.centerYAnchor.constraint(equalTo: centerYAnchor),
            leadingKeys.heightAnchor.constraint(equalToConstant: 44),
            scroll.leadingAnchor.constraint(equalTo: leadingKeys.trailingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: fixed.leadingAnchor, constant: -2),
            fixed.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -4),
            fixed.centerYAnchor.constraint(equalTo: centerYAnchor),
            stopVoice.widthAnchor.constraint(equalToConstant: 44).withPriority(.defaultHigh),
            stopVoice.heightAnchor.constraint(equalToConstant: 44),
            editButton.heightAnchor.constraint(equalToConstant: 44),
            editButton.widthAnchor.constraint(equalToConstant: 44),
            dismiss.widthAnchor.constraint(equalToConstant: 44),
            dismiss.heightAnchor.constraint(equalToConstant: 44),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            stack.heightAnchor.constraint(equalToConstant: 44),
            // キーが少なく幅に余裕があるときは中央に寄せる
            stack.centerXAnchor.constraint(equalTo: scroll.centerXAnchor).withPriority(.defaultLow),
            scroll.contentLayoutGuide.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor),
        ])
    }

    private func editMenu(isWindows: Bool) -> UIMenu {
        let command: KeyModifiers = isWindows ? .control : .command
        func shortcut(_ title: String, _ symbol: String, _ usage: Int, shift: Bool = false) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: symbol)) { [weak self] _ in
                self?.session?.sendShortcut(usage: usage, modifiers: shift ? command.union(.shift) : command)
            }
        }
        let target = isWindows ? "PC" : "Mac"
        return UIMenu(children: [
            UIAction(title: "端末で入力", image: UIImage(systemName: "square.and.pencil")) { [weak self] _ in
                self?.composeText?()
            },
            UIAction(title: "操作パネルを開く", image: UIImage(systemName: "slider.horizontal.3")) { [weak self] _ in
                self?.openPanel?()
            },
            shortcut("すべて選択", "selection.pin.in.out", 0x04),
            shortcut("コピー", "doc.on.doc", 0x06),
            shortcut("\(target) のペースト", "clipboard", 0x19),
            shortcut("カット", "scissors", 0x1B),
            shortcut("取り消す", "arrow.uturn.backward", 0x1D),
            shortcut("やり直す", "arrow.uturn.forward", isWindows ? 0x1C : 0x1D, shift: !isWindows),
            shortcut("検索", "magnifyingglass", 0x09),
        ])
    }

    /// 修飾キーは、次の 1 回だけ有効な状態とロック状態を色の濃さで示す。クリックで解除されたときも追従させる。
    /// 英数・かなは、Mac で有効な方を薄い色で示す。Mac で直接切り替えたときも追従させる。
    private func observeModifiers() {
        withObservationTracking {
            refreshModifiers()
        } onChange: { [weak self] in
            DispatchQueue.main.async { self?.observeModifiers() }
        }
    }

    private func refreshModifiers() {
        guard let session else { return }
        stopVoice.isHidden = session.isWindows || !session.isVoiceInputActive
        editButton.menu = editMenu(isWindows: session.isWindows)
        for (modifier, button) in modifierButtons {
            button.showLatchState(session.modifierLatch.state(of: modifier))
            // Windows では Ctrl / Alt / Win / Shift の表記にする (.command が Win キーになる)
            button.setTitle(Self.modifierTitle(modifier, isWindows: session.isWindows))
        }
        let inputMode = session.macInputMode
        for (mode, button) in inputModeButtons {
            button.showCurrent(mode == inputMode)
        }
    }

    private static func modifierTitle(_ modifier: KeyModifiers, isWindows: Bool) -> String {
        switch (modifier, isWindows) {
        case (.control, true): "Ctrl"
        case (.option, true): "Alt"
        case (.command, true): "Win"
        case (.shift, true): "Shift"
        case (.control, false): "⌃"
        case (.option, false): "⌥"
        case (.command, false): "⌘"
        default: "⇧"
        }
    }

    private static func inputMode(ofUsage usage: Int) -> MacInputMode? {
        switch usage {
        case 0x91: .alphanumeric
        case 0x90: .kana
        default: nil
        }
    }
}

/// キーの上から触れ始めても横スクロールできるようにする。
private final class KeyScrollView: UIScrollView {
    private let marker = UIView()

    override func layoutSubviews() {
        super.layoutSubviews()
        if marker.superview == nil {
            marker.backgroundColor = .white.withAlphaComponent(0.32)
            marker.layer.cornerRadius = 1
            marker.isUserInteractionEnabled = false
            addSubview(marker)
        }
        let frame = BridgeStyle.scrollMarker(visible: bounds.width, content: contentSize.width, offset: contentOffset.x)
        marker.frame = frame.offsetBy(dx: bounds.minX, dy: bounds.maxY - frame.height - 1)
    }

    override func touchesShouldCancel(in _: UIView) -> Bool {
        true
    }
}

/// キーボードのキーに似せたボタン。
fileprivate class KeyCapButton: UIButton {
    private var latchState = ModifierLatch.State.off
    private var isCurrent = false

    init(title: String) {
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.gray()
        configuration.title = title
        configuration.cornerStyle = .medium
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 17, weight: .medium)
            return attributes
        }
        self.configuration = configuration
        widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        accessibilityLabel = title
        addAction(UIAction { _ in UIDevice.current.playInputClick() }, for: .touchDown)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setTitle(_ title: String) {
        guard configuration?.title != title else { return }
        configuration?.title = title
        accessibilityLabel = title
    }

    /// 英数・かなのキーで、文字入力がこのキー側になっているか。
    func showCurrent(_ isCurrent: Bool) {
        guard self.isCurrent != isCurrent else { return }
        self.isCurrent = isCurrent
        setNeedsUpdateConfiguration()
        accessibilityValue = isCurrent ? "入力中" : nil
    }

    func showLatchState(_ state: ModifierLatch.State) {
        latchState = state
        setNeedsUpdateConfiguration()
        accessibilityValue = state == .off ? "オフ" : state == .once ? "次の 1 回" : "ロック"
    }

    override func updateConfiguration() {
        guard var configuration else { return }
        // 押している間は色と大きさをはっきり変え、指で隠れていても押したことが分かるようにする
        switch (isHighlighted, latchState) {
        case (true, _):
            configuration.baseBackgroundColor = .tintColor
            configuration.baseForegroundColor = .white
        case (false, .off) where isCurrent:
            configuration.baseBackgroundColor = .tintColor.withAlphaComponent(0.35)
            configuration.baseForegroundColor = .label
        case (false, .off):
            configuration.baseBackgroundColor = nil
            configuration.baseForegroundColor = nil
        case (false, .once):
            configuration.baseBackgroundColor = .tintColor.withAlphaComponent(0.35)
            configuration.baseForegroundColor = .label
        case (false, .locked):
            configuration.baseBackgroundColor = .tintColor
            configuration.baseForegroundColor = .white
        }
        self.configuration = configuration
        let transform = isHighlighted ? CGAffineTransform(scaleX: 0.9, y: 0.9) : .identity
        UIView.animate(withDuration: 0.08, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.transform = transform
        }
    }
}

/// 指を離したときに 1 回送信し、押し続けると実際のキーボードと同様にリピートする。
/// 押した瞬間に送信すると、バーを横スクロールしようとしてキーの上から触れただけでもキーが送信されてしまう。押下は表示とサウンドですぐに伝える。
private final class RepeatingButton: KeyCapButton {
    /// 押し始めの 1 回目は true、押し続けてリピートする 2 回目以降は false で呼ぶ。
    private let fire: (_ isFirst: Bool) -> Void
    private let repeats: Bool
    private var timer: Timer?
    private var didRepeat = false
    private weak var session: HostSession?
    private var inputGeneration: UInt64?

    init(title: String, repeats: Bool, session: HostSession?, fire: @escaping (_ isFirst: Bool) -> Void) {
        self.session = session
        self.fire = fire
        self.repeats = repeats
        super.init(title: title)
        addAction(UIAction { [weak self] _ in self?.press() }, for: .touchDown)
        addAction(UIAction { [weak self] _ in self?.release() }, for: .touchUpInside)
        for event: UIControl.Event in [.touchUpOutside, .touchCancel] {
            addAction(UIAction { [weak self] _ in self?.stopRepeating() }, for: event)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopRepeating() }
    }

    private func press() {
        stopRepeating()
        inputGeneration = session?.activeInputGeneration
        didRepeat = false
        guard repeats, inputGeneration != nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.fireIfCurrent() else { return }
                self.didRepeat = true
                self.timer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { [weak self] timer in
                    if MainActor.assumeIsolated({ self?.fireIfCurrent() }) != true { timer.invalidate() }
                }
            }
        }
    }

    private func fireIfCurrent() -> Bool {
        guard let inputGeneration, inputGeneration == session?.activeInputGeneration else { return false }
        fire(!didRepeat)
        return true
    }

    private func release() {
        if !didRepeat { _ = fireIfCurrent() }
        stopRepeating()
    }

    private func stopRepeating() {
        inputGeneration = nil
        timer?.invalidate()
        timer = nil
    }
}

private extension NSLayoutConstraint {
    func withPriority(_ priority: UILayoutPriority) -> NSLayoutConstraint {
        self.priority = priority
        return self
    }
}
