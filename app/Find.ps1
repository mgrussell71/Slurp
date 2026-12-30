# Find.ps1 - looks through the pages below an address for files of the kinds asked for, and reads pages that build their links
# with JavaScript through a hidden Edge. Used by Server.ps1 on threads of its own, after Slurp.ps1. Windows PowerShell 5.1. ASCII only.

# What goes with a file, to check it with. The same list as SIDE in app.js.
$script:SideExt = 'sha256', 'sha384', 'sha512', 'sha1', 'md5', 'rsig', 'rcerts', 'rsig.tsr', 'asc', 'asc.signed'

# ---------------------------------------------------------------- pages built with JavaScript

function Get-EdgePath {
    @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}

function New-EdgeProfile { Join-Path ([IO.Path]::GetTempPath()) ('slurp-edge-' + [Guid]::NewGuid().ToString('N')) }
function Remove-EdgeProfile([string]$Path) {
    # Edge lets go of its files a moment after it ends
    for ($i = 0; $i -lt 10 -and (Test-Path -LiteralPath $Path); $i++) {
        try { Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop } catch { Start-Sleep -Milliseconds 300 }
    }
}

# The page as it is once its scripts have run. An empty profile: none of the person's own sign-ins or cookies.
function Get-RenderedText([string]$Address, [string]$EdgeProfile, $Shared) {
    $edge = Get-EdgePath
    if (-not $edge) { throw 'Microsoft Edge was not found, so pages built with JavaScript could not be read.' }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $edge
    # Virtual time: waits for what the page still loads, without waiting out its timers
    $psi.Arguments = '--headless=new --disable-gpu --no-first-run --no-default-browser-check --disable-extensions --disable-sync --mute-audio ' +
        "--user-data-dir=`"$EdgeProfile`" --virtual-time-budget=10000 --dump-dom `"$(([Uri]$Address).AbsoluteUri)`""
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    if ($Shared) { $Shared.Proc = $p }
    $out = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(40000)) { try { $p.Kill() } catch { }; throw 'The page took too long to run its JavaScript.' }
    if (-not $out.Wait(5000) -or -not $out.Result.Trim()) { throw 'Edge could not read the page. An IT policy may block it from running hidden.' }
    $out.Result
}

# ---------------------------------------------------------------- one page

# Links of a page: what it links to, and the addresses its scripts name (a video player's file, for instance)
function Get-AllLinks([string]$Html, [string]$Base) {
    $links = @(Get-LinksFromHtml $Html $Base)
    foreach ($m in [regex]::Matches($Html, '(?is)<i?frame\b[^>]*?\ssrc\s*=\s*["'']([^"'']+)')) { $links += Resolve-Link $m.Groups[1].Value $Base }
    $names = @{}; foreach ($l in $links) { if ($l) { $names[(Get-LinkName $l)] = $true } }
    $code = $Html -replace '\\u002[fF]', '/' -replace '\\/', '/'
    foreach ($m in [regex]::Matches($code, '["'']([^"''\s<>]{3,1000}\.[A-Za-z0-9]{1,9}(?:\?[^"''\s<>]*)?)["'']')) {
        $t = $m.Groups[1].Value
        if (-not $t.Contains('/')) { continue }    # a bare name may be a caption, not an address
        $l = Resolve-Link $t $Base
        if ($l -and (Test-IsFile $l) -and -not $names.ContainsKey((Get-LinkName $l))) { $links += $l }
    }
    $seen = New-Object Collections.Hashtable
    foreach ($l in $links) { if ($l -and -not $seen.ContainsKey($l)) { $seen[$l] = $true; $l } }
}

# Scan page. Js: 'auto' (when the page shows no files without it), 'always' or 'never'
function Get-ScanLinks([string]$Address, [string]$Js) {
    $links = @(); $why = ''; $ran = $false
    try { $links = @(Get-PageLinks $Address $null) } catch { if ($Js -ne 'always') { throw }; $why = $_.Exception.Message }
    if ($Js -eq 'always' -or ($Js -eq 'auto' -and -not @($links | Where-Object { Test-IsFile $_ }).Count)) {
        $dir = New-EdgeProfile
        try {
            $more = @(Get-LinksFromHtml (Get-RenderedText $Address $dir $null) $Address); $ran = $true
            $links = @($links) + @($more | Where-Object { $links -cnotcontains $_ })
        } catch { if ($why) { throw $why }; $why = $_.Exception.Message }
        finally { Remove-EdgeProfile $dir }
    }
    @{ links = @($links | Where-Object { $_ }); ran = $ran; note = $(if ($ran) { '' } else { $why }) }
}

# ---------------------------------------------------------------- the search

function Test-Wanted([string]$Name, [string[]]$Patterns) {
    foreach ($p in $Patterns) { if ($Name -like ($p -replace '([\[\]`])', '`$1')) { return $true } }
    $false
}

