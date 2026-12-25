using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// iPad から届いた操作を、SendInput として Windows に注入する。HostServer の入力キュー上でのみ使う。
/// キー入力と文字入力の内容はログに残さない。
public sealed class InputInjector
{
    // 離した通知が届かずに繰り返し続けても、ここで止める
    private static readonly TimeSpan MaxKeyRepeatDuration = TimeSpan.FromSeconds(30);

    private readonly HeldModifiers _heldModifiers = new();
    private readonly HashSet<MouseButton> _pressedButtons = [];
    private readonly HashSet<int> _pressedUsages = [];
    private readonly ScrollWheel _scrollWheel = new();
    private DisplayInfo? _display;
    private (double X, double Y) _location;

    private readonly System.Threading.Timer _repeatTimer;
    private (int Usage, KeyModifiers Modifiers)? _repeatKey;
    private DateTime _repeatStartedAt;
    private readonly TimeSpan _repeatDelay;
    private readonly TimeSpan _repeatInterval;

    private readonly Action<Action> _post;

    /// post は入力キューへ処理を積むためのもの。キーリピートも同じキューで送る。
    public InputInjector(Action<Action> post)
    {
        _post = post;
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
    public void MoveToDisplayCenter() => Move(new NormalizedPoint(0.5, 0.5));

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

    /// 押したままのボタンとキーを離す。
    public void ReleaseHeldInput()
    {
        StopKeyRepeat();
        foreach (var button in _pressedButtons.ToList())
        {
            Press(button, isDown: false, at: null);
        }
        foreach (var usage in _pressedUsages.ToList())
        {
            SendKeyUsage(usage, isDown: false);
        }
        _pressedUsages.Clear();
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
        _location = ScreenPoint(point);
        var (x, y) = AbsolutePoint(_location.X, _location.Y);
        SendMouse(NativeMethods.MouseEventMove | NativeMethods.MouseEventAbsolute
            | NativeMethods.MouseEventVirtualDesk, x, y, 0);
    }

    private void Press(MouseButton button, bool isDown, NormalizedPoint? at)
    {
        if (at is { } point)
        {
            _location = ScreenPoint(point);
        }
        if (isDown)
        {
            _pressedButtons.Add(button);
        }
        else
        {
            _pressedButtons.Remove(button);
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
            if (isDown)
            {
                SetImeOpen(usage == KeyMapping.UsageKana);
            }
            return;
        }
        if (KeyMapping.ForHidUsage(usage) is null)
        {
            return;
        }
        var effective = _heldModifiers.Effective(usage, modifiers);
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
    private void InsertText(string text)
    {
        if (text.Length == 0)
        {
            return;
        }
        var inputs = new List<NativeMethods.Input>();
        foreach (var unit in text)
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

    /// IME の入・切。かなは、かなキー (VK_DBE_HIRAGANA) で入れる。
    /// 英数は、前面ウィンドウへ英語キーボードへの切り替えを依頼する
    /// (英数キーやかなキーのトグルでは、変換中だと切れなかったため)。
    public void SetImeOpen(bool open)
    {
        var foreground = NativeMethods.GetForegroundWindow();
        if (open)
        {
            RequestKeyboardLayout(foreground, 0x0411);
            Send(
            [
                KeyboardInput(0xF2, 0, isDown: true),
                KeyboardInput(0xF2, 0, isDown: false),
            ]);
        }
        else
        {
            RequestKeyboardLayout(foreground, 0x0409);
        }
        KnownImeOpen = open;
        Log.Write($"IME を{(open ? "入" : "切")}にしました");
    }

    private static void RequestKeyboardLayout(IntPtr window, int languageId)
    {
        if (window == IntPtr.Zero)
        {
            return;
        }
        var count = NativeMethods.GetKeyboardLayoutList(0, []);
        if (count <= 0)
        {
            return;
        }
        var layouts = new IntPtr[count];
        NativeMethods.GetKeyboardLayoutList(count, layouts);
        foreach (var layout in layouts)
        {
            if (((int)layout & 0xFFFF) == languageId)
            {
                NativeMethods.PostMessage(window, NativeMethods.WmInputLangChangeRequest, IntPtr.Zero, layout);
                return;
            }
        }
    }

    private static NativeMethods.Input KeyboardInput(int virtualKey, int scanCode, bool isDown) => new()
    {
        Type = NativeMethods.InputKeyboard,
        Union = new NativeMethods.InputUnion
        {
            Keyboard = new NativeMethods.KeyboardInput
            {
                VirtualKey = (ushort)virtualKey,
                ScanCode = (ushort)scanCode,
                Flags = isDown ? 0 : NativeMethods.KeyEventKeyUp,
            },
        },
    };

    private static void SendMouse(uint flags, int x, int y, uint data)
    {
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

    private static void Send(NativeMethods.Input[] inputs)
    {
        if (inputs.Length == 0)
        {
            return;
        }
        var sent = NativeMethods.SendInput((uint)inputs.Length, inputs,
            System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.Input>());
        if (sent != inputs.Length)
        {
            Log.Write($"入力を送れませんでした ({sent}/{inputs.Length})");
        }
    }
}
