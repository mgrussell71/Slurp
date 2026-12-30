<#
.SYNOPSIS
    Slurp - list every link on a web page, filter, and download in bulk.
.DESCRIPTION
    Runs as a normal user on Windows PowerShell 5.1 or PowerShell 7. Nothing to install.
    Transfers use the curl.exe that ships with Windows 10/11.

    Dot-source the file (. .\Slurp.ps1) to load the functions without the window.
.EXAMPLE
    .\Slurp.ps1
.EXAMPLE
    .\Slurp.ps1 -Url https://server/files/ -Destination D:\Downloads
#>
param(
    [string]$Url = '',
    [string]$Destination = (Join-Path ([Environment]::GetFolderPath('UserProfile')) 'Downloads\Slurp')
)

$script:PageExt = 'htm','html','php','asp','aspx','jsp','cfm'
$script:Curl = 'curl'
if ($env:SystemRoot) { $script:Curl = Join-Path $env:SystemRoot 'System32\curl.exe' }

# ---------------------------------------------------------------- curl helpers

function ConvertTo-CurlValue([string]$Text) {
    # Quote a value for a curl config file
    '"' + ($Text -replace '[\r\n]', '' -replace '\\', '\\' -replace '"', '\"') + '"'
}

function Get-Origin([string]$Address) { ([Uri]$Address).GetLeftPart([UriPartial]::Authority) }

function Get-CurlConfig {
    # Settings shared by page scans and downloads. The sign-in is only ever sent
    # to the site that was scanned ($Auth.Origin), never to other sites it links to.
    param([string]$Address, $Auth)
    $c = @(
        "url = $(ConvertTo-CurlValue $Address)"
        'globoff', 'location', 'fail', 'silent', 'show-error'
        'proto = "=http,https"', 'proto-redir = "=http,https"'
        'connect-timeout = 30'
    )
    if ($Auth -and $Auth.Origin -eq (Get-Origin $Address)) {
        if ($Auth.Mode -eq 'Token' -and $Auth.Token) {
            $c += "header = $(ConvertTo-CurlValue "Authorization: Bearer $($Auth.Token)")"
        } elseif ($Auth.Mode -eq 'Windows') {
            $c += 'anyauth', 'user = ":"'
        }
    }
    # curl.exe ignores the Windows proxy settings, so look them up
    try {
        $u = [Uri]$Address
        $sys = [Net.WebRequest]::GetSystemWebProxy()
        if (-not $sys.IsBypassed($u)) {
            $p = $sys.GetProxy($u)
            if ($p -and $p.Authority -ne $u.Authority) {
                $c += "proxy = $(ConvertTo-CurlValue $p.AbsoluteUri)", 'proxy-anyauth', 'proxy-user = ":"'
            }
        }
    } catch { }
    $c
}

function Start-Curl {
    # Settings go in through stdin so a token never shows up on a command line
    param([string[]]$Config, [string]$WorkingDirectory)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Curl
    $psi.Arguments = '-q -K -'
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($psi)
    $proc.StandardInput.Write(($Config -join "`n") + "`n")
    $proc.StandardInput.Close()
    $proc
}

