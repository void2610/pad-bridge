using System.Diagnostics;
using System.Runtime.InteropServices;
using PadBridge.Windows.Core;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;
using Windows.Graphics.Capture;
using Windows.Graphics.DirectX;
using Windows.Graphics.DirectX.Direct3D11;
using WinRT;

namespace PadBridge.WindowsHost;

/// ディスプレイをキャプチャしてエンコードし、映像用の接続へ送る。Mac 版の ScreenStreamer に対応する。
/// 受信確認 (ACK) が遅れているフレームは、エンコードする前に破棄する。
public sealed class ScreenStreamer : IDisposable
{
    private readonly MessageChannel _videoChannel;
    private readonly DisplayInfo _display;
    private readonly int _frameRate;
    private readonly Action<bool> _onQualityChange;
    private readonly object _gate = new();
    private readonly VideoFlowControl _flow;
    private readonly BitRateController _bitRate;
    private readonly StillFrameRefresh _refresh = new();
    private readonly System.Threading.Timer _refreshTimer;

    private ID3D11Device? _device;
    private ID3D11DeviceContext? _context;
    private IDirect3DDevice? _direct3DDevice;
    private Direct3D11CaptureFramePool? _framePool;
    private GraphicsCaptureSession? _session;
    private VideoEncoder? _encoder;
    private ID3D11VideoDevice? _videoDevice;
    private ID3D11VideoContext? _videoContext;
    private ID3D11VideoProcessorEnumerator? _processorEnumerator;
    private ID3D11VideoProcessor? _processor;
    private ID3D11Texture2D? _lastSource;
    // エンコーダが保持しているテクスチャを上書きしないよう、順に使い回す
    private readonly List<(ID3D11Texture2D Texture, ID3D11VideoProcessorOutputView View)> _nv12Pool = [];
    private int _nv12Index;
    private ID3D11Texture2D? _nv12;
    private (int Width, int Height) _sourceSize;
    private VideoRegion _region;
    private bool _keyFrameRequested = true;
    private long _lastPresentationTimeMicros;
    private double _lastCaptureAt;
    private double _lastEncodedAt;
    private double? _smoothedRoundTrip;
    private bool _disposed;
    // 映像の速さの内訳。取り込み・破棄・エンコードのどこで落ちているか分かるよう数える
    private long _capturedCount;
    private long _rateSkippedCount;
    private long _flowDroppedCount;
    private long _encoderBusyDroppedCount;
    private long _outputCount;
    private double _startedAt;

    public int OutputWidth { get; }
    public int OutputHeight { get; }
    public int MaximumBitRate { get; }
    public VideoCodec? Codec => _encoder?.Codec;
    public int CurrentBitRate => _bitRate.Current;
    public bool IsAcknowledged => _flow.IsAcknowledged;
    public double? SmoothedRoundTrip => _smoothedRoundTrip;
    public bool IsQualityReduced => _bitRate.IsReduced;

    /// キャプチャやエンコードが壊れたら呼ばれる。映像用の接続を閉じる。
    public event Action<Exception>? Failed;

    public ScreenStreamer(MessageChannel videoChannel, DisplayInfo display, int maxWidth, int maxHeight,
        int frameRate, VideoRegion region, bool isAcknowledged, int? initialBitRate, double? smoothedRoundTrip,
        Action<bool> onQualityChange)
    {
        _videoChannel = videoChannel;
        _display = display;
        _frameRate = frameRate;
        _region = region;
        _onQualityChange = onQualityChange;
        _smoothedRoundTrip = smoothedRoundTrip;
        (OutputWidth, OutputHeight) = CaptureSize.Fitting(display.PixelWidth, display.PixelHeight, maxWidth, maxHeight);
        MaximumBitRate = CaptureSize.BitRate(OutputWidth, OutputHeight);
        _flow = new VideoFlowControl(isAcknowledged);
        _bitRate = new BitRateController(MaximumBitRate, initial: initialBitRate);
        _refreshTimer = new System.Threading.Timer(_ => RefreshTick(), null, Timeout.Infinite, Timeout.Infinite);
    }

