# Verify.ps1 - is a file whole, and who signed it? Checks a file against what came with it, only reading:
#   <file>.sha256 .sha384 .sha512 .sha1 .md5   checksums
#   <file>.rsig + <file>.rcerts                an RSA signature of the file, and the certificate it was made with
#   <file>.rsig.tsr                            a timestamp (RFC 3161): proof of when it was signed
#   <file>.ova, <file>.ova.signed              an appliance that holds its own signature: a list of its files with their
#                                              checksums (.mf), and the signature of that list with a certificate (.cert)
#   <file>.isi                                a OneFS package that ends with its own signature, certificate and timestamp
#   <file>.asc, <file>.asc.signed              a PGP signature, checked with the keys added to Slurp (Pgp.ps1)
# Uses Windows' own .NET, so no OpenSSL. Dot-source it. Windows PowerShell 5.1 compatible. Keep this file ASCII-only.
#
# The certificate comes from the same place as the file, so a matching signature alone proves little: anyone can make a
# certificate with any name in it. Passed means Windows also trusts the certificate, for signing software, at the time of
# signing. An expired certificate is fine when a trusted timestamp shows it was used before it expired.

Add-Type -AssemblyName System.Security, System.Numerics
. (Join-Path $PSScriptRoot 'Pgp.ps1')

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

# Reads the file once for all the hashes wanted. Parts: pieces of it with a hash of their own, { start, length, kind, and tail:
# bytes that go after it }, which get theirs in got. Shared: Size and Read tell how far it is; Stop ends it.
function Get-Hashes([string]$Path, [string[]]$Kinds, $Shared, $Parts) {
    $all = @{}
    foreach ($k in $Kinds) { if (-not $all.ContainsKey($k)) { $all[$k] = New-Hasher $k } }
    $Parts = @($Parts | Where-Object { $_ })
    foreach ($p in $Parts) { $p.hasher = New-Hasher $p.kind }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 65536, [IO.FileOptions]::SequentialScan)
    try {
        $Shared.Read = [long]0; $Shared.Size = $fs.Length
        $buf = New-Object byte[] 4194304
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            if ($Shared.Stop) { throw 'Stopped' }
            foreach ($h in $all.Values) { [void]$h.TransformBlock($buf, 0, $n, $null, 0) }
            foreach ($p in $Parts) {
                $from = [Math]::Max([long]$p.start, [long]$Shared.Read); $to = [Math]::Min([long]($p.start + $p.length), [long]($Shared.Read + $n))
                if ($to -gt $from) { [void]$p.hasher.TransformBlock($buf, [int]($from - $Shared.Read), [int]($to - $from), $null, 0) }
            }
            $Shared.Read += $n
        }
        $out = @{}
        foreach ($k in $all.Keys) { [void]$all[$k].TransformFinalBlock($buf, 0, 0); $out[$k] = $all[$k].Hash }
        foreach ($p in $Parts) { $tail = [byte[]]@($p.tail | Where-Object { $null -ne $_ }); [void]$p.hasher.TransformFinalBlock($tail, 0, $tail.Length); $p.got = ConvertTo-Hex $p.hasher.Hash }
        $out
    }
    finally { $fs.Dispose(); foreach ($h in $all.Values) { $h.Dispose() }; foreach ($p in $Parts) { $p.hasher.Dispose() } }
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

function Read-Certificates([string]$Path) { ConvertTo-Certificates ([IO.File]::ReadAllBytes($Path)) }
function ConvertTo-Certificates([byte[]]$raw) {
    $pem = [regex]::Matches([Text.Encoding]::ASCII.GetString($raw), '(?s)-----BEGIN (?:TRUSTED |X509 )?CERTIFICATE-----(.+?)-----END')
    if (-not $pem.Count) { New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, $raw); return }
    foreach ($m in $pem) { New-Object Security.Cryptography.X509Certificates.X509Certificate2 (, [Convert]::FromBase64String(($m.Groups[1].Value -replace '\s', ''))) }
}

