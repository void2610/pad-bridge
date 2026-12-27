<#
.SYNOPSIS
  PadBridge Windows Host を SYSTEM サービスとして入れる (管理者の PowerShell で実行)。

.DESCRIPTION
  配る exe (自己完結の単一ファイル) を Program Files の下へ置き、管理者だけが書ける
  権限にして、自動開始のサービス PadBridgeHost を登録して開始する。
  今までの単体起動の Host が動いていれば止め、ポートを引き継ぐ。
  実行プロセスが時間内に Tailscale のアドレスで待ち受けなければ失敗とし、
  入れたものを戻して、元の Host をサインイン中のセッションの普通の権限で
  起動し直す (PID・セッション・整合性レベル・待ち受けまで確かめる)。
  更新に失敗したときは、前の版のサービスが待ち受けるまで確かめる。

  -SideBySide を付けると、元の Host を止めずに横に入れる。ポートは元の Host と
  別のものを使い (既定 29611)、ファイアウォールの規則は足さない。
  確認が終わったら uninstall-service.ps1 で外せる。

  -CheckLegacyRestartOnly を付けると、install はせず、元の Host を空いている
  別のポートで実際に起動して戻し方が使えるかだけを確かめて終わる。

  ファイアウォールの規則は -AddFirewallRule を明示したときだけ足す
  (受信・プライベート ネットワークだけ。既存の規則の範囲は広げない)。
  サービスは Tailscale のアドレスだけで待ち受け、接続元は tailscaled へ問い合わせて
  同じ利用者の iOS 端末か、-AllowedStableId で足した端末だけを通す。
  LegacyHost.ps1 が同じフォルダにあることが必要。

.EXAMPLE
  .\install-service.ps1 -ExePath .\publish\PadBridge.WindowsHost.exe -AddFirewallRule

.EXAMPLE
  .\install-service.ps1 -ExePath .\publish\PadBridge.WindowsHost.exe -SideBySide -Port 29611
#>
[CmdletBinding()]
param(
    [string]$ExePath,
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'PadBridge'),
    [int]$Port = 29610,
    [string]$HostName,
    [string[]]$AllowedStableId = @(),
    [string]$TailscalePath = (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'),
    [string]$LegacyExePath = (Join-Path $env:LOCALAPPDATA 'Programs\PadBridge\PadBridge.WindowsHost.exe'),
    [switch]$AddFirewallRule,
    [switch]$SideBySide,
    [switch]$CheckLegacyRestartOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'LegacyHost.ps1')
$ServiceName = 'PadBridgeHost'
$FirewallRuleName = 'PadBridge Windows Host (Service)'
$InstalledExe = Join-Path $InstallDir 'PadBridge.WindowsHost.exe'
$ConfigPath = Join-Path $InstallDir 'service-config.json'
$MarkerPath = Join-Path $InstallDir '.padbridge-install.json'
$BackupDir = Join-Path $InstallDir 'backup'

