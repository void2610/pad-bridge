using System.Diagnostics;
using System.Runtime.InteropServices;
using PadBridge.Windows.Core;
using SharpGen.Runtime;
using Vortice.Direct3D11;
using Vortice.MediaFoundation;

namespace PadBridge.WindowsHost;

/// エンコードした 1 フレーム。Data は Annex-B 形式。
/// Region はエンコードに渡したときの拡大範囲 (出力が遅れても、写っている範囲とずれない)。
public sealed record EncodedFrame(
    byte[] Data, bool IsKeyFrame, long PresentationTimeMicros, byte[]? SequenceHeader, VideoRegion Region);

/// Media Foundation のビデオエンコーダ (MFT)。HEVC を優先し、作れなければ H.264 にする (Mac 版と同じ)。
/// 入力は NV12 の D3D11 テクスチャ。D3D11 に対応しないエンコーダでは、読み戻してメモリで渡す。
public sealed class VideoEncoder : IDisposable
{
    private static readonly Guid H264Subtype = new("34363248-0000-0010-8000-00AA00389B71");
    private static readonly Guid HevcSubtype = new("43564548-0000-0010-8000-00AA00389B71");
    private static readonly Guid Nv12Subtype = new("3231564E-0000-0010-8000-00AA00389B71");
    private static readonly Guid CleanPoint = new("9CDF01D8-A0F0-43BA-B077-EAA06CBD728A");
    // MF_MT_VIDEO_PRIMARIES / MF_MT_TRANSFER_FUNCTION / MF_MT_YUV_MATRIX / MF_MT_VIDEO_NOMINAL_RANGE
    private static readonly Guid VideoPrimariesAttribute = new("DBFBE4D7-0740-4EE0-8192-850AB0E21935");
    private static readonly Guid TransferFunctionAttribute = new("5FB0FCE9-BE5C-4935-A811-EC838F8EED93");
    private static readonly Guid YuvMatrixAttribute = new("3E23D450-2C75-4D25-A00E-B91670D12327");
    private static readonly Guid VideoNominalRangeAttribute = new("C21B8EE5-B956-4071-8DAF-325EDF5CAB11");

    private const uint MftEnumSync = 0x1;
    private const uint MftEnumAsync = 0x2;
    private const uint MftEnumHardware = 0x4;
    private const uint MftEnumFieldOfUse = 0x8;
    private const uint MftEnumLocal = 0x10;
    private const uint MftEnumTranscodeOnly = 0x20;
    private const uint MftEnumSortAndFilter = 0x40;
    private const int MfTransformNeedMoreInput = unchecked((int)0xC00D6D72);
    private const int MfTransformStreamChange = unchecked((int)0xC00D6D61);
    private const int MfNotAccepting = unchecked((int)0xC00D36B5);

    private readonly IMFTransform _transform;
    private readonly IMFActivate _activate;
    private readonly ID3D11Device _device;
    private readonly ID3D11DeviceContext _context;
    private readonly int _width;
    private readonly int _height;
    private readonly int _frameRate;
    private readonly object _gate = new();
    /// エンコーダに渡して出力待ちのフレーム数の上限。これ以上たまっていたら新しいフレームを捨てる。
    public const int MaxPendingFrames = 2;
    // 出力待ちが上限のまま出力が止まったら、待ちの記録を捨てて受け付けを再開する
    private readonly EncoderPendingWatchdog _pendingWatchdog = new(MaxPendingFrames);

    private readonly Queue<(IMFSample Sample, bool ForceKeyFrame, long PresentationTimeMicros,
        VideoRegion Region)> _pendingInputs = [];
    // エンコーダへ渡したフレーム。出力は渡した順に来るので、範囲をここから取り戻す
    private readonly Queue<(long PresentationTimeMicros, VideoRegion Region)> _submitted = [];
    private readonly Queue<EncodedFrame> _pendingOutputs = [];
    private IMFDXGIDeviceManager? _deviceManager;
    private CodecApi? _codecApi;
    private IMFMediaEventGenerator? _eventGenerator;
    private Thread? _eventThread;
    private int _needInputCount;
    private bool _isAsync;
    private bool _useCpuInput;
    private ID3D11Texture2D? _staging;
    private bool _disposed;
    private bool _loggedForceKeyFrameFailure;

