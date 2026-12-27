using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

public static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        // サービスと、その実行プロセスは、単体起動とは別の入口にする。
        // 普通の権限のプロセスから SYSTEM 側へ入力や設定を渡す口は作らない
        if (args.Contains("--service"))
        {
            return RunService(args);
        }
        if (args.Contains("--agent"))
        {
            return RunAgent(args);
        }
        return RunStandalone(args);
    }

    private static int RunService(string[] args)
    {
        if (UnknownOption(args, ["--service"], ["--config"]) is { } unknown)
        {
            Log.SetPath(null);
            Log.Write($"知らない起動オプションです: {unknown}");
            return 2;
        }
        var configPath = ConfigPath(args);
        Log.SetPath(Path.Combine(ServiceSecurity.InstallDirectory, "logs", "service.log"),
            toConsole: false);
        return ServiceHost.Run(configPath);
    }

    private static int RunAgent(string[] args)
    {
        var configPath = ConfigPath(args);
        Log.SetPath(Path.Combine(ServiceSecurity.InstallDirectory, "logs", "agent.log"),
            toConsole: false);
        if (UnknownOption(args, ["--agent"], ["--config"]) is { } unknown)
        {
            Log.Write($"知らない起動オプションです: {unknown}");
            return 2;
        }
        if (!ServiceSecurity.IsSystem)
        {
            Log.Write("実行プロセスは SYSTEM で実行してください");
            return 2;
        }
        if (!NativeMethods.ProcessIdToSessionId((uint)Environment.ProcessId, out var sessionId)
            || sessionId == 0)
        {
            Log.Write("実行プロセスはサインイン中のセッションで実行してください");
            return 2;
        }
        ServiceSecurity.HardenProcess();
        if (ServiceSecurity.VerifyInstall(configPath) is { } problem)
        {
            Log.Write($"起動しません: {problem}");
            return 2;
        }
        var config = ServiceConfig.Parse(File.ReadAllText(configPath),
            Environment.MachineName, out var error);
        if (config is null)
        {
            Log.Write($"起動しません: {error}");
            return 2;
        }
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var tailscaleProblem = ServiceSecurity.IsUnderDirectory(config.TailscalePath, programFiles)
            ? ServiceSecurity.VerifyAdminOnlyWritable(config.TailscalePath)
            : "Program Files の下にありません";
        if (tailscaleProblem is not null)
        {
            Log.Write($"起動しません: tailscale.exe を信用できません: {tailscaleProblem}");
            return 2;
        }
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        using var desktop = new DesktopFollower(canUseSecureDesktop: true);
        desktop.ProbeInitial();
        var settings = HostSettings.Load(
            Path.Combine(ServiceSecurity.InstallDirectory, "settings.json"), Log.Write);
        var verifier = new TailscaleVerifier(config.TailscalePath, config.AllowedStableIds);
        using var server = new HostServer(new HostOptions(
            LoopbackOnly: false, config.Port, config.HostName, settings,
            Backend: CaptureBackend.DesktopDuplication,
            Desktop: desktop, Verifier: verifier, ExactPort: true));
        // トレイは出さない。状態はログとサービスの状態で見る
        using var form = new HostForm(server, console: false, desktop, showTray: false);
        server.Start();
        Log.Write($"実行プロセスを開始しました (セッション {sessionId}、ポート {config.Port})");
        Application.Run(form);
        return 0;
    }

    private static string ConfigPath(string[] args) =>
        OptionValue(args, "--config")
        ?? Path.Combine(ServiceSecurity.InstallDirectory, "service-config.json");

    private static int RunStandalone(string[] args)
    {
        var loopbackOnly = args.Contains("--loopback");
        var console = args.Contains("--console");
        var port = OptionValue(args, "--port") is { } portText && int.TryParse(portText, out var parsed)
                   && parsed is >= 1 and <= 65535
            ? parsed
            : Wire.Port;
        var hostName = OptionValue(args, "--host-name") ?? Environment.MachineName;
        Log.SetPath(OptionValue(args, "--log"));
        // 安全装置の指定を読み違えたまま通常起動しないよう、知らないオプションは止める
        if (UnknownOption(args,
                ["--loopback", "--console", "--input-log-only"],
                ["--port", "--host-name", "--log", "--settings", "--input-only-process", "--capture"])
            is { } unknown)
        {
            Log.Write($"知らない起動オプションです: {unknown}");
            return 2;
        }
        var backend = OptionValue(args, "--capture") switch
        {
            null or "graphics" => CaptureBackend.GraphicsCapture,
            "duplication" => CaptureBackend.DesktopDuplication,
            "synthetic" when loopbackOnly => CaptureBackend.Synthetic,
            "synthetic" => throw new ArgumentException("--capture synthetic は --loopback と一緒に指定してください"),
            var other => throw new ArgumentException($"--capture の値が違います: {other}"),
        };
        var onlyProcessText = OptionValue(args, "--input-only-process");
        int? onlyProcessId = null;
        if (args.Contains("--input-only-process"))
        {
            if (onlyProcessText is null || !int.TryParse(onlyProcessText, out var parsedProcessId)
                || parsedProcessId <= 0)
            {
                Log.Write("--input-only-process にはプロセス ID を指定してください");
                return 2;
            }
            onlyProcessId = parsedProcessId;
        }
        var safety = new InputSafetyOptions(args.Contains("--input-log-only"), onlyProcessId);
        if (safety.LogOnly)
        {
            Log.Write("入力はログのみにします (--input-log-only)。"
                + "SendInput・PostMessage・WM_IME_CONTROL・SetWindowPos には渡しません");
        }
        if (safety.OnlyProcessId is { } targetProcessId)
        {
            Log.Write($"入力はプロセス {targetProcessId} のウィンドウにだけ渡します"
                + " (--input-only-process)。条件から外れたら以後の入力を全部止めます");
        }
        if (console)
        {
            NativeMethods.AllocConsole();
        }
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        // 同じポートで 2 つ起動しない
        using var mutex = new Mutex(true, $"PadBridge.WindowsHost.{port}", out var isFirst);
        if (!isFirst)
        {
            Log.Write("すでに起動しています");
            return 1;
        }

        // 単体起動ではセキュア デスクトップを扱えないので、UAC の間はロックと同じ扱いにする
        using var desktop = new DesktopFollower(canUseSecureDesktop: false);
        desktop.ProbeInitial();
        var settings = HostSettings.Load(OptionValue(args, "--settings"), Log.Write);
        using var server = new HostServer(new HostOptions(loopbackOnly, port, hostName, settings,
            safety, Backend: backend, Desktop: desktop));
        using var form = new HostForm(server, console, desktop);

        // Bonjour には実際に待ち受けているポートを登録する。待ち受けに成功してから登録し、
        // ポートが変わったら登録し直す。ループバックだけのときは登録しない
        // (動作確認でファイアウォールの確認画面を出さないため)
        BonjourRegistration? bonjour = null;
        int? bonjourPort = null;
        var bonjourGate = new object();
        var exiting = false;
        void SyncBonjour()
        {
            if (loopbackOnly)
            {
                return;
            }
            lock (bonjourGate)
            {
                if (exiting || server.ListeningPort == bonjourPort)
                {
                    return;
                }
                bonjour?.Dispose();
                bonjour = null;
                bonjourPort = server.ListeningPort;
                if (bonjourPort is { } actualPort)
                {
                    bonjour = new BonjourRegistration(hostName, actualPort);
                }
            }
        }
        // StateChanged は HostServer のロックを持ったまま呼ばれることがあり、SyncBonjour は
        // bonjourGate を持ったまま ListeningPort (同じロック) を読む。呼び出し側を待たせると
        // ロックの順番が逆になって止まりうるので、別のスレッドに回す
        server.StateChanged += () => ThreadPool.QueueUserWorkItem(_ => SyncBonjour());
        server.Start();
        SyncBonjour();
        if (console)
        {
            Log.Write("コンソールで実行中です。Ctrl+C で終了します");
            Console.CancelKeyPress += (_, e) =>
            {
                e.Cancel = true;
                // ウィンドウを閉じるだけではトレイに残る扱いになるので、終了として閉じる
                form.BeginInvoke(form.Exit);
            };
        }
        Application.Run(form);
        lock (bonjourGate)
        {
            exiting = true;
            bonjour?.Dispose();
            bonjour = null;
        }
        return 0;
    }

    private static string? OptionValue(string[] args, string name)
    {
        var index = Array.IndexOf(args, name);
        return index >= 0 && index + 1 < args.Length ? args[index + 1] : null;
    }

    private static string? UnknownOption(string[] args, string[] flags, string[] valued)
    {
        for (var i = 0; i < args.Length; i++)
        {
            if (flags.Contains(args[i]))
            {
                continue;
            }
            if (valued.Contains(args[i]))
            {
                i++;
                continue;
            }
            return args[i];
        }
        return null;
    }
}

