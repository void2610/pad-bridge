<#
.SYNOPSIS
  install-service.ps1 / uninstall-service.ps1 共通の部品。単体では実行しない。

.DESCRIPTION
  元の単体起動の Host を戻すとき、管理者の SSH (セッション 0・管理者権限) から
  Start-Process すると、利用者のデスクトップでは使えない形で起動してしまう。
  管理者だけではトークンのセッションを移せない (SeTcbPrivilege が要る。w1 で実測)
  ので、一時的なスケジュール タスクをサインイン中の利用者・対話ログオン・
  普通の権限 (Medium) で登録して起動し、タスクはすぐ消す。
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

public static class PadBridgeLegacyLauncher
{
    private const uint TokenAssignPrimary = 0x0001;
    private const uint TokenDuplicate = 0x0002;
    private const uint TokenQuery = 0x0008;
    private const uint TokenAdjustDefault = 0x0080;
    private const uint TokenAdjustSessionId = 0x0100;
    private const uint ProcessQueryInformation = 0x0400;
    private const int SecurityImpersonation = 2;
    private const int TokenPrimary = 1;
    private const int TokenIntegrityLevel = 25;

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
    private static extern bool GetTokenInformation(IntPtr token, int informationClass,
        IntPtr information, uint length, out uint returnedLength);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthorityCount(IntPtr sid);

