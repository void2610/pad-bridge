using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Threading.Channels;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

public sealed record HostOptions(
    bool LoopbackOnly,
    int Port,
    string HostName,
    HostSettings Settings,
    InputSafetyOptions? Safety = null);

/// iPad からの接続を受け付け、画面を送って操作を受ける。Mac 版の HostServer と同じ振る舞い。
public sealed class HostServer : IDisposable
{
    private static readonly TimeSpan PendingTimeout = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan IdleTimeout = TimeSpan.FromMinutes(15);

    private readonly HostOptions _options;
    private readonly object _gate = new();
    private readonly HashSet<MessageChannel> _pending = [];
    private readonly Channel<Action> _inputQueue = Channel.CreateUnbounded<Action>();
    private readonly InputInjector _injector;
    private readonly DisplaySelection _selection = new();
    private readonly System.Threading.Timer _idleTimer;
    private readonly System.Threading.Timer _statsTimer;
    private readonly System.Threading.Timer _displayTimer;

    private TcpListener? _listener;
    private int? _listeningPort;
    private string? _listenError;
    private IntPtr _powerRequest;
    private bool _sleepPrevented;
    private MessageChannel? _control;
    private MessageChannel? _video;
    private ScreenStreamer? _streamer;
    private string? _clientName;
    private List<DisplayInfo> _displays = [];
    private int _videoFrameRate = PreferredFrameRate.Normal;
    private VideoRegion _videoRegion = VideoRegion.Full;
    private (int Width, int Height) _videoMaxSize;
    private bool _isVideoQualityReduced;
    private string? _clientBuildCommit;
    private InputMode? _inputMode;
    private bool _isScreenLocked;
    private int _displayRefreshGeneration;
    private int _foregroundGeneration;
    private int _streamerGeneration;
    private bool _stopped;

    public event Action? StateChanged;

    public string StatusText
    {
        get
        {
            string? clientName;
            string? displayName;
            int? listeningPort;
            string? listenError;
            lock (_gate)
            {
                clientName = _clientName;
                displayName = ShownDisplay?.Name;
                listeningPort = _listeningPort;
                listenError = _listenError;
            }
            if (clientName is { } name)
            {
                return _video is null ? $"{name} が接続中" : $"{name} が接続中 ({displayName ?? ""})";
            }
            if (listeningPort is { } port)
            {
                // iPad に入力するアドレスが分かるよう、LAN と Tailscale のアドレスとポートを出す
                var endpoints = ReachableEndpoints(port);
                var waiting = endpoints.Count > 0
                    ? $"iPad の接続を待っています ({string.Join(", ", endpoints)})"
                    : $"iPad の接続を待っています (ポート {port})";
                // 既定のポートが開けず別のポートで待っているときは、その理由も出す
                return port != _options.Port && listenError is { } error
                    ? $"{waiting}。ポート {_options.Port} は開けませんでした: {error}"
                    : waiting;
            }
            return listenError is { } reason
                ? $"待ち受けできません: {reason}"
                : "待ち受けを準備しています";
        }
    }

    /// iPad に入力できる「アドレス:ポート」の一覧。トレイのメニューからコピーできる。
    public IReadOnlyList<string> ReachableEndpoints() =>
        ListeningPort is { } port ? ReachableEndpoints(port) : [];

    private IReadOnlyList<string> ReachableEndpoints(int port) =>
        _options.LoopbackOnly
            ? [$"127.0.0.1:{port}"]
            : ReachableAddresses.Endpoints(LocalAddresses.ReadReachable(), port);

    /// 実際に待ち受けているポート    /// 実際に待ち受けているポート。待ち受けていない間は null。
    /// Bonjour にはこのポートを登録する (待ち受けに成功してから)。
    public int? ListeningPort
    {
        get
        {
            lock (_gate)
            {
                return _listeningPort;
            }
        }
    }

