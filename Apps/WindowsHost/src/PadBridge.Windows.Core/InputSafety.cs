namespace PadBridge.Windows.Core;

/// 確認用の安全装置。普段の起動ではどちらも無効で、動作は変わらない。
/// LogOnly は届いた操作を Windows に渡さず、送るはずだった内容をログに書くだけにする。
/// OnlyProcessId は、前面のウィンドウがそのプロセスのものであるときだけ入力を渡す。
public sealed record InputSafetyOptions(bool LogOnly, int? OnlyProcessId)
{
    public static readonly InputSafetyOptions None = new(false, null);
}

/// システム全体に効くキー。対象プロセスを限る確認では、渡さずにログだけにする。
public static class SystemKeys
{
    /// usage と、そのキーに効く修飾キー (保持中のものを含む) から判定する。
    public static bool IsSystemKey(int usage, KeyModifiers effectiveModifiers)
    {
        // Win キー自体と、Win との組み合わせ (Win+L・Win+E など) は全部システムに効く
        if (usage is 0xE3 or 0xE7 || effectiveModifiers.HasFlag(KeyModifiers.Command))
        {
            return true;
        }
        // Print Screen は画面全体を写すので、修飾キーによらず渡さない
        if (usage == 0x46)
        {
            return true;
        }
        // Alt+Tab・Alt+Esc・Alt+F4・Alt+Space、Ctrl+Esc・Ctrl+Shift+Esc
        if (effectiveModifiers.HasFlag(KeyModifiers.Option) && usage is 0x2B or 0x29 or 0x3D or 0x2C)
        {
            return true;
        }
        return effectiveModifiers.HasFlag(KeyModifiers.Control) && usage == 0x29;
    }
}

/// 入力を渡してよいかの判定に使う、その時点の画面の状態。
/// PointInsideForegroundWindow と TopWindowProcessId は、クリックやスクロールの位置があるときだけ入れる。
public readonly record struct InputGateContext(
    int? ForegroundProcessId,
    bool? PointInsideForegroundWindow,
    int? TopWindowProcessId);

public enum InputGateVerdict
{
    Allow,
    /// システム全体に効くキーなので渡さない。確認自体は続ける。
    SuppressSystemKey,
    /// 条件から外れたので、この入力を捨てて以後の入力を全部止める。
    Stop,
}

/// 対象プロセスを限る確認の判定。1 回でも条件から外れたら、以後は全部止める。
/// 止めたあとに押しっぱなしを離す操作は、呼び出し側が判定を通さずに送る。
public sealed class InputGate(int? onlyProcessId)
{
    public bool IsStopped { get; private set; }
    public string? StopReason { get; private set; }

    /// needsPoint はクリックやスクロールのように位置のある入力かどうか。
    /// 位置のないキーや文字は、前面のウィンドウが対象プロセスのものであることだけを見る。
    public InputGateVerdict Evaluate(bool isSystemKey, bool needsPoint, InputGateContext context)
    {
        if (IsStopped)
        {
            return InputGateVerdict.Stop;
        }
        if (onlyProcessId is not { } target)
        {
            return InputGateVerdict.Allow;
        }
        if (isSystemKey)
        {
            return InputGateVerdict.SuppressSystemKey;
        }
        if (context.ForegroundProcessId != target)
        {
            return StopWith(
                $"前面のウィンドウが対象プロセス ({target}) のものではありません"
                + $" (前面: {Describe(context.ForegroundProcessId)})");
        }
        if (needsPoint && context.PointInsideForegroundWindow != true)
        {
            return StopWith("クリックやスクロールの位置が対象ウィンドウの外にあります");
        }
        if (needsPoint && context.TopWindowProcessId != target)
        {
            return StopWith(
                $"位置の一番上のウィンドウが対象プロセス ({target}) のものではありません"
                + $" (一番上: {Describe(context.TopWindowProcessId)})");
        }
        return InputGateVerdict.Allow;
    }

    /// 入力以外の操作 (最前面のウィンドウの移動など) が条件から外れたときに止める。
    public void ForceStop(string reason)
    {
        if (onlyProcessId is null || IsStopped)
        {
            return;
        }
        IsStopped = true;
        StopReason = reason;
    }

    private InputGateVerdict StopWith(string reason)
    {
        IsStopped = true;
        StopReason = reason;
        return InputGateVerdict.Stop;
    }

    private static string Describe(int? processId) => processId?.ToString() ?? "なし";
}

/// ログだけにする確認で、送るはずだった内容を 1 行にする。
/// 普段の起動ではキーや文字の内容をログに残さないので、この整形は確認のときだけ使う。
public static class InputLog
{
    public static string MouseButtonPress(MouseButton mouseButton, bool isDown, double x, double y) =>
        $"入力(ログのみ): マウス {(mouseButton == MouseButton.Left ? "左" : "右")}ボタン"
        + $" {(isDown ? "押下" : "解放")} 位置=({x:F0},{y:F0})";

    public static string MouseMove(double x, double y) =>
        $"入力(ログのみ): マウス移動 位置=({x:F0},{y:F0})";

    public static string Scroll(int deltaX, int deltaY, double x, double y) =>
        $"入力(ログのみ): スクロール 量=({deltaX},{deltaY}) 位置=({x:F0},{y:F0})";

    public static string Key(int usage, bool isDown, KeyModifiers modifiers)
    {
        var key = KeyMapping.ForHidUsage(usage);
        var virtualKey = key is { } found ? $"0x{found.VirtualKey:X2}" : "なし";
        var scanCode = key is { ScanCode: not 0 } scanned ? $"0x{scanned.ScanCode:X2}" : "なし";
        return $"入力(ログのみ): キー {(isDown ? "押下" : "解放")} usage=0x{usage:X2}"
            + $" 仮想キー={virtualKey} スキャンコード={scanCode} 修飾キー={Modifiers(modifiers)}";
    }

    public static string InsertText(string text) =>
        $"入力(ログのみ): 文字入力 \"{text.Replace("\r", "\\r").Replace("\n", "\\n")}\"";

    public static string Ime(bool open) =>
        $"入力(ログのみ): IME を{(open ? "入" : "切")}にする"
        + $" (仮想キー={(open ? "0x16 VK_IME_ON" : "0x1A VK_IME_OFF")})";

    public static string Modifiers(KeyModifiers modifiers)
    {
        if (modifiers == KeyModifiers.None)
        {
            return "なし";
        }
        var names = new List<string>();
        if (modifiers.HasFlag(KeyModifiers.Control))
        {
            names.Add("Ctrl");
        }
        if (modifiers.HasFlag(KeyModifiers.Option))
        {
            names.Add("Alt");
        }
        if (modifiers.HasFlag(KeyModifiers.Command))
        {
            names.Add("Win");
        }
        if (modifiers.HasFlag(KeyModifiers.Shift))
        {
            names.Add("Shift");
        }
        return string.Join("+", names);
    }
}