    [DllImport("advapi32.dll")]
    private static extern IntPtr GetSidSubAuthority(IntPtr sid, uint subAuthority);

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

# サインイン中のセッションと利用者を特定する。何も起動しない。
# 使えなければ例外を投げる (呼び出し側は元の Host を止めずに終わる)
function Get-LegacyHostSessionProbe {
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
    $shell = Get-CimInstance Win32_Process -Filter "ProcessId = $($values.shellPid)"
    $owner = Invoke-CimMethod -InputObject $shell -MethodName GetOwner
    if (-not $owner -or -not $owner.User) {
        throw 'サインイン中の利用者を特定できませんでした。元の Host を戻せないので止めます'
    }
    return [pscustomobject]@{
        SessionId = [int]$values.session
        ShellPid  = [int]$values.shellPid
        Integrity = [int]$values.integrity
        UserName  = "$($owner.Domain)\$($owner.User)"
    }
}

# 元の Host をサインイン中のセッションの普通の権限で起動し、
# PID・セッション・整合性レベル・ポートの待ち受けまで確かめる。
# 一時的なスケジュール タスクで起動し、タスクは起動を確かめたらすぐ消す
# (消しても起動した Host は動き続ける。w1 で実測)
function Start-LegacyHostInUserSession {
    param(
        [Parameter(Mandatory = $true)][string]$ExePath,
        [string]$Arguments = '',
        [Parameter(Mandatory = $true)][int]$Port,
        [int]$TimeoutSeconds = 30
    )
    $probe = Get-LegacyHostSessionProbe -ExePath $ExePath
    $taskName = 'PadBridgeLegacyRestart-' + [Guid]::NewGuid().ToString('N')
    $processId = $null
    # 失敗したときに、今回起動した分だけを片付けられるよう先に控える
    # (別のポートで動いている同じ exe は触らない)
    $existingProcessIds = @(Get-CimInstance Win32_Process `
        -Filter "Name = 'PadBridge.WindowsHost.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ExecutablePath -eq $ExePath } |
        ForEach-Object { $_.ProcessId })
    try {
        $action = New-ScheduledTaskAction -Execute $ExePath -Argument $Arguments `
            -WorkingDirectory (Split-Path -Parent $ExePath)
        $principal = New-ScheduledTaskPrincipal -UserId $probe.UserName `
            -LogonType Interactive -RunLevel Limited
        # 実行時間の制限は無し (PT0S)。制限があると、タスクを消したあとも
        # 動いている Host に制限が効いて止められるおそれがある。
        # 優先度は普通 (5)。既定の 7 は通常より低い優先度になる
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
        $settings.Priority = 5
        Register-ScheduledTask -TaskName $taskName -Action $action `
            -Principal $principal -Settings $settings | Out-Null
        Start-ScheduledTask -TaskName $taskName
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        while ((Get-Date) -lt $deadline) {
            $listening = @(Get-NetTCPConnection -LocalPort $Port -State Listen `
                -ErrorAction SilentlyContinue)
            foreach ($connection in $listening) {
                $candidate = Get-CimInstance Win32_Process `
                    -Filter "ProcessId = $($connection.OwningProcess)" `
                    -ErrorAction SilentlyContinue
                if ($candidate -and $candidate.ExecutablePath -eq $ExePath -and
                    $existingProcessIds -notcontains $candidate.ProcessId) {
                    $processId = $candidate.ProcessId
                    break
                }
            }
            if ($processId) {
                $sessionId = [PadBridgeLegacyLauncher]::GetSession($processId)
                $integrity = [PadBridgeLegacyLauncher]::GetIntegrity($processId)
                if ($sessionId -ne $probe.SessionId -or $integrity -ne 8192) {
                    throw ("戻した Host のセッションか権限が違います" +
                        " (セッション $sessionId、整合性レベル $integrity)")
                }
                $priorityClass = $null
                try {
                    $priorityClass = (Get-Process -Id $processId).PriorityClass.ToString()
                } catch {
                    $priorityClass = $null
                }
                return [pscustomobject]@{
                    ProcessId     = $processId
                    SessionId     = $sessionId
                    Integrity     = $integrity
                    Port          = $Port
                    PriorityClass = $priorityClass
                }
            }
            Start-Sleep -Milliseconds 500
        }
        throw "戻した Host が $TimeoutSeconds 秒以内にポート $Port で待ち受けませんでした"
    } catch {
        # 確かめられなかった起動は残さない。別のポートへ逃げて待ち受けた分も含め、
        # 今回増えた同じ exe のプロセスだけを止める
        $startedProcessIds = @(Get-CimInstance Win32_Process `
            -Filter "Name = 'PadBridge.WindowsHost.exe'" -ErrorAction SilentlyContinue |
            Where-Object {
                $_.ExecutablePath -eq $ExePath -and
                $existingProcessIds -notcontains $_.ProcessId
            } |
            ForEach-Object { $_.ProcessId })
        foreach ($startedProcessId in $startedProcessIds) {
            Stop-Process -Id $startedProcessId -Force -ErrorAction SilentlyContinue
        }
        if ($processId -and $startedProcessIds -notcontains $processId) {
            Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
        }
        throw
    } finally {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false `
            -ErrorAction SilentlyContinue
    }
}

# 戻し方が本当に使えるかを、元の Host を止める前に確かめる。
# トークンを読むだけでなく、空いている別のポートで元の Host を実際に起動し、
# 利用者のセッション・整合性レベル 8192・待ち受けまで見て、終わらせてから戻る。
# 確認用の起動はループバックだけ・入力はログのみにし、本物の設定とログは触らない。
# 使えなければ例外を投げる (呼び出し側は元の Host を止めずに終わる)
function Test-LegacyHostRestart {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    $probe = Get-LegacyHostSessionProbe -ExePath $ExePath
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        $probePort = ([Net.IPEndPoint]$listener.LocalEndpoint).Port
    } finally {
        $listener.Stop()
    }
    $stamp = [Guid]::NewGuid().ToString('N')
    $probeLog = Join-Path $env:TEMP "padbridge-legacy-probe-$stamp.log"
    $probeSettings = Join-Path $env:TEMP "padbridge-legacy-probe-$stamp.json"
    $arguments = "--port $probePort --loopback --input-log-only" +
        " --log `"$probeLog`" --settings `"$probeSettings`""
    $started = $null
    try {
        $started = Start-LegacyHostInUserSession -ExePath $ExePath `
            -Arguments $arguments -Port $probePort
        if ($started.SessionId -ne $probe.SessionId -or $started.Integrity -ne 8192) {
            throw ("確認用の Host のセッションか権限が違います" +
                " (セッション $($started.SessionId)、整合性レベル $($started.Integrity))")
        }
    } finally {
        if ($started) {
            Stop-Process -Id $started.ProcessId -Force -ErrorAction SilentlyContinue
            $deadline = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $deadline -and
                (Get-Process -Id $started.ProcessId -ErrorAction SilentlyContinue)) {
                Start-Sleep -Milliseconds 250
            }
            if (Get-Process -Id $started.ProcessId -ErrorAction SilentlyContinue) {
                throw "確認用の Host (PID $($started.ProcessId)) を終わらせられませんでした"
            }
            $deadline = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $deadline -and
                (Get-NetTCPConnection -LocalPort $probePort -State Listen `
                    -ErrorAction SilentlyContinue)) {
                Start-Sleep -Milliseconds 250
            }
            if (Get-NetTCPConnection -LocalPort $probePort -State Listen `
                    -ErrorAction SilentlyContinue) {
                throw "確認用の Host のポート $probePort が空きませんでした"
            }
        }
        Remove-Item -LiteralPath $probeLog, $probeSettings -Force `
            -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{
        SessionId      = $probe.SessionId
        ShellPid       = $probe.ShellPid
        Integrity      = $probe.Integrity
        UserName       = $probe.UserName
        ProbeProcessId = $started.ProcessId
        ProbePort      = $probePort
        ProbeSessionId = $started.SessionId
        ProbeIntegrity = $started.Integrity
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