    public HostServer(HostOptions options)
    {
        _options = options;
        _injector = new InputInjector(action => _inputQueue.Writer.TryWrite(action), options.Safety);
        _idleTimer = new System.Threading.Timer(_ => ReleaseIdleSession(), null, Timeout.Infinite, Timeout.Infinite);
        _statsTimer = new System.Threading.Timer(_ => SendStats(), null, Timeout.Infinite, Timeout.Infinite);
        _displayTimer = new System.Threading.Timer(_ => RefreshDisplays(), null,
            TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(2));
        _ = InputLoop();
        RefreshDisplays(initial: true);
    }

    private async Task InputLoop()
    {
        await foreach (var action in _inputQueue.Reader.ReadAllAsync())
        {
            try
            {
                action();
            }
            catch (Exception e)
            {
                Log.Write($"入力の処理に失敗しました: {e.Message}");
            }
        }
    }

    private void PostInput(Action action) => _inputQueue.Writer.TryWrite(action);

    public void Start()
    {
        _ = ListenLoop();
    }

    private async Task ListenLoop()
    {
        while (!_stopped)
        {
            var listener = TryListen();
            if (listener is null)
            {
                // どの候補も開けなかった。理由はトレイに出したまま、少し待って試し直す
                StateChanged?.Invoke();
                await Task.Delay(2000);
                continue;
            }
            _listener = listener;
            StateChanged?.Invoke();
            try
            {
                while (!_stopped)
                {
                    var client = await listener.AcceptTcpClientAsync();
                    Accept(client);
                }
            }
            catch (Exception e) when (!_stopped)
            {
                Log.Write($"待ち受けが止まりました: {e.Message}。2 秒後に作り直します");
                lock (_gate)
                {
                    _listeningPort = null;
                    _listenError = e.Message;
                }
                StateChanged?.Invoke();
                await Task.Delay(2000);
            }
            finally
            {
                listener.Stop();
            }
        }
    }

    /// 候補のポートを決まった順に試し、最初に開けたもので待ち受ける。
    /// 既定のポートが OS に予約されていて開けない PC でも、別のポートでつながるようにする。
    private TcpListener? TryListen()
    {
        string? requestedError = null;
        foreach (var port in ListenPorts.Candidates(_options.Port))
        {
            foreach (var address in ListenAddresses())
            {
                var listener = new TcpListener(address, port);
                try
                {
                    if (address == IPAddress.IPv6Any)
                    {
                        // IPv4 と IPv6 の両方で待ち受ける。接続元は PeerAddressPolicy で絞る
                        listener.Server.DualMode = true;
                    }
                    listener.Start();
                    lock (_gate)
                    {
                        _listeningPort = port;
                        _listenError = requestedError;
                    }
                    Log.Write($"ポート {port} で待ち受けています{(_options.LoopbackOnly ? " (ループバックのみ)" : "")}");
                    return listener;
                }
                catch (SocketException e)
                {
                    listener.Stop();
                    if (port == _options.Port && requestedError is null)
                    {
                        requestedError = e.Message;
                    }
                    Log.Write($"ポート {port} ({address}) を開けませんでした: {e.Message}");
                }
            }
        }
        lock (_gate)
        {
            _listeningPort = null;
            _listenError = requestedError;
        }
        return null;
    }

    private IEnumerable<IPAddress> ListenAddresses()
    {
        if (_options.LoopbackOnly)
        {
            yield return IPAddress.Loopback;
            yield break;
        }
        // IPv6 が無効な PC では IPv6Any が開けないので、そのときは IPv4 だけで待ち受ける
        yield return IPAddress.IPv6Any;
        yield return IPAddress.Any;
    }

