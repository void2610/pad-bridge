using System.Diagnostics;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// iPad から届いた操作を、SendInput として Windows に注入する。HostServer の入力キュー上でのみ使う。
/// キー入力と文字入力の内容はログに残さない。確認用の安全装置 (InputSafetyOptions) を
/// 指定したときだけ、送るはずだった内容をログに書くか、対象プロセス以外へ渡さない。
public sealed class InputInjector
{
    // 離した通知が届かずに繰り返し続けても、ここで止める
    private static readonly TimeSpan MaxKeyRepeatDuration = TimeSpan.FromSeconds(30);

    private readonly HeldModifiers _heldModifiers = new();
    private readonly HashSet<MouseButton> _pressedButtons = [];
    private readonly HashSet<int> _pressedUsages = [];
    private readonly ScrollWheel _scrollWheel = new();
    private readonly ClickSnapper _clickSnapper = new();
    private readonly InputSafetyOptions _safety;
    private readonly InputGate _gate;
    // システム全体に効くキーとして渡さなかったもの。解放も渡さない
    private readonly HashSet<int> _suppressedUsages = [];
    // 止めたときに押しっぱなしを離す間は、判定を通さずに解放だけを送る
    private bool _bypassingGate;
    private DisplayInfo? _display;
    private (double X, double Y) _location;

    private readonly System.Threading.Timer _repeatTimer;
    private (int Usage, KeyModifiers Modifiers)? _repeatKey;
    private DateTime _repeatStartedAt;
    private readonly TimeSpan _repeatDelay;
    private readonly TimeSpan _repeatInterval;

    private readonly Action<Action> _post;
    private readonly Func<DesktopKind>? _desktopKind;
    private readonly InputTelemetry? _telemetry;
    private long _sendFailureCount;

    /// post は入力キューへ処理を積むためのもの。キーリピートも同じキューで送る。
    public InputInjector(Action<Action> post, InputSafetyOptions? safety = null,
        Func<DesktopKind>? desktopKind = null, InputTelemetry? telemetry = null)
    {
        _post = post;
        _desktopKind = desktopKind;
        _telemetry = telemetry;
        _safety = safety ?? InputSafetyOptions.None;
        _gate = new InputGate(_safety.OnlyProcessId);
        // Windows のキーボード設定の「表示までの待ち時間」と「表示の間隔」に合わせる
        var delay = 1;
        var speed = 31;
        NativeMethods.SystemParametersInfo(NativeMethods.SpiGetKeyboardDelay, 0, ref delay, 0);
        NativeMethods.SystemParametersInfo(NativeMethods.SpiGetKeyboardSpeed, 0, ref speed, 0);
        _repeatDelay = TimeSpan.FromMilliseconds(250 * (Math.Clamp(delay, 0, 3) + 1));
        _repeatInterval = TimeSpan.FromMilliseconds(1000.0 / (2.5 + Math.Clamp(speed, 0, 31) * 27.5 / 31));
        _repeatTimer = new System.Threading.Timer(_ => _post(PostKeyRepeat), null, Timeout.Infinite, Timeout.Infinite);
    }

    public void SetDisplay(DisplayInfo? display) => _display = display;

    /// 表示するディスプレイを選び直したときに、ポインタをそのディスプレイの中央へ移動する。
    /// 対象プロセスを限る確認では、中央が対象ウィンドウの外なら移動しない
    /// (ディスプレイの選択自体は入力ではないので、確認を止めはしない)。
    public void MoveToDisplayCenter()
    {
        if (!_safety.LogOnly && _safety.OnlyProcessId is { } target)
        {
            var center = ScreenPoint(new NormalizedPoint(0.5, 0.5));
            var context = GateContext(center);
            if (context.ForegroundProcessId != target
                || context.PointInsideForegroundWindow != true
                || context.TopWindowProcessId != target)
            {
                Log.Write("対象ウィンドウの外なので、表示先の中央へポインタを移動しませんでした");
                return;
            }
        }
        Move(new NormalizedPoint(0.5, 0.5));
    }

