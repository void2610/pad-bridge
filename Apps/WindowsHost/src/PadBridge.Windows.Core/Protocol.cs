using System.Text.Json;
using System.Text.Json.Nodes;

namespace PadBridge.Windows.Core;

// PadBridgeKit (Swift) の ControlMessage と同じ通信の決まり。
// JSON の形は Swift の合成 Codable が書き出す形で、
// tests/PadBridge.Windows.Tests/golden-messages.json (PadBridgeKit で実際に書き出した全メッセージ) と突き合わせる。

public enum ConnectionRole
{
    Control,
    Video,
}

public enum MouseButton
{
    Left,
    Right,
}

/// ディスプレイに対する位置。左上を原点に 0...1 で表す。受け取った値も丸める。
public readonly record struct NormalizedPoint
{
    public NormalizedPoint(double x, double y)
    {
        X = Math.Clamp(x, 0, 1);
        Y = Math.Clamp(y, 0, 1);
    }

    public double X { get; }
    public double Y { get; }
}

[Flags]
public enum KeyModifiers : byte
{
    None = 0,
    Shift = 1 << 0,
    Control = 1 << 1,
    Option = 1 << 2,
    Command = 1 << 3,
}

/// iPad が表示する Host の状態。必須の項目は全部送る。
/// Platform は Windows 版が足す項目で、今の iPad は読み飛ばす。
public sealed record HostStatus(
    bool CanCaptureScreen,
    bool CanControlInput,
    bool CanRelayMicrophone,
    bool TypelessCannotReadPadMicrophone,
    bool TypelessUsesOtherMicrophone,
    bool? AcceptsOpusMicrophone,
    string? Platform = null);

public enum VideoCodec : byte
{
    H264 = 0,
    Hevc = 1,
}

public sealed record VideoStats(
    VideoCodec Codec,
    int Width,
    int Height,
    int BitRate,
    int MaximumBitRate,
    int? RoundTripMillis,
    int? FrameRate)
{
    /// RTT は 1 フレームごとにジッターがあるので、新しい値を 2 割ずつ混ぜて平滑化する (Mac 版と同じ)。
    public static double SmoothedRoundTrip(double? previous, double sample) =>
        previous is { } value ? value * 0.8 + sample * 0.2 : sample;
}

/// ディスプレイのうち、映像として送る範囲。全体を 0...1 とした割合。
public readonly record struct VideoRegion
{
    public static readonly VideoRegion Full = new(0, 0, 1, 1);

    // 少しずらしただけで再要求しないよう、この刻みに丸める (iPad 側の刻み)
    public const double Step = 1.0 / 128;

    public VideoRegion(double x, double y, double width, double height)
    {
        // NaN などが届いて、切り出しが壊れないようにする
        if (!double.IsFinite(x) || !double.IsFinite(y) || !double.IsFinite(width) || !double.IsFinite(height))
        {
            (X, Y, Width, Height) = (0, 0, 1, 1);
            return;
        }
        Width = Math.Clamp(width, Step, 1);
        Height = Math.Clamp(height, Step, 1);
        X = Math.Clamp(x, 0, 1 - Width);
        Y = Math.Clamp(y, 0, 1 - Height);
    }

    public double X { get; }
    public double Y { get; }
    public double Width { get; }
    public double Height { get; }
    public bool IsFull => this == Full;
}

public enum DisplayPlacement
{
    Main,
    Left,
    Right,
    Above,
    Below,
}

public sealed record RemoteDisplay(uint Id, string Name, DisplayPlacement Placement)
{
    public const string Unnamed = "名称不明のディスプレイ";

    /// iPad のメニューに表示する名前。
    public string Label => $"{Name} ({Placement switch
    {
        DisplayPlacement.Main => "メインディスプレイ",
        DisplayPlacement.Left => "メインディスプレイの左",
        DisplayPlacement.Right => "メインディスプレイの右",
        DisplayPlacement.Above => "メインディスプレイの上",
        _ => "メインディスプレイの下",
    }})";
}

public enum SwipeDirection
{
    Left,
    Right,
    Up,
    Down,
}

/// 文字入力が英数とかなのどちらか。iPad のキーバーで有効な方を示す。
public enum InputMode
{
    Alphanumeric,
    Kana,
    Other,
}