    public VideoCodec Codec { get; }
    public string Name { get; }

    /// エンコードしたフレームが出力されたら呼ばれる (別のスレッドから呼ばれることがある)。
    public event Action<EncodedFrame>? Output;
    /// エンコーダが壊れたら呼ばれる。
    public event Action<Exception>? Failed;

    private VideoEncoder(VideoCodec codec, string name, IMFActivate activate, IMFTransform transform,
        ID3D11Device device, ID3D11DeviceContext context, int width, int height, int frameRate)
    {
        Codec = codec;
        Name = name;
        _activate = activate;
        _transform = transform;
        _device = device;
        _context = context;
        _width = width;
        _height = height;
        _frameRate = frameRate;
    }

    /// HEVC のハードウェア、HEVC、H.264 のハードウェア、H.264 の順に試す。
    public static VideoEncoder? TryCreate(ID3D11Device device, ID3D11DeviceContext context,
        int width, int height, int frameRate, int bitRate)
    {
        MediaFactory.MFStartup(true);
        foreach (var (codec, hardwareOnly) in new[]
                 {
                     (VideoCodec.Hevc, true), (VideoCodec.Hevc, false),
                     (VideoCodec.H264, true), (VideoCodec.H264, false),
                 })
        {
            var encoder = TryCreate(codec, hardwareOnly, device, context, width, height, frameRate, bitRate);
            if (encoder is not null)
            {
                return encoder;
            }
        }
        return null;
    }

    private static VideoEncoder? TryCreate(VideoCodec codec, bool hardwareOnly, ID3D11Device device,
        ID3D11DeviceContext context, int width, int height, int frameRate, int bitRate)
    {
        var outputType = new RegisterTypeInfo
        {
            GuidMajorType = MediaTypeGuids.Video,
            GuidSubtype = codec == VideoCodec.Hevc ? HevcSubtype : H264Subtype,
        };
        var flags = MftEnumSortAndFilter | (hardwareOnly
            ? MftEnumHardware
            : MftEnumSync | MftEnumAsync | MftEnumHardware | MftEnumFieldOfUse | MftEnumLocal | MftEnumTranscodeOnly);
        IMFActivateCollection? activates;
        try
        {
            activates = MediaFactory.MFTEnumEx(TransformCategoryGuids.VideoEncoder, flags, null, outputType);
        }
        catch (Exception e)
        {
            Log.Write($"{codec} エンコーダを列挙できませんでした: {e.Message}");
            return null;
        }
        if (activates is null)
        {
            return null;
        }
        foreach (var activate in activates)
        {
            var name = activate.FriendlyName;
            if (string.IsNullOrEmpty(name))
            {
                try
                {
                    name = activate.GetString(TransformAttributeKeys.MftFriendlyNameAttribute);
                }
                catch
                {
                    name = "(名前なし)";
                }
            }
            IMFTransform? transform = null;
            try
            {
                transform = activate.ActivateObject<IMFTransform>();
                var encoder = new VideoEncoder(codec, name, activate, transform, device, context, width, height, frameRate);
                encoder.Initialize(bitRate);
                Log.Write($"エンコーダ: {name} ({codec}, {width}x{height}@{frameRate}, {bitRate / 1_000_000.0:F1}Mbps)");
                return encoder;
            }
            catch (Exception e)
            {
                Log.Write($"エンコーダ {name} ({codec}) を使えませんでした: {e.Message}");
                transform?.Dispose();
                activate.Dispose();
            }
        }
        return null;
    }