    private void Accept(TcpClient client)
    {
        var address = (client.Client.RemoteEndPoint as IPEndPoint)?.Address;
        if (address is null || !PeerAddressPolicy.IsAllowed(address, LocalAddresses.Read()))
        {
            Log.Write($"LAN と Tailscale の外からの接続を断りました: {address}");
            client.Close();
            return;
        }
        var channel = new MessageChannel(client);
        channel.Received += OnReceived;
        channel.Closed += OnClosed;
        lock (_gate)
        {
            _pending.Add(channel);
        }
        channel.StartReading();
        // 名乗らない接続は閉じる
        _ = Task.Delay(PendingTimeout).ContinueWith(_ =>
        {
            lock (_gate)
            {
                if (_pending.Remove(channel))
                {
                    channel.Close();
                }
            }
        });
    }

    private void OnReceived(MessageChannel channel, WireMessage wire)
    {
        var startedAt = DateTime.UtcNow;
        lock (_gate)
        {
            if (_stopped)
            {
                return;
            }
            switch (wire)
            {
                case WireMessage.Control control:
                    Handle(channel, control.Message);
                    break;
                case WireMessage.Audio:
                    // マイクと PC の音は Windows 版では扱わない
                    break;
                default:
                    break;
            }
        }
        if (DateTime.UtcNow - startedAt > TimeSpan.FromMilliseconds(500))
        {
            Log.Write($"メッセージの処理に {(DateTime.UtcNow - startedAt).TotalSeconds:F1} 秒かかりました: {wire.GetType().Name}");
        }
    }

    private void Handle(MessageChannel channel, ControlMessage message)
    {
        switch (message)
        {
            case ControlMessage.Hello hello:
                if (hello.Role == ConnectionRole.Control)
                {
                    BeginSession(channel, hello.DeviceName, takeOver: false);
                }
                else
                {
                    BeginVideo(channel, hello.MaxVideoWidth, hello.MaxVideoHeight);
                }
                return;
            case ControlMessage.TakeOver takeOver:
                BeginSession(channel, takeOver.DeviceName, takeOver: true);
                return;
        }

        if (channel == _video)
        {
            if (message is ControlMessage.VideoFrameReceived received)
            {
                _streamer?.ReceivedAcknowledgement(received.PresentationTimeMicros);
            }
            return;
        }
        if (channel != _control)
        {
            return;
        }
        RestartIdleTimer(message);
        switch (message)
        {
            case ControlMessage.MouseMove or ControlMessage.MouseButtonMessage or ControlMessage.Scroll
                or ControlMessage.Key or ControlMessage.InsertText or ControlMessage.DesktopSwipe
                or ControlMessage.ShowDock or ControlMessage.ReleaseHeldInput:
                PostInput(() => _injector.Handle(message));
                break;
            case ControlMessage.RequestKeyFrame:
                _streamer?.RequestKeyFrame();
                break;
            case ControlMessage.VideoRegionMessage region:
                _videoRegion = region.Region;
                _streamer?.SetRegion(region.Region);
                break;
            case ControlMessage.VideoFrameRate frameRate:
                SetFrameRate(frameRate.FrameRate);
                break;
            case ControlMessage.SelectDisplay select:
                SelectDisplay(select.Id, movePointer: true);
                break;
            case ControlMessage.MoveFrontWindow move:
                MoveFrontWindow(move.ToDisplay);
                break;
            case ControlMessage.BuildCommit buildCommit:
                _clientBuildCommit = buildCommit.Commit;
                if (OwnBuildCommit is { } own && own != buildCommit.Commit)
                {
                    Log.Write($"iPad とビルドが異なります (Host {own}, iPad {buildCommit.Commit})");
                }
                break;
            case ControlMessage.VoiceInput or ControlMessage.MacAudio or ControlMessage.MacAudioCodecMessage:
                // マイクと PC の音は Windows 版では扱わない
                break;
            default:
                break;
        }
    }

