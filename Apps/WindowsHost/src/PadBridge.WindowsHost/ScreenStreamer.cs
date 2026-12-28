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

/// 画面の取り込み方。
public enum CaptureBackend
{
    /// Windows.Graphics.Capture。単体起動用。カーソルも一緒に写る。
    GraphicsCapture,
    /// DXGI Desktop Duplication。SYSTEM の実行プロセス用で、UAC のセキュア
    /// デスクトップも取り込める。カーソルは自分で合成する。
    DesktopDuplication,
    /// 単体ループバック試験用の合成フレーム。モニターが省電力待機中でも 60fps で
    /// エンコーダ・フロー制御・TCP 送受信を実測できる。
    Synthetic,
}

/// ディスプレイをキャプチャしてエンコードし、映像用の接続へ送る。Mac 版の ScreenStreamer に対応する。
/// 受信確認 (ACK) が遅れているフレームは、エンコードする前に破棄する。
public sealed class ScreenStreamer : IDisposable
{
    private readonly MessageChannel _videoChannel;
    private readonly DisplayInfo _display;
    private readonly int _frameRate;
    private readonly Action<bool> _onQualityChange;
    private readonly CaptureBackend _backend;
    private readonly Func<DesktopKind>? _attachDesktop;
    private readonly object _gate = new();
    private readonly VideoFlowControl _flow;
    private readonly BitRateController _bitRate;
    private readonly StillFrameRefresh _refresh = new();
    private readonly CursorFramePacer _cursorPacer;
    private readonly System.Threading.Timer _refreshTimer;

