<#
.SYNOPSIS
  PadBridge Windows Host のサービスを外す (管理者の PowerShell で実行)。

.DESCRIPTION
  install-service.ps1 が足したものを全部消す: サービス、足したファイアウォールの規則、
  Program Files の下の置き場所 (exe・設定・ログ・展開先・バックアップ)。
  UAC、サインイン、ほかのファイアウォールの設定には触らない。
  -RestartLegacyHost を付けると、今までの単体起動の Host をサインイン中の
  セッションの普通の権限で起動し直し、PID・セッション・整合性レベル・
  待ち受けまで確かめる。すでに動いていれば起動し直さない。
  戻し方が使えないときは、サービスを止める前に止まる。
  LegacyHost.ps1 が同じフォルダにあることが必要。
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'PadBridge'),
    [switch]$RestartLegacyHost
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'LegacyHost.ps1')
$ServiceName = 'PadBridgeHost'
$MarkerPath = Join-Path $InstallDir '.padbridge-install.json'
$InstalledExe = Join-Path $InstallDir 'PadBridge.WindowsHost.exe'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw '管理者の PowerShell で実行してください'
}

$marker = $null
if (Test-Path -LiteralPath $MarkerPath) {
    $marker = Get-Content -LiteralPath $MarkerPath -Raw | ConvertFrom-Json
}

# 元の Host を戻す準備。戻し方が使えるかを、サービスを止める前に確かめる
$legacyExePath = $null
$legacyPort = 29610
$legacyArguments = $null
$legacyAlreadyRunning = $false
if ($RestartLegacyHost) {
    if (-not $marker -or -not $marker.legacyExePath) {
        throw '印 (.padbridge-install.json) に元の Host の場所が無いので戻せません'
    }
    $legacyExePath = $marker.legacyExePath
    if ($marker.legacyPort) {
        $legacyPort = [int]$marker.legacyPort
    } elseif ($marker.port) {
        $legacyPort = [int]$marker.port
    }
    if ($marker.legacyArguments) {
        $legacyArguments = $marker.legacyArguments
    } else {
        $legacyArguments = "--port $legacyPort"
    }
    # 戻すポートを待ち受けているものだけを「すでに動いている」とする。
    # 同じ exe が別のポートで動いていても、戻すポートの Host は起動する
    $ownerIds = @(Get-NetTCPConnection -LocalPort $legacyPort -State Listen `
        -ErrorAction SilentlyContinue |
        ForEach-Object { $_.OwningProcess } | Select-Object -Unique)
    $running = @(Get-CimInstance Win32_Process -Filter "Name = 'PadBridge.WindowsHost.exe'" |
        Where-Object {
            $_.ExecutablePath -eq $legacyExePath -and $ownerIds -contains $_.ProcessId
        })
    $legacyAlreadyRunning = $running.Count -gt 0
    if (-not $legacyAlreadyRunning) {
        $null = Test-LegacyHostRestart -ExePath $legacyExePath
    }
}

# サービスを止めて消す (実行プロセスも一緒に止まる)
if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
    Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
    try {
        (Get-Service -Name $ServiceName).WaitForStatus('Stopped', '00:00:30')
    } catch {
        Write-Warning 'サービスが止まるのを待てませんでした。そのまま消します'
    }
    $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
    & $sc delete $ServiceName | Out-Null
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline -and
        (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) {
        Start-Sleep -Milliseconds 500
    }
    if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
        Write-Warning 'サービスがまだ残っています。しばらくしてから確かめてください'
    }
}

# 残っている実行プロセスがあれば止める (置き場所を消せるように)
$agents = Get-ServiceAgentProcesses
foreach ($agent in $agents) {
    Stop-Process -Id $agent.ProcessId -Force -ErrorAction SilentlyContinue
}

# 足したファイアウォールの規則だけを消す
if ($marker -and $marker.firewallAdded -and $marker.firewallRule) {
    $rule = Get-NetFirewallRule -DisplayName $marker.firewallRule -ErrorAction SilentlyContinue
    if ($rule) {
        $application = $rule | Get-NetFirewallApplicationFilter
        if ($application.Program -eq $InstalledExe) {
            Remove-NetFirewallRule -DisplayName $marker.firewallRule
        } else {
            Write-Warning "ファイアウォールの規則 $($marker.firewallRule) は対象が違うので残します"
        }
    }
}

# 置き場所を消す。install が作った印があるときだけ丸ごと消す
if (Test-Path -LiteralPath $InstallDir) {
    $programFiles = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\') + '\'
    $underProgramFiles = [IO.Path]::GetFullPath($InstallDir).StartsWith($programFiles,
        [StringComparison]::OrdinalIgnoreCase)
    if ($marker -and $underProgramFiles -and $marker.installDir -eq $InstallDir) {
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
    } else {
        Write-Warning "印が無いので丸ごと消しません。知っているファイルだけ消します: $InstallDir"
        foreach ($name in @('PadBridge.WindowsHost.exe', 'service-config.json',
                '.padbridge-install.json', 'settings.json')) {
            $path = Join-Path $InstallDir $name
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Force
            }
        }
        foreach ($name in @('extract', 'temp', 'logs', 'backup')) {
            $path = Join-Path $InstallDir $name
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Recurse -Force
            }
        }
    }
}

if ($RestartLegacyHost) {
    if ($legacyAlreadyRunning) {
        Write-Host "元の Host はすでに動いているので起動し直しません (ポート $legacyPort)"
    } else {
        $legacy = Start-LegacyHostInUserSession -ExePath $legacyExePath `
            -Arguments $legacyArguments -Port $legacyPort
        Write-Host ("今までの Host を戻しました (PID $($legacy.ProcessId)、" +
            "セッション $($legacy.SessionId)、整合性レベル $($legacy.Integrity)、" +
            "ポート $($legacy.Port))")
    }
}

Write-Host '外しました。UAC・サインイン・ほかのファイアウォールの設定には触っていません。'