    private void Initialize(int bitRate)
    {
        _isAsync = GetAttributeUInt32(TransformAttributeKeys.TransformAsync) != 0;
        if (_isAsync)
        {
            _transform.Attributes.Set(TransformAttributeKeys.TransformAsyncUnlock, 1u);
        }
        var d3d11Aware = GetAttributeUInt32(TransformAttributeKeys.D3D11Aware) != 0;
        _useCpuInput = !d3d11Aware;
        if (d3d11Aware)
        {
            _deviceManager = MediaFactory.MFCreateDXGIDeviceManager();
            _deviceManager.ResetDevice(_device).CheckError();
            _transform.ProcessMessage(TMessageType.MessageSetD3DManager, (UIntPtr)_deviceManager.NativePointer);
        }
        _codecApi = CodecApi.TryCreate(_transform.NativePointer);
        ConfigureCodec(bitRate);
        _transform.SetOutputType(0, CreateMediaType(Codec == VideoCodec.Hevc ? HevcSubtype : H264Subtype, bitRate), 0);
        _transform.SetInputType(0, CreateMediaType(Nv12Subtype, null), 0);
        ConfigureCodec(bitRate);
        _transform.ProcessMessage(TMessageType.MessageNotifyBeginStreaming, UIntPtr.Zero);
        _transform.ProcessMessage(TMessageType.MessageNotifyStartOfStream, UIntPtr.Zero);
        ConfigureCodec(bitRate);
        if (_isAsync)
        {
            _eventGenerator = _transform.QueryInterface<IMFMediaEventGenerator>();
            _eventThread = new Thread(EventLoop) { IsBackground = true, Name = "PadBridge Encoder Events" };
            _eventThread.Start();
        }
    }

    private uint GetAttributeUInt32(Guid key)
    {
        try
        {
            return _transform.Attributes.GetUInt32(key);
        }
        catch
        {
            // 属性がないエンコーダでは 0 として扱う
            return 0;
        }
    }

    private IMFMediaType CreateMediaType(Guid subtype, int? bitRate)
    {
        var type = MediaFactory.MFCreateMediaType();
        type.Set(MediaTypeAttributeKeys.MajorType, MediaTypeGuids.Video);
        type.Set(MediaTypeAttributeKeys.Subtype, subtype);
        MediaFactory.MFSetAttributeSize(type, MediaTypeAttributeKeys.FrameSize, (uint)_width, (uint)_height);
        MediaFactory.MFSetAttributeRatio(type, MediaTypeAttributeKeys.FrameRate, (uint)_frameRate, 1);
        MediaFactory.MFSetAttributeRatio(type, MediaTypeAttributeKeys.PixelAspectRatio, 1, 1);
        type.Set(MediaTypeAttributeKeys.InterlaceMode, 2u); // プログレッシブ
        // 色の情報。入力の NV12 は VideoProcessor が BT.709 の制限レンジで作るので、
        // 入力と出力の両方に同じ情報を付けて、ビットストリームにも残るようにする
        type.Set(VideoPrimariesAttribute, 2u); // MFVideoPrimaries_BT709
        type.Set(TransferFunctionAttribute, 5u); // MFVideoTransFunc_709
        type.Set(YuvMatrixAttribute, 1u); // MFVideoTransferMatrix_BT709
        type.Set(VideoNominalRangeAttribute, 2u); // MFNominalRange_16_235 (制限レンジ)
        if (bitRate is { } value)
        {
            type.Set(MediaTypeAttributeKeys.AvgBitrate, (uint)value);
            type.Set(MediaTypeAttributeKeys.MaxKeyframeSpacing, (uint)(_frameRate * 30));
        }
        else
        {
            type.Set(MediaTypeAttributeKeys.DefaultStride, (uint)_width);
        }
        return type;
    }

