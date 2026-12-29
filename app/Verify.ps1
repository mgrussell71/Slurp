# Verify.ps1 - is a file whole, and who signed it? Checks a file against what came with it, only reading:
#   <file>.sha256 .sha384 .sha512 .sha1 .md5   checksums
#   <file>.rsig + <file>.rcerts                an RSA signature of the file, and the certificate it was made with
#   <file>.rsig.tsr                            a timestamp (RFC 3161): proof of when it was signed
# Uses Windows' own .NET, so no OpenSSL. Dot-source it. Windows PowerShell 5.1 compatible. Keep this file ASCII-only.
#
# The certificate comes from the same place as the file, so a matching signature alone proves little: anyone can make a
# certificate with any name in it. Passed means Windows also trusts the certificate, for signing software, at the time of
# signing. An expired certificate is fine when a trusted timestamp shows it was used before it expired.

Add-Type -AssemblyName System.Security, System.Numerics

$SumKinds = [ordered]@{ sha256 = @('SHA-256', 64); sha384 = @('SHA-384', 96); sha512 = @('SHA-512', 128); sha1 = @('SHA-1', 40); md5 = @('MD5', 32) }
# What a hash is called inside signatures and timestamps (the object identifier, in hex)
$HashIds = @{ '608648016503040201' = 'sha256'; '608648016503040202' = 'sha384'; '608648016503040203' = 'sha512'; '2B0E03021A' = 'sha1' }

function Get-Now { [DateTime]::UtcNow }    # tests put another in its place
function ConvertTo-Hex([byte[]]$Bytes) { [BitConverter]::ToString($Bytes) -replace '-', '' }

# These work on PCs that only allow FIPS-approved code too (except MD5, which such a PC refuses)
function New-Hasher([string]$Kind) {
    switch ($Kind) {
        'sha256' { New-Object Security.Cryptography.SHA256CryptoServiceProvider }
        'sha384' { New-Object Security.Cryptography.SHA384CryptoServiceProvider }
        'sha512' { New-Object Security.Cryptography.SHA512CryptoServiceProvider }
        'sha1' { New-Object Security.Cryptography.SHA1CryptoServiceProvider }
        'md5' { New-Object Security.Cryptography.MD5CryptoServiceProvider }
    }
}

# Reads the file once for all the hashes wanted. Shared: Size and Read tell how far it is; Stop ends it.
function Get-Hashes([string]$Path, [string[]]$Kinds, $Shared) {
    $all = @{}
    foreach ($k in $Kinds) { if (-not $all.ContainsKey($k)) { $all[$k] = New-Hasher $k } }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 65536, [IO.FileOptions]::SequentialScan)
    try {
        $Shared.Read = [long]0; $Shared.Size = $fs.Length
        $buf = New-Object byte[] 4194304
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            if ($Shared.Stop) { throw 'Stopped' }
            foreach ($h in $all.Values) { [void]$h.TransformBlock($buf, 0, $n, $null, 0) }
            $Shared.Read += $n
        }
        $out = @{}
        foreach ($k in $all.Keys) { [void]$all[$k].TransformFinalBlock($buf, 0, 0); $out[$k] = $all[$k].Hash }
        $out
    }
    finally { $fs.Dispose(); foreach ($h in $all.Values) { $h.Dispose() } }
}

# ---------------------------------------------------------------- checksum files

# The lines of a checksum file: [{ name, hash }]; name is empty when the file only holds a hash.
# "SHA256 (name) = hash", "hash  name", "SHA256: hash", "checksum = hash", or just the hash.
function Read-SumText([string]$Text, [string]$Kind) {
    $hex = "[0-9A-Fa-f]{$($SumKinds[$Kind][1])}"
    $label = '(?:' + $Kind + '|' + $SumKinds[$Kind][0] + '|hash|checksum)'
    foreach ($line in ($Text -replace "^\uFEFF", '') -split '\r?\n') {
        $l = $line.Trim()
        if ($l -match "^$label\s*\(\s*(.+?)\s*\)\s*=\s*($hex)$") { @{ name = $Matches[1]; hash = $Matches[2] } }
        elseif ($l -match "^($hex)\s+\*?(\S.*)$") { @{ name = $Matches[2]; hash = $Matches[1] } }
        elseif ($l -match "^(?:$label\s*[:=]\s*)?($hex)$") { @{ name = ''; hash = $Matches[1] } }
    }
}

