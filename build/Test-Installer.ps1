#Requires -Version 5.1
<#
.SYNOPSIS
    インストーラーを実際に動かして、インストール・起動・更新・アンインストールを確かめる。
.DESCRIPTION
    この PC に本当にインストールして削除するため、GitHub Actions の使い捨ての Windows で使う。
    管理者権限が必要。
.PARAMETER Setup
    確かめるインストーラー。
.PARAMETER PreviousSetup
    公開済みの 1 つ前の版。指定すると、その版からの上書き更新を確かめる。
.PARAMETER RequireSigned
    インストールされたファイルに有効な署名が付いていることも確かめる。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Setup,
    [string]$PreviousSetup,
    [switch]$RequireSigned
)

$ErrorActionPreference = 'Stop'
$installDir = Join-Path $env:ProgramFiles 'PC TuneUp'
$uninstallKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{A7F3C2E8-5B41-4D96-9E27-3C8D1F6A0B54}_is1'
$taskName = 'PC TuneUp 週次メンテナンス'
$logDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'obj'
if (Test-Path -LiteralPath $installDir) { throw "既にインストールされています。上書きしないよう中止します: $installDir" }

function Check { param([bool]$Condition, [string]$Name)
    if (-not $Condition) { throw "NG: $Name" }
    Write-Host "  ok   $Name"
}

function Invoke-Setup { param([string]$Path, [string]$LogName, [string[]]$Extra = @())
    $log = Join-Path $logDir $LogName
    $p = Start-Process -FilePath $Path -ArgumentList (@('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/SP-', "/LOG=`"$log`"") + $Extra) -PassThru
    if (-not $p.WaitForExit(300000)) { $p.Kill(); throw "$(Split-Path $Path -Leaf) が 5 分以内に終わりません" }
    if ($p.ExitCode -ne 0) {
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 40 | Write-Host }
        throw "$(Split-Path $Path -Leaf) が失敗しました (終了コード $($p.ExitCode))"
    }
}

function Test-Launch {
    # exe から起動し、メイン ウィンドウが開くところまで確かめる
    $exe = Join-Path $installDir 'PCTuneUp.exe'
    $p = Start-Process -FilePath $exe -ArgumentList '-Version' -PassThru
    Check ($p.WaitForExit(120000) -and $p.ExitCode -eq 0) 'PCTuneUp.exe -Version が正常に終わる'
    Start-Process -FilePath $exe -ArgumentList '-NoUpdateCheck'
    $window = $null; $seen = @()
    $deadline = (Get-Date).AddSeconds(90)
    while (-not $window -and (Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $seen = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like "*$installDir*PCTuneUp.ps1*" })
        # 起動に失敗したときのエラー表示も同じ題名なので、ウィンドウの種類で見分ける (#32770 はメッセージ ボックス)
        foreach ($proc in $seen) {
            $h = (Get-Process -Id $proc.ProcessId -ErrorAction SilentlyContinue).MainWindowHandle
            if ($h -and $h -ne [IntPtr]::Zero) { $window = [pscustomobject]@{ Id = $proc.ProcessId; Class = [TuneUpWin]::ClassName($h) } }
        }
    }
    foreach ($proc in $seen) { Stop-Process -Id $proc.ProcessId -Force -ErrorAction SilentlyContinue }
    $log = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'PCTuneUp\logs') -Filter *.log -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1
    if ((-not $window -or $window.Class -notlike 'HwndWrapper*') -and $log) { Get-Content -LiteralPath $log.FullName -Tail 30 -Encoding UTF8 | Write-Host }
    Check ([bool]$window) '画面が開く'
    Check ($window.Class -like 'HwndWrapper*') "開いたのはアプリの画面で、エラー表示ではない ($($window.Class))"
}

Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class TuneUpWin {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    public static string ClassName(IntPtr h) { StringBuilder s = new StringBuilder(256); GetClassName(h, s, s.Capacity); return s.ToString(); }
}
"@

$expected = (Get-Item -LiteralPath $Setup).Name -replace '^PCTuneUp-(.+)-setup\.exe$', '$1'

if ($PreviousSetup) {
    Write-Host "[前の版を入れる] $(Split-Path $PreviousSetup -Leaf)"
    Invoke-Setup -Path $PreviousSetup -LogName 'setup-previous.log'
    Check (Test-Path -LiteralPath (Join-Path $installDir 'PCTuneUp.exe')) '前の版が入った'
} else {
    Write-Host '[新規インストール]'
    Invoke-Setup -Path $Setup -LogName 'setup-first.log'
}
# 新しい版で無くなったファイルの代わり。更新で片付かないと、読み込み時に項目が重複して起動できない
$leftover = Join-Path $installDir 'lib\Checks.Leftover.ps1'
Copy-Item -LiteralPath (Join-Path $installDir 'lib\Checks.Apps.ps1') -Destination $leftover

Write-Host "[上書き更新] $(Split-Path $Setup -Leaf)"
Invoke-Setup -Path $Setup -LogName 'setup-update.log' -Extra '/TASKS=weeklytask'
Check (-not (Test-Path -LiteralPath $leftover)) '前の版にしか無いファイルが残らない'
$entry = Get-ItemProperty -LiteralPath $uninstallKey
Check ($entry.DisplayVersion -eq $expected) "インストール済みの一覧のバージョンが $expected"
$channel = Get-Content -LiteralPath (Join-Path $installDir 'update-channel.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Check ($channel.Kind -eq 'setup' -and $channel.Version -eq $expected) '更新の設定がインストーラー版になっている'
Check ([bool](Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) '週次メンテナンスを登録できる'

if ($RequireSigned) {
    Write-Host '[インストールされたファイルの署名]'
    foreach ($f in (Get-ChildItem -LiteralPath $installDir -Recurse -File | Where-Object { $_.Extension -in '.exe', '.dll', '.ps1' })) {
        $s = Get-AuthenticodeSignature -LiteralPath $f.FullName
        Check ($s.Status -eq 'Valid' -and $s.TimeStamperCertificate) "$($f.Name): $($s.Status) / 時刻証明: $([bool]$s.TimeStamperCertificate)"
    }
}

Write-Host '[起動]'
Test-Launch

Write-Host '[アンインストール]'
$uninstaller = Join-Path $installDir 'unins000.exe'
Invoke-Setup -Path $uninstaller -LogName 'uninstall.log'
# アンインストーラーは自分の写しに処理を渡して先に終わるので、消えるまで待つ
$deadline = (Get-Date).AddSeconds(120)
while (((Test-Path -LiteralPath $installDir) -or (Test-Path -LiteralPath $uninstallKey)) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 1 }
Check (-not (Test-Path -LiteralPath $installDir)) 'フォルダーが残らない'
Check (-not (Test-Path -LiteralPath $uninstallKey)) 'インストール済みの一覧から消える'
Check (-not (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue)) '週次メンテナンスの登録も消える'
Write-Host 'インストーラーの確認: 問題ありません'