# Levels: how many links down from the first page. What it finds and how far it is goes in $Shared, a synchronized table.
function Invoke-Find([string]$Start, [string[]]$Patterns, [int]$Levels, [int]$MaxPages, [string]$Js, $Shared) {
    $script:Track = $Shared    # so Stop can end the page being read
    $Start = $Start -replace '^(https?://[^/]+)/ui/native/(.*?)/?$', '$1/artifactory/$2/'    # Artifactory's plain listing
    $todo = New-Object Collections.Queue; $todo.Enqueue(@($Start, 0))
    $seen = New-Object Collections.Hashtable; $seen[$Start] = $true
    $got = New-Object Collections.Hashtable; $used = @{}; $deeper = New-Object Collections.Hashtable
    $below = ''; $dir = New-EdgeProfile
    try {
        while ($todo.Count -and -not $Shared.Stop) {
            if ($Shared.Pages -ge $MaxPages) { $Shared.Limit = $true; break }
            $at, $level = $todo.Dequeue()
            $Shared.Now = $at; $Shared.Left = $todo.Count
            $html = $null; $final = $at
            try { $page = Get-WebText $at $null 10485760 30; $html = $page.Text; $final = $page.FinalUrl }
            catch {
                if ($Shared.Stop) { break }
                if ($Js -ne 'always') {
                    if ($level -eq 0) { throw }
                    $Shared.Failed++; $Shared.Pages++; continue
                }
            }
            if (-not $below) { $below = ([Uri]$final).GetLeftPart([UriPartial]::Path) -replace '[^/]*$', ''; $seen[$final] = $true }
            # Sent on to somewhere else, like a sign-in page: not part of this search
            if (-not $final.StartsWith($below, [StringComparison]::Ordinal)) { $Shared.Pages++; continue }

            $split = {
                param($Links)
                $r = @{ files = @(); pages = @() }
                foreach ($l in $Links) {
                    if (Test-IsFile $l) { $r.files += $l }
                    elseif ($l.StartsWith($below, [StringComparison]::Ordinal) -and $l -notmatch '\?C=[NMSD][;&]O=[AD]$') { $r.pages += $l }    # not a listing's links to sort it
                }
                $r
            }
            $found = @{ files = @(); pages = @() }
            if ($html) { $found = & $split @(Get-AllLinks $html $final) }
            $some = @($found.files | Where-Object { Test-Wanted (Get-LinkName $_) $Patterns }).Count -or @($found.pages | Where-Object { -not $seen.ContainsKey($_) }).Count
            if ($Js -eq 'always' -or ($Js -eq 'auto' -and -not $some -and $html -match '(?i)<script\b')) {
                try {
                    $more = & $split @(Get-AllLinks (Get-RenderedText $final $dir $Shared) $final)
                    $Shared.Ran++
                    $found.files += @($more.files | Where-Object { $found.files -cnotcontains $_ })
                    $found.pages += @($more.pages | Where-Object { $found.pages -cnotcontains $_ })
                } catch {
                    if ($Shared.Stop) { break }
                    $Shared.Note = $_.Exception.Message
                    if ($null -eq $html) { if ($level -eq 0) { throw }; $Shared.Failed++ }
                }
            }

            foreach ($f in $found.files) {
                $name = Get-LinkName $f
                if ($got.ContainsKey($f) -or -not (Test-Wanted $name $Patterns)) { continue }
                $got[$f] = $true
                $try = $name; $n = 2
                while ($used.ContainsKey($try)) { $try = '{0} ({1}){2}' -f [IO.Path]::GetFileNameWithoutExtension($name), $n, [IO.Path]::GetExtension($name); $n++ }
                $used[$try] = $true
                [void]$Shared.Items.Add((New-Found $try $f $final $false))
                # Its checksum and signatures from the same place, under the name it is saved as
                $place = $f -replace '[?#].*$', '' -replace '[^/]*$', ''
                foreach ($x in $script:SideExt) {
                    $side = @($found.files | Where-Object { ($_ -replace '[?#].*$', '' -replace '[^/]*$', '') -ceq $place -and (Get-LinkName $_) -eq "$name.$x" })[0]
                    if ($side -and -not $got.ContainsKey($side) -and -not (Test-Wanted "$name.$x" $Patterns)) { $got[$side] = $true; $used["$try.$x"] = $true; [void]$Shared.Items.Add((New-Found "$try.$x" $side $final $true)) }
                }
            }
            foreach ($l in $found.pages) {
                if ($seen.ContainsKey($l)) { continue }
                if ($level -ge $Levels) { $deeper[$l] = $true; continue }
                $seen[$l] = $true; $todo.Enqueue(@($l, ($level + 1)))
            }
            $Shared.Pages++; $Shared.Left = $todo.Count
        }
        $Shared.Deeper = @($deeper.Keys | Where-Object { -not $seen.ContainsKey($_) }).Count
    } finally { $Shared.Now = ''; if (Test-Path -LiteralPath $dir) { Remove-EdgeProfile $dir } }
}

function New-Found([string]$Name, [string]$Address, [string]$Page, [bool]$Side) {
    [ordered]@{ name = $Name; url = $Address; type = [IO.Path]::GetExtension(([Uri]$Address).AbsolutePath).TrimStart('.').ToLowerInvariant(); page = $Page; side = $Side }
}

function New-FindState {
    [hashtable]::Synchronized(@{ Stop = $false; Proc = $null; Pages = 0; Left = 0; Failed = 0; Ran = 0; Deeper = 0; Limit = $false; Now = ''; Note = ''
        Items = [Collections.ArrayList]::Synchronized((New-Object Collections.ArrayList)) })
}