public enum MacAudioCodec
{
    Pcm,
    Opus,
}

/// 操作用の接続でやり取りするメッセージ。PadBridgeKit の ControlMessage の全ケースに対応する。
public abstract record ControlMessage
{
    public sealed record Hello(ConnectionRole Role, string DeviceName, int MaxVideoWidth, int MaxVideoHeight) : ControlMessage;
    public sealed record Welcome(string HostName, HostStatus Status) : ControlMessage;
    public sealed record HostBusy : ControlMessage;
    public sealed record HostBusyBy(string DeviceName) : ControlMessage;
    public sealed record TakeOver(string DeviceName) : ControlMessage;
    public sealed record SessionIdleTimeout : ControlMessage;
    public sealed record HostStatusMessage(HostStatus Status) : ControlMessage;
    public sealed record MouseMove(NormalizedPoint Point) : ControlMessage;
    public sealed record MouseButtonMessage(MouseButton Button, bool IsDown, NormalizedPoint At) : ControlMessage;
    /// ディスプレイの幅・高さに対する割合で表した、指の移動量。
    public sealed record Scroll(double Dx, double Dy) : ControlMessage;
    /// Usage は USB HID の Keyboard/Keypad ページの usage。
    public sealed record Key(int Usage, bool IsDown, KeyModifiers Modifiers) : ControlMessage;
    public sealed record InsertText(string Text) : ControlMessage;
    public sealed record VoiceInput(bool IsActive) : ControlMessage;
    public sealed record VoiceInputState(bool IsActive) : ControlMessage;
    public sealed record DesktopSwipe(SwipeDirection Direction) : ControlMessage;
    public sealed record RequestKeyFrame : ControlMessage;
    public sealed record AcknowledgeVideoFrames : ControlMessage;
    public sealed record VideoFrameReceived(long PresentationTimeMicros) : ControlMessage;
    public sealed record VideoQuality(bool IsReduced) : ControlMessage;
    public sealed record VideoStatsMessage(VideoStats Stats) : ControlMessage;
    public sealed record VideoFrameRate(int FrameRate) : ControlMessage;
    public sealed record VideoRegionMessage(VideoRegion Region) : ControlMessage;
    public sealed record MacAudio(bool IsEnabled) : ControlMessage;
    public sealed record MacAudioCodecMessage(MacAudioCodec Codec) : ControlMessage;
    public sealed record Displays(IReadOnlyList<RemoteDisplay> List, uint ShownId) : ControlMessage;
    public sealed record SelectDisplay(uint Id) : ControlMessage;
    public sealed record MoveFrontWindow(uint ToDisplay) : ControlMessage;
    public sealed record ShowDock : ControlMessage;
    public sealed record ReleaseHeldInput : ControlMessage;
    public sealed record MacInputMode(InputMode Mode) : ControlMessage;
    public sealed record BuildCommit(string Commit) : ControlMessage;
    public sealed record MacScreenLocked(bool IsLocked) : ControlMessage;
    // 以下は Mac の中で Host とヘルパーアプリがやり取りするもの。Windows 版では受け取っても何もしない
    public sealed record MicrophoneRelayHello(string Token) : ControlMessage;
    public sealed record MicrophoneRelay(bool IsListening) : ControlMessage;
    public sealed record MicrophoneRelayReady(bool IsUsingPadMicrophone) : ControlMessage;
    public sealed record MicrophoneRelayStatus(bool IsAuthorized) : ControlMessage;
    public sealed record MicrophoneRelayFinish : ControlMessage;
    public sealed record MicrophoneRelayFinished : ControlMessage;
}

/// ControlMessage と Swift の合成 Codable の JSON との変換。
/// enum は {"ケース名": {引数}} で、ラベル付き引数はラベルがキー、ラベルなし引数は "_0"。
public static class ControlMessageJson
{
    public static byte[] Encode(ControlMessage message) =>
        JsonSerializer.SerializeToUtf8Bytes(ToJson(message));

