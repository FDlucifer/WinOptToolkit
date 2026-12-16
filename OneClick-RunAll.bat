@echo off
chcp 65001 >nul
setlocal EnableExtensions

:: One-Click Auto-Elevated Full Execution (Zero Menus / Zero Extra Keystrokes)
:: Double-click -> Click "Yes" on UAC -> Automatically runs:
::   1. Hardware-Adaptive Extreme Optimization (+ Pagefile bloat guard)
::   2. Cross-Vendor Network Stack + QoS + High-Concurrency + Physical NIC Low-Latency
::   3. Reparse-Point-Safe C-Drive Cleanup + DISM WinSxS Cleanup
::   4. Full Automatic Backup & Execution Log in %USERPROFILE%\.winopt-backups\

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo [WinOptToolkit] Requesting Administrator privileges...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

cd /d "%~dp0"
echo ====================================================================
echo   WinOptToolkit - One-Click Auto-Elevated Extreme Optimize ^& Clean
echo   Running all stages automatically... (Safe backup enabled)
echo ====================================================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-WinOptToolkit.ps1" -Mode Full -TunePagefile -NoAutoElevate

echo.
echo ====================================================================
echo   All operations finished!
echo   Reboot once to activate kernel-level changes (HAGS/Memory/Pagefile).
echo ====================================================================
set /p "REBOOT_NOW=Reboot now? [y/N]: "
if /i "%REBOOT_NOW%"=="Y" (
    shutdown /r /t 5 /c "WinOptToolkit: Rebooting to apply kernel optimizations."
) else (
    pause
)