function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Set-AdminOnlyAcl {
    param([string]$Path, [bool]$AllowUsersReadExecute = $false)
    $acl = Get-Acl -LiteralPath $Path
    # 継承を切り、SYSTEM と Administrators だけが書けるようにする
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @($acl.Access)) {
        [void]$acl.RemoveAccessRule($rule)
    }
    $isDirectory = (Get-Item -LiteralPath $Path).PSIsContainer
    $inheritance = 'None'
    if ($isDirectory) {
        $inheritance = 'ContainerInherit, ObjectInherit'
    }
    $system = New-Object Security.Principal.SecurityIdentifier('S-1-5-18')
    $admins = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $users = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-545')
    foreach ($sid in @($system, $admins)) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule(
            $sid, 'FullControl', $inheritance, 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    if ($AllowUsersReadExecute) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule(
            $users, 'ReadAndExecute', $inheritance, 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    $acl.SetOwner($admins)
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Write-JsonFile {
    param([string]$Path, $Value)
    $json = $Value | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($Path, $json, (New-Object Text.UTF8Encoding($false)))
}

# 入れ替えるポートを待ち受けている元の Host だけを返す。
# 同じ exe が別のポートで動いていても対象にしない (止めない)
function Get-LegacyHost {
    param([Parameter(Mandatory = $true)][int]$Port)
    if (-not (Test-Path -LiteralPath $LegacyExePath)) {
        return @()
    }
    $ownerIds = @(Get-NetTCPConnection -LocalPort $Port -State Listen `
        -ErrorAction SilentlyContinue |
        ForEach-Object { $_.OwningProcess } | Select-Object -Unique)
    if ($ownerIds.Count -eq 0) {
        return @()
    }
    return @(Get-CimInstance Win32_Process -Filter "Name = 'PadBridge.WindowsHost.exe'" |
        Where-Object {
            $_.ExecutablePath -eq $LegacyExePath -and $ownerIds -contains $_.ProcessId
        })
}

# どのポートでもよいので、待ち受けている元の Host を 1 つ返す (横入れの記録用)。
# 止める対象の判定には使わない
function Get-AnyListeningLegacyHost {
    if (-not (Test-Path -LiteralPath $LegacyExePath)) {
        return $null
    }
    $processes = @(Get-CimInstance Win32_Process `
        -Filter "Name = 'PadBridge.WindowsHost.exe'" |
        Where-Object { $_.ExecutablePath -eq $LegacyExePath })
    foreach ($process in $processes) {
        $listen = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
            Where-Object { $_.OwningProcess -eq $process.ProcessId } |
            Select-Object -First 1
        if ($listen) {
            return [pscustomobject]@{
                Process = $process
                Port    = $listen.LocalPort
            }
        }
    }
    return $null
}

function Get-LegacyArguments {
    param($Process, [int]$FallbackPort)
    $commandLine = $Process.CommandLine
    if ($commandLine) {
        $quoted = '"' + $LegacyExePath + '"'
        if ($commandLine.StartsWith($quoted, [StringComparison]::OrdinalIgnoreCase)) {
            $arguments = $commandLine.Substring($quoted.Length).Trim()
            if ($arguments) {
                return $arguments
            }
        } elseif ($commandLine.StartsWith($LegacyExePath,
                [StringComparison]::OrdinalIgnoreCase)) {
            $arguments = $commandLine.Substring($LegacyExePath.Length).Trim()
            if ($arguments) {
                return $arguments
            }
        }
    }
    return "--port $FallbackPort"
}

function Get-AgentProcesses {
    return @(Get-ServiceAgentProcesses)
}

function Wait-PortFree {
    param([int]$PortToWait, [int]$TimeoutSeconds = 10)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $listening = Get-NetTCPConnection -LocalPort $PortToWait -State Listen `
            -ErrorAction SilentlyContinue
        if (-not $listening) {
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# 実行プロセスが Tailscale のアドレスだけで待ち受けるまで待つ。
# 時間内に待ち受けなければ例外を投げ、呼び出し側が元に戻す
function Wait-AgentListening {
    param([int]$PortToWait, [int]$TimeoutSeconds = 60)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $agentSeen = $false
    while ((Get-Date) -lt $deadline) {
        # 単一の要素だと .Count が空になる (Windows PowerShell 5.1) ので @() で包む
        $agents = @(Get-AgentProcesses)
        if ($agents.Count -gt 0) {
            $agentSeen = $true
            $connections = @(Get-NetTCPConnection -LocalPort $PortToWait -State Listen `
                -ErrorAction SilentlyContinue |
                Where-Object { $agents.ProcessId -contains $_.OwningProcess })
            $outside = @($connections | Where-Object {
                -not (Test-TailscaleAddress -Address $_.LocalAddress) })
            if ($outside.Count -gt 0) {
                throw ("実行プロセスが Tailscale 以外のアドレスでも待ち受けています" +
                    " (ポート $PortToWait)。安全のため失敗として元に戻します")
            }
            if ($connections.Count -gt 0) {
                $agent = $agents | Where-Object {
                    $connections.OwningProcess -contains $_.ProcessId } | Select-Object -First 1
                return [pscustomobject]@{
                    ProcessId = $agent.ProcessId
                    SessionId = $agent.SessionId
                    Addresses = @($connections | ForEach-Object { $_.LocalAddress })
                }
            }
        }
        Start-Sleep -Seconds 1
    }
    if (-not $agentSeen) {
        throw '実行プロセスが起動しませんでした。logs\service.log と logs\agent.log を見てください'
    }
    throw ("実行プロセスが $TimeoutSeconds 秒以内に Tailscale のアドレスの" +
        "ポート $PortToWait で待ち受けませんでした。logs\agent.log を見てください")
}

