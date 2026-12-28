using System.Diagnostics;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using PadBridge.Windows.Core;

// iPad の代わりになるテスト用クライアント。
// 操作用と映像用の 2 本をつなぎ、映像を受け取って受信確認を返し、指定された操作を送る。
// 例: PadBridge.TestClient --host 127.0.0.1 --port 39610 --duration 10 --out out --actions actions.json
// 回線条件の再現: --ack-delay-ms 300 --pause-after-ms 2000 --pause-duration-ms 3000 --recv-kbps 300 --reconnect-video

var host = Option("--host") ?? "127.0.0.1";
var port = int.Parse(Option("--port") ?? Wire.Port.ToString());
var duration = double.Parse(Option("--duration") ?? "10");
var outDirectory = Option("--out") ?? ".";
var maxWidth = int.Parse(Option("--max-width") ?? "2360");
var maxHeight = int.Parse(Option("--max-height") ?? "1640");
var deviceName = Option("--device-name") ?? "TestClient";
var ackDelayMs = double.Parse(Option("--ack-delay-ms") ?? "0");
var pauseAfterMs = Option("--pause-after-ms") is { } pa ? double.Parse(pa) : (double?)null;
var pauseDurationMs = double.Parse(Option("--pause-duration-ms") ?? "0");
var recvKbps = Option("--recv-kbps") is { } rk ? double.Parse(rk) : (double?)null;
var reconnectVideo = args.Contains("--reconnect-video");
var noVideoFile = args.Contains("--no-video-file");
Directory.CreateDirectory(outDirectory);
var logPath = Path.Combine(outDirectory, "client.log");
var stopwatch = Stopwatch.StartNew();

static long NowQpcMicros() => Stopwatch.GetTimestamp() * 1_000_000 / Stopwatch.Frequency;

var logGate = new object();
void Log(string message)
{
    var line = $"{stopwatch.Elapsed.TotalSeconds:F3} {message}";
    lock (logGate)
    {
        Console.WriteLine(line);
        File.AppendAllText(logPath, line + Environment.NewLine);
    }
}

string? Option(string name)
{
    var index = Array.IndexOf(args, name);
    return index >= 0 && index + 1 < args.Length ? args[index + 1] : null;
}

var actions = new List<(double DelaySeconds, byte[] Json)>();
if (Option("--actions") is { } actionsPath)
{
    using var document = JsonDocument.Parse(File.ReadAllText(actionsPath));
    foreach (var action in document.RootElement.EnumerateArray())
    {
        actions.Add((action.GetProperty("delayMs").GetDouble() / 1000,
            Encoding.UTF8.GetBytes(action.GetProperty("message").GetRawText())));
    }
}

using var control = new TcpClient { NoDelay = true };
await control.ConnectAsync(host, port);
var controlStream = control.GetStream();
var welcome = new TaskCompletionSource<string>();
var statsMessages = new List<VideoStats>();
var receivedMessages = new List<string>();
_ = Task.Run(async () =>
{
    try
    {
        while (await ReadMessage(controlStream, null) is { } wire)
        {
            if (wire is WireMessage.Control { Message: var message })
            {
                receivedMessages.Add(message.GetType().Name);
                Log($"control: {Encoding.UTF8.GetString(ControlMessageJson.Encode(message))}");
                switch (message)
                {
                    case ControlMessage.Welcome welcomeMessage:
                        welcome.TrySetResult(welcomeMessage.HostName);
                        break;
                    case ControlMessage.VideoStatsMessage stats:
                        lock (statsMessages)
                        {
                            statsMessages.Add(stats.Stats);
                        }
                        break;
                    case ControlMessage.HostBusy:
                        welcome.TrySetException(new InvalidOperationException("hostBusy"));
                        break;
                }
            }
        }
    }
    catch
    {
        // 終了時
    }
});
await Send(controlStream, new WireMessage.Control(
    new ControlMessage.Hello(ConnectionRole.Control, deviceName, 0, 0)));
var hostName = await welcome.Task.WaitAsync(TimeSpan.FromSeconds(5));
Log($"welcome: {hostName}");

var videoStartedAt = stopwatch.Elapsed.TotalSeconds;

