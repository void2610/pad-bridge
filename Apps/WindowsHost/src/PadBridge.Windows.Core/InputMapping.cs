namespace PadBridge.Windows.Core;

/// Windows のキー。ScanCode はセット 1 のスキャンコードで、0 なら仮想キーコードで送る。
/// スキャンコードで送ると、キーボード配列によらず物理的な位置のキーになる。
public readonly record struct WindowsKey(int VirtualKey, int ScanCode, bool IsExtended, bool IsModifier);

/// iPad のハードウェアキーボードが報告する USB HID usage を、Windows のキーに変換する。
/// 修飾キーの対応は、Command を Win キー、Option を Alt キーとする。
public static class KeyMapping
{
    public const int UsageKana = 0x90;
    public const int UsageEisu = 0x91;

    public static WindowsKey? ForHidUsage(int usage) =>
        Table.TryGetValue(usage, out var key) ? key : null;

    public static bool IsModifierUsage(int usage) => usage is >= 0xE0 and <= 0xE7;

    /// 修飾キーの usage に対応する KeyModifiers のビット。
    public static KeyModifiers ModifierOf(int usage) => usage switch
    {
        0xE0 or 0xE4 => KeyModifiers.Control,
        0xE1 or 0xE5 => KeyModifiers.Shift,
        0xE2 or 0xE6 => KeyModifiers.Option,
        0xE3 or 0xE7 => KeyModifiers.Command,
        _ => KeyModifiers.None,
    };

    /// 修飾キーのビットに対応する左側の usage。メッセージの modifiers にだけある修飾キーを押すときに使う。
    public static int LeftUsageOf(KeyModifiers modifier) => modifier switch
    {
        KeyModifiers.Control => 0xE0,
        KeyModifiers.Shift => 0xE1,
        KeyModifiers.Option => 0xE2,
        KeyModifiers.Command => 0xE3,
        _ => 0,
    };

    private static WindowsKey Key(int virtualKey, int scanCode, bool isExtended = false) =>
        new(virtualKey, scanCode, isExtended, false);

    private static WindowsKey Modifier(int virtualKey, int scanCode, bool isExtended = false) =>
        new(virtualKey, scanCode, isExtended, true);