    private void BeginSession(MessageChannel channel, string deviceName, bool takeOver)
    {
        if (channel == _control)
        {
            return;
        }
        if (_control is not null)
        {
            if (!takeOver && !PeerAddressPolicy.IsSamePeer(channel.RemoteAddress, _control.RemoteAddress))
            {
                // 使用中。名前を先に送らないと iPad に表示されない
                _pending.Add(channel);
                if (_clientName is { } name)
                {
                    channel.Send(new ControlMessage.HostBusyBy(name));
                }
                channel.Send(new ControlMessage.HostBusy());
                return;
            }
            CloseSession();
        }
        _pending.Remove(channel);
        _control = channel;
        _clientName = deviceName;
        _videoFrameRate = PreferredFrameRate.Normal;
        _isVideoQualityReduced = false;
        _videoRegion = VideoRegion.Full;
        _clientBuildCommit = null;
        Log.Write($"{deviceName} が接続しました");
        channel.Send(new ControlMessage.Welcome(_options.HostName, Status()));
        channel.Send(new ControlMessage.VoiceInputState(false));
        if (_selection.Announcement is { } announcement)
        {
            channel.Send(announcement);
        }
        if (_inputMode is { } mode)
        {
            channel.Send(new ControlMessage.MacInputMode(mode));
        }
        if (_isScreenLocked)
        {
            channel.Send(new ControlMessage.MacScreenLocked(true));
        }
        if (OwnBuildCommit is { } commit)
        {
            channel.Send(new ControlMessage.BuildCommit(commit));
        }
        RestartIdleTimer(null);
        StateChanged?.Invoke();
    }

    private void BeginVideo(MessageChannel channel, int maxWidth, int maxHeight)
    {
        if (_control is null || !PeerAddressPolicy.IsSamePeer(channel.RemoteAddress, _control.RemoteAddress))
        {
            channel.Close();
            return;
        }
        StopVideo();
        _pending.Remove(channel);
        _video = channel;
        _videoMaxSize = (Math.Max(maxWidth, 2), Math.Max(maxHeight, 2));
        _isVideoQualityReduced = false;
        channel.Send(new ControlMessage.AcknowledgeVideoFrames());
        _control.Send(new ControlMessage.HostStatusMessage(Status()));
        RestartIdleTimer(null);
        ScheduleStreamer(inherit: null);
        StateChanged?.Invoke();
    }

    // CanRelayMicrophone を false で送ると、iPad は「システムオーディオの録音を
    // 許可してください」という警告を出し続ける。Windows にはその許可の仕組みがないので true にする
    private HostStatus Status() => new(
        CanCaptureScreen: true,
        CanControlInput: true,
        CanRelayMicrophone: true,
        TypelessCannotReadPadMicrophone: false,
        TypelessUsesOtherMicrophone: false,
        AcceptsOpusMicrophone: false,
        Platform: "windows");

    private static string? OwnBuildCommit
    {
        get
        {
            var version = typeof(HostServer).Assembly
                .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
            return string.IsNullOrEmpty(version) || version == "unknown" || version.Contains('$')
                ? null
                : version;
        }
    }

    private DisplayInfo? ShownDisplay =>
        _selection.ShownId is { } id ? _displays.FirstOrDefault(display => display.Id == id) : null;