function Get-WebText {
    param([string]$Address, $Auth, [long]$MaxSize = 52428800, [int]$MaxTime = 60)
    $tmp = [IO.Path]::GetTempPath()
    $name = 'slurp_' + [Guid]::NewGuid().ToString('N') + '.tmp'
    $file = Join-Path $tmp $name
    try {
        $cfg = (Get-CurlConfig $Address $Auth) + @(
            "output = `"$name`"", 'compressed', "max-time = $MaxTime", "max-filesize = $MaxSize"
            'write-out = "%{url_effective}"'
        )
        $p = Start-Curl $cfg $tmp
        if ($script:Track) { $script:Track.Proc = $p }    # a search (Find.ps1) can be stopped halfway a page
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) { throw $err.Trim() }
        $text = ''
        if (Test-Path -LiteralPath $file) { $text = [IO.File]::ReadAllText($file) }
        [pscustomobject]@{ Text = $text; FinalUrl = $out.Trim() }
    } finally {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- link finding

function Get-LinkName([string]$Address) {
    $n = [Uri]::UnescapeDataString((([Uri]$Address).AbsolutePath.TrimEnd('/') -split '/')[-1])
    $n = ($n -replace '[\x00-\x1f<>:"/\\|?*]', '_').Trim().TrimEnd('.')
    if ($n -match '^(con|prn|aux|nul|com\d|lpt\d)(\.|$)') { $n = "_$n" }
    if ($n.Length -gt 180) { $n = $n.Substring($n.Length - 180) }
    if (-not $n) { $n = 'index' }
    $n
}

function Test-IsFile([string]$Address) {
    $path = ([Uri]$Address).AbsolutePath
    if ($path.EndsWith('/')) { return $false }
    $m = [regex]::Match(($path -split '/')[-1], '\.([A-Za-z0-9_-]+)$')
    $m.Success -and ($script:PageExt -notcontains $m.Groups[1].Value)
}

function Resolve-Link([string]$Href, [string]$Base) {
    $u = $null
    $h = [Net.WebUtility]::HtmlDecode($Href).Trim()
    if (-not $h -or $h.StartsWith('#')) { return }
    if ($Base) { $ok = [Uri]::TryCreate([Uri]$Base, $h, [ref]$u) }
    else       { $ok = [Uri]::TryCreate($h, [UriKind]::Absolute, [ref]$u) }
    if (-not $ok -or $u.Scheme -notin 'http', 'https') { return }
    $s = $u.GetLeftPart([UriPartial]::Query)
    # Artifactory's browse links are web pages; the file itself is under /artifactory/
    if ($u.AbsolutePath -match '^/ui/native/.*[^/]$') { $s = $s -replace '^(https?://[^/]+)/ui/native/', '$1/artifactory/' }
    $s
}

function Get-LinksFromHtml([string]$Html, [string]$Base) {
    $Html = [regex]::Replace($Html, '(?is)<script\b.*?</script>', ' ')    # half-built links in code are no links
    $value = '\s*=\s*(?:"([^"]*)"|''([^'']*)''|([^\s>]+))'
    $b = [regex]::Match($Html, "(?is)<base\b[^>]*?\shref$value")
    if ($b.Success) {
        $r = Resolve-Link ($b.Groups[1].Value + $b.Groups[2].Value + $b.Groups[3].Value) $Base
        if ($r) { $Base = $r }
    }
    $seen = New-Object Collections.Hashtable  # unlike @{}, tells File.zip from file.zip
    $pattern = "(?is)<(?:a|area)\b[^>]*?\shref$value|<(?:img|source|video|audio)\b[^>]*?\ssrc$value"
    foreach ($m in [regex]::Matches($Html, $pattern)) {
        $raw = -join (1..6 | ForEach-Object { $m.Groups[$_].Value })
        $link = Resolve-Link $raw $Base
        if ($link -and -not $seen.ContainsKey($link)) { $seen[$link] = $true; $link }
    }
}

function Get-LinksFromText([string]$Text) {
    $seen = New-Object Collections.Hashtable  # unlike @{}, tells File.zip from file.zip
    foreach ($m in [regex]::Matches($Text, 'https?://[^\s"''<>]+')) {
        $link = Resolve-Link $m.Value ''
        if ($link -and -not $seen.ContainsKey($link)) { $seen[$link] = $true; $link }
    }
}

function Get-PageLinks {
    param([string]$Address, $Auth)
    # Artifactory folder: ask its API for the file list
    if ($Address -match '^(https?://[^/]+)/(?:ui/native|artifactory(?!/api/))/([^?#]+)') {
        $root = "$($Matches[1])/artifactory"
        $path = $Matches[2].Trim('/')
        try {
            $info = (Get-WebText "$root/api/storage/$path" $Auth).Text | ConvertFrom-Json
            $files = @($info.children | Where-Object { $_ -and -not $_.folder })
            if ($files.Count) {
                return $files | ForEach-Object { "$root/$path/" + [Uri]::EscapeDataString($_.uri.TrimStart('/')) }
            }
        } catch { }
    }
    $page = Get-WebText $Address $Auth
    Get-LinksFromHtml $page.Text $page.FinalUrl
}

function Test-Filter([string]$Name, [string]$Include, [string]$Exclude) {
    $inc = @($Include -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $exc = @($Exclude -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($e in $exc) { if ($Name -like $e) { return $false } }
    if (-not $inc.Count) { return $true }
    foreach ($i in $inc) { if ($Name -like $i) { return $true } }
    $false
}

# ---------------------------------------------------------------- downloading

function New-LinkItem([string]$Address, [string]$Name) {
    [pscustomobject]@{
        Url = $Address; Name = $Name; Status = ''; Note = ''; Size = [long]0; Got = [long]0
        Folder = ''; Part = ''; Head = ''; Proc = $null; Restarted = $false; Row = $null
    }
}

function New-LinkItems([string[]]$Links) {
    $used = @{}
    foreach ($l in $Links) {
        $name = Get-LinkName $l
        $try = $name; $n = 2
        while ($used.ContainsKey($try)) {
            $try = '{0} ({1}){2}' -f [IO.Path]::GetFileNameWithoutExtension($name), $n, [IO.Path]::GetExtension($name)
            $n++
        }
        $used[$try] = $true
        New-LinkItem $l $try
    }
}

function Read-SharedText([string]$Path) {
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete')
        try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    } catch { '' }
}

function Get-SharedLength([string]$Path) {
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite,Delete')
        try { [long]$fs.Length } finally { $fs.Dispose() }
    } catch { [long]0 }
}

function Read-Head([string]$Path) {
    # Look at the last response only (earlier ones are redirects or the proxy)
    $h = [pscustomobject]@{ Code = 0; Total = [long]0; Type = '' }
    $text = Read-SharedText $Path
    $at = [regex]::Matches($text, '(?m)^HTTP/\S+ (\d{3})')
    if (-not $at.Count) { return $h }
    $last = $at[$at.Count - 1]
    $h.Code = [int]$last.Groups[1].Value
    $block = $text.Substring($last.Index)
    if ($block -match '(?im)^content-type:\s*([^;\r\n]+)') { $h.Type = $Matches[1].Trim() }
    if ($block -match '(?im)^content-range:\s*bytes [^/\r\n]*/(\d+)') { $h.Total = [long]$Matches[1] }
    elseif ($h.Code -eq 200 -and $block -match '(?im)^content-length:\s*(\d+)') { $h.Total = [long]$Matches[1] }
    $h
}

function Start-LinkItem {
    param($Item, [string]$Folder, $Auth)
    $Item.Folder = $Folder
    $Item.Note = ''
    # Made here too: it may have gone since the download was added
    try { [void][IO.Directory]::CreateDirectory($Folder) } catch { throw "Can't make the folder. $($_.Exception.InnerException.Message)" }
    $final = Join-Path $Folder $Item.Name
    if (Test-Path -LiteralPath $final) {
        $Item.Size = $Item.Got = (Get-Item -LiteralPath $final).Length
        $Item.Status = 'Done'; $Item.Note = 'Already in folder'
        return
    }
    # Part-file name depends only on the URL, so a later run can resume it
    $sha = [Security.Cryptography.SHA256]::Create()
    $id = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Item.Url))[0..7] | ForEach-Object { $_.ToString('x2') })
    $Item.Part = Join-Path $Folder "slurp_$id.part"
    $Item.Head = Join-Path $Folder "slurp_$id.head"
    Remove-Item -LiteralPath $Item.Head -Force -ErrorAction SilentlyContinue
    $cfg = (Get-CurlConfig $Item.Url $Auth) + @(
        "output = `"slurp_$id.part`"", "dump-header = `"slurp_$id.head`"", 'continue-at = "-"'
        'retry = 5', 'retry-delay = 3', 'speed-limit = 1', 'speed-time = 120'
    )
    $Item.Proc = Start-Curl $cfg $Folder
    $Item.Status = 'Downloading'
}

function Update-LinkItem($Item) {
    # Refresh progress; finish the item if its transfer has ended
    $ended = $Item.Proc.HasExited
    $head = Read-Head $Item.Head
    $Item.Got = Get-SharedLength $Item.Part
    if ($head.Total) { $Item.Size = $head.Total }
    if (-not $ended) { return }

    $Item.Proc.WaitForExit()
    $code = $Item.Proc.ExitCode
    $err = $Item.Proc.StandardError.ReadToEnd().Trim()
    $Item.Proc.Dispose(); $Item.Proc = $null
    Remove-Item -LiteralPath $Item.Head -Force -ErrorAction SilentlyContinue

    # Part file was already complete
    if ($code -ne 0 -and $head.Code -eq 416 -and $head.Total -and $Item.Got -eq $head.Total) { $code = 0 }

    # Server can't resume, or the part file no longer matches: start over once
    if (($code -eq 33 -or $head.Code -eq 416) -and $code -ne 0 -and -not $Item.Restarted) {
        $Item.Restarted = $true
        Remove-Item -LiteralPath $Item.Part -Force -ErrorAction SilentlyContinue
        $Item.Status = 'Queued'
        return
    }
    if ($code -eq 0) {
        if ($head.Type -eq 'text/html' -and (Test-IsFile $Item.Url)) {
            Remove-Item -LiteralPath $Item.Part -Force -ErrorAction SilentlyContinue
            $Item.Status = 'Failed'; $Item.Note = 'Got a web page, not the file - sign-in needed?'
            return
        }
        try {
            # An empty file produces no output at all
            if (-not (Test-Path -LiteralPath $Item.Part)) { [IO.File]::WriteAllBytes($Item.Part, [byte[]]@()) }
            [IO.File]::Move($Item.Part, (Join-Path $Item.Folder $Item.Name))
            $Item.Size = $Item.Got
            $Item.Status = 'Done'
        } catch { $Item.Status = 'Failed'; $Item.Note = $_.Exception.Message }
        return
    }
    $Item.Status = 'Failed'
    if ($head.Code -in 401, 403) { $Item.Note = "Access denied ($($head.Code)) - check the sign-in setting" }
    elseif ($err) { $Item.Note = ($err -split "`n")[-1].Trim() }
    else { $Item.Note = "curl error $code" }
}

function Stop-LinkItem($Item) {
    if ($Item.Proc) {
        try { if (-not $Item.Proc.HasExited) { $Item.Proc.Kill(); $Item.Proc.WaitForExit(3000) | Out-Null } } catch { }
        $Item.Proc.Dispose(); $Item.Proc = $null
        Remove-Item -LiteralPath $Item.Head -Force -ErrorAction SilentlyContinue
    }
    if ($Item.Status -in 'Queued', 'Downloading') { $Item.Status = 'Stopped'; $Item.Note = 'Download again to resume' }
}

function Get-ExpectedHash($Item) {
    $f = Join-Path $Item.Folder ($Item.Name + '.sha256')
    if ((Test-Path -LiteralPath $f) -and (Get-Item -LiteralPath $f).Length -lt 4096) {
        $m = [regex]::Match([IO.File]::ReadAllText($f), '(?i)\b[0-9a-f]{64}\b')
        if ($m.Success) { $m.Value }
    }
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { '{0:N2} GB' -f ($Bytes / 1GB) }
    elseif ($Bytes -ge 1MB) { '{0:N1} MB' -f ($Bytes / 1MB) }
    elseif ($Bytes -ge 1KB) { '{0:N0} KB' -f ($Bytes / 1KB) }
    else { "$Bytes B" }
}

# Dot-sourced: functions only, no window
if ($MyInvocation.InvocationName -eq '.') { return }

# ---------------------------------------------------------------- window

if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
    Write-Warning 'PowerShell is in Constrained Language Mode here (an IT policy), so this tool cannot open its window.'
    return
}
if (-not (Test-Path -LiteralPath $script:Curl)) {
    Write-Warning "curl.exe was not found at $script:Curl. It ships with Windows 10 1803 and later."
    return
}
# Stops Windows PowerShell adding a byte-order mark to what curl reads
try { [Console]::InputEncoding = [Text.Encoding]::ASCII } catch { }

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

