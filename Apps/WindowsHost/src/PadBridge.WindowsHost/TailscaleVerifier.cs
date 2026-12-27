using System.Diagnostics;
using System.Net;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// 接続のたびに tailscaled へ問い合わせて、接続元が通してよい端末かを確かめる。
/// 確かめられない・時間切れ・Tailscale が止まっているときは断る。
public sealed class TailscaleVerifier(string tailscalePath, IReadOnlyList<string> allowedStableIds)
{
    private static readonly TimeSpan Timeout = TimeSpan.FromSeconds(3);
    private const int MaxOutputBytes = 256 * 1024;

    public async Task<ServicePeerPolicy.Decision> VerifyAsync(IPAddress remoteAddress)
    {
        try
        {
            return await VerifyCoreAsync(remoteAddress);
        }
        catch (Exception e)
        {
            // 応答の形が違うなど、確かめられなかった相手は断る
            Log.Write($"接続元を確かめられなかったので断ります: {e.Message}");
            return ServicePeerPolicy.Decision.DeniedUnverified;
        }
    }

    private async Task<ServicePeerPolicy.Decision> VerifyCoreAsync(IPAddress remoteAddress)
    {
        var ownAddresses = LocalAddresses.ReadAll();
        // ループバックと自分のアドレスは、問い合わせるまでもなく断る
        var early = ServicePeerPolicy.Decide(remoteAddress, ownAddresses, null, null, allowedStableIds);
        if (early is ServicePeerPolicy.Decision.DeniedLoopback
            or ServicePeerPolicy.Decision.DeniedOwnAddress)
        {
            return early;
        }
        var remote = ServicePeerPolicy.Unmapped(remoteAddress);
        var whoisTask = RunAsync("whois", "--json", remote.ToString());
        var statusTask = RunAsync("status", "--json");
        await Task.WhenAll(whoisTask, statusTask);
        var peer = whoisTask.Result is { } whois ? TailscaleJson.ParseWhois(whois) : null;
        var self = statusTask.Result is { } status ? TailscaleJson.ParseStatusSelf(status) : null;
        return ServicePeerPolicy.Decide(remoteAddress, ownAddresses, peer, self, allowedStableIds);
    }

    /// tailscale コマンドを絶対パスで、シェルを介さずに実行する。失敗したら null。
    private async Task<byte[]?> RunAsync(params string[] arguments)
    {
        try
        {
            var start = new ProcessStartInfo
            {
                FileName = tailscalePath,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
                WorkingDirectory = ServiceSecurity.InstallDirectory,
            };
            foreach (var argument in arguments)
            {
                start.ArgumentList.Add(argument);
            }
            using var process = Process.Start(start);
            if (process is null)
            {
                return null;
            }
            using var cancellation = new CancellationTokenSource(Timeout);
            var outputTask = ReadCappedAsync(process.StandardOutput.BaseStream, cancellation.Token);
            var errorTask = ReadCappedAsync(process.StandardError.BaseStream, cancellation.Token);
            try
            {
                await process.WaitForExitAsync(cancellation.Token);
            }
            catch (OperationCanceledException)
            {
                // 時間切れ。子プロセスを残さずに断る
                try
                {
                    process.Kill(entireProcessTree: true);
                }
                catch
                {
                    // すでに終わっている
                }
                return null;
            }
            var output = await outputTask;
            _ = await errorTask;
            return process.ExitCode == 0 ? output : null;
        }
        catch (Exception e)
        {
            Log.Write($"tailscaled へ問い合わせられませんでした: {e.Message}");
            return null;
        }
    }

    private static async Task<byte[]?> ReadCappedAsync(Stream stream, CancellationToken cancellation)
    {
        using var buffer = new MemoryStream();
        var chunk = new byte[8192];
        try
        {
            int read;
            while ((read = await stream.ReadAsync(chunk, cancellation)) > 0)
            {
                if (buffer.Length + read > MaxOutputBytes)
                {
                    return null;
                }
                buffer.Write(chunk, 0, read);
            }
        }
        catch (OperationCanceledException)
        {
            return null;
        }
        return buffer.ToArray();
    }
}