# What one checksum file says, by file: [{ name, kind, hash }]. hash is empty when it can't be read.
function Read-SumFile([string]$Dir, [string]$SumName) {
    $kind = [IO.Path]::GetExtension($SumName).TrimStart('.').ToLowerInvariant()
    $base = [IO.Path]::GetFileNameWithoutExtension($SumName)
    $path = Join-Path $Dir $SumName
    $rows = @()
    if ((Get-Item -LiteralPath $path).Length -le 1MB) { $rows = @(Read-SumText ([IO.File]::ReadAllText($path)) $kind) }
    if (-not $rows.Count) { return @{ name = $base; kind = $kind; hash = '' } }
    foreach ($r in $rows) {
        $n = ($r.name -replace '^\.[\\/]+', '').Replace('/', '\')
        # Never outside the folder; and a file that was renamed after it was made still has its own checksum file
        if (-not $n -or $n -match '[<>:"|?*]|^\\|(^|\\)\.\.(\\|$)') { $n = $base }
        elseif ($rows.Count -eq 1 -and -not (Test-Path -LiteralPath (Join-Path $Dir $n)) -and (Test-Path -LiteralPath (Join-Path $Dir $base))) { $n = $base }
        @{ name = $n; kind = $kind; hash = $r.hash }
    }
}

# ---------------------------------------------------------------- signatures

# One value of DER, the encoding of certificates and timestamps: its tag, where it starts, its length, and what follows
function Read-Der([byte[]]$Data, [int]$At) {
    $len = [int]$Data[$At + 1]; $start = $At + 2
    if ($len -ge 128) {
        $k = $len - 128; $len = 0
        if ($k -lt 1 -or $k -gt 3) { throw 'Not readable' }
        for ($i = 0; $i -lt $k; $i++) { $len = $len * 256 + $Data[$start + $i] }
        $start += $k
    }
    if ($start + $len -gt $Data.Length) { throw 'Not readable' }
    @{ Tag = $Data[$At]; Start = $start; Length = $len; Next = $start + $len }
}
function Get-Part([byte[]]$Data, [int]$Start, [int]$Length) { $b = New-Object byte[] $Length; [Array]::Copy($Data, $Start, $b, 0, $Length); , $b }

# A signature as PEM text, as base64, or as it is
function Read-SignatureFile([string]$Path) {
    $raw = [IO.File]::ReadAllBytes($Path)
    $text = [Text.Encoding]::ASCII.GetString($raw)
    $b64 = (($text -split '\r?\n') -notmatch '^-----' -join '') -replace '\s', ''
    if ($b64 -and $b64 -match '^[A-Za-z0-9+/]+=*$') { try { return , [Convert]::FromBase64String($b64) } catch { } }
    , $raw
}

function Read-Certificates([string]$Path) {
    $raw = [IO.File]::ReadAllBytes($Path)
    $pem = [regex]::Matches([Text.Encoding]::ASCII.GetString($raw), '(?s)-----BEGIN (?:TRUSTED |X509 )?CERTIFICATE-----(.+?)-----END')
    if (-not $pem.Count) { New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, $raw); return }
    foreach ($m in $pem) { New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, [Convert]::FromBase64String(($m.Groups[1].Value -replace '\s', ''))) }
}

# Which hash an RSA signature was made over: it says so inside, once opened with the public key. Empty: not made with this key.
function Get-SignedHashKind($Rsa, [byte[]]$Signature) {
    $p = $Rsa.ExportParameters($false)
    $num = { param([byte[]]$b) $r = [byte[]]$b.Clone(); [Array]::Reverse($r); New-Object Numerics.BigInteger (, [byte[]]($r + [byte]0)) }
    $open = [Numerics.BigInteger]::ModPow((& $num $Signature), (& $num $p.Exponent), (& $num $p.Modulus)).ToByteArray()
    [Array]::Reverse($open)
    $hex = ConvertTo-Hex $open
    foreach ($id in $HashIds.Keys) { if ($hex -match "FF0030[0-9A-F]{2}30[0-9A-F]{2}06[0-9A-F]{2}$id") { return $HashIds[$id] } }
    ''
}

