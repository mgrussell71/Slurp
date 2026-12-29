# Updater.ps1 - finds a newer release of Slurp on GitHub and installs it in place, when asked to.
# Windows PowerShell 5.1 compatible. Keep this file ASCII-only. The same model as Workstation Configurator's updater.
#
# A release is a commit on main that changed app\; its first line is shown as what's new. app\version.json records the
# one this copy came from. Only a release GitHub lists is ever installed. Installing replaces app\ and the top files
# below, nothing else. The version it replaces is zipped into backups\ first, and put back if installing fails.
# A git checkout (where the app is developed) is never updated: git does that. The repository is public: no token.
param([string]$Api = 'https://api.github.com')    # tests: a made-up GitHub on this PC

$UpdateRepo = 'mgrussell71/Slurp'
$UpdateApi = $Api
$ReleaseTop = @('Start.cmd', 'Start.ps1', 'Slurp.lnk', 'README.md', 'LICENSE')
# What a release must have before anything is changed
$ReleaseFiles = @('Start.cmd', 'Start.ps1', 'app\Launch.ps1', 'app\Server.ps1', 'app\Slurp.ps1', 'app\Updater.ps1', 'app\Verify.ps1', 'app\Pgp.ps1', 'app\ui\index.html', 'app\ui\app.js')

function Invoke-GitHub([string]$Path, [string]$OutFile) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'    # the progress bar makes 5.1 downloads very slow
    $p = @{ Uri = "$UpdateApi/repos/$UpdateRepo/$Path"; UseBasicParsing = $true; TimeoutSec = $(if ($OutFile) { 300 } else { 20 })
        Headers = @{ 'User-Agent' = 'Slurp'; Accept = 'application/vnd.github+json' } }
    if ($OutFile) { $p.OutFile = $OutFile }
    try { return (Invoke-WebRequest @p) }
    catch {
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch { }
        if ($code -in 403, 429) { throw "GitHub is busy right now ($code). Try again in a few minutes." }
        if ($code) { throw "GitHub answered $code." }
        throw "Could not reach GitHub: $($_.Exception.Message)"
    }
}

# Releases, newest first: [{ sha, date, title }]
function Get-Releases {
    $list = ConvertFrom-Json -InputObject (Invoke-GitHub 'commits?path=app&sha=main&per_page=30').Content
    foreach ($c in @($list)) {
        $d = $c.commit.committer.date
        if ($d -is [DateTime]) { $d = $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }    # PowerShell 7 makes it a date
        [ordered]@{ sha = [string]$c.sha; date = [string]$d; title = (([string]$c.commit.message).Trim() -split "`r?`n")[0] }
    }
}

# How many commits changed app\ up to and including this one. Empty when GitHub doesn't say.
function Get-ReleaseNumber([string]$Sha) {
    try {
        $r = Invoke-GitHub "commits?path=app&sha=$Sha&per_page=1"
        if ([string]$r.Headers['Link'] -match '[?&]page=(\d+)>; rel="last"') { return [int]$Matches[1] }
        if (@(ConvertFrom-Json -InputObject $r.Content).Count -eq 1) { return 1 }
    } catch { }
    return $null
}

function Test-Checkout([string]$Root) { Test-Path -LiteralPath (Join-Path $Root '.git') }

