@echo off
setlocal EnableExtensions DisableDelayedExpansion

set "OSCAR_SETUP=%~dp0oscar-setup.ps1"
set "OSCAR_CTL=%~dp0bin\oscar-ctl-windows-amd64.exe"
set "OSCAR_LAUNCHER=%~f0"
set "OSCAR_DIRECTORY=%~dp0"

if /I "%~1"=="--menu" goto menu
if not "%~1"=="" goto command

rem A no-argument launch is the administrator-friendly, double-click path.
rem Relaunch once with UAC elevation so init/start/stop/upgrade work from the menu.
net session >nul 2>&1
if errorlevel 1 (
    echo Requesting administrator permission for OSCAR administration...
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -Command ^
        "Start-Process -FilePath $env:OSCAR_LAUNCHER -ArgumentList '--menu' -WorkingDirectory $env:OSCAR_DIRECTORY -Verb RunAs" ^
        2>nul
    if errorlevel 1 (
        echo OSCAR could not obtain administrator permission.
        pause
        exit /b 1
    )
    exit /b 0
)
goto menu

:command
call :dispatch %*
exit /b %errorlevel%

:dispatch
if /I "%~1"=="create-autoinstall-usb" goto autoinstall_usb
if not "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" if exist "%OSCAR_CTL%" (
    if /I "%~1"=="version" goto run_oscar_ctl
    if /I "%~1"=="verify-bundle" goto run_oscar_ctl
    if /I "%~1"=="verify-signature" goto run_oscar_ctl
    if /I "%~1"=="tls-ensure" goto run_oscar_ctl
    if /I "%~1"=="tls-inspect" goto run_oscar_ctl
    if /I "%~1"=="locales" goto run_oscar_ctl
    if /I "%~1"=="image" goto run_oscar_ctl
    if /I "%~1"=="internal-exec" goto run_oscar_ctl
    if /I "%~1"=="refresh-tls" goto run_oscar_ctl
    if /I "%~1"=="check" goto run_oscar_ctl
    if /I "%~1"=="logs" goto run_oscar_ctl
    if /I "%~1"=="site-reference" goto run_oscar_ctl
    if /I "%~1"=="reset-admin-password" goto run_oscar_ctl
    if /I "%~1"=="status" goto run_oscar_ctl
    if /I "%~1"=="stop" goto run_oscar_ctl
    if /I "%~1"=="support-bundle" goto run_oscar_ctl
    if "%OSCAR_USE_GO_CTL%"=="1" goto run_oscar_ctl
)
if /I "%~1"=="remote-access" goto remote_access
if /I "%~1"=="rpm-proxy" goto rpm_proxy
if /I "%~1"=="usb-backup" goto usb_backup
if /I "%~1"=="continual-backup" goto usb_backup
if /I "%~1"=="sandbox" goto training_sandbox
if /I "%~1"=="training-sandbox" goto training_sandbox
if /I "%~1"=="update" goto system_update
if /I "%~1"=="self-update" goto system_update
if /I "%~1"=="ups" goto ups_monitor
if /I "%~1"=="host-health" goto host_health
if /I "%~1"=="host-admin" goto host_admin
if /I "%~1"=="maintenance-gui" goto maintenance_gui
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%OSCAR_SETUP%" %*
exit /b %errorlevel%

:run_oscar_ctl
set "OSCAR_RELEASE_DIR=%OSCAR_DIRECTORY%"
"%OSCAR_CTL%" %*
exit /b %errorlevel%

:autoinstall_usb
if "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" (
    echo ERROR: Legacy create-autoinstall-usb scripts have been retired. Run without OSCAR_USE_LEGACY_SCRIPTS=1 ^(uses oscar-ctl image^) or use the native OSCAR Installer ^& Imager app. >&2
    exit /b 1
)
if not exist "%OSCAR_CTL%" (
    echo ERROR: oscar-ctl binary not found at "%OSCAR_CTL%". Use the native OSCAR Installer ^& Imager app or a packaged OSCAR release bundle. >&2
    exit /b 1
)
set "OSCAR_RELEASE_DIR=%OSCAR_DIRECTORY%"
"%OSCAR_CTL%" %*
exit /b %errorlevel%

:remote_access
if not "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" if exist "%OSCAR_CTL%" goto run_oscar_ctl
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-remote-access.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-remote-access.ps1" %%B
)
exit /b %errorlevel%

:rpm_proxy
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-rpm-proxy.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-rpm-proxy.ps1" %%B
)
exit /b %errorlevel%

:usb_backup
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-usb-backup.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-usb-backup.ps1" %%B
)
exit /b %errorlevel%

:training_sandbox
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-sandbox.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-sandbox.ps1" %%B
)
exit /b %errorlevel%

:system_update
if not "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" if exist "%OSCAR_CTL%" (
    if /I "%~2"=="check" goto run_oscar_ctl
    if /I "%~2"=="apply" goto run_oscar_ctl
    if /I "%~2"=="upgrade" goto run_oscar_ctl
    if /I "%~2"=="channel" goto run_oscar_ctl
    if /I "%~2"=="status" goto run_oscar_ctl
    if /I "%~2"=="poll-bridge" goto run_oscar_ctl
    if /I "%~2"=="run-once" goto run_oscar_ctl
    if /I "%~2"=="write-completed-status" goto run_oscar_ctl
    if /I "%~2"=="prune-after-upgrade" goto run_oscar_ctl
)
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-update.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-update.ps1" %%B
)
exit /b %errorlevel%