# What Windows thinks of a certificate at a time, for a use: the names of its objections
function Get-ChainProblems($Certificate, $Extra, [string]$Use, [DateTime]$At, [string]$Revocation) {
    $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
    $chain.ChainPolicy.RevocationMode = $Revocation
    $chain.ChainPolicy.UrlRetrievalTimeout = [TimeSpan]::FromSeconds(10)
    $chain.ChainPolicy.VerificationTime = $At.ToLocalTime()
    [void]$chain.ChainPolicy.ApplicationPolicy.Add((New-Object Security.Cryptography.Oid $Use))
    foreach ($c in @($Extra)) { if ($c) { [void]$chain.ChainPolicy.ExtraStore.Add($c) } }
    [void]$chain.Build($Certificate)
    foreach ($s in $chain.ChainStatus) { [string]$s.Status }
}

# When the signature was made, by a timestamp Windows trusts. Throws what is wrong with it.
function Read-Timestamp([string]$Path, [string]$SignaturePath) {
    $data = [IO.File]::ReadAllBytes($Path)
    try {
        # An answer (status, token), or the token alone
        $first = Read-Der $data (Read-Der $data 0).Start
        if ($first.Tag -eq 0x30) { $data = Get-Part $data $first.Next ((Read-Der $data $first.Next).Next - $first.Next) }
        $cms = New-Object Security.Cryptography.Pkcs.SignedCms
        $cms.Decode($data)
        if ($cms.ContentInfo.ContentType.Value -ne '1.2.840.113549.1.9.16.1.4') { throw 'x' }
        $info = $cms.ContentInfo.Content
        $at = Read-Der $info 0
        if ($at.Tag -eq 4) { $info = Get-Part $info $at.Start $at.Length; $at = Read-Der $info 0 }
        $policy = Read-Der $info (Read-Der $info $at.Start).Next
        $imprint = Read-Der $info $policy.Next
        $algo = Read-Der $info $imprint.Start
        $id = Read-Der $info $algo.Start
        $digest = Read-Der $info $algo.Next
        $time = Read-Der $info (Read-Der $info $imprint.Next).Next
        $kind = $HashIds[(ConvertTo-Hex (Get-Part $info $id.Start $id.Length))]
        $text = [Text.Encoding]::ASCII.GetString($info, $time.Start, 14)
        $when = [DateTime]::ParseExact($text, 'yyyyMMddHHmmss', [Globalization.CultureInfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal')
    } catch { throw 'it could not be read' }
    if (-not $kind) { throw 'it uses a hash Slurp does not know' }
    $h = New-Hasher $kind
    if ((ConvertTo-Hex $h.ComputeHash([IO.File]::ReadAllBytes($SignaturePath))) -ne (ConvertTo-Hex (Get-Part $info $digest.Start $digest.Length))) { throw 'it belongs to another signature' }
    try { $cms.CheckSignature($true) } catch { throw 'it was changed after it was made' }
    $signer = $cms.SignerInfos[0].Certificate
    if (-not $signer -or @(Get-ChainProblems $signer $cms.Certificates '1.3.6.1.5.5.7.3.8' $when 'NoCheck').Count) { throw 'Windows does not trust who made it' }
    @{ Time = $when; By = $signer.GetNameInfo('SimpleName', $false) }
}

# ---------------------------------------------------------------- one file

# Sums: from Read-SumFile. Answers { name, state, text, details }: ok (signed by someone Windows trusts), part, or bad.
# details: [{ state, text }], everything that was looked at.
function Test-Package([string]$Dir, [string]$Name, $Sums, $Shared) {
    $path = Join-Path $Dir $Name
    $details = New-Object Collections.ArrayList
    $say = { param($State, $Text) [void]$details.Add([ordered]@{ state = $State; text = $Text }) }
    $answer = { param($State, $Text) [ordered]@{ name = $Name; state = $State; text = $Text; details = @($details) } }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return (& $answer 'part' 'The file itself is not here') }

    # The signature and its certificate first: they say which hashes are needed
    $sigPath = "$path.rsig"; $certPath = "$path.rcerts"
    $hasSig = Test-Path -LiteralPath $sigPath; $signKind = ''; $signer = $null; $sigWhy = ''
    if ($hasSig) {
        if (-not (Test-Path -LiteralPath $certPath)) { $sigWhy = 'the certificate (.rcerts) is not here' }
        else {
            try {
                $sig = Read-SignatureFile $sigPath
                $certs = @(Read-Certificates $certPath)
                foreach ($c in $certs) {
                    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($c)
                    if (-not $rsa) { continue }
                    $signKind = Get-SignedHashKind $rsa $sig
                    if ($signKind) { $signer = $c; break }
                }
            } catch { $certs = @(); $sigWhy = 'the signature or certificate could not be read' }
        }
    }
    $good = @($Sums | Where-Object { $_.hash })
    foreach ($s in @($Sums | Where-Object { -not $_.hash })) { & $say 'part' "The $($SumKinds[$s.kind][0]) file could not be read" }
    $kinds = @($good | ForEach-Object { $_.kind }) + @($signKind | Where-Object { $_ })
    $have = @{}
    if ($kinds.Count) { $have = Get-Hashes $path $kinds $Shared }

    $matched = @(); $wrong = @()
    foreach ($s in $good) {
        $label = $SumKinds[$s.kind][0]
        if ((ConvertTo-Hex $have[$s.kind]) -eq $s.hash) { $matched += $label; & $say 'ok' "$label matches: $($s.hash.ToLowerInvariant())" }
        else { $wrong += $label; & $say 'bad' "$label does not match: expected $($s.hash.ToLowerInvariant()), the file has $((ConvertTo-Hex $have[$s.kind]).ToLowerInvariant())" }
    }
    $sumText = (@($matched | Select-Object -Unique) -join ' and ') + $(if ($matched.Count -gt 1) { ' match' } else { ' matches' })

    $who = ''; $doubt = $sigWhy; $sigBad = ''
    if ($hasSig -and -not $sigWhy) {
        $valid = $signer -and [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($signer).VerifyHash($have[$signKind], $sig,
            (New-Object Security.Cryptography.HashAlgorithmName $signKind.ToUpperInvariant()), [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        if (-not $valid) { $sigBad = 'The signature does not belong to this file'; & $say 'bad' $sigBad }
        else {
            $who = $signer.GetNameInfo('SimpleName', $false)
            & $say 'ok' "The signature belongs to this file ($($SumKinds[$signKind][0]))"
            $when = Get-Now; $proven = $false
            if (Test-Path -LiteralPath "$sigPath.tsr") {
                try { $t = Read-Timestamp "$sigPath.tsr" $sigPath; $when = $t.Time; $proven = $true; & $say 'ok' "Signed before $($when.ToString('yyyy-MM-dd HH:mm')) UTC, says $($t.By)" }
                catch { & $say 'part' "The timestamp proves nothing: $($_.Exception.Message)" }
            }
            else { & $say '' 'No timestamp' }
            $span = "valid $($signer.NotBefore.ToUniversalTime().ToString('yyyy-MM-dd')) to $($signer.NotAfter.ToUniversalTime().ToString('yyyy-MM-dd'))"
            $why = @(Get-ChainProblems $signer $certs '1.3.6.1.5.5.7.3.3' $when 'Online')
            $soft = 'RevocationStatusUnknown', 'OfflineRevocation', 'NoError'
            $hard = @($why | Where-Object { $_ -notin $soft })
            if ($hard -contains 'Revoked') { $sigBad = "The certificate of $who was withdrawn"; & $say 'bad' $sigBad }
            elseif ($hard -contains 'NotValidForUsage') { $doubt = 'the certificate is not meant for signing software' }
            elseif (@($hard | Where-Object { $_ -ne 'NotTimeValid' }).Count) { $doubt = 'Windows could not confirm who that is' }
            elseif ($hard.Count) { $doubt = $(if ($proven) { 'the certificate was not valid when it was signed' } else { 'the certificate is not valid now, and no timestamp proves it was signed in time' }) }
            if ($doubt) { & $say 'part' "Certificate of ${who}: $doubt ($span)" }
            elseif (-not $sigBad) {
                & $say 'ok' "Windows trusts the certificate of $who, from $($signer.GetNameInfo('SimpleName', $true)) ($span)"
                if (@($why | Where-Object { $_ -in 'RevocationStatusUnknown', 'OfflineRevocation' }).Count) { & $say 'part' 'Could not check online whether the certificate was withdrawn' }
            }
        }
    }
    elseif ($hasSig) { & $say 'part' "The signature was not checked: $sigWhy" }
    else { & $say '' 'Not signed' }

    if ($wrong.Count) { return (& $answer 'bad' "$($wrong -join ' and ') does not match") }
    if ($sigBad) { return (& $answer 'bad' $sigBad) }
    if ($who -and -not $doubt) { return (& $answer 'ok' ("Signed by $who" + $(if ($matched.Count) { ", $sumText" }))) }
    $start = $(if ($matched.Count) { $sumText } else { 'No checksum' })
    if ($who) { return (& $answer 'part' "$start. Signed as $who, but $doubt") }
    if ($hasSig) { return (& $answer 'part' "$start. The signature was not checked: $doubt") }
    if (-not $matched.Count) { return (& $answer 'part' 'The checksum file could not be read') }
    & $answer 'part' "$sumText, not signed"
}

# ---------------------------------------------------------------- a download, a folder

function Test-HasProof([string]$Dir, [string]$Name) {
    foreach ($x in @($SumKinds.Keys) + 'rsig') { if (Test-Path -LiteralPath (Join-Path $Dir "$Name.$x") -PathType Leaf) { return $true } }
    $false
}

function Test-Download([string]$Dir, [string]$Name, $Shared) {
    $sums = foreach ($x in $SumKinds.Keys) {
        if (-not (Test-Path -LiteralPath (Join-Path $Dir "$Name.$x") -PathType Leaf)) { continue }
        $rows = @(Read-SumFile $Dir "$Name.$x")
        $mine = @($rows | Where-Object { $_.name -eq $Name })
        if ($mine.Count) { $mine[0] } else { @{ name = $Name; kind = $x; hash = '' } }
    }
    Test-Package $Dir $Name @($sums) $Shared
}

# Checks everything in a folder that came with something to check it by. Rows go to Shared.Items as they are done.
function Test-Folder([string]$Folder, [bool]$Deep, $Shared) {
    $side = '\.(' + (@($SumKinds.Keys) -join '|') + '|rsig|rcerts|tsr)$'
    $files = @(Get-ChildItem -LiteralPath $Folder -File -Recurse:$Deep -ErrorAction SilentlyContinue)
    $work = [ordered]@{}
    foreach ($f in $files | Sort-Object FullName) {
        if ($f.Name -notmatch $side) { continue }
        $rows = if ($f.Name -match '\.rsig$') { @{ name = $f.BaseName } } elseif ($f.Name -match '\.(rcerts|tsr)$') { @() } else { try { @(Read-SumFile $f.DirectoryName $f.Name) } catch { @{ name = $f.BaseName; kind = $f.Extension.TrimStart('.').ToLowerInvariant(); hash = '' } } }
        foreach ($r in @($rows)) {
            $key = Join-Path $f.DirectoryName $r.name
            if (-not $work.Contains($key)) { $work[$key] = @{ Dir = $f.DirectoryName; Name = $r.name; Sums = @() } }
            if ($r.kind) { $work[$key].Sums += $r }
        }
    }
    $Shared.Total = $work.Count
    $Shared.Others = @($files | Where-Object { $_.Name -notmatch $side -and -not $work.Contains($_.FullName) }).Count
    $root = $Folder.TrimEnd('\')
    foreach ($w in $work.Values) {
        if ($Shared.Stop) { return }
        $shown = (Join-Path $w.Dir $w.Name).Substring($root.Length).TrimStart('\')
        $Shared.Read = [long]0; $Shared.Size = [long]0; $Shared.Now = $shown
        try { $row = Test-Package $w.Dir $w.Name $w.Sums $Shared }
        catch {
            if ($Shared.Stop) { return }
            $row = [ordered]@{ name = ''; state = 'part'; text = "Could not be checked: $($_.Exception.Message)"; details = @() }
        }
        $row.name = $shown
        [void]$Shared.Items.Add($row)
    }
}