    public void Start()
    {
        D3D11.D3D11CreateDevice(null, DriverType.Hardware,
            DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport,
            [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0],
            out _device, out _context).CheckError();
        using (var multithread = _device.QueryInterface<ID3D11Multithread>())
        {
            multithread.SetMultithreadProtected(true);
        }
        using var dxgiDevice = _device.QueryInterface<IDXGIDevice>();
        CreateDirect3D11DeviceFromDXGIDevice(dxgiDevice.NativePointer, out var inspectable);
        _direct3DDevice = MarshalInspectable<IDirect3DDevice>.FromAbi(inspectable);

        _encoder = VideoEncoder.TryCreate(_device, _context, OutputWidth, OutputHeight, _frameRate, _bitRate.Current)
            ?? throw new InvalidOperationException("使えるビデオエンコーダがありません");
        _encoder.Output += OnEncoded;
        _encoder.Failed += exception => Failed?.Invoke(exception);

        var item = CreateCaptureItem(_display.Monitor);
        _sourceSize = (item.Size.Width, item.Size.Height);
        _framePool = Direct3D11CaptureFramePool.CreateFreeThreaded(
            _direct3DDevice, DirectXPixelFormat.B8G8R8A8UIntNormalized, 2, item.Size);
        _framePool.FrameArrived += OnFrameArrived;
        _session = _framePool.CreateCaptureSession(item);
        _session.IsCursorCaptureEnabled = true;
        try
        {
            // キャプチャ中の黄色い枠を出さない (Windows 11)
            _session.IsBorderRequired = false;
        }
        catch
        {
            // 古い Windows では枠が出る
        }
        _session.StartCapture();
        _startedAt = Now();
        Log.Write($"映像を開始しました: {_display.Name} {_display.PixelWidth}x{_display.PixelHeight} -> {OutputWidth}x{OutputHeight} ({_encoder.Name})");
    }

    private static GraphicsCaptureItem CreateCaptureItem(IntPtr monitor)
    {
        var factory = ActivationFactory.Get("Windows.Graphics.Capture.GraphicsCaptureItem");
        var interop = factory.AsInterface<IGraphicsCaptureItemInterop>();
        var iid = new Guid("79C3F95B-31F7-4EC2-A464-632EF5D30760");
        var item = interop.CreateForMonitor(monitor, in iid);
        return MarshalInspectable<GraphicsCaptureItem>.FromAbi(item);
    }

    private static double Now() => Stopwatch.GetTimestamp() / (double)Stopwatch.Frequency;

    private static long NowMicros() => Stopwatch.GetTimestamp() * 1_000_000 / Stopwatch.Frequency;

    private void OnFrameArrived(Direct3D11CaptureFramePool sender, object args)
    {
        try
        {
            // たまっているフレームは古い順に捨てて、最新の 1 枚だけ使う (遅延をためない)
            Direct3D11CaptureFrame? frame = null;
            while (sender.TryGetNextFrame() is { } next)
            {
                frame?.Dispose();
                frame = next;
            }
            if (frame is null)
            {
                return;
            }
            using (frame)
            lock (_gate)
            {
                if (_disposed)
                {
                    return;
                }
                _capturedCount++;
                var access = frame.Surface.As<IDirect3DDxgiInterfaceAccess>();
                var iid = typeof(ID3D11Texture2D).GUID;
                using var texture = new ID3D11Texture2D(access.GetInterface(in iid));
                var description = texture.Description;
                _sourceSize = ((int)description.Width, (int)description.Height);
                EnsureLastSource();
                _context!.CopyResource(_lastSource, texture);
                var time = Now();
                _lastCaptureAt = time;
                // フレームレートを超えた分は送らない
                if (time - _lastEncodedAt < 1.0 / _frameRate - 0.002 && !_keyFrameRequested)
                {
                    _rateSkippedCount++;
                    _refresh.Captured(isSent: false, time);
                    ScheduleRefresh();
                    return;
                }
                EncodeCurrent(time, isRefresh: false);
            }
        }
        catch (Exception e)
        {
            Failed?.Invoke(e);
        }
    }