$script:Items = @()
$script:Queue = @()
$script:PageOrigin = ''
$script:Auth = $null
$script:Hash = $null
$script:LastBytes = [long]0
$script:LastTime = [DateTime]::UtcNow

$form = New-Object Windows.Forms.Form
$form.Text = 'Slurp'
$form.Font = New-Object Drawing.Font('Segoe UI', 9)
$form.AutoScaleMode = 'Dpi'
$form.ClientSize = New-Object Drawing.Size(1000, 640)
$form.MinimumSize = New-Object Drawing.Size(820, 460)
$form.StartPosition = 'CenterScreen'

function New-Control([string]$Type, [string]$Text, $Props = @{}) {
    $c = New-Object "Windows.Forms.$Type"
    $c.Text = $Text
    $c.Margin = New-Object Windows.Forms.Padding(3, 4, 3, 4)
    if ($Type -in 'Label', 'CheckBox') { $c.AutoSize = $true; $c.Anchor = 'Left' }
    if ($Type -eq 'Button') { $c.AutoSize = $true; $c.Anchor = 'Left,Right' }
    if ($Type -in 'TextBox', 'ComboBox') { $c.Anchor = 'Left,Right' }
    foreach ($k in $Props.Keys) { $c.$k = $Props[$k] }
    $c
}