    /// 対象プロセスを限る確認で、この入力を渡してよいか。
    /// 外れたらこの入力を捨て、押しっぱなしを離して、以後の入力を全部止める。
    private bool PassesGate(bool isSystemKey, bool needsPoint, (double X, double Y)? point, string description)
    {
        if (_bypassingGate || _safety.LogOnly || _safety.OnlyProcessId is null)
        {
            return true;
        }
        var wasStopped = _gate.IsStopped;
        var verdict = _gate.Evaluate(isSystemKey, needsPoint,
            needsPoint && point is { } at ? GateContext(at) : GateContext(null));
        switch (verdict)
        {
            case InputGateVerdict.Allow:
                return true;
            case InputGateVerdict.SuppressSystemKey:
                _telemetry?.RecordDropped(InputDropReason.SafetyGate);
                Log.Write($"システム全体に効くキーなので渡しませんでした: {description}");
                return false;
            default:
                _telemetry?.RecordDropped(InputDropReason.SafetyGate);
                if (!wasStopped)
                {
                    Log.Write($"入力を止めました: {_gate.StopReason} (捨てた入力: {description})");
                    ReleaseHeldInput();
                }
                else if (description != "マウス移動")
                {
                    Log.Write($"入力を止めているので捨てました: {description}");
                }
                return false;
        }
    }

    private InputGateContext GateContext((double X, double Y)? point)
    {
        var foreground = NativeMethods.GetForegroundWindow();
        int? foregroundProcessId = null;
        bool? inside = null;
        if (foreground != IntPtr.Zero)
        {
            NativeMethods.GetWindowThreadProcessId(foreground, out var processId);
            foregroundProcessId = (int)processId;
            if (point is { } at)
            {
                inside = NativeMethods.GetWindowRect(foreground, out var rect)
                    && at.X >= rect.Left && at.X < rect.Right
                    && at.Y >= rect.Top && at.Y < rect.Bottom;
            }
        }
        int? topProcessId = null;
        if (point is { } position)
        {
            var top = NativeMethods.WindowFromPoint(
                new Point { X = (int)Math.Round(position.X), Y = (int)Math.Round(position.Y) });
            if (top != IntPtr.Zero)
            {
                var root = NativeMethods.GetAncestor(top, NativeMethods.GaRoot);
                NativeMethods.GetWindowThreadProcessId(
                    root != IntPtr.Zero ? root : top, out var processId);
                topProcessId = (int)processId;
            }
        }
        return new InputGateContext(foregroundProcessId, inside, topProcessId);
    }

    public void Handle(ControlMessage message)
    {
        switch (message)
        {
            case ControlMessage.MouseMove move:
                Move(move.Point);
                break;
            case ControlMessage.MouseButtonMessage button:
                Press(button.Button, button.IsDown, button.At);
                break;
            case ControlMessage.Scroll scroll:
                Scroll(scroll.Dx, scroll.Dy);
                break;
            case ControlMessage.Key key:
                Key(key.Usage, key.IsDown, key.Modifiers);
                break;
            case ControlMessage.InsertText insertText:
                InsertText(insertText.Text);
                break;
            case ControlMessage.DesktopSwipe swipe:
                DesktopSwipe(swipe.Direction);
                break;
            case ControlMessage.ShowDock:
                ShowStartMenu();
                break;
            case ControlMessage.ReleaseHeldInput:
                ReleaseHeldInput();
                break;
        }
    }

    /// 接続が切れたときに、押しっぱなしのボタンやキーが残らないよう全部離す。
    public void ReleaseAll() => ReleaseHeldInput();

    /// 省電力で消えている画面を、0 移動の相対マウス入力で起こす。
    /// 押しっぱなしや文字入力が残らないよう、ボタンもキーも押さず座標も動かさない。
    /// ロック画面・サインイン画面や確認用の安全装置では何もしない。
    public void WakeDisplay()
    {
        var kind = _desktopKind?.Invoke() ?? DesktopKind.Default;
        if (!DisplayWakePolicy.ShouldWake(kind, _safety))
        {
            return;
        }
        SendMouse(NativeMethods.MouseEventMove, 0, 0, 0);
    }