var format = (VideoFormat?)null;
var frameCount = 0;
var keyFrameCount = 0;
var totalBytes = 0L;
var firstFrameAt = 0.0;
var lastFrameAt = 0.0;
var videoReconnects = 0;
var pauseTriggered = false;
long? resumeQpcMicros = null;
var staleFramesAfterResume = 0;
double? catchUpMs = null;
var frameAgesMs = new List<double>();
FileStream? videoFile = null;
var framesCsv = new StringBuilder("arrivalSeconds,ptsMicros,ageMs,isKeyFrame,bytes\n");

var actionsTask = Task.Run(async () =>
{
    foreach (var (delay, json) in actions.OrderBy(action => action.DelaySeconds))
    {
        var wait = videoStartedAt + delay - stopwatch.Elapsed.TotalSeconds;
        if (wait > 0)
        {
            await Task.Delay(TimeSpan.FromSeconds(wait));
        }
        var message = ControlMessageJson.Decode(json)
            ?? throw new InvalidOperationException($"操作を解釈できません: {Encoding.UTF8.GetString(json)}");
        Log($"send: {Encoding.UTF8.GetString(json)}");
        await Send(controlStream, new WireMessage.Control(message));
    }
});

using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(duration));
var pacer = recvKbps is { } kbps && kbps > 0 ? new RecvRateLimiter(kbps, stopwatch) : null;
var pauseGate = new PauseGate();

