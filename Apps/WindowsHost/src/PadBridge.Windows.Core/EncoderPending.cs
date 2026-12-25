namespace PadBridge.Windows.Core;

/// エンコーダの出力待ちが上限に達したまま出力が止まったら、待ちの記録を捨てて受け付けを再開するための判定。
/// 数フレームためてから出力するエンコーダや、続けてフレームを捨てるエンコーダでは、
/// 出力待ちが上限のまま減らず、新しいフレームを永久に受け付けなくなるため。
public sealed class EncoderPendingWatchdog(int maxPendingFrames, double timeoutSeconds = 0.5)
{
    private double? _fullSince;
    private double? _lastOutputAt;

    /// 出力待ちの数が変わったときに呼ぶ。
    public void Observe(int pendingCount, double now)
    {
        if (pendingCount >= maxPendingFrames)
        {
            _fullSince ??= now;
        }
        else
        {
            _fullSince = null;
        }
    }

    /// フレームが出力されたときに呼ぶ。
    public void Output(double now) => _lastOutputAt = now;

    /// 出力待ちが上限に達してから一定時間、出力がなければ true。
    /// ためてから出力する型でも、出力が続いている間は捨てない。
    public bool ShouldReset(int pendingCount, double now)
    {
        Observe(pendingCount, now);
        if (_fullSince is not { } fullSince)
        {
            return false;
        }
        // 上限に達する前に出力が止まっていた時間は数えない (間が空いてから急にたまった場合)
        var since = Math.Max(fullSince, _lastOutputAt ?? fullSince);
        return now - since >= timeoutSeconds;
    }

    /// 待ちの記録を捨てたあとに呼ぶ。次の出力までの時間は捨てた時点から数える。
    public void Reset(double now)
    {
        _fullSince = null;
        _lastOutputAt = now;
    }
}
