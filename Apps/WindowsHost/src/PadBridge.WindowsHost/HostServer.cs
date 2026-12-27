using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Collections.Concurrent;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

public sealed record HostOptions(
    bool LoopbackOnly,
    int Port,
    string HostName,
    HostSettings Settings,
    InputSafetyOptions? Safety = null,
    CaptureBackend Backend = CaptureBackend.GraphicsCapture,
    DesktopFollower? Desktop = null,
    TailscaleVerifier? Verifier = null,
    bool ExactPort = false)
{
    /// サービスの実行プロセスとして動いているか。接続元を Tailscale の相手だけに絞る。
    public bool IsServiceAgent => Verifier is not null;
}

/// iPad からの接続を受け付け、画面を送って操作を受ける。Mac 版の HostServer と同じ振る舞い。
public sealed class HostServer : IDisposable
{
    private static readonly TimeSpan PendingTimeout = TimeSpan.FromSeconds(10);
    private static readonly TimeSpan IdleTimeout = TimeSpan.FromMinutes(15);

    private readonly HostOptions _options;
    private readonly object _gate = new();
    private readonly HashSet<MessageChannel> _pending = [];
    // 名乗る前の接続と、接続元の確かめの同時数に上限を付ける
    private readonly ConnectionGate _connectionGate = new(maxPending: 8, maxVerifying: 4);
    private readonly BlockingCollection<(Action Action, bool IsInput)> _inputQueue = new();
    private readonly InputTelemetry _inputTelemetry = new();
    private readonly VideoSessionCarryover _videoCarryover = new();
    private readonly InputInjector _injector;
    private readonly DisplaySelection _selection = new();
    private readonly System.Threading.Timer _idleTimer;
    private readonly System.Threading.Timer _statsTimer;
    private readonly System.Threading.Timer _displayTimer;

    private List<TcpListener> _listeners = [];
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
    private DesktopKind _desktopKind = DesktopKind.Default;
    private bool _videoSuspendedForLock;
    private string _listenAddressSignature = "";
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

    private IReadOnlyList<string> ReachableEndpoints(int port)
    {
        if (_options.LoopbackOnly)
        {
            return [$"127.0.0.1:{port}"];
        }
        if (_options.IsServiceAgent)
        {
            return LocalAddresses.ReadTailscale()
                .Where(address => address.AddressFamily == AddressFamily.InterNetwork)
                .Select(address => $"{address}:{port}")
                .ToList();
        }
        return ReachableAddresses.Endpoints(LocalAddresses.ReadReachable(), port);
    }