/// タスクトレイ常駐と、画面構成・前面ウィンドウ・IME の監視。ロックと UAC の判定は DesktopFollower が持つ。
public sealed class HostForm : Form
{
    private readonly HostServer _server;
    private readonly DesktopFollower _desktop;
    private readonly NotifyIcon _trayIcon;
    private readonly ToolStripMenuItem _statusItem;
    private readonly ContextMenuStrip _menu;
    private readonly List<ToolStripMenuItem> _addressItems = [];
    private readonly System.Windows.Forms.Timer _inputModeTimer;
    private IntPtr _foregroundHook;
    private NativeMethods.WinEventProc? _foregroundCallback;
    private bool _isExiting;

    public HostForm(HostServer server, bool console, DesktopFollower desktop, bool showTray = true)
    {
        _server = server;
        _desktop = desktop;
        Text = "PadBridge";
        ShowInTaskbar = false;
        WindowState = FormWindowState.Minimized;
        FormBorderStyle = FormBorderStyle.None;
        Opacity = 0;

        _statusItem = new ToolStripMenuItem(server.StatusText) { Enabled = false };
        var menu = new ContextMenuStrip();
        _menu = menu;
        menu.Items.Add(_statusItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("終了", null, (_, _) => Exit());
        // 開くたびに今のアドレスを並べ直す。選ぶと「アドレス:ポート」をコピーする
        menu.Opening += (_, _) => RefreshAddressItems();
        _trayIcon = new NotifyIcon
        {
            Icon = LoadAppIcon(),
            Text = "PadBridge",
            ContextMenuStrip = menu,
            Visible = showTray && !console,
        };
        server.StateChanged += () =>
        {
            if (IsHandleCreated)
            {
                BeginInvoke(UpdateStatus);
            }
        };
        _inputModeTimer = new System.Windows.Forms.Timer { Interval = 500 };
        _inputModeTimer.Tick += (_, _) =>
        {
            // UAC の確認画面やロック画面の IME は読まない
            if (_desktop.Current == DesktopKind.Default)
            {
                _server.SetInputMode(CurrentInputMode());
            }
        };
        _inputModeTimer.Start();
        if (_desktop.Current == DesktopKind.Default)
        {
            _server.SetInputMode(CurrentInputMode());
        }
    }

    /// トレイに残さず終了する。メニューと Ctrl+C の両方から使う。
    public void Exit()
    {
        _isExiting = true;
        Close();
    }

    /// Mac 版と同じ PadBridge のアイコン (埋め込みリソース)。
    private static Icon LoadAppIcon()
    {
        try
        {
            using var stream = typeof(HostForm).Assembly
                .GetManifestResourceStream("PadBridge.AppIcon.ico");
            if (stream is not null)
            {
                return new Icon(stream);
            }
        }
        catch
        {
            // 読めなければ既定のアイコンにする
        }
        return SystemIcons.Application;
    }

    private void RefreshAddressItems()
    {
        foreach (var item in _addressItems)
        {
            _menu.Items.Remove(item);
            item.Dispose();
        }
        _addressItems.Clear();
        var endpoints = _server.ReachableEndpoints();
        for (var i = 0; i < endpoints.Count; i++)
        {
            var endpoint = endpoints[i];
            var item = new ToolStripMenuItem($"アドレスをコピー: {endpoint}");
            item.Click += (_, _) =>
            {
                try
                {
                    Clipboard.SetText(endpoint);
                }
                catch (Exception e)
                {
                    Log.Write($"アドレスをコピーできませんでした: {e.Message}");
                }
            };
            _addressItems.Add(item);
            _menu.Items.Insert(1 + i, item);
        }
    }

    private void UpdateStatus()
    {
        _statusItem.Text = _server.StatusText;
        // トレイのツールチップには長さの上限があるので、入りきらない分は切る
        var text = $"PadBridge: {_server.StatusText}";
        _trayIcon.Text = text.Length <= 63 ? text : text[..63];
    }

    protected override void OnLoad(EventArgs e)
    {
        base.OnLoad(e);
        Hide();
        _foregroundCallback = (_, _, _, _, _, _, _) => _server.ForegroundWindowChanged();
        _foregroundHook = NativeMethods.SetWinEventHook(NativeMethods.EventSystemForeground,
            NativeMethods.EventSystemForeground, IntPtr.Zero, _foregroundCallback, 0, 0,
            NativeMethods.WineventOutOfContext);
        UpdateStatus();
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == NativeMethods.WmDisplayChange)
        {
            _server.DisplaysMayHaveChanged();
        }
        base.WndProc(ref message);
    }

