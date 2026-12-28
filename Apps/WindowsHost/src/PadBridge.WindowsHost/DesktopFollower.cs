using System.Diagnostics;
using System.Runtime.InteropServices;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// 入力デスクトップ (Default と UAC の Winlogon) の切り替わりを追い、
/// 今のデスクトップが画面と入力を渡してよいものかを判定する。
/// ロック画面とサインイン画面には渡さない。見分け方は Core の DesktopClassifier。
public sealed class DesktopFollower : IDisposable
{
    private readonly bool _canUseSecureDesktop;
    private readonly DesktopTransitionTracker _tracker = new();
    private readonly Thread _monitorThread;
    private volatile bool _disposed;
    private readonly object _attachLogGate = new();
    private string? _lastAttachFailure;

    /// 切り替わったときに呼ばれる。引数は新しい種類と、すべきこと。
    public event Action<DesktopKind, DesktopTransitionTracker.Action>? Changed;

    public DesktopKind Current => _tracker.Current;

    public DesktopFollower(bool canUseSecureDesktop)
    {
        _canUseSecureDesktop = canUseSecureDesktop;
        // デスクトップに付けたスレッドを共有プールへ戻すと、ほかの処理が違うデスクトップを
        // 見てしまうので、監視は専用スレッドで行う
        _monitorThread = new Thread(MonitorLoop) { IsBackground = true, Name = "PadBridge.DesktopMonitor" };
        _monitorThread.Start();
    }

    /// 起動直後の判定。イベントは出さず、今の種類だけを決める。
    public DesktopKind ProbeInitial()
    {
        // 呼び出し側のスレッド (画面のスレッドなど) を付け替えたままにしない
        using var scope = AttachScope(out var kind);
        _tracker.Observe(kind);
        return kind;
    }

    private void MonitorLoop()
    {
        while (!_disposed)
        {
            try
            {
                var kind = AttachCurrentThread();
                var action = _tracker.Observe(kind);
                if (action != DesktopTransitionTracker.Action.None)
                {
                    Log.Write($"入力デスクトップが {kind} に切り替わりました");
                    Changed?.Invoke(kind, action);
                }
            }
            catch (Exception e)
            {
                Log.Write($"入力デスクトップの確認に失敗しました: {e.Message}");
            }
            Thread.Sleep(200);
        }
    }

    // このスレッドが今付けているデスクトップの、こちらが開いたハンドル。
    // スレッドが使っている間は閉じず、次の付け替えで前のハンドルを閉じる。
    // 使っている間に閉じると CloseDesktop が失敗してハンドルが残るため
    [ThreadStatic]
    private static IntPtr _threadDesktopHandle;

    /// このスレッドを今の入力デスクトップに付け、その種類を返す。
    /// 入力・取り込み・前面ウィンドウの読み取りは、付けたスレッドで行うこと。
    /// 付けられなければ Blocked を返し、呼び出し側は画面も入力も渡さない。
    public DesktopKind AttachCurrentThread()
    {
        if (!TryAttach(out var kind, out var handle))
        {
            return kind;
        }
        var previous = _threadDesktopHandle;
        _threadDesktopHandle = handle;
        if (previous != IntPtr.Zero && previous != handle)
        {
            NativeMethods.CloseDesktop(previous);
        }
        return kind;
    }

    /// 入力デスクトップを開いてこのスレッドに付ける。付けられたら true と、
    /// こちらが開いたハンドルを返す (閉じるのは呼び出し側。付けている間は閉じない)。
    private bool TryAttach(out DesktopKind kind, out IntPtr handle)
    {
        handle = IntPtr.Zero;
        // 一部の権限だけで開くと、セキュア デスクトップの画面の複製と入力が
        // 拒否されることがあるので、全権限で開く (開けるのは SYSTEM など限られた相手だけ)
        var desktop = NativeMethods.OpenInputDesktop(0, false, NativeMethods.GenericAll);
        if (desktop == IntPtr.Zero)
        {
            // 普通の権限ではセキュア デスクトップを開けない。その場合は渡さない側に倒す
            LogAttachFailure($"OpenInputDesktop エラー {Marshal.GetLastWin32Error()}");
            kind = DesktopKind.Blocked;
            return false;
        }
        var name = DesktopName(desktop);
        if (!NativeMethods.SetThreadDesktop(desktop))
        {
            LogAttachFailure(
                $"SetThreadDesktop ({name}) エラー {Marshal.GetLastWin32Error()}");
            NativeMethods.CloseDesktop(desktop);
            kind = DesktopKind.Blocked;
            return false;
        }
        LogAttachFailure(null);
        handle = desktop;
        kind = Classify(name, desktop);
        return true;
    }

    /// 一時的にこのスレッドを入力デスクトップへ付け、終わったら元のデスクトップへ戻す。
    /// 共有プールのスレッドで前面ウィンドウなどを読むときに使う。
    public IDisposable AttachScope(out DesktopKind kind)
    {
        var previous = NativeMethods.GetThreadDesktop(NativeMethods.GetCurrentThreadId());
        var previousHandle = _threadDesktopHandle;
        if (!TryAttach(out kind, out var handle))
        {
            return new DesktopScope(IntPtr.Zero, IntPtr.Zero, previousHandle);
        }
        _threadDesktopHandle = handle;
        return new DesktopScope(previous, handle, previousHandle);
    }