    public static JsonObject ToJson(ControlMessage message) => message switch
    {
        ControlMessage.Hello m => Case("hello", new JsonObject
        {
            ["role"] = m.Role == ConnectionRole.Control ? "control" : "video",
            ["deviceName"] = m.DeviceName,
            ["maxVideoWidth"] = m.MaxVideoWidth,
            ["maxVideoHeight"] = m.MaxVideoHeight,
        }),
        ControlMessage.Welcome m => Case("welcome", new JsonObject
        {
            ["hostName"] = m.HostName,
            ["status"] = StatusToJson(m.Status),
        }),
        ControlMessage.HostBusy => Case("hostBusy"),
        ControlMessage.HostBusyBy m => Case("hostBusyBy", new JsonObject { ["deviceName"] = m.DeviceName }),
        ControlMessage.TakeOver m => Case("takeOver", new JsonObject { ["deviceName"] = m.DeviceName }),
        ControlMessage.SessionIdleTimeout => Case("sessionIdleTimeout"),
        ControlMessage.HostStatusMessage m => Case("hostStatus", Unlabeled(StatusToJson(m.Status))),
        ControlMessage.MouseMove m => Case("mouseMove", Unlabeled(PointToJson(m.Point))),
        ControlMessage.MouseButtonMessage m => Case("mouseButton", new JsonObject
        {
            ["_0"] = m.Button == MouseButton.Left ? "left" : "right",
            ["isDown"] = m.IsDown,
            ["at"] = PointToJson(m.At),
        }),
        ControlMessage.Scroll m => Case("scroll", new JsonObject { ["dx"] = m.Dx, ["dy"] = m.Dy }),
        ControlMessage.Key m => Case("key", new JsonObject
        {
            ["usage"] = m.Usage,
            ["isDown"] = m.IsDown,
            ["modifiers"] = (int)m.Modifiers,
        }),
        ControlMessage.InsertText m => Case("insertText", Unlabeled(m.Text)),
        ControlMessage.VoiceInput m => Case("voiceInput", new JsonObject { ["isActive"] = m.IsActive }),
        ControlMessage.VoiceInputState m => Case("voiceInputState", new JsonObject { ["isActive"] = m.IsActive }),
        ControlMessage.DesktopSwipe m => Case("desktopSwipe", Unlabeled(m.Direction switch
        {
            SwipeDirection.Left => "left",
            SwipeDirection.Right => "right",
            SwipeDirection.Up => "up",
            _ => "down",
        })),
        ControlMessage.RequestKeyFrame => Case("requestKeyFrame"),
        ControlMessage.AcknowledgeVideoFrames => Case("acknowledgeVideoFrames"),
        ControlMessage.VideoFrameReceived m => Case("videoFrameReceived",
            new JsonObject { ["presentationTimeMicros"] = m.PresentationTimeMicros }),
        ControlMessage.VideoQuality m => Case("videoQuality", new JsonObject { ["isReduced"] = m.IsReduced }),
        ControlMessage.VideoStatsMessage m => Case("videoStats", Unlabeled(StatsToJson(m.Stats))),
        ControlMessage.VideoFrameRate m => Case("videoFrameRate", Unlabeled(m.FrameRate)),
        ControlMessage.VideoRegionMessage m => Case("videoRegion", Unlabeled(RegionToJson(m.Region))),
        ControlMessage.MacAudio m => Case("macAudio", new JsonObject { ["isEnabled"] = m.IsEnabled }),
        ControlMessage.MacAudioCodecMessage m => Case("macAudioCodec",
            Unlabeled(m.Codec == MacAudioCodec.Opus ? "opus" : "pcm")),
        ControlMessage.Displays m => Case("displays", new JsonObject
        {
            ["_0"] = new JsonArray(m.List.Select(d => (JsonNode)new JsonObject
            {
                ["id"] = d.Id,
                ["name"] = d.Name,
                ["placement"] = d.Placement switch
                {
                    DisplayPlacement.Main => "main",
                    DisplayPlacement.Left => "left",
                    DisplayPlacement.Right => "right",
                    DisplayPlacement.Above => "above",
                    _ => "below",
                },
            }).ToArray()),
            ["shownID"] = m.ShownId,
        }),
        ControlMessage.SelectDisplay m => Case("selectDisplay", new JsonObject { ["id"] = m.Id }),
        ControlMessage.MoveFrontWindow m => Case("moveFrontWindow", new JsonObject { ["toDisplay"] = m.ToDisplay }),
        ControlMessage.ShowDock => Case("showDock"),
        ControlMessage.ReleaseHeldInput => Case("releaseHeldInput"),
        ControlMessage.MacInputMode m => Case("macInputMode", Unlabeled(m.Mode switch
        {
            InputMode.Alphanumeric => "alphanumeric",
            InputMode.Kana => "kana",
            _ => "other",
        })),
        ControlMessage.BuildCommit m => Case("buildCommit", Unlabeled(m.Commit)),
        ControlMessage.MacScreenLocked m => Case("macScreenLocked", Unlabeled(m.IsLocked)),
        ControlMessage.MicrophoneRelayHello m => Case("microphoneRelayHello", new JsonObject { ["token"] = m.Token }),
        ControlMessage.MicrophoneRelay m => Case("microphoneRelay", new JsonObject { ["isListening"] = m.IsListening }),
        ControlMessage.MicrophoneRelayReady m => Case("microphoneRelayReady",
            new JsonObject { ["isUsingPadMicrophone"] = m.IsUsingPadMicrophone }),
        ControlMessage.MicrophoneRelayStatus m => Case("microphoneRelayStatus",
            new JsonObject { ["isAuthorized"] = m.IsAuthorized }),
        ControlMessage.MicrophoneRelayFinish => Case("microphoneRelayFinish"),
        ControlMessage.MicrophoneRelayFinished => Case("microphoneRelayFinished"),
        _ => throw new ArgumentOutOfRangeException(nameof(message)),
    };