try
{
    while (!timeout.IsCancellationRequested)
    {
        using var video = new TcpClient { NoDelay = true };
        if (pacer is not null)
        {
            // ループバックでも受信帯域の制限がすぐ効くよう受信バッファを小さくする
            video.ReceiveBufferSize = 8192;
        }
        await video.ConnectAsync(host, port, timeout.Token);
        var videoStream = video.GetStream();
        await Send(videoStream, new WireMessage.Control(
            new ControlMessage.Hello(ConnectionRole.Video, "", maxWidth, maxHeight)), timeout.Token);

        var acknowledge = false;
        using var connCts = CancellationTokenSource.CreateLinkedTokenSource(timeout.Token);
        var ackQueue = Channel.CreateUnbounded<(double DueSeconds, long Pts)>();
        var ackTask = Task.Run(async () =>
        {
            try
            {
                await foreach (var (dueSeconds, pts) in ackQueue.Reader.ReadAllAsync(connCts.Token))
                {
                    await pauseGate.WaitIfPausedAsync(connCts.Token);
                    var delay = dueSeconds - stopwatch.Elapsed.TotalSeconds;
                    if (delay > 0)
                    {
                        await Task.Delay(TimeSpan.FromSeconds(delay), connCts.Token);
                    }
                    await pauseGate.WaitIfPausedAsync(connCts.Token);
                    await Send(videoStream, new WireMessage.Control(
                        new ControlMessage.VideoFrameReceived(pts)), connCts.Token);
                }
            }
            catch
            {
                // 切断または終了
            }
        });

        try
        {
            while (!connCts.IsCancellationRequested)
            {
                if (!pauseTriggered && pauseAfterMs is { } afterMs && pauseDurationMs > 0
                    && (stopwatch.Elapsed.TotalSeconds - videoStartedAt) * 1000.0 >= afterMs)
                {
                    pauseTriggered = true;
                    Log($"pause: start for {pauseDurationMs:F0}ms");
                    pauseGate.Pause();
                    await Task.Delay(TimeSpan.FromMilliseconds(pauseDurationMs), timeout.Token);
                    resumeQpcMicros = NowQpcMicros();
                    pacer?.Reset();
                    pauseGate.Resume();
                    Log($"pause: resumed (qpc={resumeQpcMicros})");
                }

                WireMessage? wire;
                try
                {
                    wire = await ReadMessage(videoStream, pacer, connCts.Token);
                }
                catch (IOException)
                {
                    wire = null;
                }
                catch (SocketException)
                {
                    wire = null;
                }
                if (wire is null)
                {
                    Log("video: closed by peer");
                    break;
                }

                switch (wire)
                {
                    case WireMessage.Control { Message: ControlMessage.AcknowledgeVideoFrames }:
                        acknowledge = true;
                        Log("acknowledgeVideoFrames");
                        break;
                    case WireMessage.VideoFormatMessage formatMessage:
                        format = formatMessage.Format;
                        Log($"videoFormat: {format.Codec} {format.Width}x{format.Height} parameterSets={format.ParameterSets.Count}");
                        if (!noVideoFile)
                        {
                            videoFile ??= File.Create(Path.Combine(outDirectory,
                                format.Codec == VideoCodec.Hevc ? "video.h265" : "video.h264"));
                        }
                        break;
                    case WireMessage.VideoFrameMessage frameMessage:
                    {
                        var frame = frameMessage.Frame;
                        var now = stopwatch.Elapsed.TotalSeconds;
                        var nowQpc = NowQpcMicros();
                        var ageMs = (nowQpc - frame.PresentationTimeMicros) / 1000.0;
                        if (frameCount == 0)
                        {
                            firstFrameAt = now;
                        }
                        lastFrameAt = now;
                        frameCount++;
                        keyFrameCount += frame.IsKeyFrame ? 1 : 0;
                        totalBytes += frame.Data.Length;
                        frameAgesMs.Add(ageMs);
                        if (resumeQpcMicros is { } resumed && catchUpMs is null)
                        {
                            if (frame.PresentationTimeMicros < resumed)
                            {
                                staleFramesAfterResume++;
                            }
                            else
                            {
                                catchUpMs = (nowQpc - resumed) / 1000.0;
                                Log($"pause: caught up in {catchUpMs:F1}ms (stale={staleFramesAfterResume}, age={ageMs:F1}ms)");
                            }
                        }
                        framesCsv.AppendLine($"{now:F3},{frame.PresentationTimeMicros},{ageMs:F1},{frame.IsKeyFrame},{frame.Data.Length}");
                        if (videoFile is not null && format is not null)
                        {
                            var annexB = NalUnits.ToAnnexB(
                                frame.IsKeyFrame ? format.ParameterSets : [], frame.Data);
                            await videoFile.WriteAsync(annexB);
                        }
                        if (acknowledge)
                        {
                            if (ackDelayMs <= 0 && !pauseGate.IsPaused)
                            {
                                await Send(videoStream, new WireMessage.Control(
                                    new ControlMessage.VideoFrameReceived(frame.PresentationTimeMicros)), connCts.Token);
                            }
                            else
                            {
                                ackQueue.Writer.TryWrite((now + ackDelayMs / 1000.0, frame.PresentationTimeMicros));
                            }
                        }
                        break;
                    }
                }
            }
        }
        finally
        {
            ackQueue.Writer.TryComplete();
            connCts.Cancel();
            try { await ackTask; } catch { }
        }

        if (!reconnectVideo || timeout.IsCancellationRequested)
        {
            break;
        }
        videoReconnects++;
        Log($"video: reconnecting (#{videoReconnects}) after 500ms");
        await Task.Delay(500, timeout.Token);
    }
}
catch (OperationCanceledException)
{
    // 測る時間が終わった
}
await actionsTask;
videoFile?.Dispose();
File.WriteAllText(Path.Combine(outDirectory, "frames.csv"), framesCsv.ToString());

var elapsed = frameCount > 1 ? lastFrameAt - firstFrameAt : 0;
var sortedAges = frameAgesMs.OrderBy(x => x).ToList();
double? Percentile(double p) => sortedAges.Count == 0
    ? null
    : Math.Round(sortedAges[Math.Clamp((int)Math.Floor((sortedAges.Count - 1) * p), 0, sortedAges.Count - 1)], 1);

int[] bitRates;
int?[] rttSeries;
lock (statsMessages)
{
    bitRates = statsMessages.Select(s => s.BitRate).ToArray();
    rttSeries = statsMessages.Select(s => s.RoundTripMillis).ToArray();
}