    private static readonly Dictionary<int, WindowsKey> Table = new()
    {
        // A〜Z
        [0x04] = Key(0x41, 0x1E), [0x05] = Key(0x42, 0x30), [0x06] = Key(0x43, 0x2E), [0x07] = Key(0x44, 0x20),
        [0x08] = Key(0x45, 0x12), [0x09] = Key(0x46, 0x21), [0x0A] = Key(0x47, 0x22), [0x0B] = Key(0x48, 0x23),
        [0x0C] = Key(0x49, 0x17), [0x0D] = Key(0x4A, 0x24), [0x0E] = Key(0x4B, 0x25), [0x0F] = Key(0x4C, 0x26),
        [0x10] = Key(0x4D, 0x32), [0x11] = Key(0x4E, 0x31), [0x12] = Key(0x4F, 0x18), [0x13] = Key(0x50, 0x19),
        [0x14] = Key(0x51, 0x10), [0x15] = Key(0x52, 0x13), [0x16] = Key(0x53, 0x1F), [0x17] = Key(0x54, 0x14),
        [0x18] = Key(0x55, 0x16), [0x19] = Key(0x56, 0x2F), [0x1A] = Key(0x57, 0x11), [0x1B] = Key(0x58, 0x2D),
        [0x1C] = Key(0x59, 0x15), [0x1D] = Key(0x5A, 0x2C),
        // 1〜9, 0
        [0x1E] = Key(0x31, 0x02), [0x1F] = Key(0x32, 0x03), [0x20] = Key(0x33, 0x04), [0x21] = Key(0x34, 0x05),
        [0x22] = Key(0x35, 0x06), [0x23] = Key(0x36, 0x07), [0x24] = Key(0x37, 0x08), [0x25] = Key(0x38, 0x09),
        [0x26] = Key(0x39, 0x0A), [0x27] = Key(0x30, 0x0B),
        // Return, Escape, Backspace, Tab, Space
        [0x28] = Key(0x0D, 0x1C), [0x29] = Key(0x1B, 0x01), [0x2A] = Key(0x08, 0x0E),
        [0x2B] = Key(0x09, 0x0F), [0x2C] = Key(0x20, 0x39),
        // - = [ ] \ (非 US #) ; ' ` , . /
        [0x2D] = Key(0xBD, 0x0C), [0x2E] = Key(0xBB, 0x0D), [0x2F] = Key(0xDB, 0x1A), [0x30] = Key(0xDD, 0x1B),
        [0x31] = Key(0xDC, 0x2B), [0x32] = Key(0xDC, 0x2B), [0x33] = Key(0xBA, 0x27), [0x34] = Key(0xDE, 0x28),
        [0x35] = Key(0xC0, 0x29), [0x36] = Key(0xBC, 0x33), [0x37] = Key(0xBE, 0x34), [0x38] = Key(0xBF, 0x35),
        // Caps Lock
        [0x39] = Key(0x14, 0x3A),
        // F1〜F12
        [0x3A] = Key(0x70, 0x3B), [0x3B] = Key(0x71, 0x3C), [0x3C] = Key(0x72, 0x3D), [0x3D] = Key(0x73, 0x3E),
        [0x3E] = Key(0x74, 0x3F), [0x3F] = Key(0x75, 0x40), [0x40] = Key(0x76, 0x41), [0x41] = Key(0x77, 0x42),
        [0x42] = Key(0x78, 0x43), [0x43] = Key(0x79, 0x44), [0x44] = Key(0x7A, 0x57), [0x45] = Key(0x7B, 0x58),
        // Print Screen, Scroll Lock, Pause (Mac 版では無視されるが、Windows にはあるキーなので送る)
        [0x46] = Key(0x2C, 0x37, isExtended: true), [0x47] = Key(0x91, 0x46), [0x48] = Key(0x13, 0),
        // Insert, Home, Page Up, Delete, End, Page Down
        [0x49] = Key(0x2D, 0x52, isExtended: true), [0x4A] = Key(0x24, 0x47, isExtended: true),
        [0x4B] = Key(0x21, 0x49, isExtended: true), [0x4C] = Key(0x2E, 0x53, isExtended: true),
        [0x4D] = Key(0x23, 0x4F, isExtended: true), [0x4E] = Key(0x22, 0x51, isExtended: true),
        // → ← ↓ ↑
        [0x4F] = Key(0x27, 0x4D, isExtended: true), [0x50] = Key(0x25, 0x4B, isExtended: true),
        [0x51] = Key(0x28, 0x50, isExtended: true), [0x52] = Key(0x26, 0x48, isExtended: true),
        // テンキー: Num Lock / * - + Enter 1〜9 0 .
        [0x53] = Key(0x90, 0x45), [0x54] = Key(0x6F, 0x35, isExtended: true), [0x55] = Key(0x6A, 0x37),
        [0x56] = Key(0x6D, 0x4A), [0x57] = Key(0x6B, 0x4E), [0x58] = Key(0x0D, 0x1C, isExtended: true),
        [0x59] = Key(0x61, 0x4F), [0x5A] = Key(0x62, 0x50), [0x5B] = Key(0x63, 0x51), [0x5C] = Key(0x64, 0x4B),
        [0x5D] = Key(0x65, 0x4C), [0x5E] = Key(0x66, 0x4D), [0x5F] = Key(0x67, 0x47), [0x60] = Key(0x68, 0x48),
        [0x61] = Key(0x69, 0x49), [0x62] = Key(0x60, 0x52), [0x63] = Key(0x6E, 0x53),
        // ISO の § キー、Menu
        [0x64] = Key(0xE2, 0x56), [0x65] = Key(0x5D, 0x5D, isExtended: true),
        // F13〜F20 (スキャンコードは配列によるので仮想キーコードで送る)
        [0x68] = Key(0x7C, 0), [0x69] = Key(0x7D, 0), [0x6A] = Key(0x7E, 0), [0x6B] = Key(0x7F, 0),
        [0x6C] = Key(0x80, 0), [0x6D] = Key(0x81, 0), [0x6E] = Key(0x82, 0), [0x6F] = Key(0x83, 0),
        // JIS キーボード: ろ, カタカナ/ひらがな, ¥, 無変換, 変換
        // かな (0x90) と英数 (0x91) は IME の入・切として別に扱う
        [0x87] = Key(0xE2, 0x73), [0x88] = Key(0x15, 0x70), [0x89] = Key(0xDC, 0x7D),
        [0x8A] = Key(0x1C, 0x79), [0x8B] = Key(0x1D, 0x7B),
        // 左 Control/Shift/Alt/Win, 右 Control/Shift/Alt/Win
        [0xE0] = Modifier(0xA2, 0x1D), [0xE1] = Modifier(0xA0, 0x2A),
        [0xE2] = Modifier(0xA4, 0x38), [0xE3] = Modifier(0x5B, 0x5B, isExtended: true),
        [0xE4] = Modifier(0xA3, 0x1D, isExtended: true), [0xE5] = Modifier(0xA1, 0x36),
        [0xE6] = Modifier(0xA5, 0x38, isExtended: true), [0xE7] = Modifier(0x5C, 0x5C, isExtended: true),
    };
}

