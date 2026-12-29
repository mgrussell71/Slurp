@echo off
rem Slurp launcher. No admin rights needed.
rem   Start.cmd              opens the app in a window of its own (Edge)
rem   Start.cmd -BrowserTab  opens it in your default browser instead
rem   Start.cmd -NoBrowser   starts the app server and prints its link
rem   Start.cmd -CheckUpdate lists what is new on GitHub; -Update installs it
setlocal
set "PSEXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "PSEXE=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
rem Started from a PowerShell 7 terminal, its module path breaks Windows PowerShell 5.1.
set "PSModulePath="
rem One line, because an update replaces this file while it runs.
"%PSEXE%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0app\Launch.ps1" %* || pause & exit /b
