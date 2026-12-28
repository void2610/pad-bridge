using System.Buffers.Binary;

namespace PadBridge.Windows.Core;

/// 接続の上でやり取りするメッセージ。PadBridgeKit の WireMessage に対応する。
public abstract record WireMessage
{
    public sealed record Control(ControlMessage Message) : WireMessage;
    public sealed record VideoFormatMessage(VideoFormat Format) : WireMessage;
    public sealed record VideoFrameMessage(VideoFrame Frame) : WireMessage;
    /// 音声系 (iPad のマイク、Mac のサウンド)。Windows 版では受け取っても何もしない。
    public sealed record Audio(uint Kind, byte[] Data) : WireMessage;
}

/// デコードに必要なパラメータセット。H.264 は SPS・PPS、HEVC は VPS・SPS・PPS の順。
public sealed record VideoFormat(VideoCodec Codec, int Width, int Height, IReadOnlyList<byte[]> ParameterSets);

/// 1 フレーム。Data は 4 バイト長プレフィクスの NAL の連結 (AVCC / HVCC 形式)。
public sealed record VideoFrame(bool IsKeyFrame, long PresentationTimeMicros, VideoRegion Region, byte[] Data);

/// 8 バイトのビッグエンディアンのヘッダ (種類・長さ) とペイロード。Mac 版と同じ。
public static class Wire
{
    public const int HeaderSize = 8;
    // 不正な長さを受け取ったときに巨大なバッファを確保しないための上限
    public const uint MaxPayloadLength = 32 * 1024 * 1024;

    /// Host が受け取る側の上限。SYSTEM で動くときも含め、種類ごとに必要な分だけにする。
    /// 操作の JSON は小さく、音声も 1 フレーム分しか来ない。映像は Host から送るだけなので、
    /// 受け取っても読み飛ばせる小さいものだけ受ける。知らない種類も同じ扱いにする。
    public static uint MaxInboundPayloadLength(uint kind) => kind switch
    {
        KindControl => 64 * 1024,
        KindAudio or KindMacAudio or KindMacAudioOpus or KindAudioOpus => 1024 * 1024,
        _ => 64 * 1024,
    };
    public const int Port = 39610;
    public const string ServiceType = "_padbridge._tcp";

    public const uint KindControl = 1;
    public const uint KindVideoFormat = 2;
    public const uint KindVideoFrame = 3;
    public const uint KindAudio = 4;
    public const uint KindMacAudio = 5;
    public const uint KindMacAudioOpus = 6;
    public const uint KindAudioOpus = 7;

    public static (uint Kind, byte[] Payload) Encode(WireMessage message)
    {
        switch (message)
        {
            case WireMessage.Control control:
                return (KindControl, ControlMessageJson.Encode(control.Message));
            case WireMessage.VideoFormatMessage formatMessage:
            {
                var format = formatMessage.Format;
                using var stream = new MemoryStream();
                stream.WriteByte((byte)format.Codec);
                WriteUInt32(stream, (uint)format.Width);
                WriteUInt32(stream, (uint)format.Height);
                stream.WriteByte((byte)format.ParameterSets.Count);
                foreach (var parameterSet in format.ParameterSets)
                {
                    WriteUInt32(stream, (uint)parameterSet.Length);
                    stream.Write(parameterSet);
                }
                return (KindVideoFormat, stream.ToArray());
            }
            case WireMessage.VideoFrameMessage frameMessage:
            {
                var frame = frameMessage.Frame;
                using var stream = new MemoryStream();
                stream.WriteByte(frame.IsKeyFrame ? (byte)1 : (byte)0);
                WriteInt64(stream, frame.PresentationTimeMicros);
                foreach (var value in new[] { frame.Region.X, frame.Region.Y, frame.Region.Width, frame.Region.Height })
                {
                    WriteUInt64(stream, BitConverter.DoubleToUInt64Bits(value));
                }
                stream.Write(frame.Data);
                return (KindVideoFrame, stream.ToArray());
            }
            case WireMessage.Audio audio:
                return (audio.Kind, audio.Data);
            default:
                throw new ArgumentOutOfRangeException(nameof(message));
        }
    }

