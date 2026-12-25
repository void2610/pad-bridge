using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

public static class Program
{
    [STAThread]
    public static int Main(string[] args)
    {
        var loopbackOnly = args.Contains("--loopback");
        var console = args.Contains("--console");
        var port = OptionValue(args, "--port") is { } portText && int.TryParse(portText, out var parsed)
            ? parsed
            : Wire.Port;
        var hostName = OptionValue(args, "--host-name") ?? Environment.MachineName;
        Log.SetPath(OptionValue(args, "--log"));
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

        var settings = Settings.Load(OptionValue(args, "--settings"));
        using var server = new HostServer(new HostOptions(loopbackOnly, port, hostName, settings));
        // ループバックだけのときは Bonjour に登録しない (動作確認でファイアウォールの確認画面を出さないため)
        using var bonjour = loopbackOnly ? null : new BonjourRegistration(hostName);
        using var form = new HostForm(server, console);
        server.Start();
        if (console)
        {
            Log.Write("コンソールで実行中です。Ctrl+C で終了します");
            Console.CancelKeyPress += (_, e) =>
            {
                e.Cancel = true;
                form.BeginInvoke(form.Close);
            };
        }
        Application.Run(form);
        return 0;
    }

    private static string? OptionValue(string[] args, string name)
    {
        var index = Array.IndexOf(args, name);
        return index >= 0 && index + 1 < args.Length ? args[index + 1] : null;
    }
}

/// タスクトレイ常駐と、画面構成・ロック・前面ウィンドウ・IME の監視。
public sealed class HostForm : Form
{
    private readonly HostServer _server;
    private readonly NotifyIcon _trayIcon;
    private readonly ToolStripMenuItem _statusItem;
    private readonly System.Windows.Forms.Timer _inputModeTimer;
    private IntPtr _foregroundHook;
    private NativeMethods.WinEventProc? _foregroundCallback;
    private bool _isExiting;

    public HostForm(HostServer server, bool console)
    {
        _server = server;
        Text = "PadBridge";
        ShowInTaskbar = false;
        WindowState = FormWindowState.Minimized;
        FormBorderStyle = FormBorderStyle.None;
        Opacity = 0;

        _statusItem = new ToolStripMenuItem(server.StatusText) { Enabled = false };
        var menu = new ContextMenuStrip();
        menu.Items.Add(_statusItem);
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("終了", null, (_, _) =>
        {
            _isExiting = true;
            Close();
        });
        _trayIcon = new NotifyIcon
        {
            Icon = SystemIcons.Application,
            Text = "PadBridge",
            ContextMenuStrip = menu,
            Visible = !console,
        };
        server.StateChanged += () =>
        {
            if (IsHandleCreated)
            {
                BeginInvoke(UpdateStatus);
            }
        };
        _inputModeTimer = new System.Windows.Forms.Timer { Interval = 500 };
        _inputModeTimer.Tick += (_, _) => _server.SetInputMode(CurrentInputMode());
        _inputModeTimer.Start();
        _server.SetScreenLocked(IsScreenLocked());
        _server.SetInputMode(CurrentInputMode());
    }

    private void UpdateStatus()
    {
        _statusItem.Text = _server.StatusText;
        _trayIcon.Text = $"PadBridge: {_server.StatusText}";
    }

    protected override void OnLoad(EventArgs e)
    {
        base.OnLoad(e);
        Hide();
        NativeMethods.WTSRegisterSessionNotification(Handle, NativeMethods.NotifyForThisSession);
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
        else if (message.Msg == NativeMethods.WmWtsSessionChange)
        {
            if ((int)message.WParam == NativeMethods.WtsSessionLock)
            {
                _server.SetScreenLocked(true);
            }
            else if ((int)message.WParam == NativeMethods.WtsSessionUnlock)
            {
                _server.SetScreenLocked(false);
            }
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
            if (IsHandleCreated)
            {
                NativeMethods.WTSUnRegisterSessionNotification(Handle);
            }
        }
        base.Dispose(disposing);
    }

    /// ロック中かどうか。入力デスクトップが Winlogon ならロック中。
    private static bool IsScreenLocked()
    {
        var desktop = NativeMethods.OpenInputDesktop(0, false, NativeMethods.DesktopReadObjects);
        if (desktop == IntPtr.Zero)
        {
            return true;
        }
        try
        {
            NativeMethods.GetUserObjectInformation(desktop, NativeMethods.UoiName, IntPtr.Zero, 0, out var needed);
            if (needed == 0)
            {
                return false;
            }
            var buffer = System.Runtime.InteropServices.Marshal.AllocHGlobal((int)needed);
            try
            {
                if (!NativeMethods.GetUserObjectInformation(desktop, NativeMethods.UoiName, buffer, needed, out _))
                {
                    return false;
                }
                var name = System.Runtime.InteropServices.Marshal.PtrToStringUni(buffer);
                return string.Equals(name, "Winlogon", StringComparison.OrdinalIgnoreCase);
            }
            finally
            {
                System.Runtime.InteropServices.Marshal.FreeHGlobal(buffer);
            }
        }
        finally
        {
            NativeMethods.CloseDesktop(desktop);
        }
    }

    /// 前面ウィンドウの IME 状態から、英数・かなを判定する。iPad のキーバーの表示に使う。
    private static InputMode CurrentInputMode()
    {
        var window = NativeMethods.GetForegroundWindow();
        if (window == IntPtr.Zero)
        {
            return InputMode.Alphanumeric;
        }
        var threadId = NativeMethods.GetWindowThreadProcessId(window, out _);
        var layout = NativeMethods.GetKeyboardLayout(threadId);
        var languageId = (int)layout & 0xFFFF;
        if (languageId != 0x0411) // 日本語以外は英数として扱う
        {
            return InputMode.Alphanumeric;
        }
        var context = NativeMethods.ImmGetContext(window);
        if (context == IntPtr.Zero)
        {
            return InputMode.Alphanumeric;
        }
        try
        {
            if (!NativeMethods.ImmGetOpenStatus(context))
            {
                return InputMode.Alphanumeric;
            }
            return NativeMethods.ImmGetConversionStatus(context, out var conversion, out _)
                   && (conversion & NativeMethods.ImeCmodeNative) != 0
                ? InputMode.Kana
                : InputMode.Alphanumeric;
        }
        finally
        {
            NativeMethods.ImmReleaseContext(window, context);
        }
    }
}
