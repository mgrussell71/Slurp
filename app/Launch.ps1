<#
.SYNOPSIS
    Slurp launcher: starts the local server and opens the app.
.DESCRIPTION
    Runs as a normal user, nothing to install. The server has no window: it stops when its last page closes,
    with Quit, or after IdleMinutes without use. Windows PowerShell 5.1 compatible. Keep this file ASCII-only.
#>
param([switch]$BrowserTab, [switch]$NoBrowser, [switch]$CheckUpdate, [switch]$Update, [int]$IdleMinutes = 60,
    [string]$UpdateApi = 'https://api.github.com')    # tests: a made-up GitHub

$ErrorActionPreference = 'Stop'
$AppDir = $PSScriptRoot

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Host "PowerShell is in $($ExecutionContext.SessionState.LanguageMode) mode on this PC (an IT policy), so Slurp can't run. Ask IT about it." -ForegroundColor Yellow
    exit 2
}
if ($CheckUpdate -or $Update) {
    . (Join-Path $AppDir 'Updater.ps1') -Api $UpdateApi
    $root = Split-Path $AppDir -Parent
    try {
        $u = Get-Updates $root
        if (-not $u.newer) { Write-Host 'Up to date.'; exit 0 }
        foreach ($c in $u.changes) { Write-Host "$($c.date.Substring(0, 10))  $($c.title)" }
        if ($Update) { $null = Install-Update $root $u.changes[0].sha; Write-Host 'Updated. If Slurp is open, close it and start it again.' -ForegroundColor Green }
        else { Write-Host 'Start again with -Update to install it.' }
        exit 0
    } catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }
}
if (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\curl.exe'))) {
    Write-Host 'curl.exe was not found. It comes with Windows 10 (1803) and later.' -ForegroundColor Yellow
    exit 2
}

$tl = New-Object System.Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
$tl.Start(); $port = $tl.LocalEndpoint.Port; $tl.Stop()
$bytes = New-Object byte[] 24
$rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($bytes); $rng.Dispose()
$token = ([BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()

$argList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$AppDir\Server.ps1`"", '-Port', $port, '-Token', $token, '-IdleMinutes', $IdleMinutes, '-UpdateApi', $UpdateApi)
Write-Host 'Starting Slurp...'
$proc = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $argList -PassThru -WindowStyle Hidden

$ready = $false
$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline) {
    if ($proc.HasExited) { break }
    try { $c = New-Object Net.Sockets.TcpClient; $c.Connect('localhost', $port); $c.Close(); $ready = $true; break }
    catch { Start-Sleep -Milliseconds 300 }
}
if (-not $ready) {
    Write-Host 'Slurp did not start. To see why, run in PowerShell: app\Server.ps1 -Port 8080 -Token test' -ForegroundColor Red
    exit 1
}

$url = "http://localhost:$port/#token=$token"
if ($NoBrowser) { Write-Host "Server ready. Open this link to use it: $url"; exit 0 }
$edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") |
    Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if ($edge -and -not $BrowserTab) { Start-Process -FilePath $edge -ArgumentList "--app=$url", '--window-size=1200,860' }
else { Start-Process $url }
exit 0
