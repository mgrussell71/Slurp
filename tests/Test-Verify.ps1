<#
.SYNOPSIS
    Tests app\Verify.ps1 on made-up signed files. Needs openssl.exe (it comes with Git) to make the timestamps; Slurp doesn't.
    Run: powershell -ExecutionPolicy Bypass -File tests\Test-Verify.ps1
#>
param([string]$OpenSsl = "$env:ProgramFiles\Git\usr\bin\openssl.exe")
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\app\Verify.ps1')
$failed = 0
function Check([string]$What, [bool]$Ok, $More) { if ($Ok) { "ok   $What" } else { $script:failed++; "FAIL $What  $($More | ConvertTo-Json -Depth 5 -Compress)" } }
$t = Join-Path ([IO.Path]::GetTempPath()) ('slurp-verify-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void][IO.Directory]::CreateDirectory("$t\deep")
$sha256 = [Security.Cryptography.HashAlgorithmName]::SHA256; $pkcs = [Security.Cryptography.RSASignaturePadding]::Pkcs1
$now0 = [DateTimeOffset]::UtcNow

function New-Key { New-Object Security.Cryptography.RSACng 2048 }
function New-Cert($Key, [string]$Name, $Issuer, [string]$Use, [int]$Serial) {
    $r = New-Object Security.Cryptography.X509Certificates.CertificateRequest("CN=$Name", $Key, $sha256, $pkcs)
    $r.CertificateExtensions.Add((New-Object Security.Cryptography.X509Certificates.X509BasicConstraintsExtension((-not $Issuer), $false, 0, $true)))
    if ($Use) { $o = New-Object Security.Cryptography.OidCollection; [void]$o.Add((New-Object Security.Cryptography.Oid $Use)); $r.CertificateExtensions.Add((New-Object Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension($o, $true))) }
    if (-not $Issuer) { return $r.CreateSelfSigned($now0.AddYears(-1), $now0.AddYears(9)) }
    $gen = [Security.Cryptography.X509Certificates.X509SignatureGenerator]::CreateForRSA($Issuer.Key, $pkcs)
    $r.Create($Issuer.Cert.SubjectName, $gen, $now0.AddDays(-30), $now0.AddDays(300), [byte[]](1, $Serial))
}
function ConvertTo-Pem($Bytes, [string]$Label) { "-----BEGIN $Label-----`n$([Convert]::ToBase64String($Bytes, 'InsertLineBreaks'))`n-----END $Label-----`n" }
function Get-Sha([string]$Path, [string]$Kind = 'SHA256') { (Get-FileHash -LiteralPath $Path -Algorithm $Kind).Hash.ToLower() }
function Sign([string]$Path, $Key, $Cert, [string]$As = 'pem', $Hash = $sha256) {
    $s = $Key.SignData([IO.File]::ReadAllBytes($Path), $Hash, $pkcs)
    if ($As -eq 'raw') { [IO.File]::WriteAllBytes("$Path.rsig", $s) } elseif ($As -eq 'base64') { [IO.File]::WriteAllText("$Path.rsig", [Convert]::ToBase64String($s)) } else { [IO.File]::WriteAllText("$Path.rsig", (ConvertTo-Pem $s 'RSA SIGNATURE')) }
    [IO.File]::WriteAllText("$Path.rcerts", (ConvertTo-Pem $Cert.RawData 'CERTIFICATE'))
}
function Stamp([string]$Path) {
    $ErrorActionPreference = 'Continue'
    & $OpenSsl ts -query -data "$Path.rsig" -sha512 -cert -out "$t\q.tsq" 2>&1 | Out-Null
    & $OpenSsl ts -reply -config "$t\tsa.cnf" -section tsa -queryfile "$t\q.tsq" -signer "$t\tsa.pem" -inkey "$t\tsa.key" -out "$Path.rsig.tsr" 2>&1 | Out-Null
    if (-not (Test-Path "$Path.rsig.tsr")) { throw 'openssl made no timestamp' }
}
function New-File([string]$Name, [string]$Text = "contents of $Name") { [IO.File]::WriteAllText("$t\$Name", $Text); "$t\$Name" }
function Run([string]$Name) { Test-Download $t $Name @{ Stop = $false } }

try {
    $rk = New-Key; $root = New-Cert $rk 'Test Root' $null '' 1; $ca = @{ Key = $rk; Cert = $root }
    $sk = New-Key; $signer = New-Cert $sk 'Example Vendor' $ca '1.3.6.1.5.5.7.3.3' 2
    $wk = New-Key; $web = New-Cert $wk 'Example Website' $ca '1.3.6.1.5.5.7.3.1' 3
    $tk = New-Key; $tsa = New-Cert $tk 'Test Clock' $ca '1.3.6.1.5.5.7.3.8' 4
    [IO.File]::WriteAllText("$t\tsa.pem", (ConvertTo-Pem $tsa.RawData 'CERTIFICATE'))
    [IO.File]::WriteAllText("$t\tsa.key", (ConvertTo-Pem $tk.Key.Export([Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob) 'PRIVATE KEY'))
    $c = $t.Replace('\', '/')
    [IO.File]::WriteAllText("$t\serial", '01')
    [IO.File]::WriteAllText("$t\tsa.cnf", "[tsa]`nserial=$c/serial`ndefault_policy=1.2.3.4.1`ndigests=sha256,sha512`nsigner_digest=sha256`naccuracy=secs:1`ness_cert_id_alg=sha256`n")

    # Checksum files, in every layout
    $h = 'a' * 64
    foreach ($x in @("SHA256 (my file.iso) = $h", 'my file.iso'), @("$h  my file.iso", 'my file.iso'), @("$h *./my file.iso", './my file.iso'), @("SHA-256: $h", ''), @("checksum = $h", ''), @("$h`r`n", '')) {
        $r = @(Read-SumText $x[0] 'sha256'); Check "layout: $($x[0] -replace 'a{64}', '<hash>' -replace '\s+$')" ($r.Count -eq 1 -and $r[0].hash -eq $h -and $r[0].name -eq $x[1]) $r
    }
    Check 'text without a hash' (@(Read-SumText "<html>nothing $h$h</html>" 'sha256').Count -eq 0)
    foreach ($k in 'sha256', 'sha384', 'sha512', 'sha1', 'md5') { $f = New-File "$k.bin"; [IO.File]::WriteAllText("$f.$k", "$(Get-Sha $f $k)  $k.bin"); $r = Run "$k.bin"; Check "$k matches" ($r.state -eq 'part' -and $r.text -eq "$($SumKinds[$k][0]) matches, not signed") $r }
    $f = New-File 'wrong.bin'; [IO.File]::WriteAllText("$f.sha512", 'b' * 128); $r = Run 'wrong.bin'; Check 'a wrong checksum fails' ($r.state -eq 'bad' -and $r.text -eq 'SHA-512 does not match') $r
    $f = New-File 'odd.bin'; [IO.File]::WriteAllText("$f.sha256", 'hello'); $r = Run 'odd.bin'; Check 'an unreadable checksum file is not a pass' ($r.state -eq 'part' -and $r.text -match 'could not be read') $r
    $f = New-File 'renamed.bin'; [IO.File]::WriteAllText("$f.sha256", "$(Get-Sha $f)  original.bin"); $r = Run 'renamed.bin'; Check 'a renamed file' ($r.text -match '^SHA-256 matches') $r

    # Signatures, first with a root Windows doesn't know
    $f = New-File 'vendor.tgz'; Sign $f $sk $signer; [IO.File]::WriteAllText("$f.sha256", "SHA256 (vendor.tgz) = $(Get-Sha $f)"); Stamp $f
    $r = Run 'vendor.tgz'; Check 'a signer Windows does not know is not a pass' ($r.state -eq 'part' -and $r.text -match 'Signed as Example Vendor, but Windows could not confirm') $r
    Check 'nor is a timestamp from one' ([bool]@($r.details | Where-Object { $_.text -match 'timestamp proves nothing: Windows does not trust' }).Count) $r

    # From here Windows is taken to trust the made-up root, and nothing can be asked online
    $real = ${function:Get-ChainProblems}
    function Get-ChainProblems($Certificate, $Extra, [string]$Use, [DateTime]$At, [string]$Revocation) { @(& $real $Certificate (@($Extra) + $root) $Use $At 'NoCheck') | Where-Object { $_ -ne 'UntrustedRoot' } }
    $r = Run 'vendor.tgz'; Check 'signed, trusted, with a timestamp' ($r.state -eq 'ok' -and $r.text -eq 'Signed by Example Vendor, SHA-256 matches' -and @($r.details | Where-Object { $_.text -match 'says Test Clock' }).Count -eq 1) $r
    foreach ($as in 'raw', 'base64') { $f = New-File "$as.bin"; Sign $f $sk $signer $as; $r = Run "$as.bin"; Check "signature as $as, no checksum" ($r.state -eq 'ok' -and $r.text -eq 'Signed by Example Vendor') $r }
    $f = New-File 'big.bin'; Sign $f $sk $signer 'pem' ([Security.Cryptography.HashAlgorithmName]::SHA512); $r = Run 'big.bin'; Check 'a signature over SHA-512 is recognised' ($r.state -eq 'ok' -and ($r.details | ConvertTo-Json) -match 'SHA-512') $r
    $f = New-File 'changed.bin'; Sign $f $sk $signer; [IO.File]::AppendAllText($f, '!'); $r = Run 'changed.bin'; Check 'a changed file fails' ($r.state -eq 'bad' -and $r.text -match 'does not belong to this file') $r
    $f = New-File 'swapped.bin'; Sign $f $sk $signer; [IO.File]::WriteAllText("$f.rcerts", (ConvertTo-Pem $web.RawData 'CERTIFICATE')); $r = Run 'swapped.bin'; Check 'another certificate fails' ($r.state -eq 'bad') $r
    $f = New-File 'web.bin'; Sign $f $wk $web; $r = Run 'web.bin'; Check 'a website certificate is not a pass' ($r.state -eq 'part' -and $r.text -match 'not meant for signing software') $r
    $f = New-File 'nocert.bin'; Sign $f $sk $signer; Remove-Item "$f.rcerts"; $r = Run 'nocert.bin'; Check 'no certificate is not a pass' ($r.state -eq 'part' -and $r.text -match 'rcerts') $r
    $f = New-File 'junk.bin'; Sign $f $sk $signer; [IO.File]::WriteAllText("$f.rcerts", 'junk'); $r = Run 'junk.bin'; Check 'an unreadable certificate is not a pass' ($r.state -eq 'part' -and $r.text -match 'could not be read') $r
    $f = New-File 'both.bin'; Sign $f $sk $signer; [IO.File]::WriteAllText("$f.sha256", '0' * 64); $r = Run 'both.bin'; Check 'a good signature does not hide a wrong checksum' ($r.state -eq 'bad' -and $r.text -eq 'SHA-256 does not match') $r

    # Appliances with their signature inside
    function New-Ova([string]$Name, [scriptblock]$Before, [scriptblock]$After, $Key = $sk, $Cert = $signer) {
        $d = "$t\ova-$Name"; [void][IO.Directory]::CreateDirectory($d)
        [IO.File]::WriteAllText("$d\a.ovf", '<ovf/>'); [IO.File]::WriteAllBytes("$d\a-disk1.vmdk", (New-Object byte[] 5000000))
        [IO.File]::WriteAllText("$d\a.mf", "SHA256(a.ovf)= $(Get-Sha "$d\a.ovf")`nSHA256(a-disk1.vmdk)= $(Get-Sha "$d\a-disk1.vmdk")`n")
        $names = 'a.ovf', 'a.mf', 'a.cert', 'a-disk1.vmdk'
        if ($Before) { . $Before }
        $s = $Key.SignData([IO.File]::ReadAllBytes("$d\a.mf"), $sha256, $pkcs)
        [IO.File]::WriteAllText("$d\a.cert", "SHA256(a.mf)= $((ConvertTo-Hex $s).ToLower())`n" + (ConvertTo-Pem $Cert.RawData 'CERTIFICATE'))
        if ($After) { . $After }
        & "$env:SystemRoot\System32\tar.exe" --format ustar -cf "$t\$Name" -C $d $names
        Remove-Item $d -Recurse
        Run $Name
    }
    $r = New-Ova 'good.ova.signed'; Check 'a signed appliance' ($r.state -eq 'ok' -and $r.text -eq 'Signed by Example Vendor' -and ($r.details | ConvertTo-Json) -match '2 parts') $r
    $r = New-Ova 'disk.ova' $null { $x = [IO.File]::ReadAllBytes("$d\a-disk1.vmdk"); $x[4500000] = 1; [IO.File]::WriteAllBytes("$d\a-disk1.vmdk", $x) }; Check 'a changed disk fails' ($r.state -eq 'bad' -and ($r.details | ConvertTo-Json) -match 'a-disk1.vmdk') $r
    $r = New-Ova 'list.ova' $null { [IO.File]::WriteAllText("$d\a.ovf", '<evil/>'); [IO.File]::WriteAllText("$d\a.mf", "SHA256(a.ovf)= $(Get-Sha "$d\a.ovf")`nSHA256(a-disk1.vmdk)= $(Get-Sha "$d\a-disk1.vmdk")`n") }; Check 'a changed list fails' ($r.state -eq 'bad') $r
    $r = New-Ova 'extra.ova' $null { [IO.File]::WriteAllText("$d\more.txt", 'x'); $names += 'more.txt' }; Check 'an added file is not a pass' ($r.state -eq 'part' -and $r.text -match 'could not be read') $r
    $r = New-Ova 'twice.ova' $null { $names += 'a.ovf' }; Check 'the same name twice is not a pass' ($r.state -eq 'part') $r
    $r = New-Ova 'web.ova' $null $null $wk $web; Check 'an appliance signed with a website certificate is not a pass' ($r.state -eq 'part' -and $r.text -match 'not meant for') $r
    $r = New-Ova 'plain.ova' $null { $names = 'a.ovf', 'a.mf', 'a-disk1.vmdk' }; Check 'an unsigned appliance has nothing to check' (-not (Test-HasProof $t 'plain.ova') -and (Test-HasProof $t 'good.ova.signed'))
    [IO.File]::WriteAllText("$t\plain.ova.sha256", (Get-Sha "$t\plain.ova")); $r = Run 'plain.ova'; Check 'nor is it called signed' ($r.text -eq 'SHA-256 matches, not signed') $r

    # OneFS packages, signed at their end
    function New-Isi([string]$Name, [scriptblock]$Before, [switch]$NoStamp) {
        $a = [byte[]](1..200); $b = New-Object byte[] 4194400; $extra = [byte[]]@()    # the second part crosses from one read to the next
        $h = [Security.Cryptography.SHA256]::Create(); $list = @()
        foreach ($p in $a, $b) { $n = New-Object byte[] 256; $n[0] = 65; $list += [BitConverter]::GetBytes([long]$p.Length) + $h.ComputeHash($p) + $n }
        $seal = [Text.Encoding]::ASCII.GetBytes("RSA-SHA256(manifest)= $((ConvertTo-Hex $sk.SignData([byte[]]$list, $sha256, $pkcs)).ToLower())`n" + (ConvertTo-Pem $signer.RawData 'CERTIFICATE'))
        $stamp = [byte[]]@()
        if (-not $NoStamp) { [IO.File]::WriteAllBytes("$t\seal.rsig", $seal); Stamp "$t\seal"; $stamp = [IO.File]::ReadAllBytes("$t\seal.rsig.tsr"); Remove-Item "$t\seal.*" }
        if ($Before) { . $Before }
        $sizes = [byte[]]@($seal.Length, $stamp.Length, $list.Count, 1 | ForEach-Object { [BitConverter]::GetBytes([uint32]$_) })
        $o = [IO.File]::Create("$t\$Name"); foreach ($x in $a, $b, $extra, $seal, $stamp, [byte[]]$list, $sizes, [Text.Encoding]::ASCII.GetBytes('ISLN')) { $o.Write([byte[]]$x, 0, $x.Length) }; $o.Close()
        Run $Name
    }
    $r = New-Isi 'good.isi'; Check 'a signed OneFS package' ($r.state -eq 'ok' -and ($r.details | ConvertTo-Json) -match 'Test Clock') $r
    $r = New-Isi 'plain.isi' $null -NoStamp; Check 'one without a timestamp' ($r.state -eq 'ok' -and ($r.details | ConvertTo-Json) -match 'No timestamp') $r
    $r = New-Isi 'changed.isi' { $b[4194350] = 1 }; Check 'a changed package fails' ($r.state -eq 'bad' -and $r.text -match 'changed after it was signed') $r
    $r = New-Isi 'list.isi' { $list[100] = 1 }; Check 'a package with a changed list fails' ($r.state -eq 'bad') $r
    $r = New-Isi 'extra.isi' { $extra = [byte[]](1, 2, 3) }; Check 'a package with something added is not a pass' ($r.state -eq 'part') $r
    Compress-Archive -LiteralPath "$t\good.ova.signed" "$t\holds.zip"; [IO.File]::WriteAllText("$t\holds.zip.sha256", (Get-Sha "$t\holds.zip")); $r = Run 'holds.zip'; Check 'a zip with an appliance says so' (($r.details | ConvertTo-Json) -match 'good.ova.signed, which may be signed itself') $r

    # PGP: a made-up signature that names its key
    $pgp = "-----BEGIN PGP SIGNATURE-----`n`n" + [Convert]::ToBase64String([byte[]](0x89, 1, 0xB3, 4, 0, 1, 8, 0, 0x1D, 0x16, 0x21, 4) + [byte[]](1..20) + [byte[]](9, 9)) + "`n=abcd`n-----END PGP SIGNATURE-----`n"
    $f = New-File 'pgp.tgz'; [IO.File]::WriteAllText("$f.asc.signed", $pgp); [IO.File]::WriteAllText("$f.asc.signed.md5", (Get-Sha "$f.asc.signed" MD5)); [IO.File]::WriteAllText("$f.sha256", (Get-Sha $f))
    $r = Run 'pgp.tgz'; Check 'a PGP signature is told, with its key, and is not a pass' ($r.state -eq 'part' -and $r.text -match "PGP signature, which Slurp can't check" -and ($r.details | ConvertTo-Json) -match '0102030405060708090A0B0C0D0E0F1011121314') $r
    $r = Run 'pgp.tgz.asc.signed'; Check 'the signature file is called what it is' ($r.text -eq 'MD5 matches. This is the signature of pgp.tgz') $r

    # Two years on, the certificates have expired
    function Get-Now { [DateTime]::UtcNow.AddYears(2) }
    $r = Run 'vendor.tgz'; Check 'expired since, but a timestamp proves it was signed in time' ($r.state -eq 'ok') $r
    $r = Run 'good.isi'; Check 'a package too' ($r.state -eq 'ok') $r
    $r = Run 'plain.isi'; Check 'but not without a timestamp' ($r.state -eq 'part' -and $r.text -match 'no timestamp proves') $r
    $r = Run 'raw.bin'; Check 'expired without a timestamp is not a pass' ($r.state -eq 'part' -and $r.text -match 'no timestamp proves') $r
    $f = New-File 'stolen.bin'; Sign $f $sk $signer; Copy-Item "$t\vendor.tgz.rsig.tsr" "$f.rsig.tsr"; $r = Run 'stolen.bin'; Check 'a timestamp of something else proves nothing' ($r.state -eq 'part' -and ($r.details | ConvertTo-Json) -match 'another signature') $r
    $b = [IO.File]::ReadAllBytes("$t\vendor.tgz.rsig.tsr"); $b[$b.Length - 5] = $b[$b.Length - 5] -bxor 1; Copy-Item "$t\vendor.tgz" "$t\bent.tgz"; Copy-Item "$t\vendor.tgz.rsig" "$t\bent.tgz.rsig"; Copy-Item "$t\vendor.tgz.rcerts" "$t\bent.tgz.rcerts"; [IO.File]::WriteAllBytes("$t\bent.tgz.rsig.tsr", $b)
    $r = Run 'bent.tgz'; Check 'a changed timestamp proves nothing' ($r.state -eq 'part' -and ($r.details | ConvertTo-Json) -match 'changed after') $r
    function Get-Now { [DateTime]::UtcNow }

    # A folder
    $f = New-File 'deep\in.bin'; [IO.File]::WriteAllText("$t\deep\ALL.sha256", "$(Get-Sha $f)  in.bin`n$('c' * 64)  gone.bin`n$('c' * 64)  ..\..\outside.bin")
    $sh = @{ Stop = $false; Items = New-Object Collections.ArrayList }; Test-Folder $t $false $sh
    $n = @($sh.Items | ForEach-Object { $_.name })
    Check 'a folder: each file once, none of what goes with them' ($n -contains 'vendor.tgz' -and $n -contains 'good.ova.signed' -and $n -contains 'pgp.tgz' -and @($n | Select-Object -Unique).Count -eq $n.Count -and -not ($n -match 'rsig|sha256$|deep') -and $sh.Total -eq $n.Count) $n
    $sh = @{ Stop = $false; Items = New-Object Collections.ArrayList }; Test-Folder "$t\" $true $sh
    $d = @($sh.Items | Where-Object { $_.name -like 'deep\*' })
    Check 'with subfolders, a list of several files' (($d | Where-Object { $_.name -eq 'deep\in.bin' }).text -eq 'SHA-256 matches, not signed' -and ($d | Where-Object { $_.name -eq 'deep\gone.bin' }).text -match 'not here' -and -not ($d.name -match 'outside')) $d
}
catch { $failed++; "FAIL $($_.Exception.Message) $($_.ScriptStackTrace)" }
finally { Remove-Item -LiteralPath $t -Recurse -Force -ErrorAction SilentlyContinue }
if ($failed) { "$failed failed"; exit 1 } else { 'All passed' }