    private static JsonObject Case(string name, JsonObject? arguments = null) =>
        new() { [name] = arguments ?? new JsonObject() };

    private static JsonObject Unlabeled(JsonNode? value) => new() { ["_0"] = value };

    private static JsonObject StatusToJson(HostStatus status)
    {
        var json = new JsonObject
        {
            ["canCaptureScreen"] = status.CanCaptureScreen,
            ["canControlInput"] = status.CanControlInput,
            ["canRelayMicrophone"] = status.CanRelayMicrophone,
            ["typelessCannotReadPadMicrophone"] = status.TypelessCannotReadPadMicrophone,
            ["typelessUsesOtherMicrophone"] = status.TypelessUsesOtherMicrophone,
        };
        // Optional の項目は nil のときキー自体を出さない (Swift の合成 Codable と同じ)
        if (status.AcceptsOpusMicrophone is { } acceptsOpus)
        {
            json["acceptsOpusMicrophone"] = acceptsOpus;
        }
        if (status.Platform is { } platform)
        {
            json["platform"] = platform;
        }
        return json;
    }

    private static JsonObject PointToJson(NormalizedPoint point) =>
        new() { ["x"] = point.X, ["y"] = point.Y };

    private static JsonObject RegionToJson(VideoRegion region) => new()
    {
        ["x"] = region.X,
        ["y"] = region.Y,
        ["width"] = region.Width,
        ["height"] = region.Height,
    };

    private static JsonObject StatsToJson(VideoStats stats)
    {
        var json = new JsonObject
        {
            ["codec"] = (int)stats.Codec,
            ["width"] = stats.Width,
            ["height"] = stats.Height,
            ["bitRate"] = stats.BitRate,
            ["maximumBitRate"] = stats.MaximumBitRate,
        };
        if (stats.RoundTripMillis is { } roundTrip)
        {
            json["roundTripMillis"] = roundTrip;
        }
        if (stats.FrameRate is { } frameRate)
        {
            json["frameRate"] = frameRate;
        }
        return json;
    }

