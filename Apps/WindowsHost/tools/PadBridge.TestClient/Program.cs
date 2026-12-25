using System.Diagnostics;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using PadBridge.Windows.Core;

// iPad の代わりになるテスト用クライアント。
// 操作用と映像用の 2 本をつなぎ、映像を受け取って受信確認を返し、指定された操作を送る。
// 例: PadBridge.TestClient --host 127.0.0.1 --port 39610 --duration 10 --out out --actions actions.json

var host = Option("--host") ?? "127.0.0.1";
var port = int.Parse(Option("--port") ?? Wire.Port.ToString());
var duration = double.Parse(Option("--duration") ?? "10");
var outDirectory = Option("--out") ?? ".";
var maxWidth = int.Parse(Option("--max-width") ?? "2360");
var maxHeight = int.Parse(Option("--max-height") ?? "1640");
var deviceName = Option("--device-name") ?? "TestClient";
Directory.CreateDirectory(outDirectory);
var logPath = Path.Combine(outDirectory, "client.log");
var stopwatch = Stopwatch.StartNew();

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
    while (await ReadMessage(controlStream) is { } wire)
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
});
await Send(controlStream, new WireMessage.Control(
    new ControlMessage.Hello(ConnectionRole.Control, deviceName, 0, 0)));
var hostName = await welcome.Task.WaitAsync(TimeSpan.FromSeconds(5));
Log($"welcome: {hostName}");

using var video = new TcpClient { NoDelay = true };
await video.ConnectAsync(host, port);
var videoStream = video.GetStream();
await Send(videoStream, new WireMessage.Control(
    new ControlMessage.Hello(ConnectionRole.Video, "", maxWidth, maxHeight)));
var videoStartedAt = stopwatch.Elapsed.TotalSeconds;

var format = (VideoFormat?)null;
var frameCount = 0;
var keyFrameCount = 0;
var totalBytes = 0L;
var firstFrameAt = 0.0;
var lastFrameAt = 0.0;
var acknowledge = false;
FileStream? videoFile = null;
var framesCsv = new StringBuilder("arrivalSeconds,ptsMicros,isKeyFrame,bytes\n");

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
try
{
    while (await ReadMessage(videoStream, timeout.Token) is { } wire)
    {
        switch (wire)
        {
            case WireMessage.Control { Message: ControlMessage.AcknowledgeVideoFrames }:
                acknowledge = true;
                Log("acknowledgeVideoFrames");
                break;
            case WireMessage.VideoFormatMessage formatMessage:
                format = formatMessage.Format;
                Log($"videoFormat: {format.Codec} {format.Width}x{format.Height} parameterSets={format.ParameterSets.Count}");
                videoFile ??= File.Create(Path.Combine(outDirectory,
                    format.Codec == VideoCodec.Hevc ? "video.h265" : "video.h264"));
                break;
            case WireMessage.VideoFrameMessage frameMessage:
            {
                var frame = frameMessage.Frame;
                var now = stopwatch.Elapsed.TotalSeconds;
                if (frameCount == 0)
                {
                    firstFrameAt = now;
                }
                lastFrameAt = now;
                frameCount++;
                keyFrameCount += frame.IsKeyFrame ? 1 : 0;
                totalBytes += frame.Data.Length;
                framesCsv.AppendLine($"{now:F3},{frame.PresentationTimeMicros},{frame.IsKeyFrame},{frame.Data.Length}");
                if (videoFile is not null && format is not null)
                {
                    var annexB = NalUnits.ToAnnexB(
                        frame.IsKeyFrame ? format.ParameterSets : [], frame.Data);
                    await videoFile.WriteAsync(annexB);
                }
                if (acknowledge)
                {
                    await Send(videoStream, new WireMessage.Control(
                        new ControlMessage.VideoFrameReceived(frame.PresentationTimeMicros)));
                }
                break;
            }
        }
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
    receivedMessages = receivedMessages.Distinct().ToArray(),
};
Log($"SUMMARY {JsonSerializer.Serialize(summary)}");
return frameCount > 0 ? 0 : 2;

static async Task Send(NetworkStream stream, WireMessage message)
{
    await stream.WriteAsync(Wire.EncodeFramed(message));
}

static async Task<WireMessage?> ReadMessage(NetworkStream stream, CancellationToken cancellationToken = default)
{
    var header = new byte[Wire.HeaderSize];
    if (!await ReadExactly(stream, header, cancellationToken))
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
    if (!await ReadExactly(stream, payload, cancellationToken))
    {
        return null;
    }
    return Wire.Decode(kind, payload);
}

static async Task<bool> ReadExactly(NetworkStream stream, byte[] buffer, CancellationToken cancellationToken)
{
    var offset = 0;
    while (offset < buffer.Length)
    {
        var read = await stream.ReadAsync(buffer.AsMemory(offset), cancellationToken);
        if (read == 0)
        {
            return false;
        }
        offset += read;
    }
    return true;
}
