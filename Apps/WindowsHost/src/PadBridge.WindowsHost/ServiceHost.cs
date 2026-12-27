using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// SYSTEM の Windows サービス (自動開始)。通信や取り込みは自分ではせず、
/// サインイン中のコンソールのセッションに SYSTEM の実行プロセス (--agent) を 1 つ起動し、
/// 落ちたら間隔を空けて起動し直す。再起動・サインイン・セッションの切り替わりのあとも
/// 自分で立ち上がる。普通の権限のプロセスから入力や設定を受け取る口は持たない。
public static class ServiceHost
{
    public const string ServiceName = "PadBridgeHost";

    private static readonly ManualResetEventSlim StopRequested = new(false);
    private static IntPtr _statusHandle;
    // 登録したコールバックが回収されないよう保持する
    private static readonly ServiceControlHandler HandlerCallback = Handler;
    private static readonly ServiceMainFunction ServiceMainCallback = ServiceMain;
    private static string _configPath = "";
    private static int _exitCode;
    // 実行プロセスを入れる Job object。サービスのプロセスが落ちたら
    // ハンドルが閉じて、実行プロセスも一緒に終わる (KILL_ON_JOB_CLOSE)。
    // 残った実行プロセスがポートを持ったままだと、起動し直した 2 つ目が待ち受けられない
    private static IntPtr _agentJob;

    /// SCM から起動される入口。StartServiceCtrlDispatcher で SCM につなぎ、
    /// 実際の開始処理は SCM が呼ぶ ServiceMain の中で行う。
    /// RegisterServiceCtrlHandlerEx は ServiceMain の中からでないと使えない。
    public static int Run(string configPath)
    {
        _configPath = configPath;
        if (!ServiceSecurity.IsSystem)
        {
            Log.Write("サービスは SYSTEM で実行してください");
            return 2;
        }
        ServiceSecurity.HardenProcess();
        var table = new[]
        {
            new ServiceTableEntry { ServiceName = ServiceName, ServiceMain = ServiceMainCallback },
            new ServiceTableEntry { ServiceName = null, ServiceMain = null },
        };
        // サービスが止まるまで戻らない。SCM から起動されていないとすぐ失敗する
        if (!StartServiceCtrlDispatcher(table))
        {
            Log.Write($"SCM につなげませんでした (エラー {Marshal.GetLastWin32Error()})。"
                + "サービスとして起動してください");
            return 2;
        }
        return _exitCode;
    }

    private static void ServiceMain(uint argumentCount, IntPtr arguments)
    {
        _statusHandle = RegisterServiceCtrlHandlerEx(ServiceName, HandlerCallback, IntPtr.Zero);
        if (_statusHandle == IntPtr.Zero)
        {
            Log.Write($"サービスの登録に失敗しました (エラー {Marshal.GetLastWin32Error()})");
            _exitCode = 2;
            return;
        }
        ReportStatus(ServiceStartPending, waitHint: 10000);
        try
        {
            ReportStatus(ServiceRunning);
            Log.Write("サービスを開始しました");
            // 停止・シャットダウンの指示で Supervise が抜け、実行プロセスも終わらせる
            Supervise();
            ReportStatus(ServiceStopPending, waitHint: 10000);
            Log.Write("サービスを停止しました");
            ReportStatus(ServiceStopped);
            _exitCode = 0;
        }
        catch (Exception e)
        {
            Log.Write($"サービスが止まりました: {e.Message}");
            ReportStatus(ServiceStopped, exitCode: 1);
            _exitCode = 1;
        }
    }