# This copy's release, or nothing for a copy that was never updated
function Get-AppVersion([string]$Root) {
    try { $v = [IO.File]::ReadAllText((Join-Path $Root 'app\version.json')) | ConvertFrom-Json } catch { return $null }
    if (-not $v.commit) { return $null }
    $d = $v.date; if ($d -is [DateTime]) { $d = $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [ordered]@{ commit = [string]$v.commit; date = [string]$d; number = $v.number; title = [string]$v.title }
}

# Asks GitHub what is new. more: this copy's own version is not in the list, so these are only the latest changes.
function Get-Updates([string]$Root) {
    $out = [ordered]@{ newer = $false; changes = @(); more = $false }
    if (Test-Checkout $Root) { throw 'This copy is a git checkout: update it with git pull.' }
    $list = @(Get-Releases)
    if (-not $list.Count) { throw 'GitHub lists no releases.' }
    $ver = Get-AppVersion $Root
    $at = -1
    if ($ver) { for ($i = 0; $i -lt $list.Count; $i++) { if ($list[$i].sha -eq $ver.commit) { $at = $i; break } } }
    if ($at -eq 0) { return $out }
    $out.newer = $true
    if ($at -lt 0) { $out.changes = @($list | Select-Object -First 10); $out.more = $true } else { $out.changes = @($list | Select-Object -First $at) }
    return $out
}

# Copies app\ (removing what the other has too many of) and the top files from one folder to another
function Copy-Release([string]$From, [string]$To) {
    $null = & (Join-Path $env:SystemRoot 'System32\robocopy.exe') (Join-Path $From 'app') (Join-Path $To 'app') /MIR /R:2 /W:1 /NJH /NJS /NP /NFL /NDL
    $code = $LASTEXITCODE
    $global:LASTEXITCODE = 0
    if ($code -ge 8) { throw "Copying the files failed (robocopy $code)." }
    foreach ($f in $ReleaseTop) {
        $p = Join-Path $From $f
        if (Test-Path -LiteralPath $p) { Copy-Item -LiteralPath $p -Destination (Join-Path $To $f) -Force }
    }
}

# Installs the newest release, or the one named, which must be one GitHub lists
function Install-Update([string]$Root, [string]$Sha) {
    if (Test-Checkout $Root) { throw 'This copy is a git checkout: update it with git pull.' }
    $rel = @(Get-Releases) | Where-Object { -not $Sha -or $_.sha -eq $Sha } | Select-Object -First 1
    if (-not $rel) { throw 'GitHub does not list that release. Nothing was changed: check for updates again.' }
    $old = Get-AppVersion $Root
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('slurp-update-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($tmp)
    try {
        $zip = Join-Path $tmp 'release.zip'
        $null = Invoke-GitHub "zipball/$($rel.sha)" $zip
        $src = Join-Path $tmp 'src'
        [IO.Compression.ZipFile]::ExtractToDirectory($zip, $src)
        # GitHub wraps everything in one folder
        $top = @(Get-ChildItem -LiteralPath $src)
        if ($top.Count -eq 1 -and $top[0].PSIsContainer) { $src = $top[0].FullName }

        # Complete and readable, before anything is touched
        foreach ($f in $ReleaseFiles) { if (-not (Test-Path -LiteralPath (Join-Path $src $f))) { throw "The release is missing $f. Nothing was changed." } }
        foreach ($ps in Get-ChildItem -LiteralPath (Join-Path $src 'app') -Filter '*.ps1' -Recurse) {
            $errs = $null
            $null = [Management.Automation.Language.Parser]::ParseFile($ps.FullName, [ref]$null, [ref]$errs)
            if (@($errs).Count) { throw "The release has an error in $($ps.Name). Nothing was changed." }
        }
        $ver = [ordered]@{ commit = $rel.sha; date = $rel.date; number = (Get-ReleaseNumber $rel.sha); title = $rel.title; installed = (Get-Date).ToString('s') }
        [IO.File]::WriteAllText((Join-Path $src 'app\version.json'), (ConvertTo-Json -InputObject $ver))

        # The version there is now: a folder for putting back, and a zip (the newest 5 are kept)
        $before = Join-Path $tmp 'before'
        [void][IO.Directory]::CreateDirectory($before)
        Copy-Release $Root $before
        $backups = Join-Path $Root 'backups'
        [void][IO.Directory]::CreateDirectory($backups)
        $backup = Join-Path $backups ('app-{0}-{1}.zip' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $(if ($old) { $old.commit.Substring(0, [Math]::Min(7, $old.commit.Length)) } else { 'unknown' }))
        [IO.Compression.ZipFile]::CreateFromDirectory($before, $backup)
        Get-ChildItem -LiteralPath $backups -Filter 'app-*.zip' | Sort-Object Name -Descending | Select-Object -Skip 5 | Remove-Item -Force

        try { Copy-Release $src $Root }
        catch {
            $why = $_.Exception.Message
            try { Copy-Release $before $Root }
            catch { throw "Installing the update failed: $why The previous version could not be put back either: unzip $backup over $Root." }
            throw "Installing the update failed, and the previous version was put back. $why"
        }
        return $ver
    }
    finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
