# Pgp.ps1 - reads PGP public keys and checks PGP signatures (RFC 4880, version 4, RSA) with Windows' own .NET, so no gpg.
# Dot-sourced by Verify.ps1. Windows PowerShell 5.1 compatible. Keep this file ASCII-only.
#
# Anyone can make a PGP key with any name in it, and Windows knows none of them. So only keys the person added to this copy
# of Slurp count. They are in keys\, beside app\: an update leaves them alone, and git ignores them.

$KeyDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'keys'
$PgpHashes = @{ 2 = 'sha1'; 8 = 'sha256'; 9 = 'sha384'; 10 = 'sha512' }

# The bytes in "-----BEGIN PGP <what>-----" text
function Read-PgpText([string]$Text, [string]$What) {
    if ($Text -notmatch "(?s)-----BEGIN PGP $What-----(.*?)-----END PGP $What-----") { return }
    $b64 = ($Matches[1] -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^[A-Za-z0-9+/]+={0,2}$' }) -join ''
    , [Convert]::FromBase64String($b64)
}

function Get-BigEndian([byte[]]$Data, [int]$At, [int]$Count) { $v = [long]0; for ($i = 0; $i -lt $Count; $i++) { $v = $v * 256 + $Data[$At + $i] }; $v }

function Read-PgpPackets([byte[]]$Data) {
    $at = 0
    while ($at -lt $Data.Length) {
        $from = $at; $b = [int]$Data[$at++]
        if (-not ($b -band 0x80)) { throw 'Not readable' }
        if ($b -band 0x40) {
            $tag = $b -band 63; $n = [int]$Data[$at]
            if ($n -lt 192) { $len = $n; $at++ } elseif ($n -lt 224) { $len = ($n - 192) * 256 + $Data[$at + 1] + 192; $at += 2 } elseif ($n -eq 255) { $len = Get-BigEndian $Data ($at + 1) 4; $at += 5 } else { throw 'Not readable' }
        }
        else {
            $tag = ($b -shr 2) -band 15; $size = @(1, 2, 4, 0)[$b -band 3]
            if (-not $size) { throw 'Not readable' }
            $len = Get-BigEndian $Data $at $size; $at += $size
        }
        if ($at + $len -gt $Data.Length) { throw 'Not readable' }
        @{ Tag = $tag; From = $from; Next = [int]($at + $len); Body = (Get-Part $Data $at $len) }
        $at += $len
    }
}

function Read-PgpNumber([byte[]]$Data, [int]$At) {
    $n = [int][Math]::Ceiling((Get-BigEndian $Data $At 2) / 8)
    if ($At + 2 + $n -gt $Data.Length) { throw 'Not readable' }
    @{ Bytes = (Get-Part $Data ($At + 2) $n); Next = $At + 2 + $n }
}

function Read-PgpParts([byte[]]$Data) {
    $subs = @{}; $at = 0
    while ($at -lt $Data.Length) {
        $n = [int]$Data[$at]
        if ($n -lt 192) { $len = $n; $at++ } elseif ($n -lt 255) { $len = ($n - 192) * 256 + $Data[$at + 1] + 192; $at += 2 } else { $len = Get-BigEndian $Data ($at + 1) 4; $at += 5 }
        if ($len -lt 1 -or $at + $len -gt $Data.Length) { throw 'Not readable' }
        $subs[[int]($Data[$at] -band 0x7F)] = Get-Part $Data ($at + 1) ($len - 1)
        $at += $len
    }
    $subs
}

# A signature: hash (empty when Slurp doesn't know it), tail (what is hashed after the thing signed), who made it, and when
function ConvertTo-PgpSignature([byte[]]$Body) {
    if ($Body[0] -ne 4) { throw 'Not readable' }
    $len = [int](Get-BigEndian $Body 4 2); $head = Get-Part $Body 0 (6 + $len)
    $subs = Read-PgpParts (Get-Part $Body 6 $len)
    $len2 = [int](Get-BigEndian $Body (6 + $len) 2); $loose = Read-PgpParts (Get-Part $Body (8 + $len) $len2)
    $by = ''    # the whole fingerprint, or the last 16 characters of it. It only says which key to try.
    foreach ($s in $subs, $loose) {
        if ($s[33] -and $s[33][0] -eq 4) { $by = ConvertTo-Hex (Get-Part $s[33] 1 20); break }
        if ($s[16] -and -not $by) { $by = ConvertTo-Hex $s[16] }
    }
    $n = $head.Length
    @{ Type = [int]$Body[1]; Rsa = $Body[2] -in 1, 3; Hash = [string]$PgpHashes[[int]$Body[3]]; By = $by; Subs = $subs
        Tail = [byte[]]($head + [byte[]](4, 0xFF, 0, 0, ($n -shr 8), ($n -band 255)))
        Time = $(if ($subs[2]) { [DateTimeOffset]::FromUnixTimeSeconds((Get-BigEndian $subs[2] 0 4)).UtcDateTime })
        Value = $(if ($Body[2] -in 1, 3) { (Read-PgpNumber $Body (10 + $len + $len2)).Bytes }) }
}

function Test-PgpHash($Key, [byte[]]$Hash, $Signature) {
    if (-not $Signature.Rsa -or -not $Signature.Hash -or $Signature.Value.Length -gt $Key.Modulus.Length) { return $false }
    $value = New-Object byte[] $Key.Modulus.Length
    [Array]::Copy($Signature.Value, 0, $value, $value.Length - $Signature.Value.Length, $Signature.Value.Length)
    $p = New-Object Security.Cryptography.RSAParameters; $p.Modulus = $Key.Modulus; $p.Exponent = $Key.Exponent
    $rsa = New-Object Security.Cryptography.RSACng
    try { $rsa.ImportParameters($p); $rsa.VerifyHash($Hash, $value, (New-Object Security.Cryptography.HashAlgorithmName $Signature.Hash.ToUpperInvariant()), [Security.Cryptography.RSASignaturePadding]::Pkcs1) }
    finally { $rsa.Dispose() }
}
function Test-PgpBytes($Key, [byte[]]$Data, $Signature) { if (-not $Signature.Hash) { return $false }; Test-PgpHash $Key ((New-Hasher $Signature.Hash).ComputeHash([byte[]]($Data + $Signature.Tail))) $Signature }

function ConvertTo-PgpKey([byte[]]$Body) {
    if ($Body[0] -ne 4) { throw 'This PGP key is of a version Slurp can''t use.' }
    if ($Body[5] -notin 1, 3) { throw 'This PGP key is not an RSA key. Slurp can only use those.' }
    $n = Read-PgpNumber $Body 6; $e = Read-PgpNumber $Body $n.Next
    $framed = [byte[]]([byte[]](0x99, ($Body.Length -shr 8), ($Body.Length -band 255)) + $Body)
    @{ Modulus = $n.Bytes; Exponent = $e.Bytes; Framed = $framed; Print = ConvertTo-Hex ((New-Hasher 'sha1').ComputeHash($framed)); Expires = $null
        Created = [DateTimeOffset]::FromUnixTimeSeconds((Get-BigEndian $Body 1 4)).UtcDateTime }
}
function Set-PgpExpiry($Key, $Signature) { $Key.Expires = $(if ($Signature.Subs[9] -and (Get-BigEndian $Signature.Subs[9] 0 4)) { $Key.Created.AddSeconds((Get-BigEndian $Signature.Subs[9] 0 4)) }) }

# The keys in a text: { print, name, created, expires, text, signers }. The name and the extra signing keys only count when the
# key itself signed them. Throws why a text is of no use.
function Read-PgpKeys([string]$Text) {
    if ($Text -match 'BEGIN PGP (PRIVATE|SECRET) KEY') { throw 'This is a private key. Never share it: Slurp needs the public one.' }
    if ($Text.Length -gt 1MB) { throw 'This is too large for a PGP key.' }
    try { $data = Read-PgpText $Text 'PUBLIC KEY BLOCK' } catch { throw 'This PGP key can''t be read. Part of it may be missing.' }
    if (-not $data) { throw 'There is no PGP public key in this. It starts with -----BEGIN PGP PUBLIC KEY BLOCK-----' }
    try { $packets = @(Read-PgpPackets $data) } catch { throw 'This PGP key can''t be read. Part of it may be missing.' }
    if (@($packets | Where-Object { $_.Tag -in 5, 7 }).Count) { throw 'This holds a private key. Never share it: Slurp needs the public one.' }
    $starts = @(for ($i = 0; $i -lt $packets.Count; $i++) { if ($packets[$i].Tag -eq 6) { $i } })
    if (-not $starts.Count) { throw 'There is no PGP public key in this.' }
    for ($k = 0; $k -lt $starts.Count; $k++) {
        $to = $(if ($k + 1 -lt $starts.Count) { $starts[$k + 1] } else { $packets.Count }) - 1
        $own = $packets[$starts[$k]..$to]
        $main = ConvertTo-PgpKey $own[0].Body
        $signers = @($main); $name = ''; $named = [DateTime]::MinValue; $about = $null; $sub = $null
        foreach ($p in $own) {
            if ($p.Tag -eq 13) { $about = $p.Body; $sub = $null }
            elseif ($p.Tag -eq 14) { $about = $null; try { $sub = ConvertTo-PgpKey $p.Body } catch { $sub = $null } }
            elseif ($p.Tag -eq 17) { $about = $null; $sub = $null }
            elseif ($p.Tag -eq 2) {
                try { $s = ConvertTo-PgpSignature $p.Body } catch { continue }
                if ($s.Type -eq 0x20) { if (Test-PgpBytes $main $main.Framed $s) { throw 'This PGP key was withdrawn by its owner.' } }
                elseif ($about -and $s.Type -in 0x10, 0x11, 0x12, 0x13 -and $s.Time -ge $named) {
                    $n = $about.Length
                    if (Test-PgpBytes $main ([byte[]]($main.Framed + [byte[]](0xB4, 0, 0, ($n -shr 8), ($n -band 255)) + $about)) $s) { $name = [Text.Encoding]::UTF8.GetString($about); $named = $s.Time; Set-PgpExpiry $main $s }
                }
                elseif ($sub -and $s.Type -eq 0x18 -and $s.Subs[27] -and ($s.Subs[27][0] -band 2) -and (Test-PgpBytes $main ([byte[]]($main.Framed + $sub.Framed)) $s)) { Set-PgpExpiry $sub $s; $signers += $sub }
                elseif ($sub -and $s.Type -eq 0x28 -and (Test-PgpBytes $main ([byte[]]($main.Framed + $sub.Framed)) $s)) { $gone = $sub.Print; $signers = @($signers | Where-Object { $_.Print -ne $gone }); $sub = $null }
            }
        }
        if (-not $name) { throw 'This PGP key has no name that it signed itself, so it may have been tampered with.' }
        $from = $own[0].From
        $b64 = [Convert]::ToBase64String((Get-Part $data $from ($own[-1].Next - $from)), 'InsertLineBreaks')
        @{ print = $main.Print; name = $name; created = $main.Created; expires = $main.Expires; signers = $signers
            text = "-----BEGIN PGP PUBLIC KEY BLOCK-----`r`n`r`n$b64`r`n-----END PGP PUBLIC KEY BLOCK-----`r`n" }
    }
}

# ---------------------------------------------------------------- the keys of this copy

function Get-SavedKeys {
    foreach ($f in @(Get-ChildItem -LiteralPath $KeyDir -Filter '*.asc' -File -ErrorAction SilentlyContinue)) { try { Read-PgpKeys ([IO.File]::ReadAllText($f.FullName)) | Where-Object { $_.print -eq $f.BaseName } } catch { } }
}
function Get-KeyView($Keys) {
    $day = { param($d) if ($d) { $d.ToString('yyyy-MM-dd') } else { '' } }
    @($Keys | Where-Object { $_ } | ForEach-Object { [ordered]@{ print = $_.print; name = $_.name; created = (& $day $_.created); expires = (& $day $_.expires); saved = (Test-Path -LiteralPath (Join-Path $KeyDir "$($_.print).asc")) } })
}
function Save-PgpKeys([string]$Text) {
    $keys = @(Read-PgpKeys $Text)
    [void][IO.Directory]::CreateDirectory($KeyDir)
    foreach ($k in $keys) { [IO.File]::WriteAllText((Join-Path $KeyDir "$($k.print).asc"), $k.text) }
}
function Remove-PgpKey([string]$Print) { if ($Print -match '^[0-9A-F]{40}$') { Remove-Item -LiteralPath (Join-Path $KeyDir "$Print.asc") -Force -ErrorAction SilentlyContinue } }

# ---------------------------------------------------------------- public key servers

# {0} is the fingerprint, or the last 16 characters of it: all that is sent. Tests set their own server.
$KeyServers = @(if ($env:SLURP_KEYSERVERS) { $env:SLURP_KEYSERVERS -split ' ' } else {
    'https://keys.openpgp.org/pks/lookup?op=get&options=mr&search=0x{0}'
    'https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x{0}'
    'https://pgpkeys.eu/pks/lookup?op=get&options=mr&search=0x{0}'
})

# Asks each server in turn: { keys, text, from, failed }. A server is not believed: what it sends must be the key asked for.
# Finding one trusts nothing. Anyone can put a key there under any name, so the person still has to confirm it.
function Find-PublicKey([string]$Id) {
    $Id = ($Id -replace '\s', '' -replace '^0x', '').ToUpperInvariant()
    if ($Id -notmatch '^([0-9A-F]{16}|[0-9A-F]{40})$') { throw 'Enter the fingerprint of the key: 40 characters, 0-9 and A-F.' }
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'; $failed = @()
    foreach ($s in $KeyServers) {
        $at = ([Uri]($s -f $Id)).Host
        try { $r = (Invoke-WebRequest -Uri ($s -f $Id) -UseBasicParsing -TimeoutSec 15 -Headers @{ 'User-Agent' = 'Slurp' }).Content }
        catch { $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { }; if ($code -ne 404) { $failed += $at }; continue }
        if ($r -is [byte[]]) { $r = [Text.Encoding]::ASCII.GetString($r) }
        try { $keys = @(Read-PgpKeys $r | Where-Object { @($_.signers | Where-Object { $_.Print.EndsWith($Id) }).Count }) } catch { continue }
        if ($keys.Count) { return [ordered]@{ keys = @(Get-KeyView $keys); text = ($keys | ForEach-Object { $_.text }) -join ''; from = $at; failed = $failed } }
    }
    [ordered]@{ keys = @(); text = ''; from = ''; failed = $failed }
}

# ---------------------------------------------------------------- the signature of a file

$PgpKinds = 'asc', 'asc.signed'
# The PGP signature beside a file: { file, by, signature, key, signer }. Nothing when there is none; no key when it isn't one of ours.
function Find-PgpSignature([string]$Path) {
    foreach ($x in $PgpKinds) {
        if (-not (Test-Path -LiteralPath "$Path.$x" -PathType Leaf) -or (Get-Item -LiteralPath "$Path.$x").Length -gt 64KB) { continue }
        $text = [IO.File]::ReadAllText("$Path.$x")
        if ($text -notmatch 'BEGIN PGP SIGNATURE') { continue }
        $all = @()
        try { $all = @(Read-PgpPackets (Read-PgpText $text 'SIGNATURE') | Where-Object { $_.Tag -eq 2 } | ForEach-Object { try { ConvertTo-PgpSignature $_.Body } catch { } }) } catch { }
        $keys = @(Get-SavedKeys)
        foreach ($s in $all) { foreach ($k in $keys) { foreach ($g in $k.signers) { if ($s.By -and $g.Print.EndsWith($s.By)) { return @{ file = [IO.Path]::GetFileName("$Path.$x"); by = $s.By; signature = $s; key = $k; signer = $g } } } } }
        return @{ file = [IO.Path]::GetFileName("$Path.$x"); by = $(if ($all.Count) { $all[0].By }); signature = $(if ($all.Count) { $all[0] }); key = $null }
    }
}
