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

    /// このスレッドを今の入力デスクトップに付け、その種類を返す。
    /// 入力・取り込み・前面ウィンドウの読み取りは、付けたスレッドで行うこと。
    /// 付けられなければ Blocked を返し、呼び出し側は画面も入力も渡さない。
    public DesktopKind AttachCurrentThread()
    {
        var desktop = NativeMethods.OpenInputDesktop(0, false,
            NativeMethods.DesktopReadObjects | NativeMethods.DesktopSwitchDesktop
            | NativeMethods.DesktopCreateWindow | NativeMethods.DesktopWriteObjects);
        if (desktop == IntPtr.Zero)
        {
            // 普通の権限ではセキュア デスクトップを開けない。その場合は渡さない側に倒す
            return DesktopKind.Blocked;
        }
        try
        {
            var name = DesktopName(desktop);
            if (!NativeMethods.SetThreadDesktop(desktop))
            {
                return DesktopKind.Blocked;
            }
            return Classify(name);
        }
        finally
        {
            // SetThreadDesktop の後も、スレッドが使っている間は閉じてよい (参照が残る)
            NativeMethods.CloseDesktop(desktop);
        }
    }

    /// 一時的にこのスレッドを入力デスクトップへ付け、終わったら元のデスクトップへ戻す。
    /// 共有プールのスレッドで前面ウィンドウなどを読むときに使う。
    public IDisposable AttachScope(out DesktopKind kind)
    {
        var previous = NativeMethods.GetThreadDesktop(NativeMethods.GetCurrentThreadId());
        kind = AttachCurrentThread();
        return new DesktopScope(previous);
    }

    private sealed class DesktopScope(IntPtr previous) : IDisposable
    {
        public void Dispose()
        {
            if (previous != IntPtr.Zero)
            {
                NativeMethods.SetThreadDesktop(previous);
            }
        }
    }

    private DesktopKind Classify(string? desktopName)
    {
        var locked = SessionLockState();
        string? foregroundName = null;
        if (string.Equals(desktopName, "Winlogon", StringComparison.OrdinalIgnoreCase)
            && locked == false && _canUseSecureDesktop)
        {
            foregroundName = ForegroundProcessName();
        }
        return DesktopClassifier.Classify(desktopName, locked, foregroundName, _canUseSecureDesktop);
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
        if (processId == 0)
        {
            return null;
        }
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

    public void Dispose() => _disposed = true;
}