$top = New-Object Windows.Forms.TableLayoutPanel
$top.Dock = 'Top'; $top.AutoSize = $true; $top.ColumnCount = 6; $top.RowCount = 4
$top.Padding = New-Object Windows.Forms.Padding(8, 8, 8, 4)
foreach ($w in 'Auto', 50, 'Auto', 50, 'Auto', 'Auto') {
    $style = if ($w -eq 'Auto') { New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::AutoSize) }
             else { New-Object Windows.Forms.ColumnStyle([Windows.Forms.SizeType]::Percent, $w) }
    [void]$top.ColumnStyles.Add($style)
}

$txtUrl   = New-Control TextBox $Url
$btnScan  = New-Control Button 'Scan page'
$btnClip  = New-Control Button 'Paste copied page'
$cmbAuth  = New-Control ComboBox '' @{ DropDownStyle = 'DropDownList' }
[void]$cmbAuth.Items.AddRange([object[]]('None', 'My Windows login', 'Access token'))
$cmbAuth.SelectedIndex = 0
$txtToken = New-Control TextBox '' @{ UseSystemPasswordChar = $true; Enabled = $false }
$txtInc   = New-Control TextBox ''
$txtExc   = New-Control TextBox ''
$chkFiles = New-Control CheckBox 'Files only' @{ Checked = $true }
$txtDest  = New-Control TextBox $Destination
$btnDest  = New-Control Button 'Browse...'
$btnOpen  = New-Control Button 'Open folder'