var summary = new
{
    hostName,
    codec = format?.Codec.ToString(),
    width = format?.Width,
    height = format?.Height,
    frames = frameCount,
    keyFrames = keyFrameCount,
    seconds = Math.Round(elapsed, 3),
    fps = elapsed > 0 ? Math.Round((frameCount - 1) / elapsed, 2) : 0,
    bytes = totalBytes,
    bitRate = elapsed > 0 ? (long)(totalBytes * 8 / elapsed) : 0,
    roundTripMillis = statsMessages.LastOrDefault()?.RoundTripMillis,
    meanAgeMs = frameAgesMs.Count > 0 ? Math.Round(frameAgesMs.Average(), 1) : (double?)null,
    p50AgeMs = Percentile(0.50),
    p95AgeMs = Percentile(0.95),
    maxAgeMs = sortedAges.Count > 0 ? Math.Round(sortedAges[^1], 1) : (double?)null,
    lastAgeMs = frameAgesMs.Count > 0 ? Math.Round(frameAgesMs[^1], 1) : (double?)null,
    minBitRate = bitRates.Length > 0 ? bitRates.Min() : (int?)null,
    lastBitRate = bitRates.Length > 0 ? bitRates[^1] : (int?)null,
    bitRates,
    rttSeries,
    staleFramesAfterResume,
    catchUpMs = catchUpMs is { } c ? Math.Round(c, 1) : (double?)null,
    videoReconnects,
    receivedMessages = receivedMessages.Distinct().ToArray(),
};
Log($"SUMMARY {JsonSerializer.Serialize(summary)}");
return frameCount > 0 ? 0 : 2;

static async Task Send(NetworkStream stream, WireMessage message, CancellationToken cancellationToken = default)
{
    await stream.WriteAsync(Wire.EncodeFramed(message), cancellationToken);
}

static async Task<WireMessage?> ReadMessage(NetworkStream stream, RecvRateLimiter? pacer, CancellationToken cancellationToken = default)
{
    var header = new byte[Wire.HeaderSize];
    if (!await ReadExactly(stream, header, pacer, cancellationToken))
    {
        return null;
    }
    var kind = System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header);
    var length = System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(4));
    if (length > Wire.MaxPayloadLength)
    {
        throw new InvalidOperationException($"大きすぎるメッセージ: {length}");
    }
    var payload = new byte[length];
    if (!await ReadExactly(stream, payload, pacer, cancellationToken))
    {
        return null;
    }
    return Wire.Decode(kind, payload);
}

static async Task<bool> ReadExactly(NetworkStream stream, byte[] buffer, RecvRateLimiter? pacer, CancellationToken cancellationToken)
{
    var offset = 0;
    while (offset < buffer.Length)
    {
        var chunkSize = pacer is not null ? Math.Min(buffer.Length - offset, 2048) : buffer.Length - offset;
        var read = await stream.ReadAsync(buffer.AsMemory(offset, chunkSize), cancellationToken);
        if (read == 0)
        {
            return false;
        }
        if (pacer is not null)
        {
            await pacer.ConsumeAsync(read, cancellationToken);
        }
        offset += read;
    }
    return true;
}

sealed class RecvRateLimiter(double kbps, Stopwatch stopwatch)
{
    private readonly double _bitsPerSecond = kbps * 1000.0;
    private double _nextAllowedAt = stopwatch.Elapsed.TotalSeconds;

    public void Reset() => _nextAllowedAt = stopwatch.Elapsed.TotalSeconds;

    public async Task ConsumeAsync(int bytes, CancellationToken cancellationToken)
    {
        var now = stopwatch.Elapsed.TotalSeconds;
        _nextAllowedAt = Math.Max(now, _nextAllowedAt) + bytes * 8.0 / _bitsPerSecond;
        var wait = _nextAllowedAt - now;
        if (wait >= 0.005)
        {
            await Task.Delay(TimeSpan.FromSeconds(wait), cancellationToken);
        }
    }
}

sealed class PauseGate
{
    private readonly object _gate = new();
    private TaskCompletionSource? _tcs;

    public bool IsPaused
    {
        get
        {
            lock (_gate)
            {
                return _tcs is not null;
            }
        }
    }

    public void Pause()
    {
        lock (_gate)
        {
            _tcs ??= new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        }
    }

    public void Resume()
    {
        TaskCompletionSource? tcs;
        lock (_gate)
        {
            tcs = _tcs;
            _tcs = null;
        }
        tcs?.TrySetResult();
    }

    public Task WaitIfPausedAsync(CancellationToken cancellationToken)
    {
        Task? wait;
        lock (_gate)
        {
            wait = _tcs?.Task;
        }
        return wait is null ? Task.CompletedTask : wait.WaitAsync(cancellationToken);
    }
}
