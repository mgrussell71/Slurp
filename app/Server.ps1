<#
.SYNOPSIS
    Slurp - local API and page server.
.DESCRIPTION
    Started by Launch.ps1 as the person at the keyboard. Serves the page and a JSON API on http://localhost:<Port>/
    only; every /api/ call must carry the X-Token header. Finding links and downloading is done by the functions of
    Slurp.ps1, checks by Verify.ps1, updates by Updater.ps1. Windows PowerShell 5.1 compatible. Keep this file ASCII-only.
#>
param(
    [Parameter(Mandatory = $true)][int]$Port,
    [Parameter(Mandatory = $true)][string]$Token,
    [int]$IdleMinutes = 0,
    [int]$CloseSeconds = 10,    # stop this long after the last open page closed
    [string]$OpenPages = '',    # a restart: the pages that were open
    [string]$UpdateApi = 'https://api.github.com'
)

$ErrorActionPreference = 'Stop'
$Engine = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'Slurp.ps1'))
. $Engine
$Updater = Join-Path $PSScriptRoot 'Updater.ps1'
. $Updater -Api $UpdateApi
$Verify = Join-Path $PSScriptRoot 'Verify.ps1'
. $Verify
$Finder = Join-Path $PSScriptRoot 'Find.ps1'
. $Finder
$AppRoot = Split-Path $PSScriptRoot -Parent
$Me = [Security.Principal.WindowsIdentity]::GetCurrent()
$IsAdmin = (New-Object Security.Principal.WindowsPrincipal $Me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$UiDir = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'ui'))
$ContentTypes = @{ '.html' = 'text/html; charset=utf-8'; '.js' = 'text/javascript; charset=utf-8'; '.css' = 'text/css; charset=utf-8'; '.svg' = 'image/svg+xml' }
# Stops Windows PowerShell adding a byte-order mark to what curl reads
try { [Console]::InputEncoding = [Text.Encoding]::ASCII } catch { }
Add-Type -AssemblyName System.Windows.Forms

$script:Running = $true
$script:Restart = $false    # start a new server on the same port and token after this one stops
$script:UpdateCheck = $null    # what GitHub said last; each opening of the app starts a new server, which asks once
$script:LastSeen = Get-Date
$script:Pages = @{}
foreach ($p in ($OpenPages -split '\+')) { if ($p -match '^[0-9a-f]{16}$') { $script:Pages[$p] = $true } }
$script:LeftAt = $null
$script:Queue = New-Object Collections.ArrayList
$script:NextId = 1
$script:AtOnce = 3
$script:Hash = $null      # the finished download that is being checked
$script:Folder = $null    # the folder check, running or done
$script:Find = $null      # the search for files, running or done
$script:Waiting = New-Object Collections.ArrayList    # requests answered when their background work is done
$script:LastStep = [DateTime]::MinValue

function Stop-Input([string]$Text) { throw (New-Object ArgumentException $Text) }

# ---------------------------------------------------------------- answers

function Send-Bytes($Response, [int]$Status, [byte[]]$Bytes, [string]$ContentType) {
    $Response.StatusCode = $Status
    $Response.ContentType = $ContentType
    $Response.Headers['Cache-Control'] = 'no-store'
    $Response.Headers['X-Content-Type-Options'] = 'nosniff'
    $Response.ContentLength64 = $Bytes.Length
    $Response.OutputStream.Write($Bytes, 0, $Bytes.Length)
}

function Send-Json($Response, [int]$Status, $Object) {
    Send-Bytes $Response $Status ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Object -Depth 6 -Compress))) 'application/json; charset=utf-8'
}