:ups_monitor
if not "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" if exist "%OSCAR_CTL%" (
    if "%~2"=="" goto run_oscar_ctl
    if /I "%~2"=="status" goto run_oscar_ctl
    if /I "%~2"=="simulate" goto run_oscar_ctl
    if /I "%~2"=="poll" goto run_oscar_ctl
    if /I "%~2"=="shutdown" goto run_oscar_ctl
)
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-ups.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-ups.ps1" %%B
)
exit /b %errorlevel%

:host_health
if not "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" if exist "%OSCAR_CTL%" (
    if "%~2"=="" goto run_oscar_ctl
    if /I "%~2"=="snapshot" goto run_oscar_ctl
    if /I "%~2"=="status" goto run_oscar_ctl
)
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-host-health.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-host-health.ps1" %%B
)
exit /b %errorlevel%

:host_admin
if not "%OSCAR_USE_LEGACY_SCRIPTS%"=="1" if exist "%OSCAR_CTL%" (
    if /I "%~2"=="status" goto run_oscar_ctl
    if /I "%~2"=="process-once" goto run_oscar_ctl
    if /I "%~2"=="heartbeat" goto run_oscar_ctl
    if /I "%~2"=="agent-watch" goto run_oscar_ctl
)
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-host-admin.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0oscar-host-admin.ps1" %%B
)
exit /b %errorlevel%

:maintenance_gui
if "%~2"=="" (
    powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0oscar-maintenance-gui.ps1"
    exit /b %errorlevel%
)
set "OSCAR_SUBARGS=%*"
for /f "tokens=1* delims= " %%A in ("%OSCAR_SUBARGS%") do (
    powershell.exe -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0oscar-maintenance-gui.ps1" %%B
)
exit /b %errorlevel%

:menu
title OSCAR Administration
cd /d "%~dp0"

:menu_loop
cls
echo OSCAR Administration
echo ====================
echo.
echo Enter a command and any options. Examples:
echo   create-autoinstall-usb
echo   create-autoinstall-usb -ListDrives
echo   init
echo   init -Hostname oscar.local -Port 443
echo   init -Hostname oscar.local -Runtime wsl-native
echo   init -Hostname oscar.local -TlsSan oscar-site.example.org
echo   refresh-tls
echo   refresh-tls -RotateKey
echo   reset-admin-password
echo   start
echo   stop
echo   restart
echo   status
echo   logs -Service oscar -Tail 200
echo   logs -Service postgres -Follow
echo   support-bundle
echo   site-reference [-Format html^|json] [-Lang en] [-Destination PATH]
echo   check
echo   host-check
echo   prepare-host
echo   verify
echo   upgrade
echo   update check
echo   update apply
echo   backup
echo   backup-verify -BackupId BACKUP_ID
echo   restore -BackupId BACKUP_ID -Confirm BACKUP_ID
echo   usb-backup list-drives
echo   usb-backup prepare-drive -DriveLetter R -Mode continual
echo   usb-backup mode continual
echo   usb-backup mode occasional
echo   usb-backup sync
echo   usb-backup eject
echo   usb-backup attach
echo   usb-backup status
echo   usb-backup restore -From R:\ -BackupKey FILE -Confirm RESTORE
echo   sandbox start
echo   sandbox status
echo   sandbox stop
echo   rpm-proxy configure -FromCsv lanes.csv -Mode port-map -Start
echo   rpm-proxy status
echo   rpm-proxy stop
echo   ups configure -Driver auto -MinBatteryPct 20 -MinRuntimeSeconds 300
echo   ups status
echo   ups shutdown -DryRun
echo   host-health snapshot
echo   host-health status
echo   archive shard-legacy-buckets -DryRun
echo   (Headless WSL 2 runtime cutover: .\oscar-migrate-wsl.ps1 -Mode plan^|migrate^|status)
echo   maintenance-gui
echo   host-health install
echo   host-admin status
echo   host-admin install-agent
echo   archive status
echo   archive verify
echo   archive hold list
echo   archive hold create -StoreKey KEY -IdScope INT -Generation UUID -Reason "legal hold"
echo   archive hold release -HoldId UUID
echo   archive dry-run -StoreKey KEY -IdScope INT -Before 2026-01-01T00:00:00Z
echo   archive purge -StoreKey KEY -IdScope INT -Plan UUID -Token TOKEN
echo   help
echo.
echo Enter exit to close this window.
echo.
set "OSCAR_INPUT="
set /p "OSCAR_INPUT=oscar> "
if not defined OSCAR_INPUT goto menu_loop
if /I "%OSCAR_INPUT%"=="exit" exit /b 0
if /I "%OSCAR_INPUT%"=="quit" exit /b 0

echo.
call :dispatch %OSCAR_INPUT%
set "OSCAR_RESULT=%errorlevel%"
echo.
if not "%OSCAR_RESULT%"=="0" echo Command failed with exit code %OSCAR_RESULT%.
pause
goto menu_loop