    private static void Supervise()
    {
        Process? agent = null;
        uint? agentSession = null;
        var agentStartedAt = DateTime.MinValue;
        var failures = 0;
        var nextLaunchAt = DateTime.MinValue;
        while (!StopRequested.IsSet)
        {
            if (agent is not null && agent.HasExited)
            {
                var ranFor = DateTime.UtcNow - agentStartedAt;
                // 自分で起動した Process ではないので、終了コードが読めないことがある。
                // 読めないことで監督ループごと止まらないようにする
                string exitCode;
                try
                {
                    exitCode = agent.ExitCode.ToString();
                }
                catch (Exception)
                {
                    exitCode = "不明";
                }
                Log.Write($"実行プロセスが終わりました (終了コード {exitCode}、"
                    + $"{ranFor.TotalSeconds:F0} 秒動いていました)");
                agent.Dispose();
                agent = null;
                agentSession = null;
                failures = ranFor > TimeSpan.FromSeconds(60) ? 0 : failures + 1;
                nextLaunchAt = DateTime.UtcNow + AgentSupervisorPolicy.RestartDelay(failures);
            }
            var consoleSession = ConsoleSessionWithUser();
            switch (AgentSupervisorPolicy.Decide(consoleSession, agentSession))
            {
                case AgentSupervisorPolicy.Action.StopAndWait:
                    Log.Write("サインイン中のセッションがないので実行プロセスを止めます");
                    StopAgent(agent);
                    agent = null;
                    agentSession = null;
                    break;
                case AgentSupervisorPolicy.Action.RelaunchInNewSession:
                    Log.Write($"セッションが {agentSession} から {consoleSession} に変わったので起動し直します");
                    StopAgent(agent);
                    agent = null;
                    agentSession = null;
                    failures = 0;
                    nextLaunchAt = DateTime.MinValue;
                    break;
                case AgentSupervisorPolicy.Action.Launch:
                    if (DateTime.UtcNow >= nextLaunchAt)
                    {
                        agent = TryLaunch(consoleSession!.Value, out var launchedSession);
                        if (agent is not null)
                        {
                            agentSession = launchedSession;
                            agentStartedAt = DateTime.UtcNow;
                        }
                        else
                        {
                            failures++;
                            nextLaunchAt = DateTime.UtcNow
                                + AgentSupervisorPolicy.RestartDelay(failures);
                        }
                    }
                    break;
            }
            StopRequested.Wait(TimeSpan.FromMilliseconds(500));
        }
        StopAgent(agent);
        if (_agentJob != IntPtr.Zero)
        {
            NativeMethods.CloseHandle(_agentJob);
            _agentJob = IntPtr.Zero;
        }
    }

    private static Process? TryLaunch(uint sessionId, out uint launchedSession)
    {
        launchedSession = sessionId;
        // 起動のたびに確かめる。設定や権限が直れば、サービスを再起動しなくても立ち上がる
        if (ServiceSecurity.VerifyInstall(_configPath) is { } problem)
        {
            Log.Write($"実行プロセスを起動しません: {problem}");
            return null;
        }
        try
        {
            var config = ServiceConfig.Parse(File.ReadAllText(_configPath),
                Environment.MachineName, out var error);
            if (config is null)
            {
                Log.Write($"実行プロセスを起動しません: {error}");
                return null;
            }
            var pid = LaunchAgent(sessionId);
            Log.Write($"実行プロセスを起動しました (セッション {sessionId}、プロセス {pid}、"
                + $"ポート {config.Port})");
            var agent = Process.GetProcessById(pid);
            // 終了コードを後で読めるよう、動いているうちにハンドルを開いておく
            _ = agent.Handle;
            return agent;
        }
        catch (Exception e)
        {
            Log.Write($"実行プロセスを起動できませんでした: {e.Message}");
            return null;
        }
    }

    private static void StopAgent(Process? agent)
    {
        if (agent is null)
        {
            return;
        }
        try
        {
            if (!agent.HasExited)
            {
                agent.Kill(entireProcessTree: true);
                agent.WaitForExit(5000);
            }
        }
        catch (Exception e)
        {
            Log.Write($"実行プロセスを止められませんでした: {e.Message}");
        }
        agent.Dispose();
    }