function Send-Static($Request, $Response) {
    $rel = [Uri]::UnescapeDataString($Request.Url.AbsolutePath).TrimStart('/')
    if (-not $rel) { $rel = 'index.html' }
    $full = [IO.Path]::GetFullPath((Join-Path $UiDir $rel))
    if (-not $full.StartsWith($UiDir + '\', [StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $full -PathType Leaf)) {
        Send-Bytes $Response 404 ([Text.Encoding]::UTF8.GetBytes('Not found')) 'text/plain'; return
    }
    $type = $ContentTypes[[IO.Path]::GetExtension($full).ToLowerInvariant()]
    if (-not $type) { $type = 'application/octet-stream' }
    if ($full.EndsWith('.html')) { $Response.Headers['Content-Security-Policy'] = "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:" }
    Send-Bytes $Response 200 ([IO.File]::ReadAllBytes($full)) $type
}

# Runs a script on a thread of its own; the request is answered when it ends, so downloads and other calls go on.
function Start-Waiting($Ctx, [string]$Kind, [string]$Code, [object[]]$Arguments) {
    $rs = [RunspaceFactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'; $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $ps = [PowerShell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($Code)
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    [void]$script:Waiting.Add(@{ Ctx = $Ctx; Kind = $Kind; Shell = $ps; Space = $rs; Wait = $ps.BeginInvoke() })
}

function Step-Waiting {
    foreach ($w in @($script:Waiting | Where-Object { $_.Wait.IsCompleted })) {
        $script:Waiting.Remove($w)
        try {
            try {
                $out = @($w.Shell.EndInvoke($w.Wait))
                if ($w.Kind -eq 'check') { $script:UpdateCheck = $out[0] }
                if ($w.Kind -eq 'scan') { Add-History $out[0].address }
                Send-Json $w.Ctx.Response 200 $out[0]
            }
            catch {
                $e = $_.Exception
                while ($e.InnerException) { $e = $e.InnerException }
                Send-Json $w.Ctx.Response 400 @{ error = $e.Message }
            }
        } catch { }    # the page is gone
        finally { try { $w.Ctx.Response.Close() } catch { }; $w.Shell.Dispose(); $w.Space.Dispose() }
    }
}

# ---------------------------------------------------------------- updates

$CheckCode = 'param($Updater, $Api, $Root) $ErrorActionPreference = "Stop"; . $Updater -Api $Api; Get-Updates $Root'
$InstallCode = 'param($Updater, $Api, $Root, $Sha) $ErrorActionPreference = "Stop"; . $Updater -Api $Api; Install-Update $Root $Sha'

function Test-Waiting([string]$Kind) { [bool]@($script:Waiting | Where-Object { $_.Kind -eq $Kind }).Count }
# The files are being replaced: nothing may start, and the app may not stop
function Assert-NotInstalling { if (Test-Waiting 'install') { Stop-Input 'Slurp is being updated. Wait a moment.' } }

# ---------------------------------------------------------------- the pages scanned before

# Newest first, in a file beside app\: an update leaves it alone, and git ignores it
$HistoryFile = Join-Path $AppRoot 'history.json'
function Get-History {
    try { $list = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($HistoryFile)) } catch { return }
    $list | Where-Object { $_ -is [string] -and $_ -match '^https?://' } | Select-Object -First 30
}
function Remove-History([string]$Address) {
    $list = @(Get-History | Where-Object { $_ -cne $Address })
    if ($list.Count) { [IO.File]::WriteAllText($HistoryFile, (ConvertTo-Json -InputObject $list)) }
    else { Remove-Item -LiteralPath $HistoryFile -Force -ErrorAction SilentlyContinue }
}
function Add-History([string]$Address) {
    # Not one with a sign-in in it
    if ($Address -match '^https?://[^/?#]*@' -or $Address -match '[?&][^=&]*(token|key|sig|signature|password|pwd|secret|auth)[^=&]*=') { return }
    $list = @($Address) + @(Get-History | Where-Object { $_ -cne $Address }) | Select-Object -First 30
    try { [IO.File]::WriteAllText($HistoryFile, (ConvertTo-Json -InputObject @($list))) } catch { }    # a scan works without it
}

# ---------------------------------------------------------------- links

# What the page needs to know of each link. Also used on the scan's own thread.
$LinksView = @'
function Get-LinksView([string[]]$Links, [string]$Address, [bool]$Ran, [string]$Note) {
    # Files only: links to folders and other pages are counted, not listed
    $files = @($Links | Where-Object { $_ -and (Test-IsFile $_) })
    $rows = foreach ($i in @(New-LinkItems $files)) {
        [ordered]@{ name = $i.Name; url = $i.Url; type = [IO.Path]::GetExtension(([Uri]$i.Url).AbsolutePath).TrimStart('.').ToLowerInvariant() }
    }
    [ordered]@{ address = $Address; links = @($rows | Where-Object { $_ }); pages = @($Links | Where-Object { $_ }).Count - $files.Count; ran = $Ran; note = $Note }
}
'@
. ([scriptblock]::Create($LinksView))

$ScanCode = "param(`$Engine, `$Finder, `$Address, `$Js)`n`$ErrorActionPreference = 'Stop'`n. `$Engine`n. `$Finder`n$LinksView`n`$r = Get-ScanLinks `$Address `$Js`nGet-LinksView `$r.links `$Address `$r.ran `$r.note"
function Get-JsChoice($Value) { if ($Value -in 'always', 'never') { [string]$Value } else { 'auto' } }

# ---------------------------------------------------------------- finding files on the pages below an address

function Test-Finding { [bool]($script:Find -and -not $script:Find.Wait.IsCompleted) }
function Start-Find($Body) {
    Assert-NotInstalling
    if (Test-Finding) { Stop-Input 'A search is running already.' }
    $a = Get-WebAddress ([string]$Body.address)
    $want = @($Body.patterns | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_.Length -le 200 } | Select-Object -First 200)
    if (-not $want.Count) { Stop-Input 'Choose what to look for: a kind of file, or a name like *.ova.' }
    if ($script:Find) { $script:Find.Shell.Dispose(); $script:Find.Space.Dispose() }
    $rs = [RunspaceFactory]::CreateRunspace(); $rs.Open()
    $ps = [PowerShell]::Create(); $ps.Runspace = $rs
    $s = New-FindState
    [void]$ps.AddScript('param($Engine, $Finder, $Start, $Want, $Levels, $Pages, $Js, $Shared) $ErrorActionPreference = "Stop"; . $Engine; . $Finder; Invoke-Find $Start $Want $Levels $Pages $Js $Shared')
    $levels = [Math]::Max(0, [Math]::Min(1000, [int]$Body.levels)); $pages = [Math]::Max(1, [Math]::Min(20000, [int]$Body.pages))
    foreach ($x in $Engine, $Finder, $a, $want, $levels, $pages, (Get-JsChoice $Body.js), $s) { [void]$ps.AddArgument($x) }
    $script:Find = @{ Id = [Guid]::NewGuid().ToString('N'); Shared = $s; Shell = $ps; Space = $rs; Address = $a; Kept = $false; Levels = $levels; Max = $pages; Wait = $ps.BeginInvoke() }
}
function Stop-Find {
    if (-not (Test-Finding)) { return }
    $script:Find.Shared.Stop = $true
    try { $script:Find.Shared.Proc.Kill() } catch { }    # the page being read
}
# From: how many files the page has already
function Get-FindView([int]$From) {
    if (-not $script:Find) { return [ordered]@{ id = ''; busy = $false; items = @() } }
    $f = $script:Find; $s = $f.Shared; $busy = Test-Finding; $why = ''
    if (-not $busy -and $f.Shell.InvocationStateInfo.State -eq 'Failed' -and -not $s.Stop) { $e = $f.Shell.InvocationStateInfo.Reason; while ($e.InnerException) { $e = $e.InnerException }; $why = $e.Message }
    if ($s.Pages -and -not $f.Kept) { $f.Kept = $true; Add-History $f.Address }
    $all = @($s.Items.ToArray())
    [ordered]@{ id = $f.Id; busy = $busy; address = $f.Address; levels = $f.Levels; max = $f.Max; pages = $s.Pages; left = $s.Left; failed = $s.Failed; ran = $s.Ran; deeper = $s.Deeper
        limit = $s.Limit; stopped = $s.Stop; now = $s.Now; note = $s.Note; error = $why; count = $all.Count; items = @($all | Select-Object -Skip ([Math]::Max(0, $From))) }
}