# The signature in "SHA256(name)= hex", as it stands before a certificate
function Read-Seal([byte[]]$seal) {
    if ([Text.Encoding]::ASCII.GetString($seal) -notmatch '(?m)^\s*(?:RSA-)?SHA\d+\s*\(.+?\)\s*=\s*((?:[0-9A-Fa-f]{2})+)\s*$') { throw 'no signature' }
    $x = $Matches[1]; $sig = New-Object byte[] ($x.Length / 2)
    for ($i = 0; $i -lt $sig.Length; $i++) { $sig[$i] = [Convert]::ToByte($x.Substring(2 * $i, 2), 16) }
    , $sig
}

# The signature inside an appliance (.ova, a tar file). Nothing when it has none; throws when it has one that makes no sense.
# { list (its bytes), signature, certs, parts: [{ name, start, length, kind, hash }] }
function Read-OvaSignature([string]$Path) {
    if ($Path -notmatch '\.ova(\.signed)?$') { return }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $take = { param($Length) $b = New-Object byte[] $Length; $at = 0; while ($at -lt $Length -and ($n = $fs.Read($b, $at, $Length - $at)) -gt 0) { $at += $n }; if ($at -lt $Length) { throw 'cut short' }; , $b }
        $files = [ordered]@{}; $list = $null; $seal = $null; $odd = $false
        while ($fs.Position + 512 -le $fs.Length) {
            $h = & $take 512
            if (-not $h[0]) { break }
            if ([Text.Encoding]::ASCII.GetString($h, 257, 5) -ne 'ustar') { if ($files.Count) { throw 'not a tar file' }; return }
            $name = [Text.Encoding]::UTF8.GetString($h, 0, 100).TrimEnd([char]0)
            $size = [long]0
            if ($h[124] -band 0x80) { for ($i = 125; $i -lt 136; $i++) { $size = $size * 256 + $h[$i] } }
            else { $size = [Convert]::ToInt64(('0' + ([Text.Encoding]::ASCII.GetString($h, 124, 12) -replace '[^0-7]', '')), 8) }
            $start = $fs.Position
            if ($size -lt 0 -or $start + $size -gt $fs.Length) { throw 'cut short' }
            # Anything but a plain file with a name of its own could hide something
            if ($h[156] -notin 0, 0x30 -or $h[345] -or $files.Contains($name)) { $odd = $true }
            $files[$name] = @{ name = $name; start = $start; length = $size }
            if ($name -match '\.(mf|cert)$' -and $size -le 1MB) { if ($name -match '\.mf$') { $list = & $take $size; $listName = $name } else { $seal = & $take $size; $sealName = $name } }
            $fs.Position = $start + [long][Math]::Ceiling($size / 512) * 512
        }
    } finally { $fs.Dispose() }
    if (-not $seal) { return }
    if (-not $list -or $odd) { throw 'not as an appliance should be' }
    $sig = Read-Seal $seal
    $parts = foreach ($line in [Text.Encoding]::UTF8.GetString($list) -split '\r?\n') {
        if (-not $line.Trim()) { continue }
        if ($line -notmatch '^\s*(SHA\d+)\s*\((.+?)\)\s*=\s*([0-9A-Fa-f]+)\s*$' -or -not $SumKinds.Contains($Matches[1].ToLowerInvariant()) -or -not $files.Contains($Matches[2])) { throw 'the list is not readable' }
        $f = $files[$Matches[2]]; $f.kind = $Matches[1].ToLowerInvariant(); $f.hash = $Matches[3]; $f
    }
    # Every file has to be on the list, or something could have been added
    foreach ($f in $files.Values) { if ($f.name -notin $listName, $sealName -and -not $f.hash) { throw "$($f.name) is not on its list" } }
    @{ list = $list; signature = $sig; certs = @(ConvertTo-Certificates $seal); parts = @($parts) }
}

