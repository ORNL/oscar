@echo off
setlocal EnableExtensions DisableDelayedExpansion

set "INST_DIR=%~dp0"
set "INST_PS1=%INST_DIR%oscar-installer-win.ps1"

echo Starting OSCAR Guided Installer...
powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%INST_PS1%" %*
if errorlevel 1 (
    echo.
    echo OSCAR Guided Installer exited with code %errorlevel%.
    pause
)
exit /b %errorlevel%
