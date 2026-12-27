<#
.SYNOPSIS
  install-service.ps1 / uninstall-service.ps1 共通の部品。単体では実行しない。

.DESCRIPTION
  元の単体起動の Host を戻すとき、管理者の SSH (セッション 0・管理者権限) から
  Start-Process すると、利用者のデスクトップでは使えない形で起動してしまう。
  ここではサインイン中のコンソール セッションのシェル (explorer.exe) のトークンを
  複製して、そのセッションの普通の権限 (Medium) で起動する。
  起動できたかどうかは PID・セッション・整合性レベル・待ち受けまで確かめる。
#>

function Initialize-LegacyHostLauncher {
    # Windows PowerShell 5.1 の Add-Type は古い C# しか使えない (out var などは書けない)
    if ('PadBridgeLegacyLauncher' -as [type]) {
        return
    }
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class PadBridgeLegacyLauncher
{
    private const uint TokenAssignPrimary = 0x0001;
    private const uint TokenDuplicate = 0x0002;
    private const uint TokenQuery = 0x0008;
    private const uint TokenAdjustDefault = 0x0080;
    private const uint TokenAdjustSessionId = 0x0100;
    private const uint ProcessQueryInformation = 0x0400;
    private const uint CreateUnicodeEnvironment = 0x00000400;
    private const int SecurityImpersonation = 2;
    private const int TokenPrimary = 1;
    private const int TokenIntegrityLevel = 25;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct StartupInfo
    {
        public int Size;
        public string Reserved;
        public string Desktop;
        public string Title;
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

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct ProcessEntry32
    {
        public uint Size;
        public uint Usage;
        public uint ProcessId;
        public IntPtr DefaultHeapId;
        public uint ModuleId;
        public uint Threads;
        public uint ParentProcessId;
        public int PriorityClassBase;
        public uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string ExeFile;
    }

    [DllImport("kernel32.dll")]
    private static extern uint WTSGetActiveConsoleSessionId();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool ProcessIdToSessionId(uint processId, out uint sessionId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint processId);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32FirstW(IntPtr snapshot, ref ProcessEntry32 entry);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Process32NextW(IntPtr snapshot, ref ProcessEntry32 entry);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inheritHandle, uint processId);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool DuplicateTokenEx(IntPtr existingToken, uint desiredAccess,
        IntPtr tokenAttributes, int impersonationLevel, int tokenType, out IntPtr newToken);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool SetTokenInformation(IntPtr token, int informationClass,
        ref uint information, uint length);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(IntPtr token, int informationClass,
        IntPtr information, uint length, out uint returnedLength);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint subAuthority);

    [DllImport("userenv.dll", SetLastError = true)]
    private static extern bool CreateEnvironmentBlock(out IntPtr environment, IntPtr token, bool inherit);

    [DllImport("userenv.dll", SetLastError = true)]
    private static extern bool DestroyEnvironmentBlock(IntPtr environment);

    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessWithTokenW(IntPtr token, uint logonFlags,
        string applicationName, StringBuilder commandLine, uint creationFlags,
        IntPtr environment, string currentDirectory, ref StartupInfo startupInfo,
        out ProcessInformation processInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr handle);

    private static int IntegrityOfToken(IntPtr token)
    {
        uint length;
        GetTokenInformation(token, TokenIntegrityLevel, IntPtr.Zero, 0, out length);
        if (length == 0)
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "整合性レベルを読めませんでした");
        }
        var buffer = Marshal.AllocHGlobal((int)length);
        try
        {
            uint returned;
            if (!GetTokenInformation(token, TokenIntegrityLevel, buffer, length, out returned))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "整合性レベルを読めませんでした");
            }
            var sid = Marshal.ReadIntPtr(buffer);
            var count = Marshal.ReadByte(GetSidSubAuthorityCount(sid));
            return Marshal.ReadInt32(GetSidSubAuthority(sid, (uint)(count - 1)));
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    private static uint FindShellProcess(uint sessionId)
    {
        var snapshot = CreateToolhelp32Snapshot(0x00000002, 0);
        if (snapshot == new IntPtr(-1))
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "プロセスの一覧を読めませんでした");
        }
        try
        {
            var entry = new ProcessEntry32 { Size = (uint)Marshal.SizeOf<ProcessEntry32>() };
            if (!Process32FirstW(snapshot, ref entry))
            {
                return 0;
            }
            do
            {
                uint processSession;
                if (string.Equals(entry.ExeFile, "explorer.exe", StringComparison.OrdinalIgnoreCase)
                    && ProcessIdToSessionId(entry.ProcessId, out processSession)
                    && processSession == sessionId)
                {
                    return entry.ProcessId;
                }
            }
            while (Process32NextW(snapshot, ref entry));
            return 0;
        }
        finally
        {
            CloseHandle(snapshot);
        }
    }

    // サインイン中のセッションのシェルのトークンを複製する。呼び出し側が閉じること
    private static IntPtr DuplicateShellToken(out uint sessionId, out uint shellProcessId,
        out int integrity)
    {
        sessionId = WTSGetActiveConsoleSessionId();
        if (sessionId == 0xFFFFFFFF)
        {
            throw new InvalidOperationException("サインイン中のコンソール セッションがありません");
        }
        shellProcessId = FindShellProcess(sessionId);
        if (shellProcessId == 0)
        {
            throw new InvalidOperationException(
                "サインイン中のセッションにシェル (explorer.exe) が見つかりません");
        }
        var shell = OpenProcess(ProcessQueryInformation, false, shellProcessId);
        if (shell == IntPtr.Zero)
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(),
                "シェルのプロセスを開けませんでした");
        }
        try
        {
            IntPtr token;
            if (!OpenProcessToken(shell, TokenDuplicate | TokenQuery, out token))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(),
                    "シェルのトークンを開けませんでした");
            }
            try
            {
                IntPtr duplicated;
                if (!DuplicateTokenEx(token,
                        TokenAssignPrimary | TokenDuplicate | TokenQuery
                        | TokenAdjustDefault | TokenAdjustSessionId,
                        IntPtr.Zero, SecurityImpersonation, TokenPrimary, out duplicated))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(),
                        "シェルのトークンを複製できませんでした");
                }
                integrity = IntegrityOfToken(duplicated);
                return duplicated;
            }
            finally
            {
                CloseHandle(token);
            }
        }
        finally
        {
            CloseHandle(shell);
        }
    }

    // 戻し方が使えるかの事前確認。何も起動せず、セッションと整合性レベルだけ返す
    public static string Probe()
    {
        uint sessionId;
        uint shellProcessId;
        int integrity;
        var token = DuplicateShellToken(out sessionId, out shellProcessId, out integrity);
        CloseHandle(token);
        return string.Format("session={0};shellPid={1};integrity={2}", sessionId, shellProcessId, integrity);
    }

    // サインイン中のセッションの普通の権限で起動し、PID を返す
    public static int Launch(string exePath, string arguments, string workingDirectory)
    {
        uint sessionId;
        uint shellProcessId;
        int integrity;
        var token = DuplicateShellToken(out sessionId, out shellProcessId, out integrity);
        try
        {
            // CreateProcessWithTokenW は、明示しないと呼び出し側のセッション (0) で
            // 起動してしまう。複製したトークンのセッションを利用者のものに明示する
            if (!SetTokenInformation(token, 12, ref sessionId, sizeof(uint)))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(),
                    "トークンのセッションを設定できませんでした");
            }
            IntPtr environment;
            if (!CreateEnvironmentBlock(out environment, token, false))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(),
                    "利用者の環境を作れませんでした");
            }
            try
            {
                // Desktop は指定しない。セッション 0 から winsta0\default を名指しすると
                // 付け先のデスクトップへのアクセスが無く、DLL 初期化失敗 (0xC0000142) で
                // すぐに終わる (w1 で実測)。指定しなければトークンのセッションの
                // 既定のデスクトップで起動する
                var startup = new StartupInfo
                {
                    Size = Marshal.SizeOf<StartupInfo>(),
                    Flags = 0x00000001,
                    ShowWindow = 1,
                };
                var commandLine = new StringBuilder();
                commandLine.Append('"').Append(exePath).Append('"');
                if (!string.IsNullOrWhiteSpace(arguments))
                {
                    commandLine.Append(' ').Append(arguments);
                }
                ProcessInformation processInfo;
                if (!CreateProcessWithTokenW(token, 0, exePath, commandLine,
                        CreateUnicodeEnvironment, environment, workingDirectory,
                        ref startup, out processInfo))
                {
                    throw new Win32Exception(Marshal.GetLastWin32Error(),
                        "利用者のセッションで起動できませんでした");
                }
                CloseHandle(processInfo.Thread);
                CloseHandle(processInfo.Process);
                return (int)processInfo.ProcessId;
            }
            finally
            {
                DestroyEnvironmentBlock(environment);
            }
        }
        finally
        {
            CloseHandle(token);
        }
    }

    public static int GetIntegrity(int processId)
    {
        var process = OpenProcess(ProcessQueryInformation, false, (uint)processId);
        if (process == IntPtr.Zero)
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "プロセスを開けませんでした");
        }
        try
        {
            IntPtr token;
            if (!OpenProcessToken(process, TokenQuery, out token))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "トークンを開けませんでした");
            }
            try
            {
                return IntegrityOfToken(token);
            }
            finally
            {
                CloseHandle(token);
            }
        }
        finally
        {
            CloseHandle(process);
        }
    }

    public static int GetSession(int processId)
    {
        uint sessionId;
        if (!ProcessIdToSessionId((uint)processId, out sessionId))
        {
            throw new Win32Exception(Marshal.GetLastWin32Error(), "セッションを読めませんでした");
        }
        return (int)sessionId;
    }
}
"@
}