$top.Controls.Add((New-Control Label 'Page address'), 0, 0)
$top.Controls.Add($txtUrl, 1, 0); $top.SetColumnSpan($txtUrl, 3)
$top.Controls.Add($btnScan, 4, 0); $top.Controls.Add($btnClip, 5, 0)
$top.Controls.Add((New-Control Label 'Sign-in'), 0, 1); $top.Controls.Add($cmbAuth, 1, 1)
$top.Controls.Add((New-Control Label 'Token'), 2, 1); $top.Controls.Add($txtToken, 3, 1)
$top.Controls.Add((New-Control Label 'Include'), 0, 2); $top.Controls.Add($txtInc, 1, 2)
$top.Controls.Add((New-Control Label 'Exclude'), 2, 2); $top.Controls.Add($txtExc, 3, 2)
$top.Controls.Add($chkFiles, 4, 2)
$top.Controls.Add((New-Control Label 'Save to'), 0, 3)
$top.Controls.Add($txtDest, 1, 3); $top.SetColumnSpan($txtDest, 3)
$top.Controls.Add($btnDest, 4, 3); $top.Controls.Add($btnOpen, 5, 3)

$tips = New-Object Windows.Forms.ToolTip
$tips.SetToolTip($txtInc, 'Wildcards separated by ; for example *.ova*;*.tar.gz')
$tips.SetToolTip($txtExc, 'Wildcards separated by ; for example *.md5;*.sha1')
$tips.SetToolTip($btnClip, 'In your browser press Ctrl+A then Ctrl+C on the page, then click here')
$tips.SetToolTip($txtToken, 'Sent only to the site you scan. Never saved.')

$grid = New-Object Windows.Forms.DataGridView
$grid.Dock = 'Fill'
$grid.AllowUserToAddRows = $false; $grid.AllowUserToDeleteRows = $false; $grid.AllowUserToResizeRows = $false
$grid.RowHeadersVisible = $false; $grid.SelectionMode = 'FullRowSelect'
$grid.BackgroundColor = [Drawing.SystemColors]::Window; $grid.BorderStyle = 'None'
$grid.AutoSizeColumnsMode = 'Fill'
$colOn = New-Object Windows.Forms.DataGridViewCheckBoxColumn
$colOn.Name = 'On'; $colOn.HeaderText = ''; $colOn.FillWeight = 5
[void]$grid.Columns.Add($colOn)
foreach ($d in @(('Name', 'File', 36), ('Progress', 'Progress', 9), ('Size', 'Size', 10), ('Status', 'Status', 30), ('Url', 'Address', 40))) {
    $col = New-Object Windows.Forms.DataGridViewTextBoxColumn
    $col.Name = $d[0]; $col.HeaderText = $d[1]; $col.FillWeight = $d[2]; $col.ReadOnly = $true
    [void]$grid.Columns.Add($col)
}

