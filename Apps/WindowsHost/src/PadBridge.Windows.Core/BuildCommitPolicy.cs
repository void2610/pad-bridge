namespace PadBridge.Windows.Core;

/// ビルド元コミットの正規化と、Host から相手へ BuildCommit を送り返すかの判定。
/// 配布済みのアプリは不一致の BuildCommit を受けると操作画面の上に警告を出し続けるため、
/// 相手から届いた BuildCommit が自分と同じと確認できたときだけ送り返す。
public static class BuildCommitPolicy
{
    /// 未知・未展開のプレースホルダを null として正規化する。
    public static string? Known(string? commit) =>
        string.IsNullOrWhiteSpace(commit) || commit == "unknown" || commit.Contains('$')
            ? null
            : commit;

    /// 自分のコミットを相手へ送り返してよいか。
    /// 双方のコミットが判明しており一致するときだけ true。
    public static bool ShouldSendReply(string? ownCommit, string? peerCommit) =>
        Known(ownCommit) is { } own
        && Known(peerCommit) is { } peer
        && string.Equals(own, peer, StringComparison.Ordinal);
}