    private sealed class DesktopScope(IntPtr previous, IntPtr handle, IntPtr previousHandle)
        : IDisposable
    {
        public void Dispose()
        {
            if (handle == IntPtr.Zero)
            {
                return;
            }
            // 元のデスクトップへ戻してから、開いたハンドルを閉じる
            if (previous != IntPtr.Zero)
            {
                NativeMethods.SetThreadDesktop(previous);
            }
            _threadDesktopHandle = previousHandle;
            NativeMethods.CloseDesktop(handle);
        }
    }

    // 付け替えの失敗は、同じ理由が続く間は 1 回だけ残す (監視と取り込みが頻繁に呼ぶため)
    private void LogAttachFailure(string? failure)
    {
        lock (_attachLogGate)
        {
            if (_lastAttachFailure == failure)
            {
                return;
            }
            _lastAttachFailure = failure;
            if (failure is not null)
            {
                Log.Write($"入力デスクトップへ付け替えられませんでした: {failure}");
            }
        }
    }

    private DesktopKind Classify(string? desktopName, IntPtr desktop)
    {
        var locked = SessionLockState();
        string? foregroundName = null;
        var consentWindowPresent = false;
        var logonUiWindowPresent = false;
        if (string.Equals(desktopName, "Winlogon", StringComparison.OrdinalIgnoreCase)
            && locked == false && _canUseSecureDesktop)
        {
            foregroundName = ForegroundProcessName();
            // 前面の窓は切り替わりの瞬間に取れないことがある。そのたびに Blocked にすると
            // iPad の「ロック中」表示が点滅するので、デスクトップ上の窓も見る。
            // LogonUI の窓が見えれば必ず Blocked (判定は Core)
            (consentWindowPresent, logonUiWindowPresent) = VisibleConsentOrLogonUi(desktop);
        }
        return DesktopClassifier.Classify(desktopName, locked, foregroundName, _canUseSecureDesktop,
            consentWindowPresent, logonUiWindowPresent);
    }

    /// そのデスクトップに見える窓のうち、consent.exe と LogonUI.exe のものがあるかどうか。
    private static (bool Consent, bool LogonUi) VisibleConsentOrLogonUi(IntPtr desktop)
    {
        var consent = false;
        var logonUi = false;
        var seenProcesses = new HashSet<uint>();
        NativeMethods.EnumDesktopWindows(desktop, (window, _) =>
        {
            if (!NativeMethods.IsWindowVisible(window))
            {
                return true;
            }
            NativeMethods.GetWindowThreadProcessId(window, out var processId);
            if (processId == 0 || !seenProcesses.Add(processId))
            {
                return true;
            }
            var name = ProcessName(processId);
            if (string.Equals(name, "consent.exe", StringComparison.OrdinalIgnoreCase))
            {
                consent = true;
            }
            else if (string.Equals(name, "LogonUI.exe", StringComparison.OrdinalIgnoreCase))
            {
                logonUi = true;
            }
            // 両方分かったら残りは見ない。LogonUI があれば判定は Blocked で決まるが、
            // consent の有無も記録としてそろえるため、片方だけでは止めない
            return !(consent && logonUi);
        }, IntPtr.Zero);
        return (consent, logonUi);
    }

    private static string? ProcessName(uint processId)
    {
        try
        {
            using var process = Process.GetProcessById((int)processId);
            return process.ProcessName + ".exe";
        }
        catch
        {
            // 終わった直後のプロセスなど。分からなければ渡さない側に倒す
            return null;
        }
    }

    private static string? DesktopName(IntPtr desktop)
    {
        NativeMethods.GetUserObjectInformation(desktop, NativeMethods.UoiName,
            IntPtr.Zero, 0, out var needed);
        if (needed == 0 || needed > 1024)
        {
            return null;
        }
        var buffer = Marshal.AllocHGlobal((int)needed);
        try
        {
            return NativeMethods.GetUserObjectInformation(desktop, NativeMethods.UoiName,
                buffer, needed, out _)
                ? Marshal.PtrToStringUni(buffer)
                : null;
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    /// このセッションがロック中か。分からなければ null (呼び出し側はロック扱いにする)。
    private static bool? SessionLockState()
    {
        var sessionId = NativeMethods.WTSGetActiveConsoleSessionId();
        // 実行プロセスはコンソールのセッションにいるはずだが、念のため自分のセッションで見る
        if (NativeMethods.ProcessIdToSessionId((uint)Environment.ProcessId, out var ownSession))
        {
            sessionId = ownSession;
        }
        if (!NativeMethods.WTSQuerySessionInformation(IntPtr.Zero, sessionId,
                NativeMethods.WtsSessionInfoEx, out var buffer, out var bytes))
        {
            return null;
        }
        try
        {
            if (bytes < Marshal.SizeOf<NativeMethods.WtsInfoEx>())
            {
                return null;
            }
            var info = Marshal.PtrToStructure<NativeMethods.WtsInfoEx>(buffer);
            if (info.Level != 1)
            {
                return null;
            }
            // SessionFlags: 0 がロック中、1 がロックされていない (WTS_SESSIONSTATE_*)
            return info.DataLevel1.SessionFlags switch
            {
                NativeMethods.WtsSessionStateLock => true,
                NativeMethods.WtsSessionStateUnlock => false,
                _ => null,
            };
        }
        finally
        {
            NativeMethods.WTSFreeMemory(buffer);
        }
    }

    private static string? ForegroundProcessName()
    {
        var window = NativeMethods.GetForegroundWindow();
        if (window == IntPtr.Zero)
        {
            return null;
        }
        NativeMethods.GetWindowThreadProcessId(window, out var processId);
        return processId == 0 ? null : ProcessName(processId);
    }

    public void Dispose() => _disposed = true;
}