    private void EnsureLastSource()
    {
        if (_lastSource is not null
            && _lastSource.Description.Width == _sourceSize.Width
            && _lastSource.Description.Height == _sourceSize.Height)
        {
            return;
        }
        _lastSource?.Dispose();
        _lastSource = _device!.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)_sourceSize.Width,
            Height = (uint)_sourceSize.Height,
            MipLevels = 1,
            ArraySize = 1,
            Format = Format.B8G8R8A8_UNorm,
            SampleDescription = new SampleDescription(1, 0),
            Usage = ResourceUsage.Default,
            BindFlags = BindFlags.ShaderResource | BindFlags.RenderTarget,
        });
    }

    /// 最後にキャプチャした画像を、拡大範囲で切り出して出力サイズに変換し、エンコードする。
    private void EncodeCurrent(double time, bool isRefresh, long? refreshMicros = null)
    {
        if (_lastSource is null || _encoder is null)
        {
            return;
        }
        var canSend = _videoChannel.PendingSendCount < 4 && _flow.CanSend(time);
        if (!isRefresh)
        {
            // キーフレームの ACK を待つ間と、静止画の再送はビットレートの判定に入れない
            if (!_flow.IsWaitingForKeyFrame && _bitRate.Record(!canSend, time) is { } newBitRate)
            {
                _encoder.SetBitRate(newBitRate);
                _onQualityChange(_bitRate.IsReduced);
            }
            _refresh.Captured(canSend, time);
            ScheduleRefresh();
        }
        if (!canSend)
        {
            if (!isRefresh)
            {
                _flowDroppedCount++;
            }
            return;
        }
        _encoder.ResetStalePendingIfNeeded();
        if (_encoder.PendingCount >= VideoEncoder.MaxPendingFrames)
        {
            // エンコーダが遅れている間は新しいフレームを捨てる。NV12 のテクスチャも
            // 使用中のものを上書きしない (プールは出力待ちの上限より多く持つ)
            _encoderBusyDroppedCount++;
            if (!isRefresh)
            {
                _refresh.Captured(isSent: false, time);
                ScheduleRefresh();
            }
            return;
        }
        var presentationTime = Later(refreshMicros ?? NowMicros());
        ConvertToNv12();
        var forceKeyFrame = _keyFrameRequested;
        _keyFrameRequested = false;
        // 範囲はエンコードに渡したときのものを、フレームと一緒に持ち回る
        if (_encoder.Encode(_nv12!, presentationTime, forceKeyFrame, _region))
        {
            _lastEncodedAt = time;
        }
        else
        {
            _keyFrameRequested = forceKeyFrame || _keyFrameRequested;
            _encoderBusyDroppedCount++;
        }
    }

    // ACK の突き合わせは「その時刻以下のフレーム全部が到達」という前提なので、時刻は必ず前に進める
    private long Later(long micros)
    {
        var result = Math.Max(micros, _lastPresentationTimeMicros + 1000);
        _lastPresentationTimeMicros = result;
        return result;
    }

    private void ConvertToNv12()
    {
        _videoDevice ??= _device!.QueryInterface<ID3D11VideoDevice>();
        _videoContext ??= _context!.QueryInterface<ID3D11VideoContext>();
        if (_processor is null)
        {
            var content = new VideoProcessorContentDescription
            {
                InputFrameFormat = VideoFrameFormat.Progressive,
                InputFrameRate = new Vortice.DXGI.Rational((uint)_frameRate, 1),
                InputWidth = (uint)_sourceSize.Width,
                InputHeight = (uint)_sourceSize.Height,
                OutputFrameRate = new Vortice.DXGI.Rational((uint)_frameRate, 1),
                OutputWidth = (uint)OutputWidth,
                OutputHeight = (uint)OutputHeight,
                Usage = VideoUsage.PlaybackNormal,
            };
            _processorEnumerator = _videoDevice.CreateVideoProcessorEnumerator(content);
            _processor = _videoDevice.CreateVideoProcessor(_processorEnumerator, 0);
            for (var i = 0; i < 4; i++)
            {
                var poolTexture = _device!.CreateTexture2D(new Texture2DDescription
                {
                    Width = (uint)OutputWidth,
                    Height = (uint)OutputHeight,
                    MipLevels = 1,
                    ArraySize = 1,
                    Format = Format.NV12,
                    SampleDescription = new SampleDescription(1, 0),
                    Usage = ResourceUsage.Default,
                    BindFlags = BindFlags.RenderTarget | BindFlags.ShaderResource,
                });
                var poolView = _videoDevice.CreateVideoProcessorOutputView(poolTexture, _processorEnumerator,
                    new VideoProcessorOutputViewDescription
                    {
                        ViewDimension = VideoProcessorOutputViewDimension.Texture2D,
                        Texture2D = new Texture2DVideoProcessorOutputView { MipSlice = 0 },
                    });
                _nv12Pool.Add((poolTexture, poolView));
            }
            // 入力は sRGB の RGB、出力は BT.709 の制限レンジ
            try
            {
                var videoContext1 = _context!.QueryInterface<ID3D11VideoContext1>();
                videoContext1.VideoProcessorSetStreamColorSpace1(_processor, 0,
                    Vortice.DXGI.ColorSpaceType.RgbFullG22NoneP709);
                videoContext1.VideoProcessorSetOutputColorSpace1(_processor,
                    Vortice.DXGI.ColorSpaceType.YcbcrStudioG22LeftP709);
                videoContext1.Dispose();
            }
            catch
            {
                // 既定の色空間で続ける
            }
        }
        using var inputView = _videoDevice.CreateVideoProcessorInputView(_lastSource!, _processorEnumerator!,
            new VideoProcessorInputViewDescription
            {
                FourCC = 0,
                ViewDimension = VideoProcessorInputViewDimension.Texture2D,
                Texture2D = new Texture2DVideoProcessorInputView { MipSlice = 0, ArraySlice = 0 },
            });
        var sourceLeft = (int)(_region.X * _sourceSize.Width);
        var sourceTop = (int)(_region.Y * _sourceSize.Height);
        var sourceRect = new Vortice.RawRect(sourceLeft, sourceTop,
            sourceLeft + Math.Max((int)(_region.Width * _sourceSize.Width), 2),
            sourceTop + Math.Max((int)(_region.Height * _sourceSize.Height), 2));
        _videoContext.VideoProcessorSetStreamSourceRect(_processor, 0, true, sourceRect);
        _videoContext.VideoProcessorSetStreamDestRect(_processor, 0, true,
            new Vortice.RawRect(0, 0, OutputWidth, OutputHeight));
        var stream = new VideoProcessorStream
        {
            Enable = true,
            OutputIndex = 0,
            InputFrameOrField = 0,
            PastFrames = 0,
            FutureFrames = 0,
            InputSurface = inputView,
        };
        var (currentTexture, currentView) = _nv12Pool[_nv12Index++ % _nv12Pool.Count];
        _nv12 = currentTexture;
        _videoContext.VideoProcessorBlt(_processor, currentView, 0, [stream]).CheckError();
    }

    private void OnEncoded(EncodedFrame encoded)
    {
        lock (_gate)
        {
            if (_disposed || _encoder is null)
            {
                return;
            }
            var (data, parameterSets) = NalUnits.FromAnnexB(encoded.Data, _encoder.Codec);
            if (parameterSets.Count == 0 && encoded.SequenceHeader is { } header)
            {
                parameterSets = NalUnits.SplitAnnexB(header)
                    .Where(nal => nal.Length > 0).ToList();
            }
            var time = Now();
            if (encoded.IsKeyFrame && parameterSets.Count > 0)
            {
                _videoChannel.Send(new WireMessage.VideoFormatMessage(
                    new VideoFormat(_encoder.Codec, OutputWidth, OutputHeight, parameterSets)));
            }
            var frame = new VideoFrame(encoded.IsKeyFrame, encoded.PresentationTimeMicros, encoded.Region, data);
            _videoChannel.Send(new WireMessage.VideoFrameMessage(frame));
            _flow.Sent(encoded.PresentationTimeMicros, encoded.IsKeyFrame, data.Length + 41, time);
            _refresh.Encoded(encoded.PresentationTimeMicros, data.Length);
            ScheduleRefresh();
            if (++_outputCount % 600 == 0)
            {
                var elapsed = Math.Max(Now() - _startedAt, 0.001);
                Log.Write($"映像: 出力 {_outputCount} フレーム ({_outputCount / elapsed:F1}fps) "
                    + $"取り込み {_capturedCount} レート制限 {_rateSkippedCount} "
                    + $"受信確認待ちの破棄 {_flowDroppedCount} エンコーダ待ちの破棄 {_encoderBusyDroppedCount}");
            }
        }
    }

    public void ReceivedAcknowledgement(long presentationTimeMicros)
    {
        lock (_gate)
        {
            var delivery = _flow.Received(presentationTimeMicros, Now());
            _bitRate.Delivered(delivery);
            if (delivery.RoundTrip is { } roundTrip)
            {
                _smoothedRoundTrip = VideoStats.SmoothedRoundTrip(_smoothedRoundTrip, roundTrip);
            }
        }
    }

    public void RequestKeyFrame()
    {
        lock (_gate)
        {
            _keyFrameRequested = true;
            _refresh.Requested(Now());
            ScheduleRefresh();
        }
    }

    public void SetRegion(VideoRegion region)
    {
        lock (_gate)
        {
            if (region == _region)
            {
                return;
            }
            _region = region;
            _keyFrameRequested = true;
            _refresh.Requested(Now());
            ScheduleRefresh();
        }
    }

    private void ScheduleRefresh()
    {
        if (_disposed)
        {
            return;
        }
        if (_refresh.Deadline is { } deadline)
        {
            var delay = Math.Max(deadline - Now(), 0);
            _refreshTimer.Change(TimeSpan.FromSeconds(delay), Timeout.InfiniteTimeSpan);
        }
        else
        {
            _refreshTimer.Change(Timeout.Infinite, Timeout.Infinite);
        }
    }

    private void RefreshTick()
    {
        lock (_gate)
        {
            if (_disposed || _lastSource is null)
            {
                return;
            }
            var time = Now();
            var canSend = _videoChannel.PendingSendCount < 4 && _flow.CanSend(time);
            var micros = Math.Max(NowMicros(), _lastPresentationTimeMicros + 1000);
            if (_refresh.Fire(time, canSend, micros))
            {
                EncodeCurrent(time, isRefresh: true, refreshMicros: micros);
            }
            ScheduleRefresh();
        }
    }

    public VideoStats? Stats(int frameRate)
    {
        if (_encoder is null)
        {
            return null;
        }
        return new VideoStats(_encoder.Codec, OutputWidth, OutputHeight, _bitRate.Current, MaximumBitRate,
            _smoothedRoundTrip is { } roundTrip ? (int)Math.Round(roundTrip * 1000) : null, frameRate);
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
        _refreshTimer.Dispose();
        try
        {
            _session?.Dispose();
            _framePool?.Dispose();
        }
        catch
        {
            // 終了処理なので失敗してもよい
        }
        _encoder?.Dispose();
        foreach (var (texture, view) in _nv12Pool)
        {
            view.Dispose();
            texture.Dispose();
        }
        _nv12Pool.Clear();
        _processor?.Dispose();
        _processorEnumerator?.Dispose();
        _videoContext?.Dispose();
        _videoDevice?.Dispose();
        _lastSource?.Dispose();
        _direct3DDevice = null;
        _context?.Dispose();
        _device?.Dispose();
    }

    [DllImport("d3d11.dll", ExactSpelling = true)]
    private static extern int CreateDirect3D11DeviceFromDXGIDevice(IntPtr dxgiDevice, out IntPtr graphicsDevice);

    [ComImport, Guid("3628E81B-3CAC-4C60-B7F4-23CE0E0C3356"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IGraphicsCaptureItemInterop
    {
        IntPtr CreateForWindow(IntPtr window, in Guid iid);
        IntPtr CreateForMonitor(IntPtr monitor, in Guid iid);
    }

    [ComImport, Guid("A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IDirect3DDxgiInterfaceAccess
    {
        IntPtr GetInterface(in Guid iid);
    }
}