    private void ConfigureCodec(int bitRate)
    {
        if (_codecApi is null)
        {
            return;
        }
        // 低遅延のレート制御、フレームの並べ替えなし、定期キーフレームは 30 秒間隔 (Mac 版と同じ)
        _codecApi.TrySet(CodecApi.RateControlMode, 0u); // CBR
        _codecApi.TrySet(CodecApi.LowLatencyMode, true);
        _codecApi.TrySet(CodecApi.CommonLowLatency, true);
        _codecApi.TrySet(CodecApi.MeanBitRate, (uint)bitRate);
        _codecApi.TrySet(CodecApi.MaxBitRate, (uint)bitRate);
        _codecApi.TrySet(CodecApi.GopSize, (uint)(_frameRate * 30));
        _codecApi.TrySet(CodecApi.DefaultBPictureCount, 0u);
    }

    public void SetBitRate(int bitRate)
    {
        if (_codecApi is null)
        {
            return;
        }
        _codecApi.TrySet(CodecApi.MeanBitRate, (uint)bitRate);
        _codecApi.TrySet(CodecApi.MaxBitRate, (uint)bitRate);
    }

    /// エンコーダに渡して出力待ちのフレーム数。
    public int PendingCount
    {
        get
        {
            lock (_gate)
            {
                return _pendingInputs.Count + _submitted.Count;
            }
        }
    }

    private static double NowSeconds() =>
        Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;

    /// 出力待ちが上限のまま一定時間出力がなければ、待ちの記録を捨てて受け付けを再開する。
    /// ためてから出力する型や、続けてフレームを捨てる型で映像が永久に止まらないようにする。
    /// 捨てたら true。ScreenStreamer が受け付け可否を見る前にも呼ぶ。
    public bool ResetStalePendingIfNeeded()
    {
        lock (_gate)
        {
            return !_disposed && ResetStalePending();
        }
    }

    // _gate を持ったまま呼ぶ
    private bool ResetStalePending()
    {
        var pending = _pendingInputs.Count + _submitted.Count;
        if (!_pendingWatchdog.ShouldReset(pending, NowSeconds()))
        {
            return false;
        }
        while (_pendingInputs.Count > 0)
        {
            _pendingInputs.Dequeue().Sample.Dispose();
        }
        _submitted.Clear();
        _pendingWatchdog.Reset(NowSeconds());
        Log.Write($"エンコーダの出力が止まったので、出力待ち {pending} フレームの記録を捨てて受け付けを再開します");
        return true;
    }

    /// NV12 テクスチャを 1 フレームエンコードする。出力は Output イベントで届く。
    /// エンコーダが遅れて出力待ちがたまっているときは、遅延を伸ばさないよう受け付けずに false を返す。
    /// region はこのフレームに写っている拡大範囲で、出力まで一緒に持ち回る。
    public bool Encode(ID3D11Texture2D texture, long presentationTimeMicros, bool forceKeyFrame,
        VideoRegion region)
    {
        Exception? failure = null;
        var accepted = false;
        lock (_gate)
        {
            if (_disposed)
            {
                return false;
            }
            if (_pendingInputs.Count + _submitted.Count >= MaxPendingFrames)
            {
                if (!ResetStalePending())
                {
                    return false;
                }
                // 捨てたフレームを参照しないよう、次はキーフレームにする
                forceKeyFrame = true;
            }
            try
            {
                var sample = CreateSample(texture, presentationTimeMicros);
                accepted = true;
                _pendingWatchdog.Observe(_pendingInputs.Count + _submitted.Count + 1, NowSeconds());
                if (_isAsync)
                {
                    _pendingInputs.Enqueue((sample, forceKeyFrame, presentationTimeMicros, region));
                    PumpInputs();
                }
                else
                {
                    Submit(sample, forceKeyFrame, presentationTimeMicros, region);
                    DrainOutputs();
                }
            }
            catch (Exception e)
            {
                failure = e;
            }
        }
        FlushOutputs();
        if (failure is not null)
        {
            Failed?.Invoke(failure);
        }
        return accepted;
    }

    // 出力イベントはロックの外で呼ぶ。受け手がこちらのロックを待つ処理と組み合わさって止まらないように
    private void FlushOutputs()
    {
        while (true)
        {
            EncodedFrame frame;
            lock (_gate)
            {
                if (_pendingOutputs.Count == 0)
                {
                    return;
                }
                frame = _pendingOutputs.Dequeue();
            }
            Output?.Invoke(frame);
        }
    }