    /// 実際に待ち受けているポート。待ち受けていない間は null。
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
        _desktopKind = options.Desktop?.Current ?? DesktopKind.Default;
        _isScreenLocked = _desktopKind == DesktopKind.Blocked;
        _injector = new InputInjector(action => PostInput(action), options.Safety,
            options.Desktop is null ? null : () => _desktopKind, _inputTelemetry);
        _idleTimer = new System.Threading.Timer(_ => ReleaseIdleSession(), null, Timeout.Infinite, Timeout.Infinite);
        _statsTimer = new System.Threading.Timer(_ => SendStats(), null, Timeout.Infinite, Timeout.Infinite);
        _displayTimer = new System.Threading.Timer(_ => RefreshDisplays(), null,
            TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(2));
        // 入力は専用スレッドで送る。入力デスクトップへ付けたスレッドを共有プールへ戻さないため
        new Thread(InputLoop) { IsBackground = true, Name = "PadBridge.Input" }.Start();
        if (options.Desktop is { } desktop)
        {
            desktop.Changed += OnDesktopChanged;
        }
        RefreshDisplays(initial: true);
    }

    private void InputLoop()
    {
        foreach (var (action, isInput) in _inputQueue.GetConsumingEnumerable())
        {
            try
            {
                if (_options.Desktop is { } desktop)
                {
                    // 送る直前に今の入力デスクトップへ付け、種類を確かめる。
                    // ロック画面・サインイン画面へは入力を渡さない
                    var kind = desktop.AttachCurrentThread();
                    lock (_gate)
                    {
                        _desktopKind = kind;
                    }
                    if (isInput && kind == DesktopKind.Blocked)
                    {
                        _inputTelemetry.RecordDropped(InputDropReason.ScreenLocked);
                        continue;
                    }
                }
                action();
            }
            catch (Exception e)
            {
                Log.Write($"入力の処理に失敗しました: {e.Message}");
            }
        }
    }

    private void PostInput(Action action, bool isInput = true)
    {
        try
        {
            _inputQueue.Add((action, isInput));
        }
        catch (InvalidOperationException)
        {
            // 終了処理中
            if (isInput)
            {
                _inputTelemetry.RecordDropped(InputDropReason.ShuttingDown);
            }
        }
    }

    public void Start()
    {
        _ = ListenLoop();
    }

    private async Task ListenLoop()
    {
        while (!_stopped)
        {
            var listeners = TryListen();
            if (listeners.Count == 0)
            {
                // 開けなかった。理由は状態に出したまま、少し待って試し直す
                StateChanged?.Invoke();
                await Task.Delay(2000);
                continue;
            }
            _listeners = listeners;
            StateChanged?.Invoke();
            using var generation = new CancellationTokenSource();
            var acceptTasks = listeners.Select(listener => AcceptLoop(listener, generation.Token)).ToList();
            try
            {
                // Tailscale のアドレスが変わったら待ち受けを作り直す (接続中の相手は切らない)
                while (!_stopped && acceptTasks.All(task => !task.IsCompleted))
                {
                    await Task.Delay(5000);
                    if (_options.IsServiceAgent
                        && AddressSignature(ListenAddresses()) != _listenAddressSignature)
                    {
                        Log.Write("Tailscale のアドレスが変わったので待ち受けを作り直します");
                        break;
                    }
                }
                var faulted = acceptTasks.FirstOrDefault(task => task.IsFaulted);
                if (faulted is not null && !_stopped)
                {
                    Log.Write($"待ち受けが止まりました: {faulted.Exception?.InnerException?.Message}。作り直します");
                    lock (_gate)
                    {
                        _listeningPort = null;
                        _listenError = faulted.Exception?.InnerException?.Message;
                    }
                    StateChanged?.Invoke();
                    await Task.Delay(2000);
                }
            }
            finally
            {
                generation.Cancel();
                foreach (var listener in listeners)
                {
                    listener.Stop();
                }
            }
        }
    }

    private async Task AcceptLoop(TcpListener listener, CancellationToken cancellation)
    {
        while (!_stopped)
        {
            var client = await listener.AcceptTcpClientAsync(cancellation);
            _ = AcceptAsync(client);
        }
    }

    private static string AddressSignature(IEnumerable<IPAddress> addresses) =>
        string.Join(",", addresses.Select(address => address.ToString()).Order());

    /// 候補のポートを決まった順に試し、最初に開けたもので待ち受ける。
    /// 既定のポートが OS に予約されていて開けない PC でも、別のポートでつながるようにする。
    /// サービスの実行プロセスでは、設定のポートで Tailscale のアドレスだけを待ち受ける。
    private List<TcpListener> TryListen()
    {
        string? requestedError = null;
        var addresses = ListenAddresses();
        _listenAddressSignature = AddressSignature(addresses);
        if (addresses.Count == 0)
        {
            lock (_gate)
            {
                _listeningPort = null;
                _listenError = "Tailscale のアドレスがありません";
            }
            return [];
        }
        var ports = _options.ExactPort
            ? [_options.Port]
            : ListenPorts.Candidates(_options.Port);
        foreach (var port in ports)
        {
            var started = new List<TcpListener>();
            foreach (var address in addresses)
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
                    started.Add(listener);
                    if (!_options.IsServiceAgent)
                    {
                        // 単体起動は 1 つ開ければよい (IPv6 両対応か IPv4)
                        break;
                    }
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
            if (started.Count > 0)
            {
                lock (_gate)
                {
                    _listeningPort = port;
                    _listenError = requestedError;
                }
                Log.Write($"ポート {port} で待ち受けています"
                    + $"{(_options.LoopbackOnly ? " (ループバックのみ)" : "")}"
                    + $"{(_options.IsServiceAgent ? " (Tailscale のみ)" : "")}");
                return started;
            }
        }
        lock (_gate)
        {
            _listeningPort = null;
            _listenError = requestedError;
        }
        return [];
    }

    private List<IPAddress> ListenAddresses()
    {
        if (_options.LoopbackOnly)
        {
            return [IPAddress.Loopback];
        }
        if (_options.IsServiceAgent)
        {
            // LAN には開かない。つながった相手が UAC の「はい」を押せるため
            return LocalAddresses.ReadTailscale();
        }
        // IPv6 が無効な PC では IPv6Any が開けないので、そのときは IPv4 だけで待ち受ける
        return [IPAddress.IPv6Any, IPAddress.Any];
    }

    private async Task AcceptAsync(TcpClient client)
    {
        var pendingEntered = false;
        MessageChannel? channel = null;
        try
        {
            var address = (client.Client.RemoteEndPoint as IPEndPoint)?.Address;
            if (address is null)
            {
                client.Close();
                return;
            }
            if (_options.Verifier is { } verifier)
            {
                if (!_connectionGate.TryEnterVerifying())
                {
                    Log.Write($"確かめ中の接続が多いので断りました: {address}");
                    client.Close();
                    return;
                }
                ServicePeerPolicy.Decision decision;
                try
                {
                    decision = await verifier.VerifyAsync(address);
                }
                finally
                {
                    _connectionGate.ExitVerifying();
                }
                if (!ServicePeerPolicy.IsAllowed(decision) || _stopped)
                {
                    Log.Write($"接続を断りました: {address} ({decision})");
                    client.Close();
                    return;
                }
                Log.Write($"接続を許可しました: {address} ({decision})");
            }
            else if (!PeerAddressPolicy.IsAllowed(address, LocalAddresses.Read()))
            {
                Log.Write($"LAN と Tailscale の外からの接続を断りました: {address}");
                client.Close();
                return;
            }
            if (!_connectionGate.TryEnterPending())
            {
                Log.Write($"名乗る前の接続が多いので断りました: {address}");
                client.Close();
                return;
            }
            pendingEntered = true;
            channel = new MessageChannel(client);
            channel.Received += OnReceived;
            channel.Closed += OnClosed;
            lock (_gate)
            {
                _pending.Add(channel);
            }
            // 一覧に入ったあとは、閉じるときに RemovePending が上限の数を戻す
            pendingEntered = false;
            channel.StartReading();
            // 名乗らない接続は閉じる
            var pendingChannel = channel;
            _ = Task.Delay(PendingTimeout).ContinueWith(_ =>
            {
                lock (_gate)
                {
                    if (RemovePending(pendingChannel))
                    {
                        pendingChannel.Close();
                    }
                }
            });
        }
        catch (Exception e)
        {
            // 確かめられなかった相手は、どの例外でも断って閉じる。接続を残さない
            Log.Write($"接続の受け付けに失敗したので断りました: {e.Message}");
            if (pendingEntered)
            {
                _connectionGate.ExitPending();
            }
            if (channel is not null)
            {
                lock (_gate)
                {
                    RemovePending(channel);
                }
                channel.Close();
            }
            client.Close();
        }
    }

    /// 名乗る前の接続の一覧から外す。外せたら上限の数も戻す。_gate の中で呼ぶ。
    private bool RemovePending(MessageChannel channel)
    {
        if (!_pending.Remove(channel))
        {
            return false;
        }
        _connectionGate.ExitPending();
        return true;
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
                if (InputTelemetry.KindOf(message) is { } inputKind)
                {
                    _inputTelemetry.RecordReceived(inputKind);
                }
                // ロック画面・サインイン画面へは入力を渡さない (入力スレッドでも直前に確かめる)
                if (_desktopKind != DesktopKind.Blocked)
                {
                    PostInput(() => _injector.Handle(message));
                }
                else
                {
                    _inputTelemetry.RecordDropped(InputDropReason.ScreenLocked);
                }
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
                // 配布済みアプリは不一致の BuildCommit を受けると操作画面の上に警告を出し続けるため、
                // 相手から同じコミットが届いたときだけ送り返し、違うときはログだけを残す
                if (OwnBuildCommit is { } own)
                {
                    if (BuildCommitPolicy.ShouldSendReply(own, buildCommit.Commit))
                    {
                        channel.Send(new ControlMessage.BuildCommit(own));
                    }
                    else if (own != buildCommit.Commit)
                    {
                        Log.Write($"iPad とビルドが異なります (Host {own}, iPad {buildCommit.Commit})");
                    }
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
        RemovePending(channel);
        _videoCarryover.BeginControlSession();
        _control = channel;
        _clientName = deviceName;
        _videoFrameRate = PreferredFrameRate.Normal;
        _isVideoQualityReduced = false;
        _videoRegion = VideoRegion.Full;
        _clientBuildCommit = null;
        _inputTelemetry.Reset();
        _statsTickCount = 0;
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
        // BuildCommit はここでは送らない (相手から同じコミットが届いたときだけ送り返す)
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
        RemovePending(channel);
        _video = channel;
        _videoMaxSize = (Math.Max(maxWidth, 2), Math.Max(maxHeight, 2));
        _isVideoQualityReduced = false;
        channel.Send(new ControlMessage.AcknowledgeVideoFrames());
        _control.Send(new ControlMessage.HostStatusMessage(Status()));
        RestartIdleTimer(null);
        if (_desktopKind == DesktopKind.Blocked)
        {
            // ロック中は映像を始めない。戻ったら ResumeFromLock で始める
            _videoSuspendedForLock = true;
        }
        else
        {
            // 同じ操作用の接続の間は、前の映像接続から ACK 対応の事実・ビットレート・RTT を引き継ぐ
            ScheduleStreamer(_videoCarryover.ForSession(_videoCarryover.CurrentSessionId));
        }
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

    private static string? OwnBuildCommit =>
        BuildCommitPolicy.Known(typeof(HostServer).Assembly
            .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion);

    private DisplayInfo? ShownDisplay =>
        _selection.ShownId is { } id ? _displays.FirstOrDefault(display => display.Id == id) : null;

    // キャプチャとエンコーダの作成は時間がかかるので、ロックの外で行う (その間も入力を受ける)
    private void ScheduleStreamer(VideoStreamState? inherit)
    {
        if (_desktopKind == DesktopKind.Blocked)
        {
            _videoSuspendedForLock = _video is not null;
            return;
        }
        var generation = ++_streamerGeneration;
        var sessionId = _videoCarryover.CurrentSessionId;
        var isRealCapture = _options.Backend != CaptureBackend.Synthetic;
        if (DisplayWakePolicy.ShouldWake(_desktopKind, _options.Safety, isRealCapture))
        {
            // PowerSetRequest は消えないようにするだけで消えた画面を点けないため、
            // 映像開始時に 0 移動のマウス入力で画面を起こす (入力スレッド側でも直前にロック判定を行う)
            PostInput(() => _injector.WakeDisplay(), isInput: false);
        }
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
                    }),
                    _options.Backend,
                    _options.Desktop is { } desktop ? desktop.AttachCurrentThread : null);
                var created = streamer;
                streamer.Failed += exception =>
                {
                    Log.Write($"映像を続けられませんでした: {exception}");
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
                    if (generation == _streamerGeneration && _video == video
                        && sessionId == _videoCarryover.CurrentSessionId && !_stopped)
                    {
                        _streamer = streamer;
                        if (_isVideoQualityReduced != streamer.IsQualityReduced)
                        {
                            _isVideoQualityReduced = streamer.IsQualityReduced;
                            _control?.Send(new ControlMessage.VideoQuality(_isVideoQualityReduced));
                        }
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

    private void SaveVideoCarryover(ScreenStreamer? streamer)
    {
        if (streamer is not null && _control is not null)
        {
            _videoCarryover.Save(_videoCarryover.CurrentSessionId,
                new VideoStreamState(streamer.IsAcknowledged, streamer.CurrentBitRate, streamer.SmoothedRoundTrip));
        }
    }

    private void RestartStreamer()
    {
        if (_video is null)
        {
            return;
        }
        SaveVideoCarryover(_streamer);
        ScheduleStreamer(_videoCarryover.ForSession(_videoCarryover.CurrentSessionId));
    }

    private void StopVideo(bool abort = false)
    {
        _videoSuspendedForLock = false;
        _streamerGeneration++;
        _statsTimer.Change(Timeout.Infinite, Timeout.Infinite);
        var streamer = _streamer;
        _streamer = null;
        SaveVideoCarryover(streamer);
        if (streamer is not null)
        {
            _ = Task.Run(streamer.Dispose);
        }
        SetSleepPrevention(false);
        var video = _video;
        _video = null;
        if (abort)
        {
            video?.Abort();
        }
        else
        {
            video?.Close();
        }
        RestartIdleTimer(null);
    }

    private void CloseSession()
    {
        if (_control is not null)
        {
            Log.Write($"切断時の入力集計: {_inputTelemetry.FormatSummary()}");
        }
        StopVideo();
        // 操作セッションが終わるので、次の端末や新しい操作接続へ映像状態を引き継がない
        _videoCarryover.EndControlSession();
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
            RemovePending(channel);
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
    private int _statsTickCount;

    private void SendStats()
    {
        lock (_gate)
        {
            if (_streamer is { } streamer && streamer.IsStalledForReset())
            {
                Log.Write($"映像の受信確認が長時間届かないため映像用の接続をリセットします: "
                    + $"{streamer.DiagnosticSummary()} / {_inputTelemetry.FormatSummary()}");
                StopVideo(abort: true);
                StateChanged?.Invoke();
                return;
            }
            if (_control is not null && _streamer?.Stats(_videoFrameRate) is { } stats)
            {
                if (!_loggedStats)
                {
                    _loggedStats = true;
                    Log.Write($"映像の状態を送ります: {stats.Codec} {stats.Width}x{stats.Height} {stats.BitRate}bps RTT {stats.RoundTripMillis}ms");
                }
                if (++_statsTickCount == 1 || _statsTickCount % 5 == 0)
                {
                    Log.Write($"定期状態: {_streamer.DiagnosticSummary()} / {_inputTelemetry.FormatSummary()}");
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
        PostInput(() => _injector.SetDisplay(display), isInput: false);
        if (movePointer && _desktopKind == DesktopKind.Default)
        {
            PostInput(() => _injector.MoveToDisplayCenter());
        }
    }

    private void MoveFrontWindow(uint toDisplay)
    {
        // UAC の確認画面やロック画面のウィンドウは動かさない
        if (_desktopKind != DesktopKind.Default)
        {
            return;
        }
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
                PostInput(() => _injector.SetDisplay(ShownDisplay), isInput: false);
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
                PostInput(() => _injector.SetDisplay(shown), isInput: false);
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
                if (_control is null || _video is null || !_selection.HasMultipleDisplays
                    || _desktopKind != DesktopKind.Default)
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

    /// 入力デスクトップが切り替わった。接続は切らず、映像と入力を追従させる。
    private void OnDesktopChanged(DesktopKind kind, DesktopTransitionTracker.Action action)
    {
        lock (_gate)
        {
            _desktopKind = kind;
            var locked = kind == DesktopKind.Blocked;
            if (_isScreenLocked != locked)
            {
                _isScreenLocked = locked;
                _control?.Send(new ControlMessage.MacScreenLocked(locked));
            }
            switch (action)
            {
                case DesktopTransitionTracker.Action.SuspendForLock:
                    // ロック画面の映像を送らないよう取り込みを止め、押しっぱなしは
                    // ロック画面へ解放を送らずに忘れる。映像の接続自体は残す
                    SuspendStreamerForLock();
                    PostInput(() => _injector.ForgetHeldInput(), isInput: false);
                    break;
                case DesktopTransitionTracker.Action.ResumeFromLock:
                    if (_video is not null && _videoSuspendedForLock)
                    {
                        _videoSuspendedForLock = false;
                        ScheduleStreamer(_videoCarryover.ForSession(_videoCarryover.CurrentSessionId));
                    }
                    break;
                case DesktopTransitionTracker.Action.RecaptureWithKeyFrame:
                    // Default と UAC の切り替わり。取り込みを作り直し、次をキーフレームにする
                    _streamer?.NotifyDesktopChanged();
                    break;
            }
            StateChanged?.Invoke();
        }
    }

    private void SuspendStreamerForLock()
    {
        _streamerGeneration++;
        _statsTimer.Change(Timeout.Infinite, Timeout.Infinite);
        var streamer = _streamer;
        _streamer = null;
        SaveVideoCarryover(streamer);
        if (streamer is not null)
        {
            _ = Task.Run(streamer.Dispose);
        }
        SetSleepPrevention(false);
        _videoSuspendedForLock = _video is not null;
    }

    /// 互換用。ロック状態の判定は DesktopFollower が持ち、ここでは通知だけを受ける。
    public void SetScreenLocked(bool isLocked)
    {
        // DesktopFollower があるときは、そちらの判定が正
        if (_options.Desktop is not null)
        {
            return;
        }
        lock (_gate)
        {
            if (_isScreenLocked == isLocked)
            {
                return;
            }
            _isScreenLocked = isLocked;
            _desktopKind = isLocked ? DesktopKind.Blocked : DesktopKind.Default;
            _control?.Send(new ControlMessage.MacScreenLocked(isLocked));
            if (isLocked)
            {
                SuspendStreamerForLock();
                PostInput(() => _injector.ForgetHeldInput(), isInput: false);
            }
            else if (_video is not null && _videoSuspendedForLock)
            {
                _videoSuspendedForLock = false;
                ScheduleStreamer(_videoCarryover.ForSession(_videoCarryover.CurrentSessionId));
            }
        }
    }

    public void SetInputMode(InputMode mode)
    {
        lock (_gate)
        {
            if (_desktopKind != DesktopKind.Default || _inputMode == mode)
            {
                return;
            }
            _inputMode = mode;
            PostInput(() => _injector.KnownImeOpen = mode == InputMode.Kana, isInput: false);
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
                RemovePending(channel);
                channel.Close();
            }
        }
        SetSleepPrevention(false);
        if (_powerRequest != IntPtr.Zero)
        {
            NativeMethods.CloseHandle(_powerRequest);
            _powerRequest = IntPtr.Zero;
        }
        foreach (var listener in _listeners)
        {
            listener.Stop();
        }
        _idleTimer.Dispose();
        _statsTimer.Dispose();
        _displayTimer.Dispose();
        _inputQueue.CompleteAdding();
    }
}