$BrowseCode = @'
param($Start)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
# An owner that stays on top, or the dialog opens behind the app
$owner = New-Object Windows.Forms.Form -Property @{ TopMost = $true; ShowInTaskbar = $false; Opacity = 0; FormBorderStyle = 'None'; StartPosition = 'CenterScreen'; Width = 1; Height = 1 }
$dlg = New-Object Windows.Forms.FolderBrowserDialog
$dlg.Description = 'Save downloads to'
while ($Start -and -not (Test-Path -LiteralPath $Start)) { $Start = Split-Path $Start -Parent }
if ($Start) { $dlg.SelectedPath = $Start }
$owner.Show(); $owner.Activate()
$r = $dlg.ShowDialog($owner)
$owner.Dispose()
@{ folder = $(if ($r -eq 'OK') { $dlg.SelectedPath } else { '' }) }
'@

function Get-WebAddress([string]$Text) {
    $a = $Text.Trim()
    if ($a -and $a -notmatch '^[a-z][a-z0-9+.-]*://') { $a = "https://$a" }
    $u = $null
    if (-not [Uri]::TryCreate($a, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'http', 'https') { Stop-Input 'Enter a web address that starts with http:// or https://' }
    $u.AbsoluteUri
}

# Links of what was copied: a page (Ctrl+A, Ctrl+C in a browser) or plain text with addresses in it
function Get-ClipboardView {
    $html = [Windows.Forms.Clipboard]::GetText([Windows.Forms.TextDataFormat]::Html)
    $src = ''
    if ($html) {
        if ($html -match '(?m)^SourceURL:(https?://\S+)') { $src = $Matches[1] }
        $links = @(Get-LinksFromHtml $html $src)
    }
    if (-not $html -or -not $links.Count) { $links = @(Get-LinksFromText ([Windows.Forms.Clipboard]::GetText())) }
    if (-not $links.Count) { Stop-Input 'There are no links in what you copied. In your browser, press Ctrl+A then Ctrl+C on the page first.' }
    Get-LinksView $links $src
}

# ---------------------------------------------------------------- downloads

function Get-Folder([string]$Text) {
    $f = $Text.Trim().Trim('"')
    if ($f -notmatch '^([A-Za-z]:[\\/]|\\\\[^\\]+\\[^\\]+)') { Stop-Input 'Enter a full folder path, like D:\Downloads.' }
    try { [IO.Path]::GetFullPath($f) } catch { Stop-Input 'That folder name is not allowed by Windows.' }
}

function Test-Active($Item) { $Item.Status -in 'Queued', 'Downloading' }

function Add-Downloads([string]$Folder, $Wanted) {
    Assert-NotInstalling
    $dir = Get-Folder $Folder
    if (-not @($Wanted).Count) { Stop-Input 'Check at least one link.' }
    $new = foreach ($w in @($Wanted)) {
        $u = Get-WebAddress ([string]$w.url)
        $n = [string]$w.name
        if (-not $n -or $n.Length -gt 200 -or $n -match '[\x00-\x1f<>:"/\\|?*]' -or $n -match '[. ]$') { Stop-Input "Not a usable file name: $n" }
        @{ Url = $u; Name = $n }
    }
    try { [void][IO.Directory]::CreateDirectory($dir) } catch { Stop-Input "Can't use that folder. $($_.Exception.InnerException.Message)" }
    foreach ($w in $new) {
        $here = @($script:Queue | Where-Object { $_.Folder -eq $dir })
        # The same address twice at once would write to the same part file
        $same = @($here | Where-Object { $_.Url -ceq $w.Url })
        if (@($same | Where-Object { Test-Active $_ }).Count) { continue }
        foreach ($s in $same) { if (-not $script:Hash -or $script:Hash.Item -ne $s) { $script:Queue.Remove($s) } }
        $name = $w.Name; $n = 2
        while (@($here | Where-Object { $_.Name -eq $name -and $_.Url -cne $w.Url -and (Test-Active $_) }).Count) {
            $name = '{0} ({1}){2}' -f [IO.Path]::GetFileNameWithoutExtension($w.Name), $n++, [IO.Path]::GetExtension($w.Name)
        }
        $item = New-LinkItem $w.Url $name
        $item.Folder = $dir; $item.Status = 'Queued'
        $item | Add-Member -NotePropertyMembers @{ Id = $script:NextId++; Checked = $false }
        [void]$script:Queue.Add($item)
    }
}

# Runs one of Verify.ps1's functions on a thread of its own. What it shares tells how far it is, and Stop ends it.
function Start-Verify([string]$Code, [object[]]$Arguments) {
    $shared = [hashtable]::Synchronized(@{ Stop = $false; Read = [long]0; Size = [long]0; Now = ''; Total = 0; Others = 0; Rest = @(); Items = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList)) })
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript("param(`$Verify, `$Shared, `$A, `$B)`n`$ErrorActionPreference = 'Stop'`n. `$Verify`n$Code").AddArgument($Verify).AddArgument($shared)
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    @{ Shell = $ps; Shared = $shared; Wait = $ps.BeginInvoke() }
}