    /// ロック画面へ入ったとき用。解放の入力をロック画面へ送らないよう、
    /// 送らずに押しっぱなしの記録だけを忘れる。
    public void ForgetHeldInput()
    {
        StopKeyRepeat();
        _pressedButtons.Clear();
        _pressedUsages.Clear();
        _suppressedUsages.Clear();
        _heldModifiers.RemoveAll();
    }

    private bool IsDefaultDesktop => _desktopKind is null || _desktopKind() == DesktopKind.Default;

    /// 入力以外の操作が対象プロセスの条件から外れたときに、以後の入力を全部止める。
    public void StopForSafety(string reason)
    {
        if (_safety.LogOnly || _gate.IsStopped)
        {
            return;
        }
        _gate.ForceStop(reason);
        if (_gate.IsStopped)
        {
            Log.Write($"入力を止めました: {reason}");
            ReleaseHeldInput();
        }
    }

    /// 押したままのボタンとキーを離す。解放は安全装置で止めている間も送る。
    public void ReleaseHeldInput()
    {
        StopKeyRepeat();
        _bypassingGate = true;
        try
        {
            foreach (var button in _pressedButtons.ToList())
            {
                Press(button, isDown: false, at: null);
            }
            foreach (var usage in _pressedUsages.ToList())
            {
                if (_safety.LogOnly)
                {
                    Log.Write(InputLog.Key(usage, isDown: false, _heldModifiers.Modifiers)
                        + " (押しっぱなしの解除)");
                }
                SendKeyUsage(usage, isDown: false);
            }
        }
        finally
        {
            _bypassingGate = false;
        }
        _pressedUsages.Clear();
        _suppressedUsages.Clear();
        _heldModifiers.RemoveAll();
    }

    private DisplayRect DisplayBounds => _display?.Bounds ?? MainDisplayBounds();

    private static DisplayRect MainDisplayBounds()
    {
        var displays = DisplayCatalog.Read();
        var main = displays.FirstOrDefault(display => display.IsMain) ?? displays.FirstOrDefault();
        return main?.Bounds ?? new DisplayRect(0, 0, 1920, 1080);
    }

    private (double X, double Y) ScreenPoint(NormalizedPoint point)
    {
        var bounds = DisplayBounds;
        // 右端と下端 (割合 1) は隣のディスプレイの端にあたるので、表示中のディスプレイの内側に収める
        return (Math.Min(bounds.MinX + point.X * bounds.Width, bounds.MaxX - 1),
            Math.Min(bounds.MinY + point.Y * bounds.Height, bounds.MaxY - 1));
    }

    // SendInput の絶対座標は、仮想デスクトップ全体に対する 0...65535
    private static (int X, int Y) AbsolutePoint(double x, double y)
    {
        var left = NativeMethods.GetSystemMetrics(NativeMethods.SmXVirtualScreen);
        var top = NativeMethods.GetSystemMetrics(NativeMethods.SmYVirtualScreen);
        var width = Math.Max(NativeMethods.GetSystemMetrics(NativeMethods.SmCxVirtualScreen), 1);
        var height = Math.Max(NativeMethods.GetSystemMetrics(NativeMethods.SmCyVirtualScreen), 1);
        return (Math.Clamp((int)Math.Round((x - left + 0.5) * 65535.0 / width), 0, 65535),
            Math.Clamp((int)Math.Round((y - top + 0.5) * 65535.0 / height), 0, 65535));
    }

    private void Move(NormalizedPoint point)
    {
        var location = ScreenPoint(point);
        if (!PassesGate(isSystemKey: false, needsPoint: false, location, "マウス移動"))
        {
            return;
        }
        _location = location;
        if (_safety.LogOnly)
        {
            Log.Write(InputLog.MouseMove(_location.X, _location.Y));
            return;
        }
        var (x, y) = AbsolutePoint(_location.X, _location.Y);
        SendMouse(NativeMethods.MouseEventMove | NativeMethods.MouseEventAbsolute
            | NativeMethods.MouseEventVirtualDesk, x, y, 0);
    }