    private IMFSample CreateSample(ID3D11Texture2D texture, long presentationTimeMicros)
    {
        var sample = MediaFactory.MFCreateSample();
        IMFMediaBuffer buffer;
        if (_useCpuInput)
        {
            buffer = CreateCpuBuffer(texture);
        }
        else
        {
            buffer = MediaFactory.MFCreateDXGISurfaceBuffer(typeof(ID3D11Texture2D).GUID, texture, 0, false);
        }
        sample.AddBuffer(buffer);
        buffer.Dispose();
        sample.SampleTime = presentationTimeMicros * 10;
        sample.SampleDuration = 10_000_000 / _frameRate;
        return sample;
    }

    private IMFMediaBuffer CreateCpuBuffer(ID3D11Texture2D texture)
    {
        _staging ??= _device.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)_width,
            Height = (uint)_height,
            MipLevels = 1,
            ArraySize = 1,
            Format = Vortice.DXGI.Format.NV12,
            SampleDescription = new Vortice.DXGI.SampleDescription(1, 0),
            Usage = ResourceUsage.Staging,
            BindFlags = BindFlags.None,
            CPUAccessFlags = CpuAccessFlags.Read,
        });
        _context.CopyResource(_staging, texture);
        var mapped = _context.Map(_staging, 0, MapMode.Read, MapFlags.None);
        try
        {
            var size = _width * _height * 3 / 2;
            var buffer = MediaFactory.MFCreateMemoryBuffer(size);
            buffer.Lock(out var destination, out _, out _);
            try
            {
                unsafe
                {
                    var source = (byte*)mapped.DataPointer;
                    var target = (byte*)destination;
                    for (var row = 0; row < _height; row++)
                    {
                        System.Buffer.MemoryCopy(source + (long)row * mapped.RowPitch,
                            target + (long)row * _width, _width, _width);
                    }
                    // NV12 の色差面は輝度面の後ろにある
                    var chroma = source + (long)mapped.RowPitch * _height;
                    for (var row = 0; row < _height / 2; row++)
                    {
                        System.Buffer.MemoryCopy(chroma + (long)row * mapped.RowPitch,
                            target + _width * _height + (long)row * _width, _width, _width);
                    }
                }
            }
            finally
            {
                buffer.Unlock();
            }
            buffer.CurrentLength = size;
            return buffer;
        }
        finally
        {
            _context.Unmap(_staging, 0);
        }
    }

    private void Submit(IMFSample sample, bool forceKeyFrame, long presentationTimeMicros, VideoRegion region)
    {
        if (forceKeyFrame && _codecApi is not null
            && !_codecApi.TrySet(CodecApi.ForceKeyFrame, 1u) && !_loggedForceKeyFrameFailure)
        {
            _loggedForceKeyFrameFailure = true;
            Log.Write("エンコーダがキーフレーム要求を受け付けませんでした");
        }
        try
        {
            _transform.ProcessInput(0, sample, 0);
            _submitted.Enqueue((presentationTimeMicros, region));
        }
        catch (SharpGenException e) when (!_useCpuInput && e.ResultCode.Code == MfNotAccepting)
        {
            // D3D11 テクスチャを受け付けないエンコーダでは、読み戻して渡し直す
            Log.Write("エンコーダが D3D11 テクスチャを受け付けないので、メモリで渡します");
            _useCpuInput = true;
            throw;
        }
        finally
        {
            sample.Dispose();
        }
    }

    private void PumpInputs()
    {
        while (_needInputCount > 0 && _pendingInputs.Count > 0)
        {
            var (sample, forceKeyFrame, presentationTimeMicros, region) = _pendingInputs.Dequeue();
            _needInputCount--;
            Submit(sample, forceKeyFrame, presentationTimeMicros, region);
        }
    }

    // 非同期 MFT のイベント。NeedInput で入力を渡し、HaveOutput で出力を取る
    private void EventLoop()
    {
        try
        {
            while (!_disposed && _eventGenerator is not null)
            {
                using var mediaEvent = _eventGenerator.GetEvent(0);
                if (_disposed)
                {
                    break;
                }
                lock (_gate)
                {
                    switch (mediaEvent.EventType)
                    {
                        case MediaEventTypes.TransformNeedInput:
                            _needInputCount++;
                            PumpInputs();
                            break;
                        case MediaEventTypes.TransformHaveOutput:
                            DrainOutputs();
                            break;
                    }
                }
                FlushOutputs();
            }
        }
        catch (Exception e) when (!_disposed)
        {
            Failed?.Invoke(e);
        }
    }

    private void DrainOutputs()
    {
        while (true)
        {
            var info = _transform.GetOutputStreamInfo(0);
            var providesSamples = (info.Flags & 0x100) != 0 || (info.Flags & 0x200) != 0;
            var output = new OutputDataBuffer { StreamID = 0 };
            if (!providesSamples)
            {
                output.Sample = MediaFactory.MFCreateSample();
                var buffer = MediaFactory.MFCreateMemoryBuffer(Math.Max(info.Size, _width * _height));
                output.Sample.AddBuffer(buffer);
                buffer.Dispose();
            }
            var result = _transform.ProcessOutput(ProcessOutputFlags.None, 1, ref output, out _);
            if (result.Code == MfTransformNeedMoreInput)
            {
                output.Sample?.Dispose();
                return;
            }
            if (result.Code == MfTransformStreamChange)
            {
                output.Sample?.Dispose();
                // 出力形式が変わった。新しい形式を受け入れて続ける
                var type = _transform.GetOutputAvailableType(0, 0);
                _transform.SetOutputType(0, type, 0);
                continue;
            }
            result.CheckError();
            if (output.Sample is null)
            {
                return;
            }
            using var sample = output.Sample;
            var isKeyFrame = sample.GetUInt32(CleanPoint) != 0;
            var presentationTimeMicros = sample.SampleTime / 10;
            using var contiguous = sample.ConvertToContiguousBuffer();
            contiguous.Lock(out var data, out _, out var length);
            byte[] bytes;
            try
            {
                bytes = new byte[length];
                Marshal.Copy(data, bytes, 0, length);
            }
            finally
            {
                contiguous.Unlock();
            }
            _pendingWatchdog.Output(NowSeconds());
            _pendingOutputs.Enqueue(new EncodedFrame(bytes, isKeyFrame, presentationTimeMicros,
                ReadSequenceHeader(), SubmittedRegion(presentationTimeMicros)));
            if (!_isAsync)
            {
                continue;
            }
            return;
        }
    }

    /// 出力されたフレームをエンコードに渡したときの拡大範囲。
    private VideoRegion SubmittedRegion(long presentationTimeMicros)
    {
        // エンコーダが捨てたフレームの分は読み飛ばす
        while (_submitted.Count > 0 && _submitted.Peek().PresentationTimeMicros < presentationTimeMicros)
        {
            _submitted.Dequeue();
        }
        return _submitted.Count > 0 && _submitted.Peek().PresentationTimeMicros == presentationTimeMicros
            ? _submitted.Dequeue().Region
            : VideoRegion.Full;
    }

    private byte[]? ReadSequenceHeader()
    {
        try
        {
            using var type = _transform.GetOutputCurrentType(0);
            var header = type.GetBlob(MediaTypeAttributeKeys.MpegSequenceHeader);
            return header is { Length: > 0 } ? header : null;
        }
        catch
        {
            return null;
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
        }
        try
        {
            // 残りを出し切らせて、イベント待ちのスレッドを起こす
            _transform.ProcessMessage(TMessageType.MessageCommandDrain, UIntPtr.Zero);
            _transform.ProcessMessage(TMessageType.MessageNotifyEndOfStream, UIntPtr.Zero);
            _transform.ProcessMessage(TMessageType.MessageNotifyEndStreaming, UIntPtr.Zero);
        }
        catch
        {
            // 終了処理なので失敗してもよい
        }
        // イベント待ちのスレッドが終わる前に COM オブジェクトを解放しない
        if (_eventThread is not null && _eventThread.IsAlive
            && !_eventThread.Join(TimeSpan.FromSeconds(2)))
        {
            Log.Write("エンコーダのイベントが終わらないので、解放を後回しにします");
            return;
        }
        lock (_gate)
        {
            while (_pendingInputs.Count > 0)
            {
                _pendingInputs.Dequeue().Sample.Dispose();
            }
            _submitted.Clear();
        }
        _codecApi?.Dispose();
        _eventGenerator?.Dispose();
        _staging?.Dispose();
        _transform.Dispose();
        _activate.Dispose();
        _deviceManager?.Dispose();
    }
}