    /// ヘッダ付きの 1 メッセージ分。
    public static byte[] EncodeFramed(WireMessage message)
    {
        var (kind, payload) = Encode(message);
        var framed = new byte[HeaderSize + payload.Length];
        BinaryPrimitives.WriteUInt32BigEndian(framed, kind);
        BinaryPrimitives.WriteUInt32BigEndian(framed.AsSpan(4), (uint)payload.Length);
        payload.CopyTo(framed, HeaderSize);
        return framed;
    }

    /// 解釈できないものは null を返し、呼び出し側はそのメッセージだけ読み飛ばす。
    public static WireMessage? Decode(uint kind, ReadOnlySpan<byte> payload)
    {
        try
        {
            switch (kind)
            {
                case KindControl:
                {
                    var message = ControlMessageJson.Decode(payload);
                    return message is null ? null : new WireMessage.Control(message);
                }
                case KindVideoFormat:
                {
                    var reader = new Reader(payload);
                    var codec = (VideoCodec)reader.ReadByte();
                    if (codec is not (VideoCodec.H264 or VideoCodec.Hevc))
                    {
                        return null;
                    }
                    var width = (int)reader.ReadUInt32();
                    var height = (int)reader.ReadUInt32();
                    var count = reader.ReadByte();
                    var parameterSets = new List<byte[]>();
                    for (var i = 0; i < count; i++)
                    {
                        parameterSets.Add(reader.ReadLengthPrefixed());
                    }
                    return new WireMessage.VideoFormatMessage(new VideoFormat(codec, width, height, parameterSets));
                }
                case KindVideoFrame:
                {
                    var reader = new Reader(payload);
                    var isKeyFrame = reader.ReadByte() != 0;
                    var presentationTime = reader.ReadInt64();
                    var values = new double[4];
                    for (var i = 0; i < 4; i++)
                    {
                        values[i] = BitConverter.UInt64BitsToDouble(reader.ReadUInt64());
                    }
                    var region = new VideoRegion(values[0], values[1], values[2], values[3]);
                    return new WireMessage.VideoFrameMessage(
                        new VideoFrame(isKeyFrame, presentationTime, region, reader.ReadRemaining()));
                }
                case KindAudio or KindMacAudio or KindMacAudioOpus or KindAudioOpus:
                    return new WireMessage.Audio(kind, payload.ToArray());
                default:
                    return null;
            }
        }
        catch (FormatException)
        {
            return null;
        }
    }

    private static void WriteUInt32(Stream stream, uint value)
    {
        Span<byte> buffer = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(buffer, value);
        stream.Write(buffer);
    }

    private static void WriteUInt64(Stream stream, ulong value)
    {
        Span<byte> buffer = stackalloc byte[8];
        BinaryPrimitives.WriteUInt64BigEndian(buffer, value);
        stream.Write(buffer);
    }

    private static void WriteInt64(Stream stream, long value)
    {
        Span<byte> buffer = stackalloc byte[8];
        BinaryPrimitives.WriteInt64BigEndian(buffer, value);
        stream.Write(buffer);
    }

    private ref struct Reader
    {
        private ReadOnlySpan<byte> _data;

        public Reader(ReadOnlySpan<byte> data) => _data = data;

        public byte ReadByte()
        {
            if (_data.Length < 1) throw new FormatException();
            var value = _data[0];
            _data = _data[1..];
            return value;
        }

        public uint ReadUInt32()
        {
            if (_data.Length < 4) throw new FormatException();
            var value = BinaryPrimitives.ReadUInt32BigEndian(_data);
            _data = _data[4..];
            return value;
        }

        public ulong ReadUInt64()
        {
            if (_data.Length < 8) throw new FormatException();
            var value = BinaryPrimitives.ReadUInt64BigEndian(_data);
            _data = _data[8..];
            return value;
        }

        public long ReadInt64()
        {
            if (_data.Length < 8) throw new FormatException();
            var value = BinaryPrimitives.ReadInt64BigEndian(_data);
            _data = _data[8..];
            return value;
        }

        public byte[] ReadLengthPrefixed()
        {
            var length = (int)ReadUInt32();
            if (length < 0 || _data.Length < length) throw new FormatException();
            var value = _data[..length].ToArray();
            _data = _data[length..];
            return value;
        }

        public byte[] ReadRemaining()
        {
            var value = _data.ToArray();
            _data = [];
            return value;
        }
    }
}