# Checks one finished file at a time against the checksum and signature files beside it
function Step-Hash {
    if ($script:Hash) {
        $i = $script:Hash.Item; $s = $script:Hash.Shared
        if (-not $script:Hash.Wait.IsCompleted) { $i.Note = 'Checking' + $(if ($s.Size) { " $([int][Math]::Floor(100 * $s.Read / $s.Size))%" }); return }
        try {
            $r = @($script:Hash.Shell.EndInvoke($script:Hash.Wait))[0]
            $i.Note = $r.text
            if ($r.state -eq 'bad') { $i.Status = 'Failed'; $i.Note += '. Delete the file, then retry.' }
        } catch { $i.Note = 'Could not be checked' }
        $script:Hash.Shell.Dispose(); $script:Hash = $null
    }
    foreach ($i in $script:Queue) {
        if ($i.Status -ne 'Done' -or $i.Checked) { continue }
        $i.Checked = $true
        if (-not (Test-HasProof $i.Folder $i.Name)) { continue }
        $i.Note = 'Checking'
        $script:Hash = Start-Verify 'Test-Download $A $B $Shared' @($i.Folder, $i.Name)
        $script:Hash.Item = $i
        return
    }
}

# Checking a folder, on the Check files page: one at a time
function Test-FolderBusy { [bool]($script:Folder -and -not $script:Folder.Wait.IsCompleted) }
function Start-FolderCheck([string]$Text, [bool]$Deep) {
    Assert-NotInstalling
    if (Test-FolderBusy) { Stop-Input 'A folder is being checked already.' }
    $dir = Get-Folder $Text
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { Stop-Input 'That folder does not exist, or you have no access to it.' }
    if ($script:Folder) { $script:Folder.Shell.Dispose() }
    $script:Folder = Start-Verify 'Test-Folder $A $B $Shared' @($dir, $Deep)
    $script:Folder.Path = $dir
}
function Get-FolderView {
    if (-not $script:Folder) { return [ordered]@{ busy = $false; folder = ''; items = @() } }
    $s = $script:Folder.Shared; $busy = Test-FolderBusy; $why = ''
    if (-not $busy -and $script:Folder.Shell.InvocationStateInfo.State -eq 'Failed') { $why = $script:Folder.Shell.InvocationStateInfo.Reason.Message }
    [ordered]@{ busy = $busy; folder = $script:Folder.Path; total = $s.Total; others = $s.Others; rest = @($s.Rest); now = $s.Now; read = $s.Read; size = $s.Size; stopped = $s.Stop; error = $why; items = @($s.Items.ToArray()) }
}

