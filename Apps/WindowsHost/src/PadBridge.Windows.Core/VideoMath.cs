namespace PadBridge.Windows.Core;

/// ディスプレイをキャプチャするサイズ。iPad の画素数より細かく送っても見えないので、そこまで縮小する。
public static class CaptureSize
{
    /// limitWidth・limitHeight は iPad の画素数 (向きは問わない)。
    /// 縦置きのディスプレイは iPad を縦にして見られるので、長辺どうし・短辺どうしで比べる。
    public static (int Width, int Height) Fitting(double pixelWidth, double pixelHeight, int limitWidth, int limitHeight)
    {
        var longLimit = Math.Max(limitWidth, limitHeight);
        var shortLimit = Math.Min(limitWidth, limitHeight);
        var scale = Math.Min(1, Math.Min(
            longLimit / Math.Max(pixelWidth, pixelHeight),
            shortLimit / Math.Min(pixelWidth, pixelHeight)));
        // 4:2:0 は縦横とも偶数でないとエンコードできない
        var width = (int)(pixelWidth * scale) & ~1;
        var height = (int)(pixelHeight * scale) & ~1;
        return (Math.Max(width, 2), Math.Max(height, 2));
    }

    /// 送るサイズに見合った平均ビットレート。低遅延のレート制御は予算を超えるとフレームを破棄するので、画素数に合わせて増やす。
    public static int BitRate(int width, int height) =>
        Math.Clamp(width * height * 4, 8_000_000, 40_000_000);
}

/// iPad が受信したい映像のフレームレート。
public static class PreferredFrameRate
{
    public const int Normal = 60;
    public const int Saving = 30;
    /// Host が受け付ける範囲。これより低いと、指で動かしたときに追従できない。
    public const int Minimum = 15;
    public const int Maximum = 60;

    public static int Clamp(int requested) => Math.Clamp(requested, Minimum, Maximum);
}

/// ディスプレイの更新が止まったあと、最後にキャプチャした画像を再エンコードして送るかを決める。
/// Windows Graphics Capture も画面が変わらないとフレームを出さないので、Mac 版と同じ仕組みが要る。
public sealed class StillFrameRefresh
{
    /// 最後にキャプチャしてから、再送を始めるまで。
    public const double Delay = 0.25;
    public const double Interval = 0.1;
    /// 1 枚の画像を再送する回数 (実際に出力されたフレーム数) の上限。
    public const int MaxRefreshes = 8;
    /// 再送を要求する回数の上限。大きなキーフレームのあとは、レート制御が予算を返済するために再送を 1 回おきに破棄するので、要求回数では数えない。
    public const int MaxAttempts = MaxRefreshes * 2;
    /// 再送したフレームがこれより小さければ、画像はもう仕上がっているとみなして打ち切る。
    public const int SettledBytes = 1000;

    /// 次に Fire を呼ぶ時刻。null なら、次にキャプチャするか要求されるまで再送しない。
    public double? Deadline { get; private set; }

    private int _refreshes;
    private int _attempts;
    private bool _isSettled;
    private bool _isRequested;
    private long? _pendingMicros;

    /// ディスプレイのフレームをキャプチャした。isSent は、輻輳で破棄せずにエンコードしたか。
    public void Captured(bool isSent, double time)
    {
        _refreshes = 0;
        _attempts = 0;
        _isSettled = false;
        _pendingMicros = null;
        // エンコードしたフレームが、要求されたキーフレームと範囲で送られている
        if (isSent)
        {
            _isRequested = false;
        }
        Deadline = time + Delay;
    }

    /// キーフレームか拡大範囲を要求された。画面が止まっていても、すぐ再送する。
    public void Requested(double time)
    {
        _isRequested = true;
        Deadline = Math.Min(Deadline ?? double.PositiveInfinity, time + Interval);
    }

    /// Deadline になったら呼ぶ。今再送するなら true を返し、presentationTimeMicros を再送したフレームとして記憶する。
    public bool Fire(double time, bool canSend, long presentationTimeMicros)
    {
        if (Deadline is not { } deadline || time < deadline)
        {
            return false;
        }
        if (!canSend)
        {
            Deadline = time + Interval;
            return false;
        }
        if (!_isRequested && (_isSettled || _refreshes >= MaxRefreshes || _attempts >= MaxAttempts))
        {
            Deadline = null;
            return false;
        }
        _attempts++;
        _isRequested = false;
        _pendingMicros = presentationTimeMicros;
        Deadline = time + Interval;
        return true;
    }

    /// エンコードしたフレームが出力されたら呼ぶ。
    public void Encoded(long presentationTimeMicros, int bytes)
    {
        if (presentationTimeMicros != _pendingMicros)
        {
            return;
        }
        _pendingMicros = null;
        _refreshes++;
        if (bytes < SettledBytes)
        {
            _isSettled = true;
        }
    }
}