    /// 解釈できないもの (未知のケース、壊れた JSON) は null を返し、呼び出し側はそのメッセージだけ読み飛ばす。
    /// 片方だけ新しいビルドになっても、再接続を繰り返さないため (Mac 版と同じ)。
    public static ControlMessage? Decode(ReadOnlySpan<byte> utf8Json)
    {
        try
        {
            using var document = JsonDocument.Parse(utf8Json.ToArray(), new JsonDocumentOptions { MaxDepth = 32 });
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return null;
            }
            foreach (var property in root.EnumerateObject())
            {
                return DecodeCase(property.Name, property.Value);
            }
            return null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static ControlMessage? DecodeCase(string name, JsonElement args)
    {
        try
        {
            return name switch
            {
                "hello" => new ControlMessage.Hello(
                    GetString(args, "role") switch
                    {
                        "control" => ConnectionRole.Control,
                        "video" => ConnectionRole.Video,
                        _ => throw new FormatException(),
                    },
                    GetString(args, "deviceName"), GetInt(args, "maxVideoWidth"), GetInt(args, "maxVideoHeight")),
                "welcome" => new ControlMessage.Welcome(GetString(args, "hostName"), StatusFromJson(args.GetProperty("status"))),
                "hostBusy" => new ControlMessage.HostBusy(),
                "hostBusyBy" => new ControlMessage.HostBusyBy(GetString(args, "deviceName")),
                "takeOver" => new ControlMessage.TakeOver(GetString(args, "deviceName")),
                "sessionIdleTimeout" => new ControlMessage.SessionIdleTimeout(),
                "hostStatus" => new ControlMessage.HostStatusMessage(StatusFromJson(args.GetProperty("_0"))),
                "mouseMove" => new ControlMessage.MouseMove(PointFromJson(args.GetProperty("_0"))),
                "mouseButton" => new ControlMessage.MouseButtonMessage(
                    GetString(args, "_0") switch
                    {
                        "left" => MouseButton.Left,
                        "right" => MouseButton.Right,
                        _ => throw new FormatException(),
                    },
                    GetBool(args, "isDown"), PointFromJson(args.GetProperty("at"))),
                "scroll" => new ControlMessage.Scroll(GetDouble(args, "dx"), GetDouble(args, "dy")),
                "key" => new ControlMessage.Key(GetInt(args, "usage"), GetBool(args, "isDown"),
                    (KeyModifiers)GetInt(args, "modifiers")),
                "insertText" => new ControlMessage.InsertText(GetString(args, "_0", maxLength: 8192)),
                "voiceInput" => new ControlMessage.VoiceInput(GetBool(args, "isActive")),
                "voiceInputState" => new ControlMessage.VoiceInputState(GetBool(args, "isActive")),
                "desktopSwipe" => new ControlMessage.DesktopSwipe(GetString(args, "_0") switch
                {
                    "left" => SwipeDirection.Left,
                    "right" => SwipeDirection.Right,
                    "up" => SwipeDirection.Up,
                    "down" => SwipeDirection.Down,
                    _ => throw new FormatException(),
                }),
                "requestKeyFrame" => new ControlMessage.RequestKeyFrame(),
                "acknowledgeVideoFrames" => new ControlMessage.AcknowledgeVideoFrames(),
                "videoFrameReceived" => new ControlMessage.VideoFrameReceived(GetInt64(args, "presentationTimeMicros")),
                "videoQuality" => new ControlMessage.VideoQuality(GetBool(args, "isReduced")),
                "videoStats" => new ControlMessage.VideoStatsMessage(StatsFromJson(args.GetProperty("_0"))),
                "videoFrameRate" => new ControlMessage.VideoFrameRate(GetInt(args, "_0")),
                "videoRegion" => new ControlMessage.VideoRegionMessage(RegionFromJson(args.GetProperty("_0"))),
                "macAudio" => new ControlMessage.MacAudio(GetBool(args, "isEnabled")),
                "macAudioCodec" => new ControlMessage.MacAudioCodecMessage(GetString(args, "_0") switch
                {
                    "pcm" => MacAudioCodec.Pcm,
                    "opus" => MacAudioCodec.Opus,
                    _ => throw new FormatException(),
                }),
                "displays" => new ControlMessage.Displays(
                    args.GetProperty("_0").ValueKind == JsonValueKind.Array
                    && args.GetProperty("_0").GetArrayLength() <= 32
                        ? args.GetProperty("_0").EnumerateArray().Select(DisplayFromJson).ToList()
                        : throw new FormatException(),
                    GetUInt32(args, "shownID")),
                "selectDisplay" => new ControlMessage.SelectDisplay(GetUInt32(args, "id")),
                "moveFrontWindow" => new ControlMessage.MoveFrontWindow(GetUInt32(args, "toDisplay")),
                "showDock" => new ControlMessage.ShowDock(),
                "releaseHeldInput" => new ControlMessage.ReleaseHeldInput(),
                "macInputMode" => new ControlMessage.MacInputMode(GetString(args, "_0") switch
                {
                    "alphanumeric" => InputMode.Alphanumeric,
                    "kana" => InputMode.Kana,
                    "other" => InputMode.Other,
                    _ => throw new FormatException(),
                }),
                "buildCommit" => new ControlMessage.BuildCommit(GetString(args, "_0")),
                "macScreenLocked" => new ControlMessage.MacScreenLocked(GetBool(args, "_0")),
                "microphoneRelayHello" => new ControlMessage.MicrophoneRelayHello(GetString(args, "token")),
                "microphoneRelay" => new ControlMessage.MicrophoneRelay(GetBool(args, "isListening")),
                "microphoneRelayReady" => new ControlMessage.MicrophoneRelayReady(GetBool(args, "isUsingPadMicrophone")),
                "microphoneRelayStatus" => new ControlMessage.MicrophoneRelayStatus(GetBool(args, "isAuthorized")),
                "microphoneRelayFinish" => new ControlMessage.MicrophoneRelayFinish(),
                "microphoneRelayFinished" => new ControlMessage.MicrophoneRelayFinished(),
                _ => null,
            };
        }
        catch (Exception e) when (e is FormatException or KeyNotFoundException or InvalidOperationException or OverflowException)
        {
            return null;
        }
    }

    private static HostStatus StatusFromJson(JsonElement json) => new(
        GetBool(json, "canCaptureScreen"),
        GetBool(json, "canControlInput"),
        GetBool(json, "canRelayMicrophone"),
        GetBool(json, "typelessCannotReadPadMicrophone"),
        GetBool(json, "typelessUsesOtherMicrophone"),
        json.TryGetProperty("acceptsOpusMicrophone", out var opus) ? opus.GetBoolean() : null,
        json.TryGetProperty("platform", out var platform) ? platform.GetString() : null);

    private static NormalizedPoint PointFromJson(JsonElement json) =>
        new(GetDouble(json, "x"), GetDouble(json, "y"));

    private static VideoRegion RegionFromJson(JsonElement json) =>
        new(GetDouble(json, "x"), GetDouble(json, "y"), GetDouble(json, "width"), GetDouble(json, "height"));

    private static VideoStats StatsFromJson(JsonElement json) => new(
        (VideoCodec)GetInt(json, "codec"),
        GetInt(json, "width"), GetInt(json, "height"),
        GetInt(json, "bitRate"), GetInt(json, "maximumBitRate"),
        json.TryGetProperty("roundTripMillis", out var roundTrip) ? roundTrip.GetInt32() : null,
        json.TryGetProperty("frameRate", out var frameRate) ? frameRate.GetInt32() : null);

    private static RemoteDisplay DisplayFromJson(JsonElement json) => new(
        GetUInt32(json, "id"),
        GetString(json, "name"),
        GetString(json, "placement") switch
        {
            "main" => DisplayPlacement.Main,
            "left" => DisplayPlacement.Left,
            "right" => DisplayPlacement.Right,
            "above" => DisplayPlacement.Above,
            "below" => DisplayPlacement.Below,
            _ => throw new FormatException(),
        });

    // 文字列に上限を付ける。SYSTEM で動く Host が、際限ない長さの入力でメモリを使わないため。
    // 文字入力だけは貼り付けを考えて長めにする
    private static string GetString(JsonElement json, string key, int maxLength = 256)
    {
        var value = json.GetProperty(key).GetString() ?? throw new FormatException();
        return value.Length <= maxLength ? value : throw new FormatException();
    }

    private static bool GetBool(JsonElement json, string key) => json.GetProperty(key).GetBoolean();
    private static int GetInt(JsonElement json, string key) => json.GetProperty(key).GetInt32();
    private static uint GetUInt32(JsonElement json, string key) => json.GetProperty(key).GetUInt32();
    private static long GetInt64(JsonElement json, string key) => json.GetProperty(key).GetInt64();
    private static double GetDouble(JsonElement json, string key) => json.GetProperty(key).GetDouble();
}