$bottom = New-Object Windows.Forms.FlowLayoutPanel
$bottom.Dock = 'Bottom'; $bottom.AutoSize = $true
$bottom.Padding = New-Object Windows.Forms.Padding(8, 4, 8, 6)
$btnAll  = New-Control Button 'Check all shown'
$btnNone = New-Control Button 'Uncheck all'
$numPar  = New-Control NumericUpDown '' @{ Minimum = 1; Maximum = 8; Value = 3; Width = 50 }
$btnGo   = New-Control Button 'Download' @{ Enabled = $false }
$btnStop = New-Control Button 'Stop' @{ Enabled = $false }
$lblStat = New-Control Label 'Enter a page address and click Scan page.'
$bottom.Controls.AddRange(@($btnAll, $btnNone, (New-Control Label 'At once'), $numPar, $btnGo, $btnStop, $lblStat))

# Fill first, so the docked bars take their space before the grid
$form.Controls.Add($grid); $form.Controls.Add($bottom); $form.Controls.Add($top)

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 500

function Get-AuthSetting {
    $mode = @('None', 'Windows', 'Token')[$cmbAuth.SelectedIndex]
    [pscustomobject]@{ Mode = $mode; Token = $txtToken.Text.Trim(); Origin = $script:PageOrigin }
}

function Get-Chosen { @($script:Items | Where-Object { $_.Row.Visible -and $_.Row.Cells['On'].Value }) }

function Update-Count {
    $n = @(Get-Chosen).Count
    $btnGo.Text = "Download $n file$(if ($n -ne 1) { 's' })"
    $btnGo.Enabled = ($n -gt 0 -and -not $timer.Enabled)
}

function Update-Filter {
    $grid.CurrentCell = $null
    foreach ($i in $script:Items) {
        $i.Row.Visible = (Test-Filter $i.Name $txtInc.Text $txtExc.Text) -and
                         (-not $chkFiles.Checked -or (Test-IsFile $i.Url))
    }
    Update-Count
}

function Show-Item($Item) {
    $pct = ''
    if ($Item.Status -eq 'Done') { $pct = '100%' }
    elseif ($Item.Size -gt 0) { $pct = '{0:N0}%' -f [Math]::Min(100, [Math]::Floor(100 * $Item.Got / $Item.Size)) }
    elseif ($Item.Got -gt 0) { $pct = Format-Size $Item.Got }
    $Item.Row.Cells['Progress'].Value = $pct
    $Item.Row.Cells['Size'].Value = $(if ($Item.Size -gt 0) { Format-Size $Item.Size } else { '' })
    $Item.Row.Cells['Status'].Value = $(if ($Item.Note) { "$($Item.Status) - $($Item.Note)" } else { $Item.Status })
    $Item.Row.Cells['Status'].Style.ForeColor = $(if ($Item.Status -eq 'Failed') { [Drawing.Color]::Firebrick } else { [Drawing.SystemColors]::ControlText })
}

function Set-Links([string[]]$Links) {
    $grid.Rows.Clear()
    $script:Items = @(New-LinkItems $Links)
    foreach ($i in $script:Items) {
        $n = $grid.Rows.Add($false, $i.Name, '', '', '', $i.Url)
        $i.Row = $grid.Rows[$n]
    }
    Update-Filter
    $shown = @($script:Items | Where-Object { $_.Row.Visible }).Count
    $lblStat.Text = "$($script:Items.Count) links found, $shown shown."
}

function Set-Busy([bool]$Busy) {
    foreach ($c in $txtUrl, $btnScan, $btnClip, $cmbAuth, $txtInc, $txtExc, $chkFiles, $txtDest, $btnDest, $btnAll, $btnNone) { $c.Enabled = -not $Busy }
    $txtToken.Enabled = (-not $Busy -and $cmbAuth.SelectedIndex -eq 2)
    $grid.Columns['On'].ReadOnly = $Busy
    $btnStop.Enabled = $Busy
    Update-Count
}

function Show-Problem([string]$Text) {
    [void][Windows.Forms.MessageBox]::Show($form, $Text, 'Slurp', 'OK', 'Warning')
}