    // キャプチャとエンコーダの作成は時間がかかるので、ロックの外で行う (その間も入力を受ける)
    private void ScheduleStreamer((bool IsAcknowledged, int BitRate, double? RoundTrip)? inherit)
    {
        var generation = ++_streamerGeneration;
        var old = _streamer;
        _streamer = null;
        var video = _video;
        var display = ShownDisplay;
        var maxSize = _videoMaxSize;
        var frameRate = _videoFrameRate;
        var region = _videoRegion;
        _ = Task.Run(() =>
        {
            old?.Dispose();
            if (video is null)
            {
                return;
            }
            if (display is null)
            {
                Log.Write("表示するディスプレイがありません");
                lock (_gate)
                {
                    if (generation == _streamerGeneration)
                    {
                        StopVideo();
                    }
                }
                return;
            }
            ScreenStreamer? streamer = null;
            try
            {
                streamer = new ScreenStreamer(video, display, maxSize.Width, maxSize.Height,
                    frameRate, region,
                    inherit?.IsAcknowledged ?? false, inherit?.BitRate, inherit?.RoundTrip,
                    isReduced => _ = Task.Run(() =>
                    {
                        lock (_gate)
                        {
                            if (_isVideoQualityReduced == isReduced)
                            {
                                return;
                            }
                            _isVideoQualityReduced = isReduced;
                            _control?.Send(new ControlMessage.VideoQuality(isReduced));
                        }
                    }));
                var created = streamer;
                streamer.Failed += exception =>
                {
                    Log.Write($"映像を続けられませんでした: {exception.Message}");
                    _ = Task.Run(() =>
                    {
                        lock (_gate)
                        {
                            if (_streamer == created)
                            {
                                StopVideo();
                            }
                        }
                    });
                };
                streamer.Start();
                lock (_gate)
                {
                    if (generation == _streamerGeneration && _video == video && !_stopped)
                    {
                        _streamer = streamer;
                        SetSleepPrevention(true);
                        _statsTimer.Change(TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(2));
                        return;
                    }
                }
                streamer.Dispose();
            }
            catch (Exception e)
            {
                Log.Write($"映像を開始できませんでした: {e.Message}");
                streamer?.Dispose();
                lock (_gate)
                {
                    if (generation == _streamerGeneration)
                    {
                        StopVideo();
                    }
                }
            }
        });
    }

    private void RestartStreamer()
    {
        if (_video is null)
        {
            return;
        }
        var inherit = _streamer is { } streamer
            ? (streamer.IsAcknowledged, streamer.CurrentBitRate, streamer.SmoothedRoundTrip)
            : ((bool, int, double?)?)null;
        ScheduleStreamer(inherit);
    }

    private void StopVideo()
    {
        _streamerGeneration++;
        _statsTimer.Change(Timeout.Infinite, Timeout.Infinite);
        var streamer = _streamer;
        _streamer = null;
        if (streamer is not null)
        {
            _ = Task.Run(streamer.Dispose);
        }
        SetSleepPrevention(false);
        var video = _video;
        _video = null;
        video?.Close();
        RestartIdleTimer(null);
    }

    private void CloseSession()
    {
        StopVideo();
        var control = _control;
        _control = null;
        _clientName = null;
        control?.Close();
        PostInput(() => _injector.ReleaseAll());
        RestartIdleTimer(null);
        StateChanged?.Invoke();
    }

    private void OnClosed(MessageChannel channel)
    {
        lock (_gate)
        {
            _pending.Remove(channel);
            if (channel == _control)
            {
                Log.Write("iPad との接続が切れました");
                CloseSession();
            }
            else if (channel == _video)
            {
                StopVideo();
                StateChanged?.Invoke();
            }
        }
    }

    // 映像が来ていない間だけ、無操作の切断を数える
    private void RestartIdleTimer(ControlMessage? message)
    {
        if (message is ControlMessage.Hello or ControlMessage.TakeOver
            or ControlMessage.VideoFrameReceived)
        {
            return;
        }
        if (_control is not null && _video is null && !_stopped)
        {
            _idleTimer.Change(IdleTimeout, Timeout.InfiniteTimeSpan);
        }
        else
        {
            _idleTimer.Change(Timeout.Infinite, Timeout.Infinite);
        }
    }

    private void ReleaseIdleSession()
    {
        lock (_gate)
        {
            if (_control is not { } control || _video is not null)
            {
                return;
            }
            Log.Write("15 分操作がなかったので接続を切ります");
            control.Send(new ControlMessage.SessionIdleTimeout());
            _ = Task.Delay(100).ContinueWith(_ =>
            {
                lock (_gate)
                {
                    if (_control == control)
                    {
                        CloseSession();
                    }
                }
            });
        }
    }

    private bool _loggedStats;

    private void SendStats()
    {
        lock (_gate)
        {
            if (_control is not null && _streamer?.Stats(_videoFrameRate) is { } stats)
            {
                if (!_loggedStats)
                {
                    _loggedStats = true;
                    Log.Write($"映像の状態を送ります: {stats.Codec} {stats.Width}x{stats.Height} {stats.BitRate}bps RTT {stats.RoundTripMillis}ms");
                }
                _control.Send(new ControlMessage.VideoStatsMessage(stats));
            }
        }
    }