    protected override void OnFormClosing(FormClosingEventArgs e)
    {
        // ウィンドウを閉じてもトレイに残る。終了はメニューから
        if (!_isExiting && e.CloseReason == CloseReason.UserClosing)
        {
            e.Cancel = true;
            Hide();
            return;
        }
        base.OnFormClosing(e);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing)
        {
            _inputModeTimer.Dispose();
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            if (_foregroundHook != IntPtr.Zero)
            {
                NativeMethods.UnhookWinEvent(_foregroundHook);
            }
        }
        base.Dispose(disposing);
    }

    /// 前面ウィンドウの IME 状態から、英数・かなを判定する。iPad のキーバーの表示に使う。
    /// 他のプロセスのウィンドウの入力コンテキストは使えないので、既定の IME ウィンドウへ
    /// WM_IME_CONTROL を時間切れ付きで送って読む (相手が固まっていても止まらない)。
    private static InputMode CurrentInputMode()
    {
        var window = NativeMethods.GetForegroundWindow();
        if (window == IntPtr.Zero)
        {
            return InputMode.Alphanumeric;
        }
        var threadId = NativeMethods.GetWindowThreadProcessId(window, out _);
        var layout = NativeMethods.GetKeyboardLayout(threadId);
        if (((int)layout & 0xFFFF) != 0x0411) // 日本語以外は英数として扱う
        {
            return InputMode.Alphanumeric;
        }
        var imeWindow = NativeMethods.ImmGetDefaultIMEWnd(window);
        if (imeWindow == IntPtr.Zero
            || !ImeControl(imeWindow, NativeMethods.ImcGetOpenStatus, out var open)
            || open == 0)
        {
            return InputMode.Alphanumeric;
        }
        return ImeControl(imeWindow, NativeMethods.ImcGetConversionMode, out var conversion)
               && (conversion & NativeMethods.ImeCmodeNative) == 0
            ? InputMode.Alphanumeric
            : InputMode.Kana;
    }

    private static bool ImeControl(IntPtr imeWindow, int command, out int value)
    {
        var sent = NativeMethods.SendMessageTimeout(imeWindow, NativeMethods.WmImeControl,
            new IntPtr(command), IntPtr.Zero, NativeMethods.SmtoAbortIfHung, 50, out var result);
        value = result.ToInt32();
        return sent != IntPtr.Zero;
    }
}
