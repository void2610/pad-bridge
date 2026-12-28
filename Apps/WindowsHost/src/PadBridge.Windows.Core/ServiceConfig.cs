using System.Text.Json;

namespace PadBridge.Windows.Core;

/// サービスとして動くときの設定。管理者だけが書ける場所に置き、
/// SYSTEM の実行プロセスが読む。壊れていたら起動せず、推測で補わない。
public sealed record ServiceConfig(
    int Port,
    string HostName,
    IReadOnlyList<string> AllowedStableIds,
    string TailscalePath)
{
    public const int DefaultPort = 29610;
    public const string DefaultTailscalePath = @"C:\Program Files\Tailscale\tailscale.exe";
    private const int MaxAllowedStableIds = 64;
    private const int MaxStableIdLength = 128;
    private const int MaxHostNameLength = 64;

    /// 設定ファイルの中身を読む。問題があれば error に理由を入れて null を返す。
    public static ServiceConfig? Parse(string json, string defaultHostName, out string? error)
    {
        error = null;
        try
        {
            using var document = JsonDocument.Parse(json);
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                error = "設定の最上位がオブジェクトではありません";
                return null;
            }
            var port = DefaultPort;
            if (root.TryGetProperty("port", out var portElement))
            {
                if (!portElement.TryGetInt32(out port) || port is < 1024 or > 65535)
                {
                    error = "port が 1024〜65535 の整数ではありません";
                    return null;
                }
            }
            var hostName = defaultHostName;
            if (root.TryGetProperty("hostName", out var hostNameElement))
            {
                if (hostNameElement.ValueKind != JsonValueKind.String
                    || string.IsNullOrWhiteSpace(hostNameElement.GetString())
                    || hostNameElement.GetString()!.Length > MaxHostNameLength)
                {
                    error = "hostName が空か長すぎます";
                    return null;
                }
                hostName = hostNameElement.GetString()!;
            }
            var allowed = new List<string>();
            if (root.TryGetProperty("allowedStableIds", out var allowedElement))
            {
                if (allowedElement.ValueKind != JsonValueKind.Array
                    || allowedElement.GetArrayLength() > MaxAllowedStableIds)
                {
                    error = "allowedStableIds が配列ではないか多すぎます";
                    return null;
                }
                foreach (var item in allowedElement.EnumerateArray())
                {
                    // 名前ではなく、変わらない識別子だけを受ける。空白や制御文字は読み違いの元なので断る
                    if (item.ValueKind != JsonValueKind.String
                        || item.GetString() is not { Length: > 0 and <= MaxStableIdLength } id
                        || id.Any(char.IsWhiteSpace)
                        || id.Any(char.IsControl))
                    {
                        error = "allowedStableIds に使えない識別子があります";
                        return null;
                    }
                    if (!allowed.Contains(id))
                    {
                        allowed.Add(id);
                    }
                }
            }
            var tailscalePath = DefaultTailscalePath;
            if (root.TryGetProperty("tailscalePath", out var tailscaleElement))
            {
                if (tailscaleElement.ValueKind != JsonValueKind.String
                    || tailscaleElement.GetString() is not { } path
                    || !IsAbsoluteWindowsPath(path)
                    || !path.EndsWith("tailscale.exe", StringComparison.OrdinalIgnoreCase))
                {
                    error = "tailscalePath が tailscale.exe の絶対パスではありません";
                    return null;
                }
                tailscalePath = path;
            }
            return new ServiceConfig(port, hostName, allowed, tailscalePath);
        }
        catch (JsonException e)
        {
            error = $"設定の JSON を読めません: {e.Message}";
            return null;
        }
    }

    // OS によらない判定にするため、Windows の絶対パス (C:\... か \\... ) を文字列で見る
    private static bool IsAbsoluteWindowsPath(string path) =>
        path.Length >= 3
        && ((char.IsAsciiLetter(path[0]) && path[1] == ':' && (path[2] == '\\' || path[2] == '/'))
            || path.StartsWith(@"\\", StringComparison.Ordinal));
}

/// サービスが実行プロセスを起動し直すときの待ち時間と、起動してよいかの判定。
public static class AgentSupervisorPolicy
{
    /// 落ちた直後に繰り返し起動して CPU を使わないよう、間隔を空ける。
    public static TimeSpan RestartDelay(int consecutiveFailures) => consecutiveFailures switch
    {
        <= 0 => TimeSpan.Zero,
        1 => TimeSpan.FromSeconds(1),
        2 => TimeSpan.FromSeconds(2),
        3 => TimeSpan.FromSeconds(5),
        4 => TimeSpan.FromSeconds(10),
        _ => TimeSpan.FromSeconds(30),
    };

    public enum Action
    {
        /// そのまま待つ。
        Keep,
        /// コンソールのセッションで実行プロセスを起動する。
        Launch,
        /// セッションが変わったので、今の実行プロセスを止めて起動し直す。
        RelaunchInNewSession,
        /// サインインしているセッションがないので、実行プロセスを止めて待つ。
        StopAndWait,
    }

