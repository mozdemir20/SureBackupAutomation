@echo off
rem SureBackupAutomation dashboard launcher.
rem
rem Starts Start-SbaServer.ps1 hidden; the server opens the browser itself once
rem the listener is up (config.json server.autoOpen).
rem
rem PowerShell 7 is REQUIRED, not preferred, and this is the one place that
rem cannot be enforced in PowerShell itself:
rem   - Veeam.Backup.PowerShell 13 declares PowerShellVersion 7.0, so the
rem     SureBackup cmdlets simply refuse to load under 5.1.
rem   - Invoke-RestMethod on 5.1 cannot complete a TLS handshake with the VBR
rem     REST service on port 9419 ("The underlying connection was closed").
rem   - The vendored e_sqlite3.dll is 64-bit native, so a 32-bit host cannot
rem     open the database at all (BadImageFormat, HRESULT 0x8007000B).
rem
rem ProgramW6432 always resolves to the real "C:\Program Files" regardless of
rem the caller's bitness; bare %ProgramFiles% redirects to "Program Files (x86)"
rem when a 32-bit process (such as an Inno Setup shortcut) launches us.

setlocal
set "SCRIPT_DIR=%~dp0"

set "PWSH=%ProgramW6432%\PowerShell\7\pwsh.exe"
if not exist "%PWSH%" set "PWSH=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not exist "%PWSH%" set "PWSH=C:\Program Files\PowerShell\7\pwsh.exe"

if not exist "%PWSH%" (
    echo.
    echo   PowerShell 7 was not found.
    echo.
    echo   SureBackupAutomation requires it: the Veeam SureBackup cmdlets refuse
    echo   to load under Windows PowerShell 5.1, and the VBR REST API cannot be
    echo   reached from it either.
    echo.
    echo   Install it from https://aka.ms/powershell and start this again.
    echo.
    pause
    exit /b 2
)

start "" "%PWSH%" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SCRIPT_DIR%..\Start-SbaServer.ps1" %*
exit /b 0