    private void Press(MouseButton button, bool isDown, NormalizedPoint? at)
    {
        var location = at is { } point ? ScreenPoint(point) : _location;
        var description = $"マウス {(button == MouseButton.Left ? "左" : "右")}ボタン"
            + $" {(isDown ? "押下" : "解放")} 位置=({location.X:F0},{location.Y:F0})";
        if (!PassesGate(isSystemKey: false, needsPoint: true, location, description))
        {
            return;
        }
        if (isDown)
        {
            // 指のタップのずれでダブルクリックにならないよう、時間内・16pt 相当以内の
            // 2 回目は 1 回目と同じ位置で押す (Mac 版の ClickCounter と同じ考え)。
            // 離すときは実際の位置のまま送る。近い位置で離す短いドラッグを無かったことにしないため
            var time = Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;
            var interval = NativeMethods.GetDoubleClickTime() / 1000.0;
            var maxDistance = 16 * (_display?.Scale ?? 1);
            var snapped = _clickSnapper.PreviewDown(button, location.X, location.Y,
                time, interval, maxDistance);
            // 位置合わせで送る位置が変わったら、変わった後の位置でも判定してから送る
            if (snapped != location
                && !PassesGate(isSystemKey: false, needsPoint: true, snapped,
                    $"マウス {(button == MouseButton.Left ? "左" : "右")}ボタン"
                    + $" 押下 位置=({snapped.X:F0},{snapped.Y:F0})"))
            {
                return;
            }
            _location = _clickSnapper.RegisterDown(button, location.X, location.Y,
                time, interval, maxDistance);
            _pressedButtons.Add(button);
        }
        else
        {
            _location = location;
            _pressedButtons.Remove(button);
        }
        if (_safety.LogOnly)
        {
            Log.Write(InputLog.MouseButtonPress(button, isDown, _location.X, _location.Y));
            return;
        }
        var (x, y) = AbsolutePoint(_location.X, _location.Y);
        var flags = (button, isDown) switch
        {
            (MouseButton.Left, true) => NativeMethods.MouseEventLeftDown,
            (MouseButton.Left, false) => NativeMethods.MouseEventLeftUp,
            (MouseButton.Right, true) => NativeMethods.MouseEventRightDown,
            _ => NativeMethods.MouseEventRightUp,
        };
        SendMouse(NativeMethods.MouseEventMove | NativeMethods.MouseEventAbsolute
            | NativeMethods.MouseEventVirtualDesk | flags, x, y, 0);
    }

    private void Scroll(double dx, double dy)
    {
        var bounds = DisplayBounds;
        // スクロール前にカーソルは移動しない (現在位置で効く)
        if (_scrollWheel.Deltas(dx, dy, bounds.Width, bounds.Height) is not { } deltas)
        {
            return;
        }
        if (!PassesGate(isSystemKey: false, needsPoint: true, _location,
                $"スクロール 量=({deltas.DeltaX},{deltas.DeltaY}) 位置=({_location.X:F0},{_location.Y:F0})"))
        {
            return;
        }
        if (_safety.LogOnly)
        {
            Log.Write(InputLog.Scroll(deltas.DeltaX, deltas.DeltaY, _location.X, _location.Y));
            return;
        }
        if (deltas.DeltaY != 0)
        {
            SendMouse(NativeMethods.MouseEventWheel, 0, 0, (uint)deltas.DeltaY);
        }
        if (deltas.DeltaX != 0)
        {
            SendMouse(NativeMethods.MouseEventHorizontalWheel, 0, 0, (uint)deltas.DeltaX);
        }
    }

