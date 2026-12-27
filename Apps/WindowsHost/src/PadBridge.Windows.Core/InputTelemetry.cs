namespace PadBridge.Windows.Core;

public enum InputKind
{
    MouseMove,
    MouseButton,
    Scroll,
    Key,
    InsertText,
    DesktopSwipe,
    ShowDock,
    ReleaseHeldInput,
}

public enum InputDropReason
{
    ScreenLocked,
    NonDefaultDesktop,
    SafetyGate,
    UnsupportedKey,
    SendFailed,
    ShuttingDown,
}

/// 受け取った入力の種類別件数と、捨てた理由別件数を数える。キーや文字の中身は一切保持しない。
public sealed class InputTelemetry
{
    private readonly long[] _received = new long[Enum.GetValues<InputKind>().Length];
    private readonly long[] _dropped = new long[Enum.GetValues<InputDropReason>().Length];

    public void RecordReceived(InputKind kind) => Interlocked.Increment(ref _received[(int)kind]);

    public void RecordDropped(InputDropReason reason) => Interlocked.Increment(ref _dropped[(int)reason]);

    public long ReceivedCount(InputKind kind) => Interlocked.Read(ref _received[(int)kind]);

    public long DroppedCount(InputDropReason reason) => Interlocked.Read(ref _dropped[(int)reason]);

    public long TotalReceived()
    {
        long total = 0;
        for (var i = 0; i < _received.Length; i++)
        {
            total += Interlocked.Read(ref _received[i]);
        }
        return total;
    }

    public long TotalDropped()
    {
        long total = 0;
        for (var i = 0; i < _dropped.Length; i++)
        {
            total += Interlocked.Read(ref _dropped[i]);
        }
        return total;
    }

    public void Reset()
    {
        for (var i = 0; i < _received.Length; i++)
        {
            Interlocked.Exchange(ref _received[i], 0);
        }
        for (var i = 0; i < _dropped.Length; i++)
        {
            Interlocked.Exchange(ref _dropped[i], 0);
        }
    }

    public static InputKind? KindOf(ControlMessage message) => message switch
    {
        ControlMessage.MouseMove => InputKind.MouseMove,
        ControlMessage.MouseButtonMessage => InputKind.MouseButton,
        ControlMessage.Scroll => InputKind.Scroll,
        ControlMessage.Key => InputKind.Key,
        ControlMessage.InsertText => InputKind.InsertText,
        ControlMessage.DesktopSwipe => InputKind.DesktopSwipe,
        ControlMessage.ShowDock => InputKind.ShowDock,
        ControlMessage.ReleaseHeldInput => InputKind.ReleaseHeldInput,
        _ => null,
    };

    /// 定期ログ用の要約。種類別の受信件数と、破棄理由別の件数だけを出す (入力の中身は書かない)。
    public string FormatSummary()
    {
        var totalReceived = TotalReceived();
        var receivedParts = new List<string>();
        AddIfPositive(receivedParts, "移動", InputKind.MouseMove);
        AddIfPositive(receivedParts, "ボタン", InputKind.MouseButton);
        AddIfPositive(receivedParts, "スクロール", InputKind.Scroll);
        AddIfPositive(receivedParts, "キー", InputKind.Key);
        AddIfPositive(receivedParts, "文字", InputKind.InsertText);
        AddIfPositive(receivedParts, "スワイプ", InputKind.DesktopSwipe);
        AddIfPositive(receivedParts, "スタート", InputKind.ShowDock);
        AddIfPositive(receivedParts, "解放", InputKind.ReleaseHeldInput);

        var totalDropped = TotalDropped();
        var droppedParts = new List<string>();
        AddDropIfPositive(droppedParts, "ロック中", InputDropReason.ScreenLocked);
        AddDropIfPositive(droppedParts, "非既定デスクトップ", InputDropReason.NonDefaultDesktop);
        AddDropIfPositive(droppedParts, "安全装置", InputDropReason.SafetyGate);
        AddDropIfPositive(droppedParts, "未対応キー", InputDropReason.UnsupportedKey);
        AddDropIfPositive(droppedParts, "送信失敗", InputDropReason.SendFailed);
        AddDropIfPositive(droppedParts, "終了中", InputDropReason.ShuttingDown);

        var receivedText = receivedParts.Count > 0
            ? $"{totalReceived}({string.Join(" ", receivedParts)})"
            : "0";
        var droppedText = droppedParts.Count > 0
            ? $"{totalDropped}({string.Join(" ", droppedParts)})"
            : "0";
        return $"入力受信 {receivedText} 入力破棄 {droppedText}";
    }

    private void AddIfPositive(List<string> parts, string label, InputKind kind)
    {
        var count = ReceivedCount(kind);
        if (count > 0)
        {
            parts.Add($"{label}{count}");
        }
    }

    private void AddDropIfPositive(List<string> parts, string label, InputDropReason reason)
    {
        var count = DroppedCount(reason);
        if (count > 0)
        {
            parts.Add($"{label}{count}");
        }
    }
}
