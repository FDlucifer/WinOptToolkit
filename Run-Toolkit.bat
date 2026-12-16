@echo off
chcp 65001 >nul
setlocal EnableExtensions

:: Auto-elevate to Administrator via UAC
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Requesting Administrator privileges...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

cd /d "%~dp0"

:MENU
cls
echo ====================================================================
echo   WinOptToolkit - Portable Windows 10/11 Extreme Optimizer ^& Cleaner
echo ====================================================================
echo   [1] Full Run      : Hardware + Network + Safe C-Drive Clean + DISM
echo   [2] Optimize Only : Hardware + Network (no C-Drive Clean)
echo   [3] Net Safe Only : Hardware + Network (Skip NIC 3s blink)
echo   [4] Clean Only    : Top Space Scan + Safe C-Drive Clean + DISM
echo   [5] DryRun Preview: Safe Read-Only Audit (Zero Changes)
echo   [6] Rollback      : Restore Latest Backup
echo   [0] Exit
echo ====================================================================
set /p "CHOICE=Select option [0-6]: "

if "%CHOICE%"=="1" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-WinOptToolkit.ps1" -Mode Full -TunePagefile
    goto DONE
)
if "%CHOICE%"=="2" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-WinOptToolkit.ps1" -Mode OptimizeOnly -TunePagefile
    goto DONE
)
if "%CHOICE%"=="3" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-WinOptToolkit.ps1" -Mode OptimizeOnly -SkipNicDriverTweaks
    goto DONE
)
if "%CHOICE%"=="4" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-WinOptToolkit.ps1" -Mode CleanOnly -ScanTopHogs
    goto DONE
)
if "%CHOICE%"=="5" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Invoke-WinOptToolkit.ps1" -Mode Full -DryRun -ScanTopHogs -TunePagefile
    goto DONE
)
if "%CHOICE%"=="6" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Restore-WinOptBackup.ps1"
    goto DONE
)
if "%CHOICE%"=="0" exit /b 0
goto MENU

:DONE
echo.
pause
goto MENU