    private ID3D11Device? _device;
    private ID3D11DeviceContext? _context;
    // DXGI 複製と同じデバイスで変換すると VideoProcessor が待つので、
    // 変換とエンコードは別デバイスで行い、画面は共有テクスチャで渡す
    private ID3D11Device? _encodeDevice;
    private ID3D11DeviceContext? _encodeContext;
    private bool _ownsEncodeDevice;
    private ID3D11Texture2D? _sharedSource;
    private IDXGIKeyedMutex? _captureMutex;
    private IDXGIKeyedMutex? _encodeMutex;
    private ulong _sharedKey;
    private bool _sharedReady;
    private IDirect3DDevice? _direct3DDevice;
    private Direct3D11CaptureFramePool? _framePool;
    private GraphicsCaptureSession? _session;
    private VideoEncoder? _encoder;
    private ID3D11VideoDevice? _videoDevice;
    private ID3D11VideoContext? _videoContext;
    private ID3D11VideoProcessorEnumerator? _processorEnumerator;
    private ID3D11VideoProcessor? _processor;
    private (int Width, int Height) _processorSourceSize;
    private ID3D11Texture2D? _lastSource;
    // DXGI 取り込み用。カーソルを合成した画面と、そのための作業用テクスチャ
    private ID3D11Texture2D? _composedSource;
    private ID3D11Texture2D? _cursorStaging;
    private (int Width, int Height) _cursorStagingSize;
    private IDXGIOutput1? _duplicationOutput;
    private Thread? _captureThread;
    private volatile bool _duplicationNeedsRecreate;
    private bool _cursorVisible;
    private int _cursorX;
    private int _cursorY;
    private byte[]? _cursorShape;
    private OutduplPointerShapeInfo _cursorShapeInfo;
    private CursorShapeConverter.Result? _cursorConverted;
    private ID3D11Texture2D? _cursorTexture;
    private bool _cursorTextureDirty;
    private bool _cursorStreamFailed;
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
    private long _cursorDeferredCount;
    private long _encoderBusyDroppedCount;
    private long _outputCount;
    private bool _hasUnsentCapture;
    private long _duplicationTimeoutCount;
    private double _maxEncodeSeconds;
    private double _maxConvertSeconds;
    private double _maxSubmitSeconds;
    private double _maxInputViewSeconds;
    private double _maxBltSeconds;
    private double _lastViewSeconds;
    private double _lastBltSeconds;
    private double _lastCursorSeconds;
    private double _lastSetStreamSeconds;
    private double _lastDisposeSeconds;
    // VideoProcessor の状態変更は GPU と同期して遅いので、変わったときだけ設定する
    private (int, int, int, int)? _stream0SourceRect;
    private (int, int, int, int)? _stream0DestRect;
    private (int, int, int, int)? _stream1SourceRect;
    private (int, int, int, int)? _stream1DestRect;
    private bool _stream1AlphaSet;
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
        Action<bool> onQualityChange,
        CaptureBackend backend = CaptureBackend.GraphicsCapture,
        Func<DesktopKind>? attachDesktop = null)
    {
        _videoChannel = videoChannel;
        _display = display;
        _frameRate = frameRate;
        _region = region;
        _onQualityChange = onQualityChange;
        _backend = backend;
        _attachDesktop = attachDesktop;
        _smoothedRoundTrip = smoothedRoundTrip;
        (OutputWidth, OutputHeight) = CaptureSize.Fitting(display.PixelWidth, display.PixelHeight, maxWidth, maxHeight);
        MaximumBitRate = CaptureSize.BitRate(OutputWidth, OutputHeight);
        _flow = new VideoFlowControl(isAcknowledged);
        _cursorPacer = new CursorFramePacer(frameRate);
        // Mac 版 (BitRateController の既定 1.5 Mbps) と異なり、モバイル回線や Tailscale 中継など
        // 1 Mbps 未満の回線でも遅延が積み上がらないよう下限を 300 kbps にする。
        // 帯域が十分な回線では実測容量の 85% より下がらないため高速回線の画質には影響しない。
        _bitRate = new BitRateController(MaximumBitRate, minimum: 300_000, initial: initialBitRate);
        _refreshTimer = new System.Threading.Timer(_ => RefreshTick(), null, Timeout.Infinite, Timeout.Infinite);
    }

    public void Start()
    {
        IDXGIAdapter? adapter = null;
        if (_backend == CaptureBackend.DesktopDuplication)
        {
            // 取り込む出力を持つアダプターでデバイスを作る (別の GPU の出力は複製できない)
            (adapter, _duplicationOutput) = FindDuplicationOutput(_display);
            using (var adapter1 = adapter.QueryInterface<IDXGIAdapter1>())
            {
                Log.Write($"DXGI のアダプター: {adapter1.Description1.Description} "
                    + $"出力 {_duplicationOutput.Description.DeviceName}");
            }
        }
        // まず既定のアダプターで作る。取り込む出力が別の GPU のときだけ、そのアダプターで作り直す
        // (別の GPU の出力は複製できない)
        D3D11.D3D11CreateDevice(null, DriverType.Hardware,
            DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport,
            [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0],
            out _device, out _context).CheckError();
        using (var dxgiDevice = _device.QueryInterface<IDXGIDevice>())
        using (var deviceAdapter = dxgiDevice.GetAdapter())
        using (var deviceAdapter1 = deviceAdapter.QueryInterface<IDXGIAdapter1>())
        {
            Log.Write($"D3D11 デバイスのアダプター: {deviceAdapter1.Description1.Description}");
            if (adapter is not null)
            {
                using var outputAdapter1 = adapter.QueryInterface<IDXGIAdapter1>();
                var deviceLuid = deviceAdapter1.Description1.Luid;
                var outputLuid = outputAdapter1.Description1.Luid;
                if (deviceLuid.LowPart != outputLuid.LowPart
                    || deviceLuid.HighPart != outputLuid.HighPart)
                {
                    _context.Dispose();
                    _device.Dispose();
                    // アダプターを指定するときは DriverType.Unknown でなければならない
                    D3D11.D3D11CreateDevice(adapter, DriverType.Unknown,
                        DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport,
                        [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0],
                        out _device, out _context).CheckError();
                    Log.Write("出力のアダプターで D3D11 デバイスを作り直しました");
                }
            }
        }
        using (var multithread = _device.QueryInterface<ID3D11Multithread>())
        {
            multithread.SetMultithreadProtected(true);
        }
        if (_backend == CaptureBackend.DesktopDuplication)
        {
            // 変換とエンコード用の別デバイス。アダプターは取り込む出力と同じものにする
            D3D11.D3D11CreateDevice(adapter, DriverType.Unknown,
                DeviceCreationFlags.BgraSupport | DeviceCreationFlags.VideoSupport,
                [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0],
                out _encodeDevice, out _encodeContext).CheckError();
            _ownsEncodeDevice = true;
            using var encodeMultithread = _encodeDevice.QueryInterface<ID3D11Multithread>();
            encodeMultithread.SetMultithreadProtected(true);
        }
        else
        {
            _encodeDevice = _device;
            _encodeContext = _context;
        }
        adapter?.Dispose();

        _encoder = VideoEncoder.TryCreate(_encodeDevice, _encodeContext, OutputWidth, OutputHeight, _frameRate, _bitRate.Current)
            ?? throw new InvalidOperationException("使えるビデオエンコーダがありません");
        _encoder.Output += OnEncoded;
        _encoder.Failed += exception => Failed?.Invoke(exception);
        _startedAt = Now();

        if (_backend == CaptureBackend.DesktopDuplication)
        {
            _sourceSize = (_display.PixelWidth, _display.PixelHeight);
            StartDuplicationThread();
        }
        else if (_backend == CaptureBackend.Synthetic)
        {
            _sourceSize = (_display.PixelWidth, _display.PixelHeight);
            StartSyntheticThread();
        }
        else
        {
            using var dxgiDevice = _device.QueryInterface<IDXGIDevice>();
            CreateDirect3D11DeviceFromDXGIDevice(dxgiDevice.NativePointer, out var inspectable);
            _direct3DDevice = MarshalInspectable<IDirect3DDevice>.FromAbi(inspectable);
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
        }
        Log.Write($"映像を開始しました: {_display.Name} {_display.PixelWidth}x{_display.PixelHeight} -> {OutputWidth}x{OutputHeight} ({_encoder.Name}、{_backend})");
    }

    /// デスクトップが切り替わった。取り込みを作り直し、次をキーフレームにする。
    /// 接続と映像のチャネルは切らない。
    public void NotifyDesktopChanged()
    {
        _duplicationNeedsRecreate = true;
        lock (_gate)
        {
            _keyFrameRequested = true;
            _refresh.Requested(Now());
            ScheduleRefresh();
        }
    }

    private static (IDXGIAdapter Adapter, IDXGIOutput1 Output) FindDuplicationOutput(DisplayInfo display)
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        IDXGIOutput1? byBounds = null;
        IDXGIAdapter? byBoundsAdapter = null;
        for (uint adapterIndex = 0;
             factory.EnumAdapters1(adapterIndex, out var adapter).Success;
             adapterIndex++)
        {
            for (uint outputIndex = 0;
                 adapter.EnumOutputs(outputIndex, out var output).Success;
                 outputIndex++)
            {
                var description = output.Description;
                var output1 = output.QueryInterface<IDXGIOutput1>();
                output.Dispose();
                if (!description.AttachedToDesktop)
                {
                    output1.Dispose();
                    continue;
                }
                if (string.Equals(description.DeviceName, display.DeviceName,
                        StringComparison.OrdinalIgnoreCase))
                {
                    byBounds?.Dispose();
                    byBoundsAdapter?.Dispose();
                    return (adapter, output1);
                }
                var bounds = description.DesktopCoordinates;
                if (byBounds is null
                    && bounds.Left == display.Bounds.X && bounds.Top == display.Bounds.Y
                    && bounds.Right - bounds.Left == display.PixelWidth
                    && bounds.Bottom - bounds.Top == display.PixelHeight)
                {
                    byBounds = output1;
                    // アダプターは後で使うので、複製して保持する
                    byBoundsAdapter = adapter.QueryInterface<IDXGIAdapter>();
                }
                else
                {
                    output1.Dispose();
                }
            }
            adapter.Dispose();
        }
        if (byBounds is not null && byBoundsAdapter is not null)
        {
            return (byBoundsAdapter, byBounds);
        }
        throw new InvalidOperationException($"DXGI の出力が見つかりません: {display.DeviceName}");
    }

    private void StartSyntheticThread()
    {
        _captureThread = new Thread(SyntheticLoop)
        {
            IsBackground = true,
            Name = "PadBridge.SyntheticCapture",
        };
        _captureThread.Start();
    }

    /// ループバック試験用の 60fps スクロール模様。実画面に触れず、エンコーダと送信経路を本物と同じに動かす。
    private void SyntheticLoop()
    {
        var width = Math.Max(_sourceSize.Width, 64);
        var height = Math.Max(_sourceSize.Height, 64);
        const int extraRows = 256;
        var rowBytes = width * 4;
        var pattern = new byte[(height + extraRows) * rowBytes];
        // 実デスクトップに近い帯・カード・格子模様を作り、キーフレームが数十KB、差分が数〜十数KBになるようにする
        for (var y = 0; y < height + extraRows; y++)
        {
            var rowOffset = y * rowBytes;
            var band = (y / 64) % 6;
            var isHLine = (y % 64) < 2;
            for (var x = 0; x < width; x++)
            {
                var isVLine = (x % 96) < 2;
                var card = ((x / 96) + (y / 64)) % 3 == 0;
                var idx = rowOffset + x * 4;
                if (isHLine || isVLine)
                {
                    pattern[idx] = 220;
                    pattern[idx + 1] = 220;
                    pattern[idx + 2] = 220;
                }
                else
                {
                    var boost = card ? 28 : 0;
                    pattern[idx] = (byte)((band is 2 or 4 ? 130 : 36) + boost);
                    pattern[idx + 1] = (byte)((band is 1 or 3 ? 130 : 36) + boost);
                    pattern[idx + 2] = (byte)((band is 0 or 5 ? 130 : 36) + boost);
                }
                pattern[idx + 3] = 255;
            }
        }
        using var texture = _device!.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)width,
            Height = (uint)height,
            MipLevels = 1,
            ArraySize = 1,
            Format = Format.B8G8R8A8_UNorm,
            SampleDescription = new SampleDescription(1, 0),
            Usage = ResourceUsage.Default,
            BindFlags = BindFlags.ShaderResource | BindFlags.RenderTarget,
        });
        var interval = 1.0 / Math.Max(_frameRate, 1);
        var nextAt = Now();
        var frameIndex = 0;
        var handle = GCHandle.Alloc(pattern, GCHandleType.Pinned);
        try
        {
            var basePtr = handle.AddrOfPinnedObject();
            while (!_disposed)
            {
                var now = Now();
                var waitMs = (int)((nextAt - now) * 1000);
                if (waitMs > 1)
                {
                    Thread.Sleep(Math.Min(waitMs, 50));
                    continue;
                }
                nextAt = Math.Max(nextAt + interval, now);
                var shiftRow = (frameIndex++ * 7) % extraRows;
                var slicePtr = basePtr + shiftRow * rowBytes;
                lock (_gate)
                {
                    if (_disposed)
                    {
                        return;
                    }
                    _context!.UpdateSubresource(texture, 0, null, slicePtr, (uint)rowBytes, 0);
                    OnCapturedTexture(texture);
                }
            }
        }
        catch (Exception e) when (!_disposed)
        {
            Failed?.Invoke(e);
        }
        finally
        {
            handle.Free();
        }
    }

    private void StartDuplicationThread()
    {
        using var ready = new ManualResetEventSlim(false);
        Exception? startError = null;
        _captureThread = new Thread(() => DuplicationLoop(ready, error => startError = error))
        {
            IsBackground = true,
            Name = "PadBridge.DuplicationCapture",
        };
        _captureThread.Start();
        if (!ready.Wait(TimeSpan.FromSeconds(10)))
        {
            throw new InvalidOperationException("DXGI の取り込みを開始できませんでした (時間切れ)");
        }
        if (startError is not null)
        {
            throw startError;
        }
    }

    // DXGI_ERROR_WAIT_TIMEOUT / DXGI_ERROR_ACCESS_LOST
    private const int DxgiWaitTimeout = unchecked((int)0x887A0027);
    private const int DxgiAccessLost = unchecked((int)0x887A0026);

    private void DuplicationLoop(ManualResetEventSlim ready, Action<Exception> reportStartError)
    {
        IDXGIOutputDuplication? duplication = null;
        var first = true;
        var policy = new DuplicationCapturePolicy();
        var createdAt = Now();
        var recreateStreak = 0;
        try
        {
            while (!_disposed)
            {
                if (duplication is null || _duplicationNeedsRecreate)
                {
                    duplication?.Dispose();
                    duplication = null;
                    _duplicationNeedsRecreate = false;
                    // 今の入力デスクトップに付けてから複製する。ロック中は作らない
                    var kind = _attachDesktop?.Invoke() ?? DesktopKind.Default;
                    if (kind == DesktopKind.Blocked)
                    {
                        if (first)
                        {
                            reportStartError(new InvalidOperationException(
                                "ロック中またはサインイン画面なので取り込みを開始しません"));
                            ready.Set();
                            first = false;
                        }
                        Thread.Sleep(200);
                        continue;
                    }
                    try
                    {
                        duplication = _duplicationOutput!.DuplicateOutput(_device!);
                        var description = duplication.Description;
                        if ((int)description.Rotation is not (0 or 1)) // Unspecified / Identity 以外
                        {
                            throw new InvalidOperationException(
                                $"回転したディスプレイの DXGI 取り込みには対応していません ({description.Rotation})");
                        }
                        lock (_gate)
                        {
                            _keyFrameRequested = true;
                        }
                        policy.DuplicationCreated(kind, Now());
                        createdAt = Now();
                        if (!first)
                        {
                            Log.Write($"DXGI の取り込みを作り直しました (デスクトップ {kind})");
                        }
                        if (first)
                        {
                            ready.Set();
                            first = false;
                        }
                    }
                    catch (Exception e)
                    {
                        if (first)
                        {
                            reportStartError(e);
                            ready.Set();
                            first = false;
                            return;
                        }
                        // デスクトップの切り替わり直後は失敗することがある。間隔を空けて作り直す
                        Log.Write($"DXGI の取り込みを作り直せませんでした: {e.Message}。再試行します");
                        Thread.Sleep(100);
                        continue;
                    }
                }
                var result = duplication.AcquireNextFrame(50, out var frameInfo, out var resource);
                if (result.Code == DxgiWaitTimeout)
                {
                    _duplicationTimeoutCount++;
                    // 切り替わり直後に作った複製は、前のデスクトップに結び付いたまま
                    // 今のデスクトップのフレームを一切出さないことがある (w1 で実測)。
                    // 今のデスクトップで 1 枚写すまでは短い間隔で作り直し、
                    // 写したら止める (動かない確認画面で作り直し続けないため)。
                    // UAC から Default へ戻るときも同じ
                    if (policy.ShouldRecreateOnTimeout(Now()))
                    {
                        recreateStreak++;
                        Log.Write("今のデスクトップのフレームが来ないので"
                            + $" DXGI の取り込みを作り直します ({recreateStreak} 回目)");
                        duplication.Dispose();
                        duplication = null;
                    }
                    continue;
                }
                if (!result.Success || resource is null)
                {
                    if (result.Code != DxgiAccessLost)
                    {
                        Log.Write($"DXGI のフレーム取得に失敗しました (0x{result.Code:X8})。作り直します");
                    }
                    // デスクトップの切り替わり (UAC の出入り) では ACCESS_LOST になる
                    duplication.Dispose();
                    duplication = null;
                    continue;
                }
                double? encodeAt = null;
                var isCursorOnly = false;
                try
                {
                    // 送る直前にデスクトップを確かめる。ロック画面の映像は送らない
                    var kind = _attachDesktop?.Invoke() ?? DesktopKind.Default;
                    if (kind == DesktopKind.Blocked)
                    {
                        continue;
                    }
                    var firstFrame = policy.AwaitingFirstFrame;
                    var captureScreen = policy.FrameArrived(kind, frameInfo.LastPresentTime);
                    if (firstFrame)
                    {
                        // 作り直した直後の 1 枚は LastPresentTime が 0 でも画面全体が
                        // 入っていることがある。根拠がログで追えるよう残す
                        Log.Write($"DXGI の最初のフレーム (デスクトップ {kind}、"
                            + $"LastPresentTime {frameInfo.LastPresentTime}、"
                            + $"AccumulatedFrames {frameInfo.AccumulatedFrames}、"
                            + $"作ってから {(Now() - createdAt) * 1000:F0}ms、"
                            + $"作り直し {recreateStreak} 回のあと) を"
                            + (captureScreen ? "写します" : "写しません"));
                        recreateStreak = 0;
                    }
                    using var texture = resource.QueryInterface<ID3D11Texture2D>();
                    lock (_gate)
                    {
                        if (_disposed)
                        {
                            return;
                        }
                        UpdateCursor(duplication, frameInfo);
                        if (!captureScreen)
                        {
                            // カーソルだけの更新。画面は前回のものを、カーソル位置だけ
                            // 新しくして、通常のフレームと同じ間隔で送る
                            // (静止画の再送へ回すと 0.1 秒間隔の 10fps になる)
                            if (_sharedReady)
                            {
                                var cursorTime = Now();
                                if (_cursorPacer.Moved(cursorTime, _lastEncodedAt))
                                {
                                    encodeAt = cursorTime;
                                    isCursorOnly = true;
                                }
                                ScheduleRefresh();
                            }
                        }
                        else
                        {
                            // 複製フレームを持ったままエンコードすると画面の合成が止まるので、
                            // 控えたらすぐ解放し、エンコードは解放の後で行う
                            encodeAt = PrepareCapturedTexture(texture);
                        }
                    }
                }
                finally
                {
                    resource.Dispose();
                    duplication.ReleaseFrame();
                }
                if (encodeAt is { } time)
                {
                    lock (_gate)
                    {
                        if (!_disposed)
                        {
                            if (isCursorOnly && !CanSendFrame(time))
                            {
                                // カーソルだけの更新は ACK 待ち中に破棄扱いへ入れず、短い間隔へ退避する
                                _cursorPacer.Deferred(time);
                                _cursorDeferredCount++;
                            }
                            else
                            {
                                var submitted = EncodeCurrent(time, isRefresh: false, isCursorOnly: isCursorOnly);
                                if (isCursorOnly)
                                {
                                    _cursorPacer.Encoded(submitted, time);
                                }
                                else if (submitted)
                                {
                                    _cursorPacer.Clear();
                                }
                            }
                            ScheduleRefresh();
                        }
                    }
                }
            }
        }
        catch (Exception e)
        {
            if (first)
            {
                reportStartError(e);
                ready.Set();
            }
            else if (!_disposed)
            {
                Failed?.Invoke(e);
            }
        }
        finally
        {
            duplication?.Dispose();
        }
    }

    /// カーソルの位置と形を覚える。形は変わったときだけ届く。
    private void UpdateCursor(IDXGIOutputDuplication duplication, OutduplFrameInfo frameInfo)
    {
        if (frameInfo.LastMouseUpdateTime != 0)
        {
            _cursorVisible = frameInfo.PointerPosition.Visible;
            _cursorX = frameInfo.PointerPosition.Position.X;
            _cursorY = frameInfo.PointerPosition.Position.Y;
        }
        if (frameInfo.PointerShapeBufferSize == 0)
        {
            return;
        }
        var buffer = new byte[frameInfo.PointerShapeBufferSize];
        var handle = GCHandle.Alloc(buffer, GCHandleType.Pinned);
        try
        {
            var result = duplication.GetFramePointerShape(
                frameInfo.PointerShapeBufferSize, handle.AddrOfPinnedObject(),
                out var required, out var shapeInfo);
            if (result.Success && required <= buffer.Length)
            {
                _cursorShape = buffer;
                _cursorShapeInfo = shapeInfo;
                _cursorConverted = CursorShapeConverter.ToBgra(
                    (CursorShapeKind)shapeInfo.Type,
                    (int)shapeInfo.Width, (int)shapeInfo.Height, (int)shapeInfo.Pitch, buffer);
                _cursorTextureDirty = true;
            }
        }
        finally
        {
            handle.Free();
        }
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
                var access = frame.Surface.As<IDirect3DDxgiInterfaceAccess>();
                var iid = typeof(ID3D11Texture2D).GUID;
                using var texture = new ID3D11Texture2D(access.GetInterface(in iid));
                OnCapturedTexture(texture);
            }
        }
        catch (Exception e)
        {
            Failed?.Invoke(e);
        }
    }

    /// 取り込んだ 1 枚を控え、レート制限を通ればエンコードする。_gate の中で呼ぶ。
    private void OnCapturedTexture(ID3D11Texture2D texture)
    {
        if (PrepareCapturedTexture(texture) is { } time)
        {
            EncodeCurrent(time, isRefresh: false);
        }
    }

    /// 取り込んだ 1 枚を控える。エンコードすべきならその時刻を返す。_gate の中で呼ぶ。
    private double? PrepareCapturedTexture(ID3D11Texture2D texture)
    {
        _capturedCount++;
        var description = texture.Description;
        if (description.Format != Format.B8G8R8A8_UNorm)
        {
            // HDR などで形式が違う画面は、今の変換では扱えない
            throw new InvalidOperationException(
                $"取り込んだ画面の形式に対応していません ({description.Format})");
        }
        _sourceSize = ((int)description.Width, (int)description.Height);
        EnsureLastSource();
        if (_backend == CaptureBackend.DesktopDuplication && _captureMutex is not null)
        {
            AcquireShared(_captureMutex, _sharedKey);
            try
            {
                _context!.CopyResource(_lastSource, texture);
            }
            finally
            {
                _captureMutex.ReleaseSync(1);
                _sharedKey = 1;
                _sharedReady = true;
            }
        }
        else
        {
            _context!.CopyResource(_lastSource, texture);
        }
        var time = Now();
        _lastCaptureAt = time;
        // フレームレートを超えた分は送らない
        if (time - _lastEncodedAt < 1.0 / _frameRate - 0.002 && !_keyFrameRequested)
        {
            _rateSkippedCount++;
            _refresh.Captured(isSent: false, time);
            ScheduleRefresh();
            return null;
        }
        return time;
    }

    // Vortice の AcquireSync は戻り値を返さないので、時間切れを見分けるため直接呼ぶ
    private static void AcquireShared(IDXGIKeyedMutex mutex, ulong key)
    {
        var vtable = Marshal.ReadIntPtr(mutex.NativePointer);
        var method = Marshal.ReadIntPtr(vtable, 8 * IntPtr.Size);
        var acquire = Marshal.GetDelegateForFunctionPointer<AcquireSyncDelegate>(method);
        var result = acquire(mutex.NativePointer, key, 1000);
        if (result == 0x102) // WAIT_TIMEOUT
        {
            throw new TimeoutException("共有テクスチャの順番待ちが時間切れになりました");
        }
        if (result < 0)
        {
            Marshal.ThrowExceptionForHR(result);
        }
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    private delegate int AcquireSyncDelegate(IntPtr self, ulong key, uint timeoutMilliseconds);

    private void EnsureLastSource()
    {
        if (_lastSource is not null
            && _lastSource.Description.Width == _sourceSize.Width
            && _lastSource.Description.Height == _sourceSize.Height)
        {
            return;
        }
        _sharedSource?.Dispose();
        _sharedSource = null;
        _captureMutex?.Dispose();
        _captureMutex = null;
        _encodeMutex?.Dispose();
        _encodeMutex = null;
        _lastSource?.Dispose();
        var shared = _backend == CaptureBackend.DesktopDuplication;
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
            MiscFlags = shared ? ResourceOptionFlags.SharedKeyedMutex : ResourceOptionFlags.None,
        });
        if (shared)
        {
            using var resource = _lastSource.QueryInterface<IDXGIResource>();
            _sharedSource = _encodeDevice!.OpenSharedResource<ID3D11Texture2D>(
                resource.SharedHandle);
            _captureMutex = _lastSource.QueryInterface<IDXGIKeyedMutex>();
            _encodeMutex = _sharedSource.QueryInterface<IDXGIKeyedMutex>();
            _sharedKey = 0;
            _sharedReady = false;
        }
    }

    private bool CanSendFrame(double time) =>
        _videoChannel.PendingSendCount < 4 && _flow.CanSend(time);

    /// 最後にキャプチャした画像を、拡大範囲で切り出して出力サイズに変換し、エンコードする。
    /// エンコーダへ渡せたら true。
    private bool EncodeCurrent(double time, bool isRefresh, long? refreshMicros = null, bool isCursorOnly = false)
    {
        if (_lastSource is null || _encoder is null)
        {
            return false;
        }
        var canSend = CanSendFrame(time);
        if (!isRefresh && !isCursorOnly)
        {
            // キーフレームの ACK を待つ間・初回 ACK 待ち・静止画の再送・カーソルだけの更新はビットレートの判定に入れない
            if (!_flow.IsWaitingForKeyFrame && !_flow.IsWaitingForInitialAck(time)
                && _bitRate.Record(!canSend, time) is { } newBitRate)
            {
                _encoder.SetBitRate(newBitRate);
                _onQualityChange(_bitRate.IsReduced);
            }
            _refresh.Captured(canSend, time);
            ScheduleRefresh();
        }
        if (!canSend)
        {
            if (!isRefresh && !isCursorOnly)
            {
                _flowDroppedCount++;
                _hasUnsentCapture = true;
            }
            return false;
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
            return false;
        }
        var presentationTime = Later(refreshMicros ?? NowMicros());
        var encodeStartedAt = Now();
        ConvertToNv12();
        var convertSeconds = Now() - encodeStartedAt;
        _maxConvertSeconds = Math.Max(_maxConvertSeconds, convertSeconds);
        if (convertSeconds > 0.1)
        {
            Log.Write($"変換に {convertSeconds:F3} 秒かかりました "
                + $"(入力ビュー {_lastViewSeconds:F3} カーソル {_lastCursorSeconds:F3} "
                + $"設定 {_lastSetStreamSeconds:F3} Blt {_lastBltSeconds:F3} 解放 {_lastDisposeSeconds:F3} "
                + $"取り込み {_capturedCount} 出力 {_outputCount})");
        }
        var submitStartedAt = Now();
        var forceKeyFrame = _keyFrameRequested;
        _keyFrameRequested = false;
        // 範囲はエンコードに渡したときのものを、フレームと一緒に持ち回る
        var encoded = _encoder.Encode(_nv12!, presentationTime, forceKeyFrame, _region);
        _maxSubmitSeconds = Math.Max(_maxSubmitSeconds, Now() - submitStartedAt);
        _maxEncodeSeconds = Math.Max(_maxEncodeSeconds, Now() - encodeStartedAt);
        if (encoded)
        {
            _lastEncodedAt = time;
            _hasUnsentCapture = false;
        }
        else
        {
            _keyFrameRequested = forceKeyFrame || _keyFrameRequested;
            _encoderBusyDroppedCount++;
            if (!isRefresh && !isCursorOnly)
            {
                _hasUnsentCapture = true;
            }
        }
        return encoded;
    }

    // ACK の突き合わせは「その時刻以下のフレーム全部が到達」という前提なので、時刻は必ず前に進める
    private long Later(long micros)
    {
        var result = Math.Max(micros, _lastPresentationTimeMicros + 1000);
        _lastPresentationTimeMicros = result;
        return result;
    }


    /// DXGI 取り込みではカーソルが写らないので、最後の画面にカーソルを合成したものを返す。
    /// 合成はカーソルの矩形だけを CPU で行い、色の反転 (XOR) もそのまま再現する。
    private ID3D11Texture2D ComposeCursor()
    {
        if (_composedSource is null
            || _composedSource.Description.Width != _sourceSize.Width
            || _composedSource.Description.Height != _sourceSize.Height)
        {
            _composedSource?.Dispose();
            _composedSource = _encodeDevice!.CreateTexture2D(new Texture2DDescription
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
        _encodeContext!.CopyResource(_composedSource, _sharedSource ?? _lastSource);
        if (!_cursorVisible || _cursorShape is null)
        {
            return _composedSource;
        }
        var shapeWidth = (int)_cursorShapeInfo.Width;
        var shapeHeight = (PointerShapeType)_cursorShapeInfo.Type == PointerShapeType.Monochrome
            ? (int)_cursorShapeInfo.Height / 2
            : (int)_cursorShapeInfo.Height;
        if (shapeWidth <= 0 || shapeHeight <= 0 || shapeWidth > 512 || shapeHeight > 512)
        {
            return _composedSource;
        }
        var left = Math.Max(_cursorX, 0);
        var top = Math.Max(_cursorY, 0);
        var right = Math.Min(_cursorX + shapeWidth, _sourceSize.Width);
        var bottom = Math.Min(_cursorY + shapeHeight, _sourceSize.Height);
        if (right <= left || bottom <= top)
        {
            return _composedSource;
        }
        EnsureCursorStaging(shapeWidth, shapeHeight);
        var box = new Vortice.Mathematics.Box(left, top, 0, right, bottom, 1);
        _encodeContext!.CopySubresourceRegion(_cursorStaging!, 0, 0, 0, 0, _composedSource, 0, box);
        var mapped = _encodeContext.Map(_cursorStaging!, 0, MapMode.ReadWrite, Vortice.Direct3D11.MapFlags.None);
        try
        {
            BlendCursor(mapped, left - _cursorX, top - _cursorY, right - left, bottom - top);
        }
        finally
        {
            _encodeContext.Unmap(_cursorStaging!, 0);
        }
        var stagingBox = new Vortice.Mathematics.Box(0, 0, 0, right - left, bottom - top, 1);
        _encodeContext.CopySubresourceRegion(_composedSource, 0, (uint)left, (uint)top, 0,
            _cursorStaging!, 0, stagingBox);
        return _composedSource;
    }

    private void EnsureCursorStaging(int width, int height)
    {
        if (_cursorStaging is not null && _cursorStagingSize.Width >= width
            && _cursorStagingSize.Height >= height)
        {
            return;
        }
        _cursorStaging?.Dispose();
        _cursorTexture?.Dispose();
        _cursorStagingSize = (Math.Max(width, 64), Math.Max(height, 64));
        _cursorStaging = _encodeDevice!.CreateTexture2D(new Texture2DDescription
        {
            Width = (uint)_cursorStagingSize.Width,
            Height = (uint)_cursorStagingSize.Height,
            MipLevels = 1,
            ArraySize = 1,
            Format = Format.B8G8R8A8_UNorm,
            SampleDescription = new SampleDescription(1, 0),
            Usage = ResourceUsage.Staging,
            BindFlags = BindFlags.None,
            CPUAccessFlags = CpuAccessFlags.Read | CpuAccessFlags.Write,
        });
    }

    /// 作業用テクスチャの左上 (width x height) にカーソルを重ねる。
    /// offsetX/offsetY は、カーソルが画面の端で切り取られた分。
    private unsafe void BlendCursor(MappedSubresource mapped, int offsetX, int offsetY,
        int width, int height)
    {
        var shape = _cursorShape!;
        var pitch = (int)_cursorShapeInfo.Pitch;
        for (var y = 0; y < height; y++)
        {
            var row = (byte*)mapped.DataPointer + y * mapped.RowPitch;
            var shapeY = y + offsetY;
            for (var x = 0; x < width; x++)
            {
                var shapeX = x + offsetX;
                var pixel = row + x * 4;
                switch ((PointerShapeType)_cursorShapeInfo.Type)
                {
                    case PointerShapeType.Color:
                    {
                        var source = shapeY * pitch + shapeX * 4;
                        if (source + 3 >= shape.Length)
                        {
                            break;
                        }
                        var alpha = shape[source + 3];
                        if (alpha == 255)
                        {
                            pixel[0] = shape[source];
                            pixel[1] = shape[source + 1];
                            pixel[2] = shape[source + 2];
                        }
                        else if (alpha != 0)
                        {
                            for (var channel = 0; channel < 3; channel++)
                            {
                                pixel[channel] = (byte)(
                                    (shape[source + channel] * alpha
                                     + pixel[channel] * (255 - alpha)) / 255);
                            }
                        }
                        break;
                    }
                    case PointerShapeType.MaskedColor:
                    {
                        var source = shapeY * pitch + shapeX * 4;
                        if (source + 3 >= shape.Length)
                        {
                            break;
                        }
                        if (shape[source + 3] == 0)
                        {
                            pixel[0] = shape[source];
                            pixel[1] = shape[source + 1];
                            pixel[2] = shape[source + 2];
                        }
                        else
                        {
                            // アルファが 0xFF の画素は背景と XOR する決まり
                            pixel[0] ^= shape[source];
                            pixel[1] ^= shape[source + 1];
                            pixel[2] ^= shape[source + 2];
                        }
                        break;
                    }
                    case PointerShapeType.Monochrome:
                    {
                        var byteIndex = shapeX / 8;
                        var bit = 7 - shapeX % 8;
                        var andIndex = shapeY * pitch + byteIndex;
                        var xorIndex = (shapeY + (int)_cursorShapeInfo.Height / 2) * pitch + byteIndex;
                        if (xorIndex >= shape.Length)
                        {
                            break;
                        }
                        var andBit = (shape[andIndex] >> bit) & 1;
                        var xorBit = (shape[xorIndex] >> bit) & 1;
                        if (andBit == 0)
                        {
                            var value = xorBit == 0 ? (byte)0 : (byte)255;
                            pixel[0] = value;
                            pixel[1] = value;
                            pixel[2] = value;
                        }
                        else if (xorBit != 0)
                        {
                            pixel[0] = (byte)~pixel[0];
                            pixel[1] = (byte)~pixel[1];
                            pixel[2] = (byte)~pixel[2];
                        }
                        break;
                    }
                }
                pixel[3] = 255;
            }
        }
    }

    /// カーソルの形を GPU のテクスチャへ上げる。形が変わったときだけ書き直す。
    private void EnsureCursorTexture(CursorShapeConverter.Result cursor)
    {
        if (_cursorTexture is null
            || _cursorTexture.Description.Width != (uint)cursor.Width
            || _cursorTexture.Description.Height != (uint)cursor.Height)
        {
            _cursorTexture?.Dispose();
            _cursorTexture = _encodeDevice!.CreateTexture2D(new Texture2DDescription
            {
                Width = (uint)cursor.Width,
                Height = (uint)cursor.Height,
                MipLevels = 1,
                ArraySize = 1,
                Format = Format.B8G8R8A8_UNorm,
                SampleDescription = new SampleDescription(1, 0),
                Usage = ResourceUsage.Default,
                BindFlags = BindFlags.ShaderResource | BindFlags.RenderTarget,
            });
            _cursorTextureDirty = true;
        }
        if (!_cursorTextureDirty)
        {
            return;
        }
        _encodeContext!.UpdateSubresource(cursor.Bgra, _cursorTexture, 0,
            (uint)(cursor.Width * 4), 0, null);
        _cursorTextureDirty = false;
    }

    private void ConvertToNv12()
    {
        try
        {
            ConvertToNv12Core(forceCpuCursor: false, out var attemptedCursorStream);
            _ = attemptedCursorStream;
        }
        catch (Exception e) when (!_cursorStreamFailed
            && _backend == CaptureBackend.DesktopDuplication
            && _cursorConverted is { HasInvert: false })
        {
            // VideoProcessor でカーソルを合成できない環境では、CPU 合成へ落として続ける
            _cursorStreamFailed = true;
            Log.Write($"カーソルの合成を CPU へ切り替えます: {e}");
            ConvertToNv12Core(forceCpuCursor: true, out _);
        }
    }

    private void ConvertToNv12Core(bool forceCpuCursor, out bool attemptedCursorStream)
    {
        attemptedCursorStream = false;
        _lastCursorSeconds = 0;
        var sharedAcquired = false;
        if (_backend == CaptureBackend.DesktopDuplication && _sharedReady
            && _encodeMutex is not null)
        {
            AcquireShared(_encodeMutex, _sharedKey);
            sharedAcquired = true;
        }
        try
        {
            ConvertToNv12Inner(forceCpuCursor, out attemptedCursorStream);
        }
        finally
        {
            if (sharedAcquired)
            {
                _encodeMutex!.ReleaseSync(0);
                _sharedKey = 0;
            }
        }
    }

    private void ConvertToNv12Inner(bool forceCpuCursor, out bool attemptedCursorStream)
    {
        attemptedCursorStream = false;
        _lastCursorSeconds = 0;
        _lastSetStreamSeconds = 0;
        _lastDisposeSeconds = 0;
        _videoDevice ??= _encodeDevice!.QueryInterface<ID3D11VideoDevice>();
        _videoContext ??= _encodeContext!.QueryInterface<ID3D11VideoContext>();
        if (_processor is not null && _processorSourceSize != _sourceSize)
        {
            // 画面の大きさが変わったら作り直す (NV12 のプールは出力サイズのまま使える)
            _processor.Dispose();
            _processor = null;
            _processorEnumerator?.Dispose();
            _processorEnumerator = null;
            _stream0SourceRect = null;
            _stream0DestRect = null;
            _stream1SourceRect = null;
            _stream1DestRect = null;
            _stream1AlphaSet = false;
        }
        if (_processor is null)
        {
            _processorSourceSize = _sourceSize;
            var content = new VideoProcessorContentDescription
            {
                InputFrameFormat = VideoFrameFormat.Progressive,
                InputFrameRate = new Vortice.DXGI.Rational((uint)_frameRate, 1),
                InputWidth = (uint)_sourceSize.Width,
                InputHeight = (uint)_sourceSize.Height,
                OutputFrameRate = new Vortice.DXGI.Rational((uint)_frameRate, 1),
                OutputWidth = (uint)OutputWidth,
                OutputHeight = (uint)OutputHeight,
                // 遅延を増やさないよう、再生向けの処理より速さを優先する
                Usage = VideoUsage.OptimalSpeed,
            };
            _processorEnumerator = _videoDevice.CreateVideoProcessorEnumerator(content);
            _processor = _videoDevice.CreateVideoProcessor(_processorEnumerator, 0);
            var caps = _processorEnumerator.VideoProcessorCaps;
            Log.Write($"VideoProcessor: 入力ストリーム上限 {caps.MaxInputStreams} "
                + $"状態上限 {caps.MaxStreamStates}");
            for (var i = _nv12Pool.Count; i < 4; i++)
            {
                var poolTexture = _encodeDevice!.CreateTexture2D(new Texture2DDescription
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
                var videoContext1 = _encodeContext!.QueryInterface<ID3D11VideoContext1>();
                videoContext1.VideoProcessorSetStreamColorSpace1(_processor, 0,
                    Vortice.DXGI.ColorSpaceType.RgbFullG22NoneP709);
                videoContext1.VideoProcessorSetStreamColorSpace1(_processor, 1,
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
        // 色の反転がある形だけ CPU で合成する。読み戻しは GPU と同期して遅いので、
        // 通常の形は VideoProcessor の第 2 ストリームでアルファ合成する
        var useCpuCursor = forceCpuCursor
            || (_backend == CaptureBackend.DesktopDuplication
                && _cursorConverted is { HasInvert: true });
        var source = useCpuCursor ? ComposeCursor() : _sharedSource ?? _lastSource!;
        var viewStartedAt = Now();
        _videoDevice.CreateVideoProcessorInputView(source, _processorEnumerator!,
            new VideoProcessorInputViewDescription
            {
                FourCC = 0,
                ViewDimension = VideoProcessorInputViewDimension.Texture2D,
                Texture2D = new Texture2DVideoProcessorInputView { MipSlice = 0, ArraySlice = 0 },
            }, out var inputView).CheckError();
        _lastViewSeconds = Now() - viewStartedAt;
        _maxInputViewSeconds = Math.Max(_maxInputViewSeconds, _lastViewSeconds);
        var sourceLeft = (int)(_region.X * _sourceSize.Width);
        var sourceTop = (int)(_region.Y * _sourceSize.Height);
        var sourceRect = new Vortice.RawRect(sourceLeft, sourceTop,
            sourceLeft + Math.Max((int)(_region.Width * _sourceSize.Width), 2),
            sourceTop + Math.Max((int)(_region.Height * _sourceSize.Height), 2));
        var setStreamStartedAt = Now();
        var stream0Source = (sourceRect.Left, sourceRect.Top, sourceRect.Right, sourceRect.Bottom);
        if (_stream0SourceRect != stream0Source)
        {
            _videoContext.VideoProcessorSetStreamSourceRect(_processor, 0, true, sourceRect);
            _stream0SourceRect = stream0Source;
        }
        var stream0Dest = (0, 0, OutputWidth, OutputHeight);
        if (_stream0DestRect != stream0Dest)
        {
            _videoContext.VideoProcessorSetStreamDestRect(_processor, 0, true,
                new Vortice.RawRect(0, 0, OutputWidth, OutputHeight));
            _stream0DestRect = stream0Dest;
        }
        _lastSetStreamSeconds += Now() - setStreamStartedAt;
        var streams = new List<VideoProcessorStream>
        {
            new()
            {
                Enable = true,
                OutputIndex = 0,
                InputFrameOrField = 0,
                PastFrames = 0,
                FutureFrames = 0,
                InputSurface = inputView,
            },
        };
        ID3D11VideoProcessorInputView? cursorView = null;
        try
        {
            if (_backend == CaptureBackend.DesktopDuplication && !useCpuCursor
                && !_cursorStreamFailed
                && _cursorVisible && _cursorConverted is { } cursor
                && CursorPlacement.InOutputWithSource(_cursorX, _cursorY,
                    cursor.Width, cursor.Height, _sourceSize.Width, _sourceSize.Height,
                    _region, OutputWidth, OutputHeight) is { } placed)
            {
                attemptedCursorStream = true;
                var cursorStartedAt = Now();
                EnsureCursorTexture(cursor);
                _videoDevice.CreateVideoProcessorInputView(
                    _cursorTexture!, _processorEnumerator!,
                    new VideoProcessorInputViewDescription
                    {
                        FourCC = 0,
                        ViewDimension = VideoProcessorInputViewDimension.Texture2D,
                        Texture2D = new Texture2DVideoProcessorInputView
                        {
                            MipSlice = 0,
                            ArraySlice = 0,
                        },
                    }, out cursorView).CheckError();
                _lastCursorSeconds = Now() - cursorStartedAt;
                setStreamStartedAt = Now();
                var stream1Source = (placed.Source.X, placed.Source.Y,
                    placed.Source.X + placed.Source.Width,
                    placed.Source.Y + placed.Source.Height);
                if (_stream1SourceRect != stream1Source)
                {
                    _videoContext.VideoProcessorSetStreamSourceRect(_processor, 1, true,
                        new Vortice.RawRect(stream1Source.Item1, stream1Source.Item2,
                            stream1Source.Item3, stream1Source.Item4));
                    _stream1SourceRect = stream1Source;
                }
                var stream1Dest = (placed.Dest.X, placed.Dest.Y,
                    placed.Dest.X + placed.Dest.Width,
                    placed.Dest.Y + placed.Dest.Height);
                if (_stream1DestRect != stream1Dest)
                {
                    _videoContext.VideoProcessorSetStreamDestRect(_processor, 1, true,
                        new Vortice.RawRect(stream1Dest.Item1, stream1Dest.Item2,
                            stream1Dest.Item3, stream1Dest.Item4));
                    _stream1DestRect = stream1Dest;
                }
                if (!_stream1AlphaSet)
                {
                    _videoContext.VideoProcessorSetStreamAlpha(_processor, 1, true, 1.0f);
                    _stream1AlphaSet = true;
                }
                _lastSetStreamSeconds += Now() - setStreamStartedAt;
                streams.Add(new VideoProcessorStream
                {
                    Enable = true,
                    OutputIndex = 0,
                    InputFrameOrField = 0,
                    PastFrames = 0,
                    FutureFrames = 0,
                    InputSurface = cursorView,
                });
            }
            var (currentTexture, currentView) = _nv12Pool[_nv12Index++ % _nv12Pool.Count];
            _nv12 = currentTexture;
            var bltStartedAt = Now();
            _videoContext.VideoProcessorBlt(
                _processor, currentView, 0, streams.ToArray()).CheckError();
            _lastBltSeconds = Now() - bltStartedAt;
            _maxBltSeconds = Math.Max(_maxBltSeconds, _lastBltSeconds);
        }
        finally
        {
            // 入力ビューの解放は GPU と同期して遅いことがあるので、別のスレッドへ回す
            var disposeStartedAt = Now();
            var views = (inputView, cursorView);
            ThreadPool.QueueUserWorkItem(_ =>
            {
                views.cursorView?.Dispose();
                views.inputView.Dispose();
            });
            _lastDisposeSeconds = Now() - disposeStartedAt;
        }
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
            if (_videoChannel.ReadTcpSendProgress() is { } tcpProgress)
            {
                _flow.ObserveTcpProgress(tcpProgress, time);
            }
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
        var tcpProgress = _videoChannel.ReadTcpSendProgress();
        lock (_gate)
        {
            var now = Now();
            if (tcpProgress is { } progress)
            {
                _flow.ObserveTcpProgress(progress, now);
            }
            var delivery = _flow.Received(presentationTimeMicros, now);
            _bitRate.Delivered(delivery);
            if (delivery.RoundTrip is { } roundTrip)
            {
                _smoothedRoundTrip = VideoStats.SmoothedRoundTrip(_smoothedRoundTrip, roundTrip);
            }
            // ACK が届いたら、待っていたカーソル更新や破棄した直後の最新画面を即座に送る
            var shouldWake = false;
            if (_cursorPacer.IsDirty)
            {
                _cursorPacer.WakeNow(now);
                shouldWake = true;
            }
            if (_hasUnsentCapture)
            {
                _refresh.SendNow(now);
                shouldWake = true;
            }
            if (shouldWake)
            {
                ScheduleRefresh();
            }
        }
    }

    /// 途絶して ACK も TCP 送信進捗も長時間一切進まず、映像接続のリセットが必要か。
    public bool IsStalledForReset()
    {
        var tcpProgress = _videoChannel.ReadTcpSendProgress();
        lock (_gate)
        {
            return !_disposed && _flow.ShouldResetConnection(Now(), tcpProgress);
        }
    }

    /// 定期ログ用の映像状態。ACK の往復時間・ACK を待っている時間・送信待ちの数・TCP 進捗を含める。
    public string DiagnosticSummary()
    {
        var tcpProgress = _videoChannel.ReadTcpSendProgress();
        lock (_gate)
        {
            var now = Now();
            var ackWaitMs = _flow.AckWaitDuration(now) * 1000.0;
            var stallMs = _flow.StallDuration(now) * 1000.0;
            var rttText = _smoothedRoundTrip is { } rtt ? $"{rtt * 1000.0:F0}ms" : "-";
            var baseRttText = _flow.BaseRoundTrip is { } baseRtt ? $"{baseRtt * 1000.0:F0}ms" : "-";
            var lastRttText = _flow.LastRoundTrip is { } lastRtt ? $"{lastRtt * 1000.0:F0}ms" : "-";
            var tcpText = tcpProgress is { } tcp
                ? $" TCP(確認済{tcp.BytesAcked}B/転送中{tcp.BytesInFlight}B/再送{tcp.BytesRetrans}B)"
                : "";
            return $"出力 {_outputCount} 取り込み {_capturedCount} ACK待ち破棄 {_flowDroppedCount} "
                + $"カーソル延期 {_cursorDeferredCount} エンコーダ待ち破棄 {_encoderBusyDroppedCount} "
                + $"ACK待ち {_flow.InFlightCount}枚({ackWaitMs:F0}ms/無進捗{stallMs:F0}ms) "
                + $"RTT {rttText}(直近{lastRttText}/基準{baseRttText}) "
                + $"送信待ち {_videoChannel.PendingSendCount} エンコーダ待ち {_encoder?.PendingCount ?? 0} "
                + $"{_bitRate.Current / 1_000_000.0:F2}Mbps{tcpText}";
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
        // 静止画の再送とカーソルだけの更新の、早いほうの期限で起こす
        var deadline = (_refresh.Deadline, _cursorPacer.Deadline) switch
        {
            ({ } refresh, { } cursor) => Math.Min(refresh, cursor),
            ({ } refresh, null) => refresh,
            (null, { } cursor) => cursor,
            _ => (double?)null,
        };
        if (deadline is { } next)
        {
            var delay = Math.Max(next - Now(), 0);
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
            if (_cursorPacer.Fire(time))
            {
                // カーソルだけの更新。送れない間は破棄やビットレート低下に数えず、短い間隔へ退避する
                if (CanSendFrame(time))
                {
                    var submitted = EncodeCurrent(time, isRefresh: false, isCursorOnly: true);
                    _cursorPacer.Encoded(submitted, time);
                    ScheduleRefresh();
                    return;
                }
                _cursorPacer.Deferred(time);
                _cursorDeferredCount++;
            }
            var canSend = CanSendFrame(time);
            var micros = Math.Max(NowMicros(), _lastPresentationTimeMicros + 1000);
            if (_refresh.Fire(time, canSend, micros))
            {
                if (EncodeCurrent(time, isRefresh: true, refreshMicros: micros))
                {
                    _cursorPacer.Clear();
                }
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
        // 取り込みスレッドが止まってから、使っているものを解放する
        _captureThread?.Join(TimeSpan.FromSeconds(2));
        Log.Write($"映像の内訳: 取り込み {_capturedCount} (時間切れ {_duplicationTimeoutCount}) "
            + $"出力 {_outputCount} レート制限 {_rateSkippedCount} "
            + $"受信確認待ちの破棄 {_flowDroppedCount} カーソル延期 {_cursorDeferredCount} "
            + $"エンコーダ待ちの破棄 {_encoderBusyDroppedCount} "
            + $"変換とエンコードの最長 {_maxEncodeSeconds:F3} 秒 "
            + $"(変換 {_maxConvertSeconds:F3} 入力ビュー {_maxInputViewSeconds:F3} "
            + $"Blt {_maxBltSeconds:F3} 投入 {_maxSubmitSeconds:F3})");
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
        _composedSource?.Dispose();
        _cursorStaging?.Dispose();
        _cursorTexture?.Dispose();
        _duplicationOutput?.Dispose();
        _direct3DDevice = null;
        _sharedSource?.Dispose();
        _captureMutex?.Dispose();
        _encodeMutex?.Dispose();
        if (_ownsEncodeDevice)
        {
            _encodeContext?.Dispose();
            _encodeDevice?.Dispose();
        }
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