/// 押されている修飾キーを保持する。
/// iPadOS は ⌘. のように、押している修飾キーをキーの情報から外して渡すことがあるので、
/// 修飾キーでないキーには、メッセージの modifiers と保持中の修飾キーの和集合を効かせる (Mac 版と同じ)。
public sealed class HeldModifiers
{
    private readonly HashSet<int> _usages = [];

    public KeyModifiers Modifiers =>
        _usages.Aggregate(KeyModifiers.None, (result, usage) => result | KeyMapping.ModifierOf(usage));

    public IReadOnlyCollection<int> Usages => _usages;

    /// 修飾キーの押下・解放を反映する。
    public void Apply(int usage, bool isDown)
    {
        if (!KeyMapping.IsModifierUsage(usage))
        {
            return;
        }
        if (isDown)
        {
            _usages.Add(usage);
        }
        else
        {
            _usages.Remove(usage);
        }
    }

    /// このキーを送るときに効かせる修飾キー。
    public KeyModifiers Effective(int usage, KeyModifiers modifiers) =>
        KeyMapping.IsModifierUsage(usage) ? modifiers : modifiers | Modifiers;

    /// 効かせる修飾キーのうち、まだ押されていないもの (左側の usage)。
    /// SendInput にはイベントごとの修飾フラグがないので、キーの前後で押して離す。
    public IEnumerable<int> MissingUsages(KeyModifiers effective)
    {
        var held = Modifiers;
        foreach (var modifier in new[]
                 { KeyModifiers.Command, KeyModifiers.Option, KeyModifiers.Control, KeyModifiers.Shift })
        {
            if (effective.HasFlag(modifier) && !held.HasFlag(modifier))
            {
                yield return KeyMapping.LeftUsageOf(modifier);
            }
        }
    }

    public void RemoveAll() => _usages.Clear();
}

/// iPad から届いたスクロール量 (ディスプレイの幅・高さに対する割合) を、ホイールの量にする。
public sealed class ScrollWheel
{
    /// 1 回に送る量の上限。極端な値が届いても壊れないように (ペアリングなしで、同じ LAN の誰でも送れる)
    public const double MaxPixels = 10_000;
    /// ホイールの 1 ノッチ (120) あたりのピクセル数。指を動かした分だけ内容が動く量に合わせる。
    public const double PixelsPerNotch = 100;
    public const int WheelDelta = 120;

    private double _remainderX;
    private double _remainderY;
    private double _deltaRemainderX;
    private double _deltaRemainderY;