function Stop-PadBridgeService {
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        try {
            (Get-Service -Name $ServiceName).WaitForStatus('Stopped', '00:00:30')
        } catch {
            Write-Warning 'サービスが止まるのを待てませんでした'
        }
    }
    # 実行プロセスが残っていたら止める (サービスの停止で一緒に止まるはず)
    foreach ($agent in Get-AgentProcesses) {
        Stop-Process -Id $agent.ProcessId -Force -ErrorAction SilentlyContinue
    }
}

# ---- 事前の確認 (何も止める前に全部確かめる) ----
if (-not (Test-Administrator)) {
    throw '管理者の PowerShell で実行してください'
}
if ($CheckLegacyRestartOnly) {
    $targets = @(Get-LegacyHost -Port $Port)
    if ($targets.Count -eq 0) {
        Write-Host "ポート $Port を待ち受けている元の Host はありません (止める対象なし)"
    } else {
        foreach ($target in $targets) {
            Write-Host ("止める対象はこの 1 つだけです: PID $($target.ProcessId)、" +
                "ポート $Port、$($target.ExecutablePath)")
        }
    }
    $check = Test-LegacyHostRestart -ExePath $LegacyExePath
    Write-Host ("戻し方の確認が通りました: 確認用の Host PID $($check.ProbeProcessId)、" +
        "ポート $($check.ProbePort)、セッション $($check.ProbeSessionId)、" +
        "整合性レベル $($check.ProbeIntegrity)。確認用の Host は終わらせました。")
    Write-Host 'install はしていません。元の Host は止めていません。'
    return
}
if (-not $ExePath) {
    throw '-ExePath を指定してください'
}
if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
    throw "exe が見つかりません: $ExePath"
}
if (-not (Test-Path -LiteralPath $TailscalePath -PathType Leaf)) {
    throw "tailscale.exe が見つかりません: $TailscalePath (サービスは Tailscale の相手だけを通します)"
}
if ($SideBySide -and $AddFirewallRule) {
    throw '-SideBySide ではファイアウォールの規則を足しません。-AddFirewallRule を外してください'
}
$programFiles = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\') + '\'
if (-not [IO.Path]::GetFullPath($InstallDir).StartsWith($programFiles,
        [StringComparison]::OrdinalIgnoreCase)) {
    throw "InstallDir は Program Files の下にしてください: $InstallDir"
}
foreach ($id in $AllowedStableId) {
    if ($id -match '\s' -or $id.Length -eq 0 -or $id.Length -gt 128) {
        throw "AllowedStableId に使えない識別子があります: $id"
    }
}
$installDirExisted = Test-Path -LiteralPath $InstallDir
$markerExisted = Test-Path -LiteralPath $MarkerPath
if ($installDirExisted -and -not $markerExisted -and
    @(Get-ChildItem -LiteralPath $InstallDir -Force).Count -gt 0) {
    throw "InstallDir に別のものがあるので止めます: $InstallDir"
}
$serviceExisted = $null -ne (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)
$existingMarker = $null
if ($markerExisted) {
    $existingMarker = Get-Content -LiteralPath $MarkerPath -Raw | ConvertFrom-Json
}

# 既存の設定は、明示されなかった項目を引き継ぐ
$existingConfig = $null
if (Test-Path -LiteralPath $ConfigPath) {
    $existingConfig = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
}
$previousPort = $null
if ($existingConfig -and $existingConfig.port) {
    $previousPort = [int]$existingConfig.port
}
if (-not $PSBoundParameters.ContainsKey('Port')) {
    if ($SideBySide -and -not $serviceExisted) {
        $Port = 29611
    } elseif ($previousPort) {
        $Port = $previousPort
    }
}
if ($Port -lt 1024 -or $Port -gt 65535) {
    throw "Port が範囲外です: $Port"
}
if (-not $HostName) {
    if ($existingConfig -and $existingConfig.hostName) {
        $HostName = $existingConfig.hostName
    } else {
        $HostName = $env:COMPUTERNAME
    }
}
if ($AllowedStableId.Count -eq 0 -and $existingConfig -and $existingConfig.allowedStableIds) {
    $AllowedStableId = @($existingConfig.allowedStableIds)
}

