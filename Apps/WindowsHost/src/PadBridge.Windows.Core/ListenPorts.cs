namespace PadBridge.Windows.Core;

/// 待ち受けポートの候補。既定のポートが OS に予約されていて開けない PC があるため、
/// 開けないときは決まった順で別のポートを試す。実際に開いたポートは Bonjour に登録するので、
/// iPad はどのポートでも見つけられる。
public static class ListenPorts
{
    /// requested を先頭に、10000 ずつずらした候補を返す。予約範囲は数千ポート続くことがあるので、
    /// 1 つずつ増やすのではなく大きく離れたポートを順に試す。
    public static IReadOnlyList<int> Candidates(int requested)
    {
        var result = new List<int>();
        if (requested is >= 1 and <= 65535)
        {
            result.Add(requested);
        }
        for (var step = 10000; step <= 60000; step += 10000)
        {
            foreach (var candidate in new[] { requested - step, requested + step })
            {
                if (candidate is >= 1024 and <= 65535 && !result.Contains(candidate))
                {
                    result.Add(candidate);
                }
            }
        }
        return result;
    }
}