    /// consoleSessionId はサインイン中のコンソールのセッション (なければ null)、
    /// agentSessionId は動いている実行プロセスのセッション (動いていなければ null)。
    public static Action Decide(uint? consoleSessionId, uint? agentSessionId)
    {
        if (consoleSessionId is null)
        {
            return agentSessionId is null ? Action.Keep : Action.StopAndWait;
        }
        if (agentSessionId is null)
        {
            return Action.Launch;
        }
        return agentSessionId == consoleSessionId ? Action.Keep : Action.RelaunchInNewSession;
    }
}

/// 名乗る前の接続と、接続元の確かめの同時数の上限。
/// SYSTEM で動くので、際限なく接続を受けてメモリやプロセスを使われないようにする。
public sealed class ConnectionGate(int maxPending, int maxVerifying)
{
    private int _pending;
    private int _verifying;

    public int Pending => Volatile.Read(ref _pending);
    public int Verifying => Volatile.Read(ref _verifying);

    public bool TryEnterPending() => TryEnter(ref _pending, maxPending);
    public void ExitPending() => Interlocked.Decrement(ref _pending);
    public bool TryEnterVerifying() => TryEnter(ref _verifying, maxVerifying);
    public void ExitVerifying() => Interlocked.Decrement(ref _verifying);

    private static bool TryEnter(ref int count, int max)
    {
        while (true)
        {
            var current = Volatile.Read(ref count);
            if (current >= max)
            {
                return false;
            }
            if (Interlocked.CompareExchange(ref count, current + 1, current) == current)
            {
                return true;
            }
        }
    }
}

/// カーソルの矩形を、取り込んだ画面の座標から出力映像の座標へ移す計算。
/// 拡大範囲 (region) で切り出して出力サイズへ縮める分を合わせる。
public static class CursorPlacement
{
    /// cursor は取り込んだ画面でのカーソルの左上と大きさ (DXGI の PointerPosition)、
    /// source は取り込んだ画面の大きさ、region は切り出す範囲 (0...1)、
    /// output は出力映像の大きさ。出力の外に出る部分は切り取り、残らなければ null。
    public static (int X, int Y, int Width, int Height)? InOutput(
        int cursorX, int cursorY, int cursorWidth, int cursorHeight,
        int sourceWidth, int sourceHeight, VideoRegion region,
        int outputWidth, int outputHeight)
    {
        if (cursorWidth <= 0 || cursorHeight <= 0 || sourceWidth <= 0 || sourceHeight <= 0
            || outputWidth <= 0 || outputHeight <= 0)
        {
            return null;
        }
        var regionX = region.X * sourceWidth;
        var regionY = region.Y * sourceHeight;
        var regionWidth = Math.Max(region.Width * sourceWidth, 1);
        var regionHeight = Math.Max(region.Height * sourceHeight, 1);
        var scaleX = outputWidth / regionWidth;
        var scaleY = outputHeight / regionHeight;
        var left = (cursorX - regionX) * scaleX;
        var top = (cursorY - regionY) * scaleY;
        var right = left + cursorWidth * scaleX;
        var bottom = top + cursorHeight * scaleY;
        var clippedLeft = Math.Max(left, 0);
        var clippedTop = Math.Max(top, 0);
        var clippedRight = Math.Min(right, outputWidth);
        var clippedBottom = Math.Min(bottom, outputHeight);
        if (clippedRight - clippedLeft < 1 || clippedBottom - clippedTop < 1)
        {
            return null;
        }
        return ((int)Math.Round(clippedLeft), (int)Math.Round(clippedTop),
            Math.Max((int)Math.Round(clippedRight - clippedLeft), 1),
            Math.Max((int)Math.Round(clippedBottom - clippedTop), 1));
    }

    /// 出力の矩形と、それに対応するカーソルの形の中の矩形を返す。
    /// 端で切り取られた分だけ、形の読み取り位置もずらす。
    public static ((int X, int Y, int Width, int Height) Dest,
        (int X, int Y, int Width, int Height) Source)? InOutputWithSource(
        int cursorX, int cursorY, int cursorWidth, int cursorHeight,
        int sourceWidth, int sourceHeight, VideoRegion region,
        int outputWidth, int outputHeight)
    {
        if (InOutput(cursorX, cursorY, cursorWidth, cursorHeight,
                sourceWidth, sourceHeight, region, outputWidth, outputHeight) is not { } dest)
        {
            return null;
        }
        var regionX = region.X * sourceWidth;
        var regionY = region.Y * sourceHeight;
        var scaleX = outputWidth / Math.Max(region.Width * sourceWidth, 1);
        var scaleY = outputHeight / Math.Max(region.Height * sourceHeight, 1);
        var sourceLeft = Math.Clamp(
            (int)Math.Round((dest.X - (cursorX - regionX) * scaleX) / scaleX), 0, cursorWidth - 1);
        var sourceTop = Math.Clamp(
            (int)Math.Round((dest.Y - (cursorY - regionY) * scaleY) / scaleY), 0, cursorHeight - 1);
        var sourceWidthOut = Math.Clamp(
            (int)Math.Round(dest.Width / scaleX), 1, cursorWidth - sourceLeft);
        var sourceHeightOut = Math.Clamp(
            (int)Math.Round(dest.Height / scaleY), 1, cursorHeight - sourceTop);
        return (dest, (sourceLeft, sourceTop, sourceWidthOut, sourceHeightOut));
    }
}
