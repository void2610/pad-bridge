<#
.SYNOPSIS
  確認用に UAC の確認画面を出す (手で実行する。自動では実行しない)。

.DESCRIPTION
  無害な Windows 標準のプログラム (メモ帳) を管理者として起動しようとして、
  UAC の確認画面を出す。その間に iPad から画面が見えて「はい」「いいえ」を
  押せるかを確かめるためのもの。「はい」を自動で押す仕組みは無い。

  時間切れになっても片付ける: 起動したメモ帳は終了し、確認画面が残っていれば
  「いいえ」を押すよう知らせて、消えるまで待つ。
#>
[CmdletBinding()]
param(
    [int]$TimeoutSeconds = 120
)

$ErrorActionPreference = 'Stop'
$notepad = Join-Path $env:SystemRoot 'System32\notepad.exe'
$startedAt = Get-Date
$before = @(Get-Process -Name 'notepad' -ErrorAction SilentlyContinue |
    Select-Object -ExpandProperty Id)

Write-Host 'UAC の確認画面を出します。iPad から見えるか、押せるか確かめてください。'
Write-Host "時間切れは $TimeoutSeconds 秒です。「はい」を押すとメモ帳が開き、このスクリプトが閉じます。"

# 確認画面が出ている間 Start-Process が戻らないことがあるので、別のプロセスで出す
$launcher = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') `
    -ArgumentList '-NoProfile', '-Command',
    "Start-Process -FilePath '$notepad' -Verb RunAs" `
    -WindowStyle Hidden -PassThru

try {
    $deadline = $startedAt.AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        $consent = Get-Process -Name 'consent' -ErrorAction SilentlyContinue
        $newNotepad = @(Get-Process -Name 'notepad' -ErrorAction SilentlyContinue |
            Where-Object { $before -notcontains $_.Id -and $_.StartTime -ge $startedAt })
        if ($newNotepad.Count -gt 0) {
            Write-Host '「はい」が押されてメモ帳が開きました。閉じます。'
            break
        }
        if (-not $consent -and $launcher.HasExited) {
            Write-Host '確認画面が閉じました (「いいえ」か時間切れ)。'
            break
        }
        Start-Sleep -Milliseconds 500
    }
} finally {
    # 起動したメモ帳は必ず閉じる
    Get-Process -Name 'notepad' -ErrorAction SilentlyContinue |
        Where-Object { $before -notcontains $_.Id -and $_.StartTime -ge $startedAt } |
        Stop-Process -Force -ErrorAction SilentlyContinue
    if (Get-Process -Name 'consent' -ErrorAction SilentlyContinue) {
        Write-Warning '確認画面がまだ出ています。「いいえ」を押してください。消えるまで待ちます。'
        $deadline = (Get-Date).AddSeconds(120)
        while ((Get-Date) -lt $deadline -and
            (Get-Process -Name 'consent' -ErrorAction SilentlyContinue)) {
            Start-Sleep -Milliseconds 500
        }
    }
    if (-not $launcher.HasExited) {
        Stop-Process -Id $launcher.Id -Force -ErrorAction SilentlyContinue
    }
    Write-Host '片付けました。'
}