/// エンコーダが出す Annex-B (スタートコード付き) と、通信で送る長プレフィクス形式との変換。
/// パラメータセットはフレームに入れず、videoFormat で別に送る (Mac 版と同じ形)。
public static class NalUnits
{
    /// Annex-B の 1 フレームを、長プレフィクス形式のデータとパラメータセットに分ける。
    /// AUD (アクセスユニット区切り) は落とす。キーフレームかどうかは呼び出し側がエンコーダの情報で決める。
    public static (byte[] Data, List<byte[]> ParameterSets) FromAnnexB(ReadOnlySpan<byte> annexB, VideoCodec codec)
    {
        using var stream = new MemoryStream();
        var parameterSets = new List<byte[]>();
        Span<byte> length = stackalloc byte[4];
        foreach (var nal in SplitAnnexB(annexB))
        {
            if (nal.Length == 0)
            {
                continue;
            }
            var type = NalType(nal, codec);
            if (IsParameterSet(type, codec))
            {
                parameterSets.Add(nal);
                continue;
            }
            if (IsAccessUnitDelimiter(type, codec))
            {
                continue;
            }
            BinaryPrimitives.WriteUInt32BigEndian(length, (uint)nal.Length);
            stream.Write(length);
            stream.Write(nal);
        }
        return (stream.ToArray(), parameterSets);
    }

    /// 長プレフィクス形式を Annex-B に戻す (テスト用クライアントがデコーダへ渡すため)。
    public static byte[] ToAnnexB(IEnumerable<byte[]> parameterSets, ReadOnlySpan<byte> lengthPrefixed)
    {
        using var stream = new MemoryStream();
        foreach (var parameterSet in parameterSets)
        {
            stream.Write([0, 0, 0, 1]);
            stream.Write(parameterSet);
        }
        var data = lengthPrefixed;
        while (data.Length >= 4)
        {
            var length = (int)BinaryPrimitives.ReadUInt32BigEndian(data);
            if (length < 0 || data.Length - 4 < length)
            {
                break;
            }
            stream.Write([0, 0, 0, 1]);
            stream.Write(data.Slice(4, length));
            data = data[(4 + length)..];
        }
        return stream.ToArray();
    }

    public static List<byte[]> SplitAnnexB(ReadOnlySpan<byte> annexB)
    {
        var units = new List<byte[]>();
        var starts = new List<(int Offset, int HeaderLength)>();
        for (var i = 0; i + 3 <= annexB.Length; i++)
        {
            if (annexB[i] == 0 && annexB[i + 1] == 0 && annexB[i + 2] == 1)
            {
                // 4 バイトのスタートコード (00 00 00 01) は 3 バイトの形も含むので、直前の 0 を取り除く
                var offset = i > 0 && annexB[i - 1] == 0 ? i - 1 : i;
                starts.Add((offset, i + 3 - offset));
                i += 2;
            }
        }
        for (var i = 0; i < starts.Count; i++)
        {
            var (offset, headerLength) = starts[i];
            var end = i + 1 < starts.Count ? starts[i + 1].Offset : annexB.Length;
            var nal = annexB.Slice(offset + headerLength, end - offset - headerLength);
            // 次のスタートコードの前のゼロバイト (trailing_zero) を除く
            while (nal.Length > 0 && nal[^1] == 0)
            {
                nal = nal[..^1];
            }
            units.Add(nal.ToArray());
        }
        return units;
    }

    private static int NalType(byte[] nal, VideoCodec codec) =>
        codec == VideoCodec.Hevc ? (nal[0] >> 1) & 0x3F : nal[0] & 0x1F;

    private static bool IsParameterSet(int type, VideoCodec codec) =>
        codec == VideoCodec.Hevc ? type is 32 or 33 or 34 : type is 7 or 8;

    private static bool IsAccessUnitDelimiter(int type, VideoCodec codec) =>
        codec == VideoCodec.Hevc ? type == 35 : type == 9;
}