# 戻し方が使えるかを、元の Host を止める前に確かめる。
# 使えなければ例外を投げる (呼び出し側は元の Host を止めずに終わる)
function Test-LegacyHostRestart {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        throw "元の Host の exe が見つかりません: $ExePath"
    }
    Initialize-LegacyHostLauncher
    $probe = [PadBridgeLegacyLauncher]::Probe()
    $values = @{}
    foreach ($pair in $probe.Split(';')) {
        $parts = $pair.Split('=', 2)
        $values[$parts[0]] = $parts[1]
    }
    # Medium (8192) でなければ、戻した Host が利用者のデスクトップで普通に使えない
    if ([int]$values.integrity -ne 8192) {
        throw ("サインイン中のセッションの権限が普通の権限 (Medium) ではありません" +
            " (整合性レベル $($values.integrity))。元の Host を戻せないので止めます")
    }
    return [pscustomobject]@{
        SessionId = [int]$values.session
        ShellPid  = [int]$values.shellPid
        Integrity = [int]$values.integrity
    }
}

# 元の Host をサインイン中のセッションの普通の権限で起動し、
# PID・セッション・整合性レベル・ポートの待ち受けまで確かめる
function Start-LegacyHostInUserSession {
    param(
        [Parameter(Mandatory = $true)][string]$ExePath,
        [string]$Arguments = '',
        [Parameter(Mandatory = $true)][int]$Port,
        [int]$TimeoutSeconds = 30
    )
    $probe = Test-LegacyHostRestart -ExePath $ExePath
    $workingDirectory = Split-Path -Parent $ExePath
    $processId = [PadBridgeLegacyLauncher]::Launch($ExePath, $Arguments, $workingDirectory)
    try {
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
            if (-not $process) {
                throw "戻した Host (PID $processId) がすぐに終わりました"
            }
            $listening = Get-NetTCPConnection -LocalPort $Port -State Listen `
                -ErrorAction SilentlyContinue |
                Where-Object { $_.OwningProcess -eq $processId }
            if ($listening) {
                $sessionId = [PadBridgeLegacyLauncher]::GetSession($processId)
                $integrity = [PadBridgeLegacyLauncher]::GetIntegrity($processId)
                if ($sessionId -ne $probe.SessionId -or $integrity -ne 8192) {
                    throw ("戻した Host のセッションか権限が違います" +
                        " (セッション $sessionId、整合性レベル $integrity)")
                }
                return [pscustomobject]@{
                    ProcessId = $processId
                    SessionId = $sessionId
                    Integrity = $integrity
                    Port      = $Port
                }
            }
            Start-Sleep -Milliseconds 500
        }
        throw "戻した Host (PID $processId) が $TimeoutSeconds 秒以内にポート $Port で待ち受けませんでした"
    } catch {
        # 確かめられなかった起動は残さない
        Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
        throw
    }
}

# そのアドレスが Tailscale のものかどうか (IPv4 100.64.0.0/10、IPv6 fd7a:115c:a1e0::/48)
function Test-TailscaleAddress {
    param([Parameter(Mandatory = $true)][string]$Address)
    $parsed = $null
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$parsed)) {
        return $false
    }
    $bytes = $parsed.GetAddressBytes()
    if ($bytes.Length -eq 4) {
        return $bytes[0] -eq 100 -and ($bytes[1] -band 0xC0) -eq 64
    }
    if ($bytes.Length -eq 16) {
        $prefix = @(0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0)
        for ($i = 0; $i -lt $prefix.Length; $i++) {
            if ($bytes[$i] -ne $prefix[$i]) {
                return $false
            }
        }
        return $true
    }
    return $false
}

function Get-TailscaleAddresses {
    return @(Get-NetIPAddress -ErrorAction SilentlyContinue |
        Where-Object { Test-TailscaleAddress -Address $_.IPAddress } |
        ForEach-Object { $_.IPAddress })
}

# サービスの実行プロセスの一覧。SYSTEM のプロセスは WMI で ExecutablePath と
# CommandLine が空になるので、名前・セッション・所有者 (SYSTEM) で見分ける。
# サービス本体はセッション 0、元の Host は利用者の所有なので、どちらも入らない
function Get-ServiceAgentProcesses {
    $agents = @()
    foreach ($process in Get-CimInstance Win32_Process `
            -Filter "Name = 'PadBridge.WindowsHost.exe'") {
        if ($process.SessionId -eq 0) {
            continue
        }
        $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwner `
            -ErrorAction SilentlyContinue
        if ($owner -and $owner.User -eq 'SYSTEM') {
            $agents += $process
        }
    }
    return $agents
}