    private void Key(int usage, bool isDown, KeyModifiers modifiers)
    {
        // 英数・かなは IME の切・入
        if (usage is KeyMapping.UsageEisu or KeyMapping.UsageKana)
        {
            // UAC の確認画面では IME を切り替えない (戻ったときに今までどおり使えるようにする)
            if (!IsDefaultDesktop)
            {
                _telemetry?.RecordDropped(InputDropReason.NonDefaultDesktop);
                return;
            }
            if (isDown && PassesGate(isSystemKey: false, needsPoint: false, null,
                    usage == KeyMapping.UsageKana ? "かな (IME を入)" : "英数 (IME を切)"))
            {
                SetImeOpen(usage == KeyMapping.UsageKana);
            }
            return;
        }
        if (KeyMapping.ForHidUsage(usage) is null)
        {
            _telemetry?.RecordDropped(InputDropReason.UnsupportedKey);
            return;
        }
        if (!isDown && _suppressedUsages.Remove(usage))
        {
            // 押下を渡さなかったシステム全体に効くキーの解放も渡さない
            return;
        }
        var effective = _heldModifiers.Effective(usage, modifiers);
        if (!PassesGate(SystemKeys.IsSystemKey(usage, effective), needsPoint: false, null,
                $"キー usage=0x{usage:X2} {(isDown ? "押下" : "解放")} 修飾キー={InputLog.Modifiers(effective)}"))
        {
            if (isDown && !_gate.IsStopped)
            {
                _suppressedUsages.Add(usage);
            }
            return;
        }
        if (_safety.LogOnly)
        {
            Log.Write(InputLog.Key(usage, isDown, effective));
        }
        else
        {
            // メッセージの modifiers にだけある修飾キーは、キーの前後で押して離す
            var missing = KeyMapping.IsModifierUsage(usage)
                ? []
                : _heldModifiers.MissingUsages(effective).ToList();
            foreach (var missingUsage in missing)
            {
                SendKeyUsage(missingUsage, isDown: true);
            }
            SendKeyUsage(usage, isDown);
            foreach (var missingUsage in missing.AsEnumerable().Reverse())
            {
                SendKeyUsage(missingUsage, isDown: false);
            }
        }
        _heldModifiers.Apply(usage, isDown);
        if (isDown)
        {
            _pressedUsages.Add(usage);
        }
        else
        {
            _pressedUsages.Remove(usage);
        }
        UpdateKeyRepeat(usage, isDown, effective);
    }

    private void SendKeyUsage(int usage, bool isDown)
    {
        if (KeyMapping.ForHidUsage(usage) is not { } key)
        {
            return;
        }
        var flags = (isDown ? 0u : NativeMethods.KeyEventKeyUp)
            | (key.IsExtended ? NativeMethods.KeyEventExtendedKey : 0);
        var input = new NativeMethods.Input
        {
            Type = NativeMethods.InputKeyboard,
            Union = new NativeMethods.InputUnion
            {
                Keyboard = key.ScanCode != 0
                    ? new NativeMethods.KeyboardInput
                    {
                        ScanCode = (ushort)key.ScanCode,
                        Flags = flags | NativeMethods.KeyEventScanCode,
                    }
                    : new NativeMethods.KeyboardInput
                    {
                        VirtualKey = (ushort)key.VirtualKey,
                        Flags = flags,
                    },
            },
        };
        Send([input]);
    }

    /// 文字をそのまま入力する。クリップボードは使わない。
    /// 改行は Unicode の文字では多くのアプリで改行にならないので、Enter キーで送る。
    private void InsertText(string text)
    {
        if (text.Length == 0)
        {
            return;
        }
        if (!PassesGate(isSystemKey: false, needsPoint: false, null, "文字入力"))
        {
            return;
        }
        if (_safety.LogOnly)
        {
            Log.Write(InputLog.InsertText(text));
            return;
        }
        var inputs = new List<NativeMethods.Input>();
        foreach (var segment in InsertTextPlan.Segments(text))
        {
            if (segment.Kind == InsertTextPlan.SegmentKind.Enter)
            {
                inputs.Add(KeyboardInput(0x0D, 0x1C, isDown: true, scanCodeFlag: true));
                inputs.Add(KeyboardInput(0x0D, 0x1C, isDown: false, scanCodeFlag: true));
                continue;
            }
            foreach (var unit in segment.Text)
            {
                foreach (var isDown in new[] { true, false })
                {
                    inputs.Add(new NativeMethods.Input
                    {
                        Type = NativeMethods.InputKeyboard,
                        Union = new NativeMethods.InputUnion
                        {
                            Keyboard = new NativeMethods.KeyboardInput
                            {
                                ScanCode = unit,
                                Flags = NativeMethods.KeyEventUnicode
                                    | (isDown ? 0 : NativeMethods.KeyEventKeyUp),
                            },
                        },
                    });
                }
            }
        }
        Send(inputs.ToArray());
    }