    /// サインイン中のコンソールのセッション。なければ null。
    private static uint? ConsoleSessionWithUser()
    {
        var sessionId = NativeMethods.WTSGetActiveConsoleSessionId();
        if (sessionId == 0xFFFFFFFF)
        {
            return null;
        }
        if (!NativeMethods.WTSQuerySessionInformation(IntPtr.Zero, sessionId,
                WtsUserName, out var buffer, out _))
        {
            return null;
        }
        try
        {
            var userName = Marshal.PtrToStringUni(buffer);
            return string.IsNullOrEmpty(userName) ? null : sessionId;
        }
        finally
        {
            NativeMethods.WTSFreeMemory(buffer);
        }
    }

    /// SYSTEM のトークンを複製してコンソールのセッションへ移し、winsta0 で実行プロセスを起動する。
    private static int LaunchAgent(uint sessionId)
    {
        if (!OpenProcessToken(GetCurrentProcess(),
                TokenAssignPrimary | TokenDuplicate | TokenQuery, out var token))
        {
            throw new InvalidOperationException(
                $"自分のトークンを開けませんでした (エラー {Marshal.GetLastWin32Error()})");
        }
        try
        {
            if (!DuplicateTokenEx(token,
                    TokenAssignPrimary | TokenDuplicate | TokenQuery
                    | TokenAdjustDefault | TokenAdjustSessionId,
                    IntPtr.Zero, SecurityImpersonation, TokenPrimary, out var sessionToken))
            {
                throw new InvalidOperationException(
                    $"トークンを複製できませんでした (エラー {Marshal.GetLastWin32Error()})");
            }
            try
            {
                if (!SetTokenInformation(sessionToken, TokenSessionIdClass,
                        ref sessionId, sizeof(uint)))
                {
                    throw new InvalidOperationException(
                        $"トークンのセッションを移せませんでした (エラー {Marshal.GetLastWin32Error()})");
                }
                var environment = BuildEnvironment(sessionToken);
                var startup = new StartupInfo
                {
                    Size = Marshal.SizeOf<StartupInfo>(),
                    Desktop = @"winsta0\default",
                    Flags = StartfUseShowWindow,
                    ShowWindow = 0,
                };
                var exePath = ServiceSecurity.ExePath;
                var commandLine = $"\"{exePath}\" --agent --config \"{_configPath}\"";
                var environmentHandle = Marshal.AllocHGlobal(environment.Length);
                try
                {
                    Marshal.Copy(environment, 0, environmentHandle, environment.Length);
                    // 止めた状態で作り、Job object に入れてから動かす。
                    // 入れられなければ起動しない (サービスだけ落ちて残る形を作らない)
                    if (!CreateProcessAsUser(sessionToken, exePath, commandLine,
                            IntPtr.Zero, IntPtr.Zero, false,
                            CreateUnicodeEnvironment | CreateNoWindow | CreateSuspended,
                            environmentHandle, ServiceSecurity.InstallDirectory,
                            ref startup, out var processInfo))
                    {
                        throw new InvalidOperationException(
                            $"実行プロセスを作れませんでした (エラー {Marshal.GetLastWin32Error()})");
                    }
                    try
                    {
                        if (!AssignProcessToJobObject(EnsureAgentJob(), processInfo.Process))
                        {
                            throw new InvalidOperationException(
                                "実行プロセスを Job object に入れられませんでした"
                                + $" (エラー {Marshal.GetLastWin32Error()})");
                        }
                        if (ResumeThread(processInfo.Thread) == uint.MaxValue)
                        {
                            throw new InvalidOperationException(
                                "実行プロセスを動かせませんでした"
                                + $" (エラー {Marshal.GetLastWin32Error()})");
                        }
                    }
                    catch
                    {
                        TerminateProcess(processInfo.Process, 1);
                        throw;
                    }
                    finally
                    {
                        NativeMethods.CloseHandle(processInfo.Thread);
                        NativeMethods.CloseHandle(processInfo.Process);
                    }
                    return (int)processInfo.ProcessId;
                }
                finally
                {
                    Marshal.FreeHGlobal(environmentHandle);
                }
            }
            finally
            {
                NativeMethods.CloseHandle(sessionToken);
            }
        }
        finally
        {
            NativeMethods.CloseHandle(token);
        }
    }