    private void SetFrameRate(int requested)
    {
        var frameRate = PreferredFrameRate.Clamp(requested);
        if (frameRate == _videoFrameRate)
        {
            return;
        }
        _videoFrameRate = frameRate;
        RestartStreamer();
    }

    private void SelectDisplay(uint id, bool movePointer)
    {
        switch (_selection.SwitchTo(id))
        {
            case DisplaySelection.Switch.Missing:
                if (_selection.Announcement is { } announcement)
                {
                    _control?.Send(announcement);
                }
                return;
            case DisplaySelection.Switch.AlreadyShown:
                // すでに表示中でも、選んだことは覚える (外れている別のディスプレイへ戻らないように)
                _options.Settings.PreferredDisplayId = id;
                _options.Settings.Save();
                if (_selection.Announcement is { } shown)
                {
                    _control?.Send(shown);
                }
                return;
            case DisplaySelection.Switch.Switched:
                _options.Settings.PreferredDisplayId = id;
                _options.Settings.Save();
                ApplyShownDisplay(movePointer);
                if (_selection.Announcement is { } switched)
                {
                    _control?.Send(switched);
                }
                RestartStreamer();
                StateChanged?.Invoke();
                return;
        }
    }

    private void ApplyShownDisplay(bool movePointer)
    {
        _videoRegion = VideoRegion.Full;
        var display = ShownDisplay;
        PostInput(() =>
        {
            _injector.SetDisplay(display);
            if (movePointer)
            {
                _injector.MoveToDisplayCenter();
            }
        });
    }

    private void MoveFrontWindow(uint toDisplay)
    {
        // 安全装置: ログだけの確認では SetWindowPos に渡さず、対象プロセスを限る確認では
        // 前面のウィンドウが対象のものでなければ捨てて以後の入力を止める
        if (_options.Safety?.LogOnly == true)
        {
            Log.Write($"入力(ログのみ): 最前面のウィンドウをディスプレイ {toDisplay} へ移動");
            return;
        }
        if (_options.Safety?.OnlyProcessId is { } target)
        {
            var foreground = NativeMethods.GetForegroundWindow();
            uint foregroundProcessId = 0;
            if (foreground != IntPtr.Zero)
            {
                NativeMethods.GetWindowThreadProcessId(foreground, out foregroundProcessId);
            }
            if ((int)foregroundProcessId != target)
            {
                PostInput(() => _injector.StopForSafety(
                    $"最前面のウィンドウが対象プロセス ({target}) のものではありません"));
                return;
            }
        }
        if (!_selection.Contains(toDisplay))
        {
            if (_selection.Announcement is { } announcement)
            {
                _control?.Send(announcement);
            }
            return;
        }
        var destination = _displays.First(display => display.Id == toDisplay);
        var window = NativeMethods.GetForegroundWindow();
        if (window == IntPtr.Zero || window == NativeMethods.GetDesktopWindow()
            || window == NativeMethods.GetShellWindow() || !NativeMethods.GetWindowRect(window, out var rect))
        {
            return;
        }
        var windowRect = new DisplayRect(rect.Left, rect.Top, rect.Width, rect.Height);
        var bounds = _displays.Where(display => !display.IsMirror)
            .ToDictionary(display => display.Id, display => display.Bounds);
        var sourceId = RemoteDisplays.Showing(windowRect, bounds);
        if (sourceId == toDisplay)
        {
            SelectDisplay(toDisplay, movePointer: true);
            return;
        }
        var source = sourceId is { } id
            ? _displays.First(display => display.Id == id)
            : _displays.First(display => display.IsMain);
        var moved = RemoteDisplays.Moved(windowRect, source.WorkArea, destination.WorkArea);
        // 相手が固まっていても Host が止まらないよう、非同期で動かす
        NativeMethods.SetWindowPos(window, IntPtr.Zero, (int)moved.X, (int)moved.Y,
            (int)moved.Width, (int)moved.Height,
            NativeMethods.SwpNoZOrder | NativeMethods.SwpNoActivate | NativeMethods.SwpAsyncWindowPos);
        // 非同期なので、移り終わった頃に確かめて表示を切り替える
        _ = Task.Delay(300).ContinueWith(_ =>
        {
            lock (_gate)
            {
                if (_stopped || _control is null)
                {
                    return;
                }
                if (NativeMethods.GetWindowRect(window, out var after)
                    && RemoteDisplays.Showing(
                        new DisplayRect(after.Left, after.Top, after.Width, after.Height), bounds)
                    == toDisplay)
                {
                    SelectDisplay(toDisplay, movePointer: true);
                }
            }
        });
    }