    // SendInput で押したキーは OS が繰り返さないので、Mac 版と同じく自分で繰り返す
    private void UpdateKeyRepeat(int usage, bool isDown, KeyModifiers modifiers)
    {
        if (KeyMapping.IsModifierUsage(usage))
        {
            if (_repeatKey is { } repeat)
            {
                _repeatKey = (repeat.Usage, _heldModifiers.Effective(repeat.Usage, repeat.Modifiers));
            }
            return;
        }
        if (isDown)
        {
            _repeatKey = (usage, modifiers);
            _repeatStartedAt = DateTime.UtcNow;
            _repeatTimer.Change(_repeatDelay, _repeatInterval);
        }
        else if (_repeatKey?.Usage == usage)
        {
            StopKeyRepeat();
        }
    }

    private void StopKeyRepeat()
    {
        _repeatKey = null;
        _repeatTimer.Change(Timeout.Infinite, Timeout.Infinite);
    }

    private void PostKeyRepeat()
    {
        if (_repeatKey is not { } repeat || DateTime.UtcNow - _repeatStartedAt > MaxKeyRepeatDuration)
        {
            StopKeyRepeat();
            return;
        }
        if (!PassesGate(SystemKeys.IsSystemKey(repeat.Usage, repeat.Modifiers),
                needsPoint: false, null, $"キーリピート usage=0x{repeat.Usage:X2}"))
        {
            return;
        }
        if (_safety.LogOnly)
        {
            Log.Write(InputLog.Key(repeat.Usage, isDown: true, repeat.Modifiers) + " (キーリピート)");
            return;
        }
        var missing = _heldModifiers.MissingUsages(repeat.Modifiers).ToList();
        foreach (var missingUsage in missing)
        {
            SendKeyUsage(missingUsage, isDown: true);
        }
        SendKeyUsage(repeat.Usage, isDown: true);
        foreach (var missingUsage in missing.AsEnumerable().Reverse())
        {
            SendKeyUsage(missingUsage, isDown: false);
        }
    }

    /// 3 本指スワイプ。左右は仮想デスクトップの切り替え、上はタスクビュー、下はデスクトップの表示。
    private void DesktopSwipe(SwipeDirection direction)
    {
        if (!IsDefaultDesktop)
        {
            _telemetry?.RecordDropped(InputDropReason.NonDefaultDesktop);
            return;
        }
        var description = direction switch
        {
            SwipeDirection.Left => "仮想デスクトップを右へ (Win+Ctrl+→)",
            SwipeDirection.Right => "仮想デスクトップを左へ (Win+Ctrl+←)",
            SwipeDirection.Up => "タスクビュー (Win+Tab)",
            _ => "デスクトップの表示 (Win+D)",
        };
        if (!PassesGate(isSystemKey: true, needsPoint: false, null, description))
        {
            return;
        }
        if (_safety.LogOnly)
        {
            Log.Write($"入力(ログのみ): {description}");
            return;
        }
        switch (direction)
        {
            case SwipeDirection.Left:
                // 左へスワイプすると右隣のデスクトップへ移る (トラックパッドと同じ)
                TapWithModifiers([0xE0, 0xE3], 0x4F);
                break;
            case SwipeDirection.Right:
                TapWithModifiers([0xE0, 0xE3], 0x50);
                break;
            case SwipeDirection.Up:
                TapWithModifiers([0xE3], 0x2B);
                break;
            case SwipeDirection.Down:
                TapWithModifiers([0xE3], 0x07);
                break;
        }
    }