    /// 実行プロセス用の Job object。サービスのプロセスが終われば実行プロセスも終わる。
    private static IntPtr EnsureAgentJob()
    {
        if (_agentJob != IntPtr.Zero)
        {
            return _agentJob;
        }
        var job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero)
        {
            throw new InvalidOperationException(
                $"Job object を作れませんでした (エラー {Marshal.GetLastWin32Error()})");
        }
        var limits = new JobObjectExtendedLimitInformation
        {
            BasicLimitInformation = new JobObjectBasicLimitInformation
            {
                LimitFlags = JobObjectLimitKillOnJobClose,
            },
        };
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformationClass,
                ref limits, Marshal.SizeOf<JobObjectExtendedLimitInformation>()))
        {
            var error = Marshal.GetLastWin32Error();
            NativeMethods.CloseHandle(job);
            throw new InvalidOperationException(
                $"Job object の制限を設定できませんでした (エラー {error})");
        }
        _agentJob = job;
        return job;
    }

    /// SYSTEM の環境に、展開先と一時フォルダ (管理者だけ書ける場所) を足した環境ブロックを作る。
    private static byte[] BuildEnvironment(IntPtr token)
    {
        var variables = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (CreateEnvironmentBlock(out var block, token, false))
        {
            try
            {
                var text = Marshal.PtrToStringUni(block) ?? "";
                // 環境ブロックはヌル区切りで、空文字列で終わる。PtrToStringUni は最初の区切りで
                // 止まるので、バイト列として読み直す
                var length = 0;
                while (Marshal.ReadInt16(block, length) != 0
                       || Marshal.ReadInt16(block, length + 2) != 0)
                {
                    length += 2;
                    if (length > 1024 * 1024)
                    {
                        break;
                    }
                }
                text = Marshal.PtrToStringUni(block, length / 2) ?? "";
                foreach (var entry in text.Split('\0', StringSplitOptions.RemoveEmptyEntries))
                {
                    var equals = entry.IndexOf('=');
                    if (equals > 0)
                    {
                        variables[entry[..equals]] = entry[(equals + 1)..];
                    }
                }
            }
            finally
            {
                DestroyEnvironmentBlock(block);
            }
        }
        var install = ServiceSecurity.InstallDirectory;
        variables["DOTNET_BUNDLE_EXTRACT_BASE_DIR"] = Path.Combine(install, "extract");
        variables["TEMP"] = Path.Combine(install, "temp");
        variables["TMP"] = Path.Combine(install, "temp");
        var builder = new StringBuilder();
        foreach (var (name, value) in variables.OrderBy(pair => pair.Key, StringComparer.OrdinalIgnoreCase))
        {
            builder.Append(name).Append('=').Append(value).Append('\0');
        }
        builder.Append('\0');
        return Encoding.Unicode.GetBytes(builder.ToString());
    }

    private static uint Handler(uint control, uint eventType, IntPtr eventData, IntPtr context)
    {
        switch (control)
        {
            case ServiceControlStop:
            case ServiceControlShutdown:
                ReportStatus(ServiceStopPending, waitHint: 10000);
                StopRequested.Set();
                return 0;
            case ServiceControlInterrogate:
                ReportStatus(StopRequested.IsSet ? ServiceStopPending : ServiceRunning,
                    waitHint: StopRequested.IsSet ? 10000u : 0u);
                return 0;
            case ServiceControlSessionChange:
                // セッションの切り替わりは監督ループがすぐ気づくよう、待ちを解くだけにする
                return 0;
            default:
                return 0;
        }
    }

    private static void ReportStatus(uint state, uint waitHint = 0, uint exitCode = 0)
    {
        var status = new ServiceStatus
        {
            ServiceType = ServiceWin32OwnProcess,
            CurrentState = state,
            ControlsAccepted = state == ServiceRunning
                ? ServiceAcceptStop | ServiceAcceptShutdown | ServiceAcceptSessionChange
                : 0,
            Win32ExitCode = exitCode,
            WaitHint = waitHint,
        };
        SetServiceStatus(_statusHandle, ref status);
    }

    private const uint ServiceWin32OwnProcess = 0x00000010;
    private const uint ServiceStopped = 1;
    private const uint ServiceStartPending = 2;
    private const uint ServiceStopPending = 3;
    private const uint ServiceRunning = 4;
    private const uint ServiceAcceptStop = 0x00000001;
    private const uint ServiceAcceptShutdown = 0x00000004;
    private const uint ServiceAcceptSessionChange = 0x00000080;
    private const uint ServiceControlStop = 1;
    private const uint ServiceControlInterrogate = 4;
    private const uint ServiceControlShutdown = 5;
    private const uint ServiceControlSessionChange = 14;
    private const int WtsUserName = 5;

    private const uint TokenAssignPrimary = 0x0001;
    private const uint TokenDuplicate = 0x0002;
    private const uint TokenQuery = 0x0008;
    private const uint TokenAdjustDefault = 0x0080;
    private const uint TokenAdjustSessionId = 0x0100;
    private const int SecurityImpersonation = 2;
    private const int TokenPrimary = 1;
    private const int TokenSessionIdClass = 12;
    private const uint CreateUnicodeEnvironment = 0x00000400;
    private const uint CreateNoWindow = 0x08000000;
    private const uint CreateSuspended = 0x00000004;
    private const uint StartfUseShowWindow = 0x00000001;
    private const int JobObjectExtendedLimitInformationClass = 9;
    private const uint JobObjectLimitKillOnJobClose = 0x00002000;

    private delegate uint ServiceControlHandler(
        uint control, uint eventType, IntPtr eventData, IntPtr context);

    private delegate void ServiceMainFunction(uint argumentCount, IntPtr arguments);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ServiceTableEntry
    {
        public string? ServiceName;
        public ServiceMainFunction? ServiceMain;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ServiceStatus
    {
        public uint ServiceType;
        public uint CurrentState;
        public uint ControlsAccepted;
        public uint Win32ExitCode;
        public uint ServiceSpecificExitCode;
        public uint CheckPoint;
        public uint WaitHint;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int Size;
        public string? Reserved;
        public string? Desktop;
        public string? Title;
        public uint X;
        public uint Y;
        public uint XSize;
        public uint YSize;
        public uint XCountChars;
        public uint YCountChars;
        public uint FillAttribute;
        public uint Flags;
        public ushort ShowWindow;
        public ushort Reserved2;
        public IntPtr Reserved2Pointer;
        public IntPtr StdInput;
        public IntPtr StdOutput;
        public IntPtr StdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInformation
    {
        public IntPtr Process;
        public IntPtr Thread;
        public uint ProcessId;
        public uint ThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectBasicLimitInformation
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JobObjectExtendedLimitInformation
    {
        public JobObjectBasicLimitInformation BasicLimitInformation;
        public IoCounters IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool StartServiceCtrlDispatcher(ServiceTableEntry[] serviceTable);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr RegisterServiceCtrlHandlerEx(
        string serviceName, ServiceControlHandler handler, IntPtr context);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetServiceStatus(IntPtr statusHandle, ref ServiceStatus status);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool DuplicateTokenEx(IntPtr existingToken, uint desiredAccess,
        IntPtr tokenAttributes, int impersonationLevel, int tokenType, out IntPtr newToken);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(IntPtr token, int informationClass,
        ref uint information, uint length);

    [DllImport("userenv.dll", SetLastError = true)]
    private static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, bool inherit);

    [DllImport("userenv.dll", SetLastError = true)]
    private static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessAsUser(IntPtr token, string applicationName,
        string commandLine, IntPtr processAttributes, IntPtr threadAttributes,
        bool inheritHandles, uint creationFlags, IntPtr environment, string currentDirectory,
        ref StartupInfo startupInfo, out ProcessInformation processInformation);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr jobAttributes, string? name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr job, int informationClass,
        ref JobObjectExtendedLimitInformation information, int informationLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint ResumeThread(IntPtr thread);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateProcess(IntPtr process, uint exitCode);
}
