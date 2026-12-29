# Slurp launcher for PCs where .cmd files are blocked. The same as Start.cmd, with the same options:
#   -BrowserTab, -NoBrowser, -CheckUpdate, -Update
# Right-click it and choose Run with PowerShell, or type: powershell -ExecutionPolicy Bypass -File .\Start.ps1
# No admin rights needed. Keep this file ASCII-only.
$exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$native = Join-Path $env:SystemRoot 'Sysnative\WindowsPowerShell\v1.0\powershell.exe'
if (Test-Path -LiteralPath $native) { $exe = $native }
# Started from PowerShell 7, its module path breaks Windows PowerShell 5.1
$old = $env:PSModulePath
$env:PSModulePath = $null
try { & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'app\Launch.ps1') @args }
finally { $env:PSModulePath = $old }
if ($LASTEXITCODE) { $code = $LASTEXITCODE; try { $null = Read-Host 'Press Enter to close' } catch { }; exit $code }
