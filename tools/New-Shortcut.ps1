<#
.SYNOPSIS
    Makes Slurp.lnk, the shortcut in the top folder. Only needed again when what it starts changes.
.DESCRIPTION
    Written byte by byte ([MS-SHLLINK]), because a shortcut that Windows saves holds the PC's name and full paths, and this
    repository is public. It has no "Start in" folder: Explorer then starts it in the folder the shortcut is in, which is
    what makes .\Start.ps1 work wherever Slurp is unzipped. Keep this file ASCII-only.
#>
param([string]$Path = (Join-Path (Split-Path $PSScriptRoot -Parent) 'Slurp.lnk'))
$ErrorActionPreference = 'Stop'
$target = '%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe'
$arguments = '-NoProfile -ExecutionPolicy Bypass -File .\Start.ps1'
$ms = New-Object IO.MemoryStream
$w = New-Object IO.BinaryWriter $ms
$w.Write([uint32]0x4C)
$w.Write(([guid]'00021401-0000-0000-C000-000000000046').ToByteArray())
# HasLinkTargetIDList, HasName, HasArguments, IsUnicode, ForceNoLinkInfo, HasExpString, ForceNoLinkTrack
$w.Write([uint32](0x1 -bor 0x4 -bor 0x20 -bor 0x80 -bor 0x100 -bor 0x200 -bor 0x40000))
$w.Write([uint32]0)                 # attributes
$w.Write((New-Object byte[] 24))    # three times
$w.Write([uint32]0); $w.Write([int32]0); $w.Write([uint32]1)    # size, icon, normal window
$w.Write((New-Object byte[] 12))    # no hot key, reserved
# The program as a list of places: This PC, C:, folders, file. Names only, no dates or sizes. Explorer wants one, though it goes
# by %SystemRoot% below.
$items = @(, ([byte[]](0x1F, 0x50) + ([guid]'20D04FE0-3AEA-1069-A2D8-08002B30309D').ToByteArray()))
$items += , ([byte[]](0x2F) + [Text.Encoding]::ASCII.GetBytes('C:\') + (New-Object byte[] 19))
foreach ($n in 'Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe') {
    $file = $n -like '*.exe'
    $b = [byte[]]($(if ($file) { 0x32 } else { 0x31 }), 0) + (New-Object byte[] 8) + [byte[]]($(if ($file) { 0x20 } else { 0x10 }), 0) + [Text.Encoding]::ASCII.GetBytes($n) + [byte[]](0)
    if ($b.Length % 2) { $b += [byte]0 }
    $items += , ([byte[]]$b)
}
$size = 2; foreach ($i in $items) { $size += 2 + $i.Length }
$w.Write([uint16]$size)
foreach ($i in $items) { $w.Write([uint16]($i.Length + 2)); $w.Write([byte[]]$i) }
$w.Write([uint16]0)
foreach ($t in 'Slurp: grab the links on a web page', $arguments) { $w.Write([uint16]$t.Length); $w.Write([Text.Encoding]::Unicode.GetBytes($t)) }
# Where the program is, with %SystemRoot% filled in by the PC it runs on
$w.Write([uint32]0x314); $w.Write([uint32]2684354561)
$a = New-Object byte[] 260; [void][Text.Encoding]::ASCII.GetBytes($target, 0, $target.Length, $a, 0); $w.Write($a)
$u = New-Object byte[] 520; [void][Text.Encoding]::Unicode.GetBytes($target, 0, $target.Length, $u, 0); $w.Write($u)
$w.Write([uint32]0)
[IO.File]::WriteAllBytes($Path, $ms.ToArray())