/// ICodecAPI。Vortice にないので直接呼ぶ。
public sealed class CodecApi : IDisposable
{
    private static readonly Guid Iid = new("901DB4C7-31CE-41A2-85DC-8FBF8BFF418A");

    public static readonly Guid RateControlMode = new("1C0608E9-370C-4710-8A58-CB6181C42423");
    public static readonly Guid CommonLowLatency = new("9D3ECD55-89E8-490A-970A-0C9548D5A56E");
    public static readonly Guid MeanBitRate = new("F7222374-2144-4815-B550-A37F8E12EE52");
    public static readonly Guid MaxBitRate = new("9651EAE4-39B9-4EBF-85EF-D7F444EC7465");
    public static readonly Guid LowLatencyMode = new("9C27891A-ED7A-40E1-88E8-B22727A024EE");
    public static readonly Guid ForceKeyFrame = new("398C1B98-8353-475A-9EF2-8F265D260345");
    public static readonly Guid GopSize = new("95F31B26-95A4-41AA-9303-246A7FC6EEF1");
    public static readonly Guid DefaultBPictureCount = new("8D390AAC-DC5C-4200-B57F-814D04BABAB2");

    private IntPtr _unknown;

    private CodecApi(IntPtr unknown) => _unknown = unknown;

    public static CodecApi? TryCreate(IntPtr transform)
    {
        var iid = Iid;
        var result = Marshal.QueryInterface(transform, in iid, out var unknown);
        return result == 0 && unknown != IntPtr.Zero ? new CodecApi(unknown) : null;
    }