    /// Dock の表示にあたるものとして、スタートメニューを開く。
    private void ShowStartMenu()
    {
        if (!IsDefaultDesktop)
        {
            _telemetry?.RecordDropped(InputDropReason.NonDefaultDesktop);
            return;
        }
        if (!PassesGate(isSystemKey: true, needsPoint: false, null, "スタートメニュー (Win)"))
        {
            return;
        }
        if (_safety.LogOnly)
        {
            Log.Write("入力(ログのみ): スタートメニュー (Win)");
            return;
        }
        if (_heldModifiers.Modifiers.HasFlag(KeyModifiers.Command))
        {
            return;
        }
        SendKeyUsage(0xE3, isDown: true);
        SendKeyUsage(0xE3, isDown: false);
    }

    private void TapWithModifiers(int[] modifierUsages, int usage)
    {
        foreach (var modifierUsage in modifierUsages)
        {
            if (!_pressedUsages.Contains(modifierUsage))
            {
                SendKeyUsage(modifierUsage, isDown: true);
            }
        }
        SendKeyUsage(usage, isDown: true);
        SendKeyUsage(usage, isDown: false);
        foreach (var modifierUsage in modifierUsages.Reverse())
        {
            if (!_pressedUsages.Contains(modifierUsage))
            {
                SendKeyUsage(modifierUsage, isDown: false);
            }
        }
    }

    /// IME が入っているか。Host が監視した状態と、ここで切り替えた結果で更新する。
    public bool KnownImeOpen { get; set; }

    /// IME の入・切。VK_IME_ON / VK_IME_OFF で切り替える。
    /// 英数ではキーボード配列を切り替えない (日本語キーボードしか無い PC でも効く)。
    /// ただし前面が日本語以外の配列だと VK_IME_ON が効かないので、かなのときだけ
    /// 日本語配列への切り替えを依頼してから入れる。変換中は VK_IME_OFF が効かないことが
    /// あるので、切り替わらなければ WM_IME_CONTROL で直接入・切する。
    public void SetImeOpen(bool open)
    {
        if (_safety.LogOnly)
        {
            // PostMessage も WM_IME_CONTROL も送らない
            Log.Write(InputLog.Ime(open));
            KnownImeOpen = open;
            return;
        }
        var description = open ? "かな (IME を入)" : "英数 (IME を切)";
        var foreground = NativeMethods.GetForegroundWindow();
        if (open && foreground != IntPtr.Zero && !IsJapaneseLayout(foreground))
        {
            if (!RequestJapaneseLayout(foreground, description))
            {
                return;
            }
            // 配列が切り替わる前に VK_IME_ON を送ると効かないので、少し待つ
            for (var i = 0; i < 30 && !IsJapaneseLayout(foreground); i++)
            {
                Thread.Sleep(10);
            }
        }
        // 待つ間に前面が変わりうるので、キーを送る直前にもう一度判定する
        if (!PassesGate(isSystemKey: false, needsPoint: false, null, description))
        {
            return;
        }
        foreground = NativeMethods.GetForegroundWindow();
        var virtualKey = open ? 0x16 : 0x1A; // VK_IME_ON / VK_IME_OFF
        Send(
        [
            KeyboardInput(virtualKey, 0, isDown: true),
            KeyboardInput(virtualKey, 0, isDown: false),
        ]);
        if (foreground != IntPtr.Zero)
        {
            // WM_IME_CONTROL を送る直前にもう一度判定する
            if (!PassesGate(isSystemKey: false, needsPoint: false, null, description))
            {
                return;
            }
            if (ImeControl(foreground, NativeMethods.ImcGetOpenStatus, 0) is { } current
                && (current != 0) != open
                && PassesGate(isSystemKey: false, needsPoint: false, null, description))
            {
                ImeControl(foreground, NativeMethods.ImcSetOpenStatus, open ? 1 : 0);
            }
        }
        KnownImeOpen = open;
        Log.Write($"IME を{(open ? "入" : "切")}にしました");
    }