# Tailscale のアドレスが無ければ実行プロセスは待ち受けられない。
# 元の Host を止める前に止まる
if (@(Get-TailscaleAddresses).Count -eq 0) {
    throw 'Tailscale のアドレスがありません。Tailscale が動いているか確かめてから実行してください'
}

# 止める対象は、入れ替えるポートを待ち受けている元の Host だけ。
# 同じ exe が別のポートで動いていても止めない
$legacyProcesses = @(Get-LegacyHost -Port $Port)
if ($legacyProcesses.Count -gt 1) {
    throw ("ポート $Port を待ち受けている元の Host が複数あります" +
        " (PID $($legacyProcesses.ProcessId -join ', '))。どれを止めるか決められないので止めます")
}
$legacyWasRunning = $legacyProcesses.Count -gt 0
$legacyPort = $Port
$legacyArguments = $null
if ($legacyWasRunning) {
    # 今の起動の引数を引き継ぐ (戻すときに同じ形で起動する)
    $legacyArguments = Get-LegacyArguments -Process $legacyProcesses[0] `
        -FallbackPort $legacyPort
} elseif ($SideBySide) {
    # 横入れでは元の Host を止めないが、戻すときのために今の形を記録する
    $anyLegacy = Get-AnyListeningLegacyHost
    if ($anyLegacy) {
        $legacyWasRunning = $true
        $legacyPort = $anyLegacy.Port
        $legacyArguments = Get-LegacyArguments -Process $anyLegacy.Process `
            -FallbackPort $legacyPort
    } elseif ($existingMarker -and $existingMarker.legacyArguments) {
        $legacyArguments = $existingMarker.legacyArguments
        if ($existingMarker.legacyPort) {
            $legacyPort = [int]$existingMarker.legacyPort
        }
    }
} elseif ($existingMarker -and $existingMarker.legacyArguments) {
    $legacyArguments = $existingMarker.legacyArguments
    if ($existingMarker.legacyPort) {
        $legacyPort = [int]$existingMarker.legacyPort
    }
}