function Step-Queue {
    if (([DateTime]::UtcNow - $script:LastStep).TotalMilliseconds -lt 200) { return }
    $script:LastStep = [DateTime]::UtcNow
    foreach ($i in @($script:Queue | Where-Object { $_.Status -eq 'Downloading' })) {
        try { Update-LinkItem $i } catch { Stop-LinkItem $i; $i.Status = 'Failed'; $i.Note = $_.Exception.Message }
    }
    $running = @($script:Queue | Where-Object { $_.Status -eq 'Downloading' }).Count
    foreach ($i in @($script:Queue | Where-Object { $_.Status -eq 'Queued' })) {
        if ($running -ge $script:AtOnce) { break }
        try { Start-LinkItem $i $i.Folder $null } catch { $i.Status = 'Failed'; $i.Note = $_.Exception.Message }
        if ($i.Status -eq 'Downloading') { $running++ }
    }
    # What a file is checked against may come after it, so checking waits for the downloads
    if (-not @($script:Queue | Where-Object { Test-Active $_ }).Count) { Step-Hash }
}

function Stop-Downloads { foreach ($i in @($script:Queue)) { if (Test-Active $i) { Stop-LinkItem $i } } }

function Restart-Downloads([int]$Id) {
    Assert-NotInstalling
    foreach ($i in $script:Queue) {
        if ($i.Status -in 'Failed', 'Stopped' -and ($Id -eq 0 -or $i.Id -eq $Id)) { $i.Status = 'Queued'; $i.Note = ''; $i.Got = [long]0; $i.Restarted = $false; $i.Checked = $false }
    }
}