    /// ディスプレイ構成を読み直す。変わったら iPad に知らせ、必要ならキャプチャを作り直す。
    public void RefreshDisplays(bool initial = false)
    {
        // 読み取りはロックの外で行う (時間がかかっても入力や映像を止めない)
        var startedAt = DateTime.UtcNow;
        var displays = DisplayCatalog.Read();
        if (DateTime.UtcNow - startedAt > TimeSpan.FromMilliseconds(500))
        {
            Log.Write($"ディスプレイの読み取りに {(DateTime.UtcNow - startedAt).TotalSeconds:F1} 秒かかりました");
        }
        lock (_gate)
        {
            if (_stopped)
            {
                return;
            }
            var previousShown = ShownDisplay;
            var signature = string.Join(";", displays.Select(d =>
                $"{d.Id}:{d.Bounds.X},{d.Bounds.Y},{d.Bounds.Width}x{d.Bounds.Height}:{d.IsMain}:{d.IsMirror}:{d.Name}"));
            var previousSignature = string.Join(";", _displays.Select(d =>
                $"{d.Id}:{d.Bounds.X},{d.Bounds.Y},{d.Bounds.Width}x{d.Bounds.Height}:{d.IsMain}:{d.IsMirror}:{d.Name}"));
            _displays = displays;
            var list = RemoteDisplays.List(displays.Select(display => new RemoteDisplays.Source(
                display.Id, display.Name, display.Bounds, display.IsMain, display.IsMirror)).ToList());
            var update = _selection.UpdateList(list, _options.Settings.PreferredDisplayId);
            if (initial)
            {
                PostInput(() => _injector.SetDisplay(ShownDisplay));
                return;
            }
            if (signature == previousSignature && !update.NeedsAnnouncement)
            {
                return;
            }
            if (update.IsShownChanged)
            {
                ApplyShownDisplay(movePointer: false);
            }
            else
            {
                var shown = ShownDisplay;
                PostInput(() => _injector.SetDisplay(shown));
            }
            if (update.NeedsAnnouncement && _selection.Announcement is { } announcement)
            {
                _control?.Send(announcement);
            }
            var shownNow = ShownDisplay;
            if (_streamer is not null && (update.IsShownChanged
                || previousShown?.Bounds != shownNow?.Bounds
                || previousShown?.Id != shownNow?.Id))
            {
                RestartStreamer();
            }
            StateChanged?.Invoke();
        }
    }

    /// 画面構成が変わった通知。少し待ってから読み直す。
    public void DisplaysMayHaveChanged()
    {
        var generation = Interlocked.Increment(ref _displayRefreshGeneration);
        _ = Task.Delay(500).ContinueWith(_ =>
        {
            if (Volatile.Read(ref _displayRefreshGeneration) == generation)
            {
                RefreshDisplays();
            }
        });
    }