$btnScan.Add_Click({
    $a = $txtUrl.Text.Trim()
    if ($a -and $a -notmatch '^[a-z]+://') { $a = "https://$a" }
    $u = $null
    if (-not [Uri]::TryCreate($a, [UriKind]::Absolute, [ref]$u) -or $u.Scheme -notin 'http', 'https') {
        Show-Problem 'Enter a web address that starts with http:// or https://'; return
    }
    $txtUrl.Text = $a
    $form.Cursor = 'WaitCursor'; $lblStat.Text = 'Scanning...'; $form.Refresh()
    try {
        $script:PageOrigin = Get-Origin $a
        $links = @(Get-PageLinks $a (Get-AuthSetting))
        Set-Links $links
        if (-not $links.Count) {
            Show-Problem "No links found. The page may need a sign-in or build itself with script.`n`nOpen it in your browser, press Ctrl+A then Ctrl+C, and click 'Paste copied page'."
        }
    } catch {
        $lblStat.Text = 'Scan failed.'
        Show-Problem "Could not read the page.`n`n$($_.Exception.Message)`n`nIf it opens in your browser, press Ctrl+A then Ctrl+C there and click 'Paste copied page'."
    } finally { $form.Cursor = 'Default' }
})

$btnClip.Add_Click({
    try {
        $html = [Windows.Forms.Clipboard]::GetText([Windows.Forms.TextDataFormat]::Html)
        if ($html) {
            $src = ''
            if ($html -match '(?m)^SourceURL:(https?://\S+)') { $src = $Matches[1] }
            $links = @(Get-LinksFromHtml $html $src)
        } else {
            $src = ''
            $links = @(Get-LinksFromText ([Windows.Forms.Clipboard]::GetText()))
        }
        if (-not $links.Count) { Show-Problem 'No links in the clipboard. In your browser press Ctrl+A then Ctrl+C on the page first.'; return }
        if ($src) { $txtUrl.Text = $src } else { $src = $links[0] }
        $script:PageOrigin = Get-Origin $src
        Set-Links $links
    } catch { Show-Problem $_.Exception.Message }
})

$cmbAuth.Add_SelectedIndexChanged({ $txtToken.Enabled = ($cmbAuth.SelectedIndex -eq 2) })
$txtInc.Add_TextChanged({ Update-Filter })
$txtExc.Add_TextChanged({ Update-Filter })
$chkFiles.Add_CheckedChanged({ Update-Filter })
$btnAll.Add_Click({ foreach ($i in $script:Items) { if ($i.Row.Visible) { $i.Row.Cells['On'].Value = $true } }; Update-Count })
$btnNone.Add_Click({ foreach ($i in $script:Items) { $i.Row.Cells['On'].Value = $false }; Update-Count })
$grid.Add_CurrentCellDirtyStateChanged({ if ($grid.IsCurrentCellDirty) { [void]$grid.CommitEdit([Windows.Forms.DataGridViewDataErrorContexts]::Commit); Update-Count } })

