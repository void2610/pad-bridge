using System.Net;

namespace PadBridge.Windows.Core;

/// Host が接続を受け付ける相手のアドレス。認証をしないので、直接つながった LAN と Tailscale の相手だけに絞り、
/// ルーターを越えて届いた接続は断る。PadBridgeKit の PeerAddressPolicy と同じ判定。
public static class PeerAddressPolicy
{
    /// インターフェースに付いたアドレスと、そのネットワークの範囲。
    public sealed record LocalAddress(byte[] Address, int PrefixLength, bool IsPointToPoint);

    /// 1 対 1 の接続のインターフェースか。interfaceType は IANA の ifType。
    /// PPP (23) とトンネル (131) のほか、Wintun などの仮想インターフェース (53) も
    /// VPN の 1 対 1 接続なので、LAN として扱わない。Tailscale も 53 だが、
    /// その範囲の相手はアドレス自体で判定するので影響しない。
    public static bool IsPointToPointInterface(int interfaceType) =>
        interfaceType is 23 or 53 or 131;

    // Tailscale が端末に割り当てる範囲 (https://tailscale.com/kb/1015/100.x-addresses)
    private static readonly (byte[] Address, int PrefixLength) TailscaleIPv4 = ([100, 64, 0, 0], 10);
    private static readonly (byte[] Address, int PrefixLength) TailscaleIPv6 =
        ([0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], 48);

    /// TCP ポートは操作と映像で異なるため、接続元のアドレスだけを比べる。
    public static bool IsSamePeer(IPAddress first, IPAddress second) =>
        first.GetAddressBytes().AsSpan().SequenceEqual(second.GetAddressBytes());

    public static bool IsAllowed(IPAddress address, IReadOnlyList<LocalAddress> localAddresses) =>
        IsAllowed(address.GetAddressBytes(), localAddresses);

    public static bool IsAllowed(byte[] rawAddress, IReadOnlyList<LocalAddress> localAddresses)
    {
        var address = Unmapped(rawAddress);
        var isIPv4 = address.Length == 4;
        if (isIPv4
                ? Matches(address, [127, 0, 0, 0], 8)
                : address.AsSpan().SequenceEqual(new byte[] { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }))
        {
            return true;
        }
        // リンクローカルはルーターを越えないので、直接つながった相手に限られる
        if (isIPv4
                ? Matches(address, [169, 254, 0, 0], 16)
                : Matches(address, [0xFE, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], 10))
        {
            return true;
        }
        // 100.64.0.0/10 は携帯回線の CGNAT にも使われるので、この PC が Tailscale に入っているときだけ受け付ける
        if (IsTailscaleAddress(address) && localAddresses.Any(local => IsTailscaleAddress(local.Address)))
        {
            return true;
        }
        return localAddresses.Any(local =>
            !local.IsPointToPoint
            && local.Address.Length == address.Length
            && Matches(address, local.Address, local.PrefixLength));
    }

    // 両対応で待ち受けると、IPv4 の相手が ::ffff:a.b.c.d の形で届く
    private static byte[] Unmapped(byte[] address)
    {
        if (address.Length != 16)
        {
            return address;
        }
        for (var i = 0; i < 10; i++)
        {
            if (address[i] != 0)
            {
                return address;
            }
        }
        return address[10] == 0xFF && address[11] == 0xFF ? address[12..] : address;
    }

    /// Tailscale が割り当てる範囲のアドレスか。トレイに出すアドレスの選択にも使う。
    public static bool IsTailscaleAddress(byte[] address) =>
        Matches(address, TailscaleIPv4.Address, TailscaleIPv4.PrefixLength)
        || Matches(address, TailscaleIPv6.Address, TailscaleIPv6.PrefixLength);

    public static bool Matches(byte[] address, byte[] network, int prefixLength)
    {
        if (address.Length != network.Length || prefixLength > address.Length * 8)
        {
            return false;
        }
        for (var bit = 0; bit < prefixLength; bit++)
        {
            var shift = 7 - bit % 8;
            if (((address[bit / 8] >> shift) & 1) != ((network[bit / 8] >> shift) & 1))
            {
                return false;
            }
        }
        return true;
    }
}