    /// 最前面のウィンドウが別のディスプレイに移ったら、表示も追従する (ポインタは動かさない)。
    public void ForegroundWindowChanged()
    {
        var generation = Interlocked.Increment(ref _foregroundGeneration);
        _ = Task.Delay(300).ContinueWith(_ =>
        {
            if (Volatile.Read(ref _foregroundGeneration) != generation)
            {
                return;
            }
            lock (_gate)
            {
                if (_control is null || _video is null || !_selection.HasMultipleDisplays)
                {
                    return;
                }
                var window = NativeMethods.GetForegroundWindow();
                if (window == IntPtr.Zero || !NativeMethods.GetWindowRect(window, out var rect))
                {
                    return;
                }
                var bounds = _displays.Where(display => !display.IsMirror)
                    .ToDictionary(display => display.Id, display => display.Bounds);
                var showing = RemoteDisplays.Showing(
                    new DisplayRect(rect.Left, rect.Top, rect.Width, rect.Height), bounds);
                if (showing is { } id && id != _selection.ShownId && _selection.SwitchTo(id)
                    == DisplaySelection.Switch.Switched)
                {
                    ApplyShownDisplay(movePointer: false);
                    if (_selection.Announcement is { } announcement)
                    {
                        _control.Send(announcement);
                    }
                    RestartStreamer();
                    StateChanged?.Invoke();
                }
            }
        });
    }

    public void SetScreenLocked(bool isLocked)
    {
        lock (_gate)
        {
            if (_isScreenLocked == isLocked)
            {
                return;
            }
            _isScreenLocked = isLocked;
            _control?.Send(new ControlMessage.MacScreenLocked(isLocked));
            if (!isLocked)
            {
                RestartStreamer();
            }
        }
    }

    public void SetInputMode(InputMode mode)
    {
        lock (_gate)
        {
            if (_inputMode == mode)
            {
                return;
            }
            _inputMode = mode;
            PostInput(() => _injector.KnownImeOpen = mode == InputMode.Kana);
            _control?.Send(new ControlMessage.MacInputMode(mode));
        }
    }

    /// 映像を送っている間、画面とシステムがスリープしないようにする。
    /// Power Request はプロセス全体の状態なので、どのスレッドからでも確実に解除できる。
    private void SetSleepPrevention(bool enabled)
    {
        lock (_gate)
        {
            if (_sleepPrevented == enabled)
            {
                return;
            }
            if (_powerRequest == IntPtr.Zero)
            {
                var context = new NativeMethods.ReasonContext
                {
                    Version = 0,
                    Flags = NativeMethods.PowerRequestContextSimpleString,
                    SimpleReasonString = "PadBridge の映像を送っています",
                };
                _powerRequest = NativeMethods.PowerCreateRequest(ref context);
                if (_powerRequest == IntPtr.Zero || _powerRequest == new IntPtr(-1))
                {
                    _powerRequest = IntPtr.Zero;
                    Log.Write("スリープ防止を作れませんでした");
                    return;
                }
            }
            if (enabled)
            {
                NativeMethods.PowerSetRequest(_powerRequest, NativeMethods.PowerRequestDisplayRequired);
                NativeMethods.PowerSetRequest(_powerRequest, NativeMethods.PowerRequestSystemRequired);
            }
            else
            {
                NativeMethods.PowerClearRequest(_powerRequest, NativeMethods.PowerRequestDisplayRequired);
                NativeMethods.PowerClearRequest(_powerRequest, NativeMethods.PowerRequestSystemRequired);
            }
            _sleepPrevented = enabled;
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_stopped)
            {
                return;
            }
            _stopped = true;
            CloseSession();
            foreach (var channel in _pending.ToList())
            {
                channel.Close();
            }
            _pending.Clear();
        }
        SetSleepPrevention(false);
        if (_powerRequest != IntPtr.Zero)
        {
            NativeMethods.CloseHandle(_powerRequest);
            _powerRequest = IntPtr.Zero;
        }
        _listener?.Stop();
        _idleTimer.Dispose();
        _statsTimer.Dispose();
        _displayTimer.Dispose();
        _inputQueue.Writer.TryComplete();
    }
}