$btnDest.Add_Click({
    $dlg = New-Object Windows.Forms.FolderBrowserDialog
    if (Test-Path -LiteralPath $txtDest.Text) { $dlg.SelectedPath = $txtDest.Text }
    if ($dlg.ShowDialog($form) -eq 'OK') { $txtDest.Text = $dlg.SelectedPath }
    $dlg.Dispose()
})
$btnOpen.Add_Click({
    if (Test-Path -LiteralPath $txtDest.Text) { Start-Process explorer.exe -ArgumentList "`"$($txtDest.Text)`"" }
    else { Show-Problem 'That folder does not exist yet. It is created when you download.' }
})

$btnGo.Add_Click({
    try { $folder = [IO.Directory]::CreateDirectory($txtDest.Text.Trim()).FullName }
    catch { Show-Problem "Cannot use that folder.`n`n$($_.Exception.Message)"; return }
    $txtDest.Text = $folder
    $script:Auth = Get-AuthSetting
    $script:Queue = @(Get-Chosen)
    foreach ($i in $script:Queue) { $i.Status = 'Queued'; $i.Note = ''; $i.Got = 0; $i.Restarted = $false; Show-Item $i }
    $script:LastBytes = [long]0; $script:LastTime = [DateTime]::UtcNow
    $timer.Start()
    Set-Busy $true
})

function Stop-All {
    $timer.Stop()
    foreach ($i in $script:Queue) { Stop-LinkItem $i; if ($i.Note -eq 'Checking SHA-256...') { $i.Note = 'SHA-256 not checked' } }
    if ($script:Hash) { try { $script:Hash.Shell.Stop() } catch { }; $script:Hash.Shell.Dispose(); $script:Hash = $null }
}

$btnStop.Add_Click({
    Stop-All
    foreach ($i in $script:Queue) { Show-Item $i }
    Set-Busy $false
    $lblStat.Text = 'Stopped. Download again to resume.'
})

function Step-Hash {
    # Check one finished file at a time against its .sha256, off the window's thread.
    # Returns $true while there is still checking to do.
    if ($script:Hash) {
        if (-not $script:Hash.Wait.IsCompleted) { return $true }
        $i = $script:Hash.Item
        try {
            $actual = "$($script:Hash.Shell.EndInvoke($script:Hash.Wait))"
            if (-not $actual) { $i.Note = 'SHA-256 could not be checked' }
            elseif ($actual -eq $script:Hash.Expected) { $i.Note = 'SHA-256 matches' }
            else { $i.Status = 'Failed'; $i.Note = 'SHA-256 MISMATCH - delete the file and retry' }
        } catch { $i.Note = 'SHA-256 could not be checked' }
        $script:Hash.Shell.Dispose(); $script:Hash = $null
        Show-Item $i
    }
    foreach ($i in $script:Queue) {
        if ($i.Status -ne 'Done' -or $i.Note -like 'SHA-256*') { continue }
        $want = Get-ExpectedHash $i
        if (-not $want) { continue }
        $ps = [PowerShell]::Create()
        [void]$ps.AddScript('param($p) (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash').AddArgument((Join-Path $i.Folder $i.Name))
        $i.Note = 'Checking SHA-256...'
        $script:Hash = @{ Shell = $ps; Item = $i; Expected = $want; Wait = $ps.BeginInvoke() }
        Show-Item $i
        return $true
    }
    $false
}

$timer.Add_Tick({
    try {
        foreach ($i in @($script:Queue | Where-Object { $_.Status -eq 'Downloading' })) { Update-LinkItem $i; Show-Item $i }
        $running = @($script:Queue | Where-Object { $_.Status -eq 'Downloading' }).Count
        foreach ($i in @($script:Queue | Where-Object { $_.Status -eq 'Queued' })) {
            if ($running -ge $numPar.Value) { break }
            try { Start-LinkItem $i $txtDest.Text $script:Auth } catch { $i.Status = 'Failed'; $i.Note = $_.Exception.Message }
            if ($i.Status -eq 'Downloading') { $running++ }
            Show-Item $i
        }
        $done = @($script:Queue | Where-Object { $_.Status -eq 'Done' }).Count
        $bad  = @($script:Queue | Where-Object { $_.Status -eq 'Failed' }).Count
        $left = @($script:Queue | Where-Object { $_.Status -in 'Queued', 'Downloading' }).Count
        if ($left) {
            $bytes = [long]($script:Queue | Measure-Object Got -Sum).Sum
            $now = [DateTime]::UtcNow
            $secs = ($now - $script:LastTime).TotalSeconds
            if ($secs -ge 2) {
                $rate = [Math]::Max(0, ($bytes - $script:LastBytes) / $secs)
                $script:LastBytes = $bytes; $script:LastTime = $now
                $lblStat.Text = "$done of $($script:Queue.Count) done, $(Format-Size $rate)/s"
            }
        } elseif (Step-Hash) {
            $lblStat.Text = 'Downloads finished. Checking SHA-256...'
        } else {
            $timer.Stop()
            Set-Busy $false
            $bad = @($script:Queue | Where-Object { $_.Status -eq 'Failed' }).Count
            $lblStat.Text = "Finished: $($script:Queue.Count - $bad) OK, $bad failed."
        }
    } catch {
        Stop-All
        Set-Busy $false
        $lblStat.Text = "Stopped by an error: $($_.Exception.Message)"
    }
})

$form.Add_FormClosing({
    if ($timer.Enabled) {
        $r = [Windows.Forms.MessageBox]::Show($form, 'Downloads are still running. Stop them and close? You can resume later.', 'Slurp', 'YesNo', 'Question')
        if ($r -ne 'Yes') { $_.Cancel = $true; return }
    }
    Stop-All
})

$form.AcceptButton = $btnScan
[void]$form.ShowDialog()
$form.Dispose()
