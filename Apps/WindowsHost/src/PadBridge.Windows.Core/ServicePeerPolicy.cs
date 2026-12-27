using System.Net;
using System.Text.Json;

namespace PadBridge.Windows.Core;

/// tailscaled への whois 問い合わせで分かった、接続元の端末の情報。
/// 名前 (Hostname) は同じ名前の端末が複数ありうるので、判定には使わない。
public sealed record TailscalePeer(string StableId, long UserId, string? Os);

/// tailscaled の status で分かった、この PC 自身の情報。
public sealed record TailscaleSelf(string StableId, long UserId, IReadOnlyList<string> Addresses);

/// tailscale コマンドの JSON 出力の読み取り。形が違えば null を返し、呼び出し側は接続を断る。
public static class TailscaleJson
{
    /// `tailscale whois --json <アドレス>` の出力。
    public static TailscalePeer? ParseWhois(ReadOnlySpan<byte> json)
    {
        try
        {
            using var document = JsonDocument.Parse(json.ToArray());
            var root = document.RootElement;
            // TryGetProperty はオブジェクトでない要素に呼ぶと InvalidOperationException を投げるので、
            // 形を先に確かめる。Node が null・文字列・配列の応答は信用しない
            if (root.ValueKind != JsonValueKind.Object
                || !root.TryGetProperty("Node", out var node)
                || node.ValueKind != JsonValueKind.Object
                || !node.TryGetProperty("StableID", out var stableId)
                || stableId.ValueKind != JsonValueKind.String
                || string.IsNullOrEmpty(stableId.GetString())
                || !node.TryGetProperty("User", out var user)
                || !user.TryGetInt64(out var userId))
            {
                return null;
            }
            string? os = null;
            if (node.TryGetProperty("Hostinfo", out var hostinfo)
                && hostinfo.ValueKind == JsonValueKind.Object
                && hostinfo.TryGetProperty("OS", out var osElement)
                && osElement.ValueKind == JsonValueKind.String)
            {
                os = osElement.GetString();
            }
            // UserProfile が Node と食い違う・形が違う出力は信用しない
            if (root.TryGetProperty("UserProfile", out var profile)
                && (profile.ValueKind != JsonValueKind.Object
                    || (profile.TryGetProperty("ID", out var profileId)
                        && profileId.TryGetInt64(out var profileUserId)
                        && profileUserId != userId)))
            {
                return null;
            }
            return new TailscalePeer(stableId.GetString()!, userId, os);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException)
        {
            return null;
        }
    }

    /// `tailscale status --json` の出力のうち、自分自身の部分。
    public static TailscaleSelf? ParseStatusSelf(ReadOnlySpan<byte> json)
    {
        try
        {
            using var document = JsonDocument.Parse(json.ToArray());
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            // 止まっている・未ログインのときは自分を特定できないので断る側に倒す
            if (root.TryGetProperty("BackendState", out var state)
                && state.ValueKind == JsonValueKind.String
                && state.GetString() != "Running")
            {
                return null;
            }
            if (!root.TryGetProperty("Self", out var self)
                || self.ValueKind != JsonValueKind.Object
                || !self.TryGetProperty("ID", out var id)
                || id.ValueKind != JsonValueKind.String
                || string.IsNullOrEmpty(id.GetString())
                || !self.TryGetProperty("UserID", out var user)
                || !user.TryGetInt64(out var userId))
            {
                return null;
            }
            var addresses = new List<string>();
            if (self.TryGetProperty("TailscaleIPs", out var ips) && ips.ValueKind == JsonValueKind.Array)
            {
                foreach (var ip in ips.EnumerateArray())
                {
                    if (ip.ValueKind == JsonValueKind.String && ip.GetString() is { } text)
                    {
                        addresses.Add(text);
                    }
                }
            }
            return new TailscaleSelf(id.GetString()!, userId, addresses);
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException)
        {
            return null;
        }
    }
}

/// サービスとして動くときの接続元の判定。つながった相手は管理者の確認 (UAC) の
/// 「はい」を押せるので、単体起動よりずっと狭くする。
public static class ServicePeerPolicy
{
    public enum Decision
    {
        /// この PC と同じ利用者の iOS 端末。
        AllowedSameUserIos,
        /// 管理者が設定ファイルに識別子で足した端末。
        AllowedListed,
        /// ループバックからの接続。この PC の普通のプログラムが自分で許可する抜け道になる。
        DeniedLoopback,
        /// この PC 自身のアドレスからの接続。理由はループバックと同じ。
        DeniedOwnAddress,
        /// whois や自分の特定ができなかった。確かめられない相手は断る。
        DeniedUnverified,
        /// 確かめられたが、通してよい相手ではない。
        DeniedNotAllowed,
    }

    public static bool IsAllowed(Decision decision) =>
        decision is Decision.AllowedSameUserIos or Decision.AllowedListed;

    /// remoteAddress は TCP の接続元、ownAddresses はこの PC の全インターフェースのアドレス、
    /// peer は whois の結果 (取れなければ null)、self は status の結果 (取れなければ null)、
    /// allowedStableIds は管理者が設定ファイルに書いた端末の識別子。
    public static Decision Decide(
        IPAddress remoteAddress,
        IReadOnlyList<IPAddress> ownAddresses,
        TailscalePeer? peer,
        TailscaleSelf? self,
        IReadOnlyCollection<string> allowedStableIds)
    {
        var remote = Unmapped(remoteAddress);
        if (IsLoopback(remote))
        {
            return Decision.DeniedLoopback;
        }
        if (ownAddresses.Any(own => Unmapped(own).Equals(remote)))
        {
            return Decision.DeniedOwnAddress;
        }
        if (peer is null || self is null)
        {
            return Decision.DeniedUnverified;
        }
        // 自分自身の端末として名乗る相手は、この PC のプログラムの可能性を消せないので断る
        if (peer.StableId == self.StableId)
        {
            return Decision.DeniedOwnAddress;
        }
        if (allowedStableIds.Contains(peer.StableId))
        {
            return Decision.AllowedListed;
        }
        if (peer.UserId == self.UserId
            && string.Equals(peer.Os, "iOS", StringComparison.OrdinalIgnoreCase))
        {
            return Decision.AllowedSameUserIos;
        }
        return Decision.DeniedNotAllowed;
    }

    public static bool IsLoopback(IPAddress address)
    {
        var bytes = Unmapped(address).GetAddressBytes();
        return bytes.Length == 4
            ? bytes[0] == 127
            : bytes.AsSpan().SequenceEqual(new byte[] { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 });
    }

    // 両対応で待ち受けると、IPv4 の相手が ::ffff:a.b.c.d の形で届く
    public static IPAddress Unmapped(IPAddress address) =>
        address.IsIPv4MappedToIPv6 ? address.MapToIPv4() : address;
}
