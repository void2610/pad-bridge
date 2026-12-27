<#
.SYNOPSIS
  PadBridge Windows Host を SYSTEM サービスとして入れる (管理者の PowerShell で実行)。

.DESCRIPTION
  配る exe (自己完結の単一ファイル) を Program Files の下へ置き、管理者だけが書ける
  権限にして、自動開始のサービス PadBridgeHost を登録して開始する。
  今までの単体起動の Host が動いていれば止め、ポートを引き継ぐ。
  途中で失敗したら、入れたものを戻して元の Host を起動し直す。

  ファイアウォールの規則は -AddFirewallRule を明示したときだけ足す
  (受信・プライベート ネットワークだけ。既存の規則の範囲は広げない)。
  サービスは Tailscale のアドレスだけで待ち受け、接続元は tailscaled へ問い合わせて
  同じ利用者の iOS 端末か、-AllowedStableId で足した端末だけを通す。

.EXAMPLE
  .\install-service.ps1 -ExePath .\publish\PadBridge.WindowsHost.exe -AddFirewallRule
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ExePath,
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'PadBridge'),
    [int]$Port = 29610,
    [string]$HostName,
    [string[]]$AllowedStableId = @(),
    [string]$TailscalePath = (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'),
    [string]$LegacyExePath = (Join-Path $env:LOCALAPPDATA 'Programs\PadBridge\PadBridge.WindowsHost.exe'),
    [switch]$AddFirewallRule
)

$ErrorActionPreference = 'Stop'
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

function Get-LegacyHost {
    if (-not (Test-Path -LiteralPath $LegacyExePath)) {
        return @()
    }
    return @(Get-CimInstance Win32_Process -Filter "Name = 'PadBridge.WindowsHost.exe'" |
        Where-Object { $_.ExecutablePath -eq $LegacyExePath })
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

# ---- 事前の確認 (何も止める前に全部確かめる) ----
if (-not (Test-Administrator)) {
    throw '管理者の PowerShell で実行してください'
}
if (-not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
    throw "exe が見つかりません: $ExePath"
}
if (-not (Test-Path -LiteralPath $TailscalePath -PathType Leaf)) {
    throw "tailscale.exe が見つかりません: $TailscalePath (サービスは Tailscale の相手だけを通します)"
}
$programFiles = [IO.Path]::GetFullPath($env:ProgramFiles).TrimEnd('\') + '\'
if (-not [IO.Path]::GetFullPath($InstallDir).StartsWith($programFiles,
        [StringComparison]::OrdinalIgnoreCase)) {
    throw "InstallDir は Program Files の下にしてください: $InstallDir"
}
if ($Port -lt 1024 -or $Port -gt 65535) {
    throw "Port が範囲外です: $Port"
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

# 既存の設定は、明示されなかった項目を引き継ぐ
$existingConfig = $null
if (Test-Path -LiteralPath $ConfigPath) {
    $existingConfig = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
}
if (-not $PSBoundParameters.ContainsKey('Port') -and $existingConfig -and $existingConfig.port) {
    $Port = [int]$existingConfig.port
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

$legacyProcesses = Get-LegacyHost
$legacyWasRunning = $legacyProcesses.Count -gt 0
$legacyPort = $Port
if ($legacyWasRunning) {
    $legacyListen = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Where-Object { $legacyProcesses.ProcessId -contains $_.OwningProcess } |
        Select-Object -First 1
    if ($legacyListen) {
        $legacyPort = $legacyListen.LocalPort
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
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        (Get-Service -Name $ServiceName).WaitForStatus('Stopped', '00:00:30')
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

    # ---- 今までの Host を止めてポートを引き継ぐ ----
    if ($legacyWasRunning) {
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

    Write-JsonFile -Path $MarkerPath -Value ([ordered]@{
        installDir      = $InstallDir
        port            = $Port
        firewallAdded   = $firewallAdded
        firewallRule    = $FirewallRuleName
        legacyExePath   = $LegacyExePath
        legacyWasRunning = $legacyWasRunning
        installedAt     = (Get-Date).ToString('o')
    })
    Set-AdminOnlyAcl -Path $MarkerPath -AllowUsersReadExecute $true

    # ---- 開始して確かめる ----
    Start-Service -Name $ServiceName
    (Get-Service -Name $ServiceName).WaitForStatus('Running', '00:00:30')
    $deadline = (Get-Date).AddSeconds(60)
    $agentRunning = $false
    $listening = $false
    while ((Get-Date) -lt $deadline) {
        $agent = Get-CimInstance Win32_Process -Filter "Name = 'PadBridge.WindowsHost.exe'" |
            Where-Object { $_.ExecutablePath -eq $InstalledExe -and $_.CommandLine -like '*--agent*' }
        if ($agent) {
            $agentRunning = $true
            $connection = Get-NetTCPConnection -LocalPort $Port -State Listen `
                -ErrorAction SilentlyContinue |
                Where-Object { $agent.ProcessId -contains $_.OwningProcess }
            if ($connection) {
                $listening = $true
                break
            }
        }
        Start-Sleep -Seconds 1
    }
    if (-not $agentRunning) {
        throw '実行プロセスが起動しませんでした。logs\service.log と logs\agent.log を見てください'
    }
    if (-not $listening) {
        Write-Warning ("実行プロセスは動いていますが、まだポート $Port で待ち受けていません。" +
            'Tailscale のアドレスが無い間は待ち続けます。logs\agent.log を見てください')
    }
    Write-Host "入れました: サービス $ServiceName (自動開始)、ポート $Port、置き場所 $InstallDir"
    Write-Host 'iPad からは Tailscale の名前かアドレスでつないでください (例: <このPCのTailscale名>:'"$Port)"
    Write-Host 'つながるのは、同じ利用者の iOS 端末と、-AllowedStableId で足した端末だけです。'
} catch {
    Write-Warning "失敗したので元に戻します: $($_.Exception.Message)"
    # サービスを止める・消す
    try {
        if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
            if ($serviceCreated) {
                $sc = Join-Path $env:SystemRoot 'System32\sc.exe'
                & $sc delete $ServiceName | Out-Null
            }
        }
    } catch {
        Write-Warning "サービスの後片付けに失敗しました: $($_.Exception.Message)"
    }
    if ($firewallAdded) {
        Remove-NetFirewallRule -DisplayName $FirewallRuleName -ErrorAction SilentlyContinue
    }
    if ($backedUp) {
        # 前の exe と設定に戻して、サービスを起動し直す
        $backupExe = Join-Path $BackupDir 'PadBridge.WindowsHost.exe'
        $backupConfig = Join-Path $BackupDir 'service-config.json'
        if (Test-Path -LiteralPath $backupExe) {
            Copy-Item -LiteralPath $backupExe -Destination $InstalledExe -Force
        }
        if (Test-Path -LiteralPath $backupConfig) {
            Copy-Item -LiteralPath $backupConfig -Destination $ConfigPath -Force
        }
        if ($serviceExisted) {
            Start-Service -Name $ServiceName -ErrorAction SilentlyContinue
        }
    } elseif (-not $serviceExisted -and -not $markerExisted) {
        # 新規で失敗したときは、入れたものを消す
        if (Test-Path -LiteralPath $InstallDir) {
            Remove-Item -LiteralPath $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    if ($legacyStopped -and (Test-Path -LiteralPath $LegacyExePath)) {
        Start-Process -FilePath $LegacyExePath -ArgumentList "--port $legacyPort"
        Write-Warning "元の Host をポート $legacyPort で起動し直しました"
    }
    throw
}