# The signature at the end of a OneFS package (.isi). Same answer as above, and stamp (the timestamp) and stamped (what it is of).
# From the end: "ISLN", version, and the lengths of the list, the timestamp and the signature with its certificate, which stand
# before that in the other order. Each entry of the list: length (8 bytes), SHA-256 (32), name (256).
function Read-IsiSignature([string]$Path) {
    if ($Path -notmatch '\.isi$') { return }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        if ($fs.Length -lt 20) { return }
        $take = { param($Length) $b = New-Object byte[] $Length; $at = 0; while ($at -lt $Length -and ($n = $fs.Read($b, $at, $Length - $at)) -gt 0) { $at += $n }; if ($at -lt $Length) { throw 'cut short' }; , $b }
        [void]$fs.Seek(-20, 'End'); $end = & $take 20
        if ([Text.Encoding]::ASCII.GetString($end, 16, 4) -cne 'ISLN') { return }
        $sigLen, $stampLen, $listLen, $version = 0, 4, 8, 12 | ForEach-Object { [long][BitConverter]::ToUInt32($end, $_) }
        $body = $fs.Length - 20 - $sigLen - $stampLen - $listLen
        if ($version -ne 1 -or $sigLen -gt 512KB -or $stampLen -gt 512KB -or $listLen -gt 512KB -or -not $listLen -or $listLen % 296 -or $body -lt 0) { throw 'not as a package should be' }
        $fs.Position = $body
        $seal = & $take $sigLen; $stamp = & $take $stampLen; $list = & $take $listLen
    } finally { $fs.Dispose() }
    if (-not $sigLen) { return }
    $at = [long]0
    $parts = for ($i = 0; $i -lt $listLen; $i += 296) {
        $len = [BitConverter]::ToInt64($list, $i)
        if ($len -lt 0 -or $len -gt $body - $at) { throw 'the list is not readable' }
        @{ name = [Text.Encoding]::ASCII.GetString($list, $i + 40, 256).TrimEnd([char]0); start = $at; length = $len; kind = 'sha256'; hash = ConvertTo-Hex (Get-Part $list ($i + 8) 32) }
        $at += $len
    }
    if ($at -ne $body) { throw 'it holds more than its list says' }
    @{ list = $list; signature = (Read-Seal $seal); certs = @(ConvertTo-Certificates $seal); parts = @($parts); stamp = $(if ($stampLen) { $stamp }); stamped = $seal }
}
function Read-InnerSignature([string]$Path) { if ($Path -match '\.isi$') { Read-IsiSignature $Path } else { Read-OvaSignature $Path } }
$Inner = '\.(isi|ova|ova\.signed)$'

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
function Read-Timestamp([byte[]]$data, [byte[]]$Covered) {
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
    if ((ConvertTo-Hex $h.ComputeHash($Covered)) -ne (ConvertTo-Hex (Get-Part $info $digest.Start $digest.Length))) { throw 'it belongs to another signature' }
    try { $cms.CheckSignature($true) } catch { throw 'it was changed after it was made' }
    $signer = $cms.SignerInfos[0].Certificate
    if (-not $signer -or @(Get-ChainProblems $signer $cms.Certificates '1.3.6.1.5.5.7.3.8' $when 'NoCheck').Count) { throw 'Windows does not trust who made it' }
    @{ Time = $when; By = $signer.GetNameInfo('SimpleName', $false) }
}

# ---------------------------------------------------------------- one file