    /// ホイールの量 (デルタ)。縦は指を下へ動かすと正 (内容が指についてくる向き)、
    /// 横は指を右へ動かすと負 (WM_MOUSEHWHEEL の正は右へスクロールして内容が左へ動くため)。
    /// 1 ピクセル未満と 1 デルタ未満の端数は持ち越し、ゆっくり動かしたときの移動量が失われないようにする。
    public (int DeltaX, int DeltaY)? Deltas(double dx, double dy, double width, double height)
    {
        if (!double.IsFinite(dx) || !double.IsFinite(dy) || !double.IsFinite(width) || !double.IsFinite(height))
        {
            return null;
        }
        _remainderX = Clamp(_remainderX + dx * width);
        _remainderY = Clamp(_remainderY + dy * height);
        var pixelsX = (int)Math.Truncate(_remainderX);
        var pixelsY = (int)Math.Truncate(_remainderY);
        if (pixelsX == 0 && pixelsY == 0)
        {
            return null;
        }
        _remainderX -= pixelsX;
        _remainderY -= pixelsY;
        _deltaRemainderX += -pixelsX * WheelDelta / PixelsPerNotch;
        _deltaRemainderY += pixelsY * WheelDelta / PixelsPerNotch;
        var deltaX = (int)Math.Truncate(_deltaRemainderX);
        var deltaY = (int)Math.Truncate(_deltaRemainderY);
        _deltaRemainderX -= deltaX;
        _deltaRemainderY -= deltaY;
        return deltaX == 0 && deltaY == 0 ? null : (deltaX, deltaY);
    }

    private static double Clamp(double value) => Math.Clamp(value, -MaxPixels, MaxPixels);
}

/// ダブルクリックの位置合わせ。指のタップは 2 回目が数ピクセルずれるので、
/// Windows の許容 (数ピクセル) を超えてダブルクリックにならないことがある。
/// Mac 版の ClickCounter と同じ考えで、時間内・近い位置の 2 回目は 1 回目と同じ位置で押す。
public sealed class ClickSnapper
{
    private (MouseButton Button, double X, double Y, double Time)? _last;

    /// 押した位置を返す。直前の押下と時間・距離が近ければ、直前と同じ位置を返す。
    /// interval は Windows のダブルクリック時間、maxDistance は物理ピクセル (拡大率を反映した 16pt 相当)。
    public (double X, double Y) RegisterDown(
        MouseButton button, double x, double y, double time, double interval, double maxDistance)
    {
        var result = PreviewDown(button, x, y, time, interval, maxDistance);
        _last = (button, result.X, result.Y, time);
        return result;
    }

    /// 記録せずに、位置合わせの結果だけを返す。判定で止めた押下を次の合わせ先にしないため。
    public (double X, double Y) PreviewDown(
        MouseButton button, double x, double y, double time, double interval, double maxDistance) =>
        _last is { } last && last.Button == button && time - last.Time <= interval
            && Math.Sqrt((x - last.X) * (x - last.X) + (y - last.Y) * (y - last.Y)) <= maxDistance
            ? (last.X, last.Y)
            : (x, y);
}

/// insertText の送り方。改行は Unicode の文字として送っても多くのアプリで改行にならないので、
/// Enter キーとして送る部分と、文字のまま送る部分に分ける。
public static class InsertTextPlan
{
    public enum SegmentKind
    {
        Text,
        Enter,
    }

    public readonly record struct Segment(SegmentKind Kind, string Text);

    /// \r\n・\r・\n はそれぞれ Enter 1 回分にする。
    public static IReadOnlyList<Segment> Segments(string text)
    {
        var result = new List<Segment>();
        var start = 0;
        for (var i = 0; i < text.Length; i++)
        {
            if (text[i] is not ('\r' or '\n'))
            {
                continue;
            }
            if (i > start)
            {
                result.Add(new Segment(SegmentKind.Text, text[start..i]));
            }
            result.Add(new Segment(SegmentKind.Enter, ""));
            if (text[i] == '\r' && i + 1 < text.Length && text[i + 1] == '\n')
            {
                i++;
            }
            start = i + 1;
        }
        if (start < text.Length)
        {
            result.Add(new Segment(SegmentKind.Text, text[start..]));
        }
        return result;
    }
}