    public bool TrySet(Guid key, uint value) => Set(key, new PropVariant { VarType = 19, UIntValue = value });

    public bool TrySet(Guid key, bool value) =>
        Set(key, new PropVariant { VarType = 11, BoolValue = value ? (short)-1 : (short)0 });

    private bool Set(Guid key, PropVariant value)
    {
        if (_unknown == IntPtr.Zero)
        {
            return false;
        }
        try
        {
            // ICodecAPI::SetValue は vtable の 7 番目 (IUnknown 3 + IsSupported, IsModifiable, GetParameterRange, GetParameterValues, GetDefaultValue, GetValue の次)
            var vtable = Marshal.ReadIntPtr(_unknown);
            var method = Marshal.ReadIntPtr(vtable, 9 * IntPtr.Size);
            var setValue = Marshal.GetDelegateForFunctionPointer<SetValueDelegate>(method);
            return setValue(_unknown, ref key, ref value) == 0;
        }
        catch
        {
            return false;
        }
    }

    private delegate int SetValueDelegate(IntPtr self, ref Guid key, ref PropVariant value);

    [StructLayout(LayoutKind.Explicit, Size = 24)]
    private struct PropVariant
    {
        [FieldOffset(0)] public ushort VarType;
        [FieldOffset(8)] public uint UIntValue;
        [FieldOffset(8)] public short BoolValue;
    }

    public void Dispose()
    {
        if (_unknown != IntPtr.Zero)
        {
            Marshal.Release(_unknown);
            _unknown = IntPtr.Zero;
        }
    }
}