# Sums: from Read-SumFile. Answers { name, state, text, details, proof }: ok (signed, and it is known who by), sum (whole, not signed),
# part (something could not be confirmed), bad, or none (the file is not here).
# details: [{ state, text }], everything that was looked at. proof: in a few words, what an ok or sum stands on.
function Test-Package([string]$Dir, [string]$Name, $Sums, $Shared) {
    $path = Join-Path $Dir $Name
    $details = New-Object Collections.ArrayList
    $say = { param($State, $Text) [void]$details.Add([ordered]@{ state = $State; text = $Text }) }
    $missing = ''    # the PGP key that would settle it
    $answer = { param($State, $Text) [ordered]@{ name = $Name; state = $State; text = $Text; details = @($details); pgpKey = $missing
            proof = @(if ($State -eq 'ok') { 'Signature valid'; if ($matched.Count) { 'Checksum valid' } else { 'No checksum' } } elseif ($State -eq 'sum' -and -not $isPgp) { 'No signature' }) } }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        & $say '' 'Download the file into this folder, then check again'
        return (& $answer 'none' 'Only its checksum or signature is in this folder')
    }

    # The signature and its certificate first: they say which hashes are needed
    $sigPath = "$path.rsig"; $certPath = "$path.rcerts"
    $hasSig = Test-Path -LiteralPath $sigPath; $signKind = ''; $signer = $null; $sigWhy = ''; $ova = $null; $sigError = 'the signature or certificate could not be read'
    if (-not $hasSig) { try { $ova = Read-InnerSignature $path } catch { $ova = @{ certs = @() }; $sigWhy = 'the one inside could not be read' }; $hasSig = [bool]$ova }
    if ($hasSig) {
        if ($sigWhy) { }
        elseif (-not $ova -and -not (Test-Path -LiteralPath $certPath)) { $sigWhy = 'the certificate (.rcerts) is not here' }
        else {
            try {
                if ($ova) { $sig = $ova.signature; $certs = $ova.certs }
                else { $sig = Read-SignatureFile $sigPath; $certs = @(Read-Certificates $certPath) }
                foreach ($c in $certs) {
                    $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($c)
                    if (-not $rsa) { continue }
                    $signKind = Get-SignedHashKind $rsa $sig
                    if ($signKind) { $signer = $c; break }
                }
            } catch { $certs = @(); $sigWhy = $sigError }
        }
    }
    $good = @($Sums | Where-Object { $_.hash })
    foreach ($s in @($Sums | Where-Object { -not $_.hash })) { & $say 'part' "The $($SumKinds[$s.kind][0]) file could not be read" }
    $kinds = @($good | ForEach-Object { $_.kind }) + @($signKind | Where-Object { $_ -and -not $ova })
    $have = @{}
    $parts = if ($ova) { $ova.parts }
    $pgp = Find-PgpSignature $path; $pgpPart = $null; $pgpWhy = ''; $pgpBad = ''; $pgpWho = ''
    if ($pgp) {
        if (-not $pgp.signature) { $pgpWhy = 'it could not be read' }
        elseif (-not $pgp.key) { $pgpWhy = 'its key is not one of the PGP keys in Settings'; $missing = [string]$pgp.by }
        elseif ($pgp.signature.Type -ne 0 -or -not $pgp.signature.Rsa -or -not $pgp.signature.Hash) { $pgpWhy = 'it is of a kind Slurp does not know' }
        elseif ($pgp.signature.Hash -eq 'sha1') { $pgpWhy = 'it uses SHA-1, which is too weak to trust' }
        else { $pgpPart = @{ start = [long]0; length = (Get-Item -LiteralPath $path).Length; kind = $pgp.signature.Hash; tail = $pgp.signature.Tail } }
    }
    if ($kinds.Count -or $parts -or $pgpPart) { $have = Get-Hashes $path $kinds $Shared (@($parts) + $pgpPart) }

    $matched = @(); $wrong = @()
    foreach ($s in $good) {
        $label = $SumKinds[$s.kind][0]
        if ((ConvertTo-Hex $have[$s.kind]) -eq $s.hash) { $matched += $label; & $say 'ok' "$label matches: $($s.hash.ToLowerInvariant())" }
        else { $wrong += $label; & $say 'bad' "$label does not match: expected $($s.hash.ToLowerInvariant()), the file has $((ConvertTo-Hex $have[$s.kind]).ToLowerInvariant())" }
    }
    $sumText = (@($matched | Select-Object -Unique) -join ' and ') + $(if ($matched.Count -gt 1) { ' match' } else { ' matches' })

    $who = ''; $doubt = $sigWhy; $sigBad = ''
    if ($hasSig -and -not $sigWhy) {
        $signed = $(if ($ova) { if ($signKind) { (New-Hasher $signKind).ComputeHash($ova.list) } } else { $have[$signKind] })
        $valid = $signer -and [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($signer).VerifyHash($signed, $sig,
            (New-Object Security.Cryptography.HashAlgorithmName $signKind.ToUpperInvariant()), [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $changed = @($parts | Where-Object { $_ -and $_.got -ne $_.hash } | ForEach-Object { $_.name })
        if ($valid -and $changed.Count) { $sigBad = 'It was changed after it was signed'; & $say 'bad' "${sigBad}: $($changed -join ', ')" }
        elseif (-not $valid) { $sigBad = 'The signature does not belong to this file'; & $say 'bad' $sigBad }
        else {
            $who = $signer.GetNameInfo('SimpleName', $false)
            & $say 'ok' $(if ($ova) { "The signature inside belongs to it, and so does all it holds ($(@($parts).Count) $(if (@($parts).Count -eq 1) { 'part' } else { 'parts' }))" } else { "The signature belongs to this file ($($SumKinds[$signKind][0]))" })
            $when = Get-Now; $proven = $false
            if ($ova.stamp -or (-not $ova -and (Test-Path -LiteralPath "$sigPath.tsr"))) {
                try {
                    $t = $(if ($ova) { Read-Timestamp $ova.stamp $ova.stamped } else { Read-Timestamp ([IO.File]::ReadAllBytes("$sigPath.tsr")) ([IO.File]::ReadAllBytes($sigPath)) })
                    $when = $t.Time; $proven = $true; & $say 'ok' "Signed before $($when.ToString('yyyy-MM-dd HH:mm')) UTC, says $($t.By)"
                }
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
    $of = $Name -replace '\.asc(\.signed)?$', ''; $isPgp = $false
    if ($of -ne $Name) { $isPgp = [bool](Find-PgpSignature (Join-Path $Dir $of)) }
    if ($pgpPart) {
        $k = $pgp.key; $made = $pgp.signature.Time
        $print = [byte[]]@(for ($i = 0; $i -lt $pgpPart.got.Length; $i += 2) { [Convert]::ToByte($pgpPart.got.Substring($i, 2), 16) })
        if (-not (Test-PgpHash $pgp.signer $print $pgp.signature)) { $pgpBad = 'The PGP signature does not belong to this file'; & $say 'bad' "$pgpBad ($($pgp.file))" }
        else {
            & $say 'ok' "The PGP signature belongs to this file ($($pgp.file)$(if ($made) { ", made $($made.ToString('yyyy-MM-dd'))" }))"
            if ($pgp.signer.Expires -and (-not $made -or $made -gt $pgp.signer.Expires)) { $pgpWhy = "its key had expired on $($pgp.signer.Expires.ToString('yyyy-MM-dd'))"; $missing = [string]$pgp.by }
            elseif ($pgp.signature.Subs[3] -and (Get-BigEndian $pgp.signature.Subs[3] 0 4) -and $made -and $made.AddSeconds((Get-BigEndian $pgp.signature.Subs[3] 0 4)) -lt (Get-Now)) { $pgpWhy = 'it was only valid for a time that is over' }
            else { $pgpWho = $k.name; & $say 'ok' "By the PGP key of $($k.name), $($k.print), which you added to Slurp" }
        }
    }
    if ($pgpWhy) { & $say 'part' "$($pgp.file) is a PGP signature$(if ($pgp.by) { " by key $($pgp.by)" }), but $pgpWhy" }
    if (-not $pgp -and $isPgp) { & $say '' "This is the PGP signature of $of" }
    elseif (-not $pgp -and -not $hasSig) {
        & $say '' 'Not signed'
        # What a zip holds may be signed all the same
        if ($Name -like '*.zip') {
            try {
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $zip = [IO.Compression.ZipFile]::OpenRead($path)
                try { $in = @($zip.Entries | Where-Object { $_.FullName -match $Inner } | ForEach-Object { $_.FullName }) } finally { $zip.Dispose() }
                if ($in.Count) { & $say '' "To see who made it, unzip it and check $($in -join ', '): that may be signed" }
            } catch { }
        }
    }
    if (-not $hasSig -and $Name -like '*.ova' -and (Test-Path -LiteralPath "$path.signed" -PathType Leaf)) { & $say '' "There is a signed copy: $Name.signed" }

    if ($wrong.Count) { return (& $answer 'bad' "$($wrong -join ' and ') does not match") }
    if ($sigBad) { return (& $answer 'bad' $sigBad) }
    if ($pgpBad) { return (& $answer 'bad' $pgpBad) }
    if ($who -and -not $doubt) { return (& $answer 'ok' ("Signed by $who" + $(if ($matched.Count) { ", $sumText" }))) }
    if ($pgpWho) { return (& $answer 'ok' ("Signed with the PGP key of $pgpWho" + $(if ($matched.Count) { ", $sumText" }))) }
    $start = $(if ($matched.Count) { $sumText } else { 'No checksum' })
    if ($who) { return (& $answer 'part' "$start. Signed as $who, but $doubt") }
    if ($hasSig) { return (& $answer 'part' "$start. The signature was not checked: $doubt") }
    if ($pgp) { return (& $answer 'part' "$start. It has a PGP signature, but $pgpWhy") }
    if (-not $matched.Count) { return (& $answer 'part' 'The checksum file could not be read') }
    & $answer 'sum' $(if ($isPgp) { "$sumText. This is the signature of $of" } else { "$sumText. No signature came with it" })
}

# ---------------------------------------------------------------- a download, a folder

function Test-SignedInside([string]$Path) { try { [bool](Read-InnerSignature $Path) } catch { $true } }

function Test-HasProof([string]$Dir, [string]$Name) {
    foreach ($x in @($SumKinds.Keys) + 'rsig' + $PgpKinds) { if (Test-Path -LiteralPath (Join-Path $Dir "$Name.$x") -PathType Leaf) { return $true } }
    Test-SignedInside (Join-Path $Dir $Name)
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
    $side = '\.(' + (@($SumKinds.Keys) -join '|') + '|rsig|rcerts|tsr|asc|asc\.signed)$'
    $files = @(Get-ChildItem -LiteralPath $Folder -File -Recurse:$Deep -ErrorAction SilentlyContinue)
    $work = [ordered]@{}
    foreach ($f in $files | Sort-Object FullName) {
        if ($f.Name -notmatch $side) {
            if ($f.Name -match $Inner -and -not $work.Contains($f.FullName) -and (Test-SignedInside $f.FullName)) { $work[$f.FullName] = @{ Dir = $f.DirectoryName; Name = $f.Name; Sums = @() } }
            continue
        }
        $rows = if ($f.Name -match '\.asc(\.signed)?$') { @{ name = $f.Name -replace '\.asc(\.signed)?$', '' } } elseif ($f.Name -match '\.rsig$') { @{ name = $f.BaseName } } elseif ($f.Name -match '\.(rcerts|tsr)$') { @() } else { try { @(Read-SumFile $f.DirectoryName $f.Name) } catch { @{ name = $f.BaseName; kind = $f.Extension.TrimStart('.').ToLowerInvariant(); hash = '' } } }
        foreach ($r in @($rows)) {
            $key = Join-Path $f.DirectoryName $r.name
            if (-not $work.Contains($key)) { $work[$key] = @{ Dir = $f.DirectoryName; Name = $r.name; Sums = @() } }
            if ($r.kind) { $work[$key].Sums += $r }
        }
    }
    $Shared.Total = $work.Count
    $root = $Folder.TrimEnd('\')
    $rest = @($files | Where-Object { $_.Name -notmatch $side -and -not $work.Contains($_.FullName) } | ForEach-Object { $_.FullName.Substring($root.Length).TrimStart('\') })
    $Shared.Others = $rest.Count; $Shared.Rest = @($rest | Sort-Object | Select-Object -First 200)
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