if ($SideBySide) {
    if ($legacyProcesses.Count -gt 0) {
        throw "-SideBySide では元の Host (ポート $Port) と別の -Port を指定してください"
    }
    $inUse = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if ($inUse -and -not $serviceExisted) {
        throw "ポート $Port はすでに使われています。別の -Port を指定してください"
    }
} else {
    # ポートを使っているのが元の Host と今の実行プロセス以外なら、止める前に止まる
    $knownPids = @($legacyProcesses.ProcessId) + @((Get-AgentProcesses).ProcessId)
    $others = @(Get-NetTCPConnection -LocalPort $Port -State Listen `
        -ErrorAction SilentlyContinue |
        Where-Object { $knownPids -notcontains $_.OwningProcess })
    if ($others.Count -gt 0) {
        throw "ポート $Port は別のプロセス (PID $($others[0].OwningProcess)) が使っています"
    }
    if ($legacyWasRunning) {
        # 戻し方が使えるかを、元の Host を止める前に確かめる
        $null = Test-LegacyHostRestart -ExePath $LegacyExePath
    }
}

$firewallAdded = $false
$legacyStopped = $false
$serviceCreated = $false
$backedUp = $false

try {
    # ---- 置き場所と exe と設定 ----
    foreach ($dir in @($InstallDir, (Join-Path $InstallDir 'extract'),
            (Join-Path $InstallDir 'temp'), (Join-Path $InstallDir 'logs'))) {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir | Out-Null
        }
    }
    Set-AdminOnlyAcl -Path $InstallDir -AllowUsersReadExecute $true
    foreach ($name in @('extract', 'temp', 'logs')) {
        Set-AdminOnlyAcl -Path (Join-Path $InstallDir $name)
    }

    if ($serviceExisted) {
        Stop-PadBridgeService
        if (-not (Wait-PortFree -PortToWait $Port)) {
            throw "ポート $Port が空きませんでした"
        }
    }
    if ((Test-Path -LiteralPath $InstalledExe) -or (Test-Path -LiteralPath $ConfigPath)) {
        if (-not (Test-Path -LiteralPath $BackupDir)) {
            New-Item -ItemType Directory -Path $BackupDir | Out-Null
        }
        Set-AdminOnlyAcl -Path $BackupDir
        if (Test-Path -LiteralPath $InstalledExe) {
            Copy-Item -LiteralPath $InstalledExe `
                -Destination (Join-Path $BackupDir 'PadBridge.WindowsHost.exe') -Force
        }
        if (Test-Path -LiteralPath $ConfigPath) {
            Copy-Item -LiteralPath $ConfigPath `
                -Destination (Join-Path $BackupDir 'service-config.json') -Force
        }
        $backedUp = $true
    }
    Copy-Item -LiteralPath $ExePath -Destination $InstalledExe -Force
    Set-AdminOnlyAcl -Path $InstalledExe -AllowUsersReadExecute $true
    Write-JsonFile -Path $ConfigPath -Value ([ordered]@{
        port             = $Port
        hostName         = $HostName
        allowedStableIds = @($AllowedStableId)
        tailscalePath    = $TailscalePath
    })
    Set-AdminOnlyAcl -Path $ConfigPath

    # ---- 今までの Host を止めてポートを引き継ぐ (横に入れるときは止めない) ----
    if ($legacyWasRunning -and -not $SideBySide) {
        foreach ($process in $legacyProcesses) {
            Stop-Process -Id $process.ProcessId -Force
        }
        $legacyStopped = $true
        if (-not (Wait-PortFree -PortToWait $Port)) {
            throw "ポート $Port が空きませんでした"
        }
    }

    # ---- ファイアウォール (明示したときだけ、受信・プライベートだけ) ----
    if ($AddFirewallRule) {
        $existingRule = Get-NetFirewallRule -DisplayName $FirewallRuleName `
            -ErrorAction SilentlyContinue
        if (-not $existingRule) {
            New-NetFirewallRule -DisplayName $FirewallRuleName -Direction Inbound `
                -Action Allow -Protocol TCP -LocalPort $Port -Program $InstalledExe `
                -Profile Private | Out-Null
            $firewallAdded = $true
        }
    }

    # ---- サービスの登録 ----
    $binaryPath = '"' + $InstalledExe + '" --service --config "' + $ConfigPath + '"'
    if ($serviceExisted) {
        $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
        & $sc config $ServiceName binPath= $binaryPath start= auto | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "サービスの更新に失敗しました (sc.exe config: $LASTEXITCODE)"
        }
    } else {
        New-Service -Name $ServiceName -BinaryPathName $binaryPath `
            -DisplayName 'PadBridge Windows Host' `
            -Description 'PadBridge の Host。UAC の確認画面も含めて iPad から操作できるようにする。' `
            -StartupType Automatic | Out-Null
        $serviceCreated = $true
    }
    $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
    & $sc failure $ServiceName reset= 86400 actions= restart/5000/restart/15000/restart/60000 | Out-Null
    & $sc failureflag $ServiceName 1 | Out-Null
    # 単一ファイル exe の展開先と一時フォルダを、管理者だけ書ける場所へ向ける
    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    New-ItemProperty -Path $serviceKey -Name Environment -PropertyType MultiString -Force `
        -Value @(
            "DOTNET_BUNDLE_EXTRACT_BASE_DIR=$(Join-Path $InstallDir 'extract')",
            "TEMP=$(Join-Path $InstallDir 'temp')",
            "TMP=$(Join-Path $InstallDir 'temp')"
        ) | Out-Null

    # ---- 開始して、Tailscale のアドレスで待ち受けるまで確かめる ----
    Start-Service -Name $ServiceName
    (Get-Service -Name $ServiceName).WaitForStatus('Running', '00:00:30')
    $agent = Wait-AgentListening -PortToWait $Port -TimeoutSeconds 60

    # 待ち受けを確かめてから印を書く (失敗したときは前の印のまま)
    $markerFirewallAdded = $firewallAdded -or
        ($existingMarker -and $existingMarker.firewallAdded)
    Write-JsonFile -Path $MarkerPath -Value ([ordered]@{
        installDir       = $InstallDir
        port             = $Port
        sideBySide       = [bool]$SideBySide
        firewallAdded    = [bool]$markerFirewallAdded
        firewallRule     = $FirewallRuleName
        legacyExePath    = $LegacyExePath
        legacyWasRunning = $legacyWasRunning
        legacyPort       = $legacyPort
        legacyArguments  = $legacyArguments
        installedAt      = (Get-Date).ToString('o')
    })
    Set-AdminOnlyAcl -Path $MarkerPath -AllowUsersReadExecute $true

    Write-Host "入れました: サービス $ServiceName (自動開始)、ポート $Port、置き場所 $InstallDir"
    Write-Host ("実行プロセス PID $($agent.ProcessId)、セッション $($agent.SessionId)、" +
        "Tailscale のアドレスで待ち受けています")
    if ($SideBySide) {
        Write-Host ("元の Host は止めていません (ポート $legacyPort)。" +
            'ファイアウォールの規則も足していません。')
        Write-Host 'この PC 自身からの接続 (127.0.0.1 と自分の Tailscale アドレス) は断られます。'
    }
    Write-Host "iPad からは Tailscale の名前かアドレスでつないでください (例: <このPCのTailscale名>:$Port)"
    Write-Host 'つながるのは、同じ利用者の iOS 端末と、-AllowedStableId で足した端末だけです。'
} catch {
    $failure = $_
    Write-Warning "失敗したので元に戻します: $($failure.Exception.Message)"
    # 戻すとログも消えることがあるので、理由が見えるよう末尾を出す
    foreach ($logName in @('service.log', 'agent.log')) {
        $logPath = Join-Path $InstallDir "logs\$logName"
        if (Test-Path -LiteralPath $logPath) {
            Write-Warning "$logName の末尾:"
            Get-Content -LiteralPath $logPath -Tail 10 | ForEach-Object { Write-Warning "  $_" }
        }
    }
    $restored = $false
    try {
        Stop-PadBridgeService
        if ($serviceCreated) {
            $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
            & $sc delete $ServiceName | Out-Null
            $deadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $deadline -and
                (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) {
                Start-Sleep -Milliseconds 500
            }
        }
    } catch {
        Write-Warning "サービスの後片付けに失敗しました: $($_.Exception.Message)"
    }
    if ($firewallAdded) {
        Remove-NetFirewallRule -DisplayName $FirewallRuleName -ErrorAction SilentlyContinue
    }
    if ($backedUp -and $serviceExisted) {
        # 前の exe と設定に戻して、前の版が待ち受けるまで確かめる
        try {
            $backupExe = Join-Path $BackupDir 'PadBridge.WindowsHost.exe'
            $backupConfig = Join-Path $BackupDir 'service-config.json'
            if (Test-Path -LiteralPath $backupExe) {
                Copy-Item -LiteralPath $backupExe -Destination $InstalledExe -Force
                Set-AdminOnlyAcl -Path $InstalledExe -AllowUsersReadExecute $true
            }
            if (Test-Path -LiteralPath $backupConfig) {
                Copy-Item -LiteralPath $backupConfig -Destination $ConfigPath -Force
                Set-AdminOnlyAcl -Path $ConfigPath
            }
            Start-Service -Name $ServiceName
            (Get-Service -Name $ServiceName).WaitForStatus('Running', '00:00:30')
            $restorePort = if ($previousPort) { $previousPort } else { $Port }
            $null = Wait-AgentListening -PortToWait $restorePort -TimeoutSeconds 60
            $restored = $true
            Write-Warning "前の版のサービスに戻し、ポート $restorePort の待ち受けを確かめました"
        } catch {
            Write-Warning "前の版のサービスに戻せませんでした: $($_.Exception.Message)"
            try { Stop-PadBridgeService } catch { }
        }
    } elseif (-not $serviceExisted -and -not $markerExisted) {
        # 新規で失敗したときは、入れたものを消す
        if (Test-Path -LiteralPath $InstallDir) {
            Remove-Item -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if (-not $restored -and $legacyStopped) {
        # 元の Host を、サインイン中のセッションの普通の権限で戻す
        try {
            $legacy = Start-LegacyHostInUserSession -ExePath $LegacyExePath `
                -Arguments $legacyArguments -Port $legacyPort
            Write-Warning ("元の Host を戻しました (PID $($legacy.ProcessId)、" +
                "セッション $($legacy.SessionId)、整合性レベル $($legacy.Integrity)、" +
                "ポート $($legacy.Port))")
        } catch {
            Write-Warning "元の Host を戻せませんでした: $($_.Exception.Message)"
        }
    }
    throw $failure
}