function Clear-Downloads {
    foreach ($i in @($script:Queue)) { if (-not (Test-Active $i) -and (-not $script:Hash -or $script:Hash.Item -ne $i)) { $script:Queue.Remove($i) } }
}

function Get-QueueView {
    $rows = foreach ($i in $script:Queue) { [ordered]@{ id = $i.Id; name = $i.Name; url = $i.Url; folder = $i.Folder; status = $i.Status; note = $i.Note; size = $i.Size; got = $i.Got } }
    [ordered]@{ items = @($rows); busy = [bool](@($script:Queue | Where-Object { Test-Active $_ }).Count -or $script:Hash) }
}

# ---------------------------------------------------------------- requests

# A page says when it opens, every few minutes while open, and when it closes. was: the id it had before a reload.
function Set-Page([string]$Id, [string]$Was, [bool]$Open) {
    if ($Id -notmatch '^[0-9a-f]{16}$') { return }
    if ($Was) { $script:Pages.Remove($Was) }
    if ($Open) { $script:Pages[$Id] = $true; $script:LeftAt = $null; return }
    $script:Pages.Remove($Id)
    if (-not $script:Pages.Count) { $script:LeftAt = Get-Date }
}

function Invoke-Request($Ctx) {
    $req = $Ctx.Request; $res = $Ctx.Response
    $later = $false
    try {
        $path = $req.Url.AbsolutePath
        if (-not $path.StartsWith('/api/')) { Send-Static $req $res; return }
        if ($req.Headers['X-Token'] -cne $Token) { Send-Json $res 401 @{ error = 'This page is from an earlier start. Close it and start Slurp again.' }; return }
        $body = $null
        if ($req.HasEntityBody) {
            $sr = New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)
            $text = $sr.ReadToEnd(); $sr.Close()
            if ($text) { $body = ConvertFrom-Json -InputObject $text }
        }
        switch ("$($req.HttpMethod) $path") {
            'GET /api/app' { Send-Json $res 200 ([ordered]@{ pc = $env:COMPUTERNAME; user = $Me.Name; admin = $IsAdmin; folder = $Destination; version = (Get-AppVersion $AppRoot); checkout = (Test-Checkout $AppRoot); repo = $UpdateRepo }) }
            'GET /api/ping' { Send-Json $res 200 @{ pid = $PID } }
            'POST /api/page' { Set-Page ([string]$body.id) ([string]$body.was) ([bool]$body.open); Send-Json $res 200 @{ ok = $true } }
            'POST /api/scan' { $a = Get-WebAddress ([string]$body.address); Start-Waiting $Ctx 'scan' $ScanCode @($Engine, $Finder, $a, (Get-JsChoice $body.js)); $later = $true }
            'POST /api/find' { Start-Find $body; Send-Json $res 200 (Get-FindView 0) }
            'GET /api/find' { Send-Json $res 200 (Get-FindView ([int]$req.QueryString['from'])) }
            'POST /api/find/stop' { Stop-Find; Send-Json $res 200 @{ ok = $true } }
            'GET /api/history' { Send-Json $res 200 @{ pages = @(Get-History) } }
            'POST /api/history/remove' { Remove-History ([string]$body.address); Send-Json $res 200 @{ pages = @(Get-History) } }
            'POST /api/history/clear' { Remove-Item -LiteralPath $HistoryFile -Force -ErrorAction SilentlyContinue; Send-Json $res 200 @{ pages = @(Get-History) } }
            'POST /api/paste' { Send-Json $res 200 (Get-ClipboardView) }
            'POST /api/browse' {
                if (@($script:Waiting | Where-Object { $_.Kind -eq 'browse' }).Count) { Stop-Input 'The folder window is already open.' }
                $f = ''; try { $f = Get-Folder ([string]$body.folder) } catch { }
                Start-Waiting $Ctx 'browse' $BrowseCode @($f); $later = $true
            }
            'POST /api/open' {
                $f = Get-Folder ([string]$body.folder)
                if (-not (Test-Path -LiteralPath $f -PathType Container)) { Stop-Input 'That folder does not exist yet. It is made when you download.' }
                Start-Process explorer.exe -ArgumentList "`"$f`""; Send-Json $res 200 @{ ok = $true }
            }
            'POST /api/download' { Add-Downloads ([string]$body.folder) $body.items; Send-Json $res 200 (Get-QueueView) }
            'GET /api/queue' { Send-Json $res 200 (Get-QueueView) }
            'POST /api/queue/atonce' { $script:AtOnce = [Math]::Max(1, [Math]::Min(8, [int]$body.count)); Send-Json $res 200 @{ ok = $true } }
            'POST /api/queue/stop' { Stop-Downloads; Send-Json $res 200 (Get-QueueView) }
            'POST /api/queue/retry' { Restart-Downloads ([int]$body.id); Send-Json $res 200 (Get-QueueView) }
            'POST /api/queue/clear' { Clear-Downloads; Send-Json $res 200 (Get-QueueView) }
            'POST /api/update/check' {
                # auto: the page asks by itself when it opens; GitHub is asked once each time the app starts
                if ($body.auto -and $script:UpdateCheck) { Send-Json $res 200 $script:UpdateCheck }
                else { Assert-NotInstalling; Start-Waiting $Ctx 'check' $CheckCode @($Updater, $UpdateApi, $AppRoot); $later = $true }
            }
            'POST /api/update/install' {
                Assert-NotInstalling
                if (@($script:Queue | Where-Object { Test-Active $_ }).Count) { Stop-Input 'Downloads are still running. Stop them or let them finish, then update.' }
                if ($script:Hash -or (Test-FolderBusy)) { Stop-Input 'Files are still being checked. Wait for it, or stop it, then update.' }
                if (Test-Finding) { Stop-Input 'Slurp is still looking for files. Wait for it, or stop it, then update.' }
                Start-Waiting $Ctx 'install' $InstallCode @($Updater, $UpdateApi, $AppRoot, [string]$body.sha); $later = $true
            }
            'POST /api/restart' { Assert-NotInstalling; $script:Restart = $true; $script:Running = $false; Send-Json $res 200 @{ pid = $PID } }
            'POST /api/verify' { Start-FolderCheck ([string]$body.folder) ([bool]$body.deep); Send-Json $res 200 (Get-FolderView) }
            'GET /api/verify' { Send-Json $res 200 (Get-FolderView) }
            'POST /api/verify/stop' { if (Test-FolderBusy) { $script:Folder.Shared.Stop = $true }; Send-Json $res 200 (Get-FolderView) }
            'GET /api/keys' { Send-Json $res 200 @{ keys = @(Get-KeyView (Get-SavedKeys)) } }
            # read: shows what a text holds, so the person can confirm it before it is saved
            'POST /api/keys/read' { try { $k = @(Read-PgpKeys ([string]$body.text)) } catch { Stop-Input $_.Exception.Message }; Send-Json $res 200 @{ keys = @(Get-KeyView $k) } }
            'POST /api/keys' { Assert-NotInstalling; try { Save-PgpKeys ([string]$body.text) } catch { Stop-Input $_.Exception.Message }; Send-Json $res 200 @{ keys = @(Get-KeyView (Get-SavedKeys)) } }
            'POST /api/keys/find' { Start-Waiting $Ctx 'key' 'param($Verify, $Id) $ErrorActionPreference = "Stop"; . $Verify; Find-PublicKey $Id' @($Verify, [string]$body.id); $later = $true }
            'POST /api/keys/remove' { Remove-PgpKey ([string]$body.print); Send-Json $res 200 @{ keys = @(Get-KeyView (Get-SavedKeys)) } }
            'POST /api/shutdown' { Assert-NotInstalling; $script:Running = $false; Send-Json $res 200 @{ ok = $true } }
            default { Send-Json $res 404 @{ error = "No such endpoint: $($req.HttpMethod) $path" } }
        }
    }
    catch {
        $code = if ($_.Exception -is [ArgumentException]) { 400 } else { 500 }
        Write-Host "$code $($req.HttpMethod) $($req.Url.AbsolutePath): $($_.Exception.Message)"
        try { Send-Json $res $code @{ error = $_.Exception.Message } } catch { }
    }
    finally { if (-not $later) { try { $res.Close() } catch { } } }
}

# ---------------------------------------------------------------- main loop

# After a restart the previous server may still be letting go of the port: retry for a few seconds
for ($try = 1; ; $try++) {
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$Port/")
    try { $listener.Start(); break }
    catch { if ($try -ge 20) { throw }; $listener.Close(); Start-Sleep -Milliseconds 500 }
}
Write-Host "Slurp on http://localhost:$Port/, process $PID"
try {
    while ($script:Running) {
        $task = $listener.GetContextAsync()
        while (-not $task.AsyncWaitHandle.WaitOne(200)) {
            Step-Queue; Step-Waiting
            if (Test-Waiting 'install') { continue }
            $active = @($script:Queue | Where-Object { Test-Active $_ }).Count
            if ($IdleMinutes -gt 0 -and -not $active -and -not $script:Hash -and -not (Test-FolderBusy) -and -not (Test-Finding) -and ((Get-Date) - $script:LastSeen).TotalMinutes -ge $IdleMinutes) { $script:Running = $false; break }
            if ($script:LeftAt -and ((Get-Date) - $script:LeftAt).TotalSeconds -ge $CloseSeconds) { $script:Running = $false; break }
        }
        if (-not $script:Running) { break }
        $ctx = $task.GetAwaiter().GetResult()
        $script:LastSeen = Get-Date
        Invoke-Request $ctx
        Step-Queue; Step-Waiting
    }
}
finally {
    Stop-Downloads    # part files stay, so the same link resumes next time
    $listener.Close()
    if (Test-Finding) { Stop-Find; [void]$script:Find.Wait.AsyncWaitHandle.WaitOne(5000) }    # clears its temporary files
    if ($script:Restart) {
        $argList = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSScriptRoot\Server.ps1`"", '-Port', $Port, '-Token', $Token, '-IdleMinutes', $IdleMinutes, '-CloseSeconds', $CloseSeconds, '-UpdateApi', $UpdateApi)
        if ($script:Pages.Count) { $argList += @('-OpenPages', (@($script:Pages.Keys) -join '+')) }
        Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList $argList -WindowStyle Hidden
    }
}
# An open folder window would keep the process alive
[Environment]::Exit(0)
