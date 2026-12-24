#Requires -Version 5.1
<#
.SYNOPSIS
    dist\ に出来た配布物を、公開してよい状態か確かめる。問題があれば例外で止まる。
.DESCRIPTION
    見るのはビルドの途中のファイルではなく、利用者に渡る zip とインストーラーそのもの。
      - 本体が名乗るバージョンと配布物のバージョンが一致する
      - zip とインストーラー用で update-channel.json の Kind が正しい
      - SHA256SUMS.txt が今のファイルと一致する
      - 署名できるファイルすべてに、有効な署名と時刻の証明が付いている (-RequireSigned)
.PARAMETER RequireSigned
    署名が無ければ失敗にする。公開するビルドでは必ず付ける。
.PARAMETER SummaryPath
    署名したファイルと署名していないファイルの一覧を Markdown で書き足すファイル。
#>
[CmdletBinding()]
param([switch]$RequireSigned, [string]$SummaryPath)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dist = Join-Path $root 'dist'
$signScript = Join-Path $root '.github\scripts\sign-files.ps1'

# sign-files.ps1 は道具が無いと何も確かめずに正常終了する。署名が要るのに道具が無い場合をここで止める
if ($RequireSigned -and -not $env:SIGNTOOL) { throw '署名の道具がありません。署名を確かめられないため中止します' }

# ---- バージョンと更新の設定 ------------------------------------------------
$stage = Join-Path $dist 'stage\PCTuneUp'
. (Join-Path $stage 'lib\Core.ps1')
$version = $Global:PCTuneUp.Version
$channel = Get-UpdateChannel -Path (Join-Path $stage 'update-channel.json')
if (-not $channel) { throw 'update-channel.json を読み取れません' }
if ($channel.Kind -ne 'setup') { throw "インストーラー用の Kind が setup ではありません: $($channel.Kind)" }
# ずれていると、更新した後も「新しいバージョンがあります」と出続ける
if ($channel.Version -ne $version) { throw "本体のバージョン ($version) が配布物 ($($channel.Version)) と一致しません" }
if ($RequireSigned -and -not $channel.Signed) { throw 'update-channel.json の Signed が true ではありません' }
Write-Host "バージョン $version / 更新の確認先 $($channel.Repo) / 署名 $($channel.Signed)"

$setup = Join-Path $dist "PCTuneUp-$version-setup.exe"
$zip = Join-Path $dist "PCTuneUp-$version-portable.zip"
foreach ($f in $setup, $zip) { if (-not (Test-Path -LiteralPath $f)) { throw "配布物がありません: $f" } }

# ---- チェックサム ----------------------------------------------------------
$sums = @(Get-Content -LiteralPath (Join-Path $dist 'SHA256SUMS.txt') | Where-Object { $_ -match '\S' })
$files = @(Get-ChildItem -LiteralPath $dist -File | Where-Object { $_.Extension -in '.exe', '.zip' })
if ($sums.Count -ne $files.Count) { throw "SHA256SUMS.txt の行数が合いません ($($sums.Count) 行 / 配布物 $($files.Count) 件)" }
foreach ($f in $files) {
    $expected = ConvertFrom-ChecksumFile -Lines $sums -FileName $f.Name
    if (-not $expected -or -not (Test-FileChecksum -Path $f.FullName -Expected $expected)) { throw "SHA256SUMS.txt と一致しません: $($f.Name)" }
}
$sums | ForEach-Object { Write-Host "  $_" }

# ---- zip の中身と署名 -------------------------------------------------------
$work = Join-Path $root 'obj\zip-check'
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
Expand-Archive -LiteralPath $zip -DestinationPath $work
$zipRoot = Join-Path $work 'PCTuneUp'
$zipChannel = Get-UpdateChannel -Path (Join-Path $zipRoot 'update-channel.json')
if (-not $zipChannel -or $zipChannel.Kind -ne 'portable') { throw 'zip の update-channel.json が portable になっていません' }

$signable = @(); $plain = @()
foreach ($f in (Get-ChildItem -LiteralPath $zipRoot -Recurse -File)) {
    if ($f.Extension -in '.exe', '.dll', '.ps1') { $signable += $f.FullName } else { $plain += $f.FullName }
}
if ($RequireSigned) {
    & $signScript -VerifyOnly $setup
    & $signScript -VerifyOnly @signable
}

if ($SummaryPath) {
    $rel = { param($p) '- `' + $p.Substring($zipRoot.Length + 1) + '`' }
    $out = @("## PC TuneUp $version", '')
    if ($RequireSigned) {
        $signer = (Get-AuthenticodeSignature -LiteralPath $setup).SignerCertificate.Subject
        $out += @("発行元: ``$signer``", '', '### 署名済み', "- ``$(Split-Path $setup -Leaf)`` (アンインストーラーを含む)")
    } else {
        $out += '### 署名できるファイル (このビルドでは署名なし)'
    }
    $out += @($signable | ForEach-Object { & $rel $_ })
    $out += @('', '### 署名を付けられない形式のファイル')
    $out += @($plain | ForEach-Object { & $rel $_ })
    [System.IO.File]::AppendAllText($SummaryPath, (($out -join "`n") + "`n"), (New-Object System.Text.UTF8Encoding($false)))
}
Remove-Item -LiteralPath $work -Recurse -Force
Write-Host '配布物の確認: 問題ありません'