    private static bool IsJapaneseLayout(IntPtr window)
    {
        var threadId = NativeMethods.GetWindowThreadProcessId(window, out _);
        return ((int)NativeMethods.GetKeyboardLayout(threadId) & 0xFFFF) == 0x0411;
    }

    /// 判定で止めたら false。日本語配列が無ければ、今までどおり何もせず true。
    private bool RequestJapaneseLayout(IntPtr window, string description)
    {
        var count = NativeMethods.GetKeyboardLayoutList(0, []);
        if (count <= 0)
        {
            return true;
        }
        var layouts = new IntPtr[count];
        NativeMethods.GetKeyboardLayoutList(count, layouts);
        foreach (var layout in layouts)
        {
            if (((int)layout & 0xFFFF) == 0x0411)
            {
                // PostMessage を送る直前にもう一度判定する
                if (!PassesGate(isSystemKey: false, needsPoint: false, null, description))
                {
                    return false;
                }
                NativeMethods.PostMessage(window, NativeMethods.WmInputLangChangeRequest,
                    IntPtr.Zero, layout);
                return true;
            }
        }
        return true;
    }

    /// 既定の IME ウィンドウへの WM_IME_CONTROL。相手が固まっていても止まらないよう時間切れ付き。
    private static int? ImeControl(IntPtr window, int command, int value)
    {
        var imeWindow = NativeMethods.ImmGetDefaultIMEWnd(window);
        if (imeWindow == IntPtr.Zero)
        {
            return null;
        }
        var sent = NativeMethods.SendMessageTimeout(imeWindow, NativeMethods.WmImeControl,
            new IntPtr(command), new IntPtr(value), NativeMethods.SmtoAbortIfHung, 50, out var result);
        return sent == IntPtr.Zero ? null : result.ToInt32();
    }

    private static NativeMethods.Input KeyboardInput(
        int virtualKey, int scanCode, bool isDown, bool scanCodeFlag = false) => new()
    {
        Type = NativeMethods.InputKeyboard,
        Union = new NativeMethods.InputUnion
        {
            Keyboard = new NativeMethods.KeyboardInput
            {
                VirtualKey = scanCodeFlag ? (ushort)0 : (ushort)virtualKey,
                ScanCode = (ushort)scanCode,
                Flags = (isDown ? 0 : NativeMethods.KeyEventKeyUp)
                    | (scanCodeFlag ? NativeMethods.KeyEventScanCode : 0),
            },
        },
    };

    private void SendMouse(uint flags, int x, int y, uint data)
    {
        if (_safety.LogOnly)
        {
            return;
        }
        Send(
        [
            new NativeMethods.Input
            {
                Type = NativeMethods.InputMouse,
                Union = new NativeMethods.InputUnion
                {
                    Mouse = new NativeMethods.MouseInput { Dx = x, Dy = y, MouseData = data, Flags = flags },
                },
            },
        ]);
    }

    private void Send(NativeMethods.Input[] inputs)
    {
        // ログだけの確認では、どの経路からも SendInput に渡さない
        if (_safety.LogOnly || inputs.Length == 0)
        {
            return;
        }
        var sent = NativeMethods.SendInput((uint)inputs.Length, inputs,
            System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.Input>());
        if (sent != inputs.Length)
        {
            _telemetry?.RecordDropped(InputDropReason.SendFailed);
            // 内容は残さず、エラー番号だけ残す。続くときは間引く
            var error = System.Runtime.InteropServices.Marshal.GetLastWin32Error();
            if (++_sendFailureCount == 1 || _sendFailureCount % 100 == 0)
            {
                Log.Write($"入力を送れませんでした ({sent}/{inputs.Length}、エラー {error}、"
                    + $"通算 {_sendFailureCount} 件)");
            }
        }
    }
}
