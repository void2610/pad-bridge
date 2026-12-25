namespace PadBridge.Windows.Core;

/// iPad に入力してもらう、この PC のアドレスの候補。
/// トレイに LAN と Tailscale の IPv4 アドレスを出すために選ぶ。
public static class ReachableAddresses
{
    /// インターフェースに付いたアドレス 1 つ分。
    public sealed record Candidate(
        string Address,
        byte[] AddressBytes,
        bool IsIPv4,
        bool IsPointToPoint,
        bool IsLoopback,
        bool IsLinkLocal);

    /// LAN のアドレスを先に、Tailscale のアドレスを後に並べ、重なりを除く。
    /// VPN などの 1 対 1 接続のアドレスは、Tailscale のものだけを出す
    /// (その範囲の相手だけを受け付ける接続元の判定と合わせる)。
    public static IReadOnlyList<string> Select(IEnumerable<Candidate> candidates)
    {
        var lan = new List<string>();
        var tailscale = new List<string>();
        foreach (var candidate in candidates)
        {
            if (!candidate.IsIPv4 || candidate.IsLoopback || candidate.IsLinkLocal)
            {
                continue;
            }
            if (PeerAddressPolicy.IsTailscaleAddress(candidate.AddressBytes))
            {
                if (!tailscale.Contains(candidate.Address))
                {
                    tailscale.Add(candidate.Address);
                }
            }
            else if (!candidate.IsPointToPoint && !lan.Contains(candidate.Address))
            {
                lan.Add(candidate.Address);
            }
        }
        return [.. lan, .. tailscale];
    }

    /// アドレスとポートを、iPad にそのまま入力できる形にする。
    public static IReadOnlyList<string> Endpoints(IEnumerable<string> addresses, int port) =>
        addresses.Select(address => $"{address}:{port}").ToList();
}
