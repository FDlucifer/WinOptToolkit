#Requires -Version 5.1
<#
.SYNOPSIS
    Universal Windows 10/11 Extreme Performance & C-Drive Cleanup Toolkit (Main Entry Point)
.DESCRIPTION
    Orchestrates hardware-adaptive performance tuning, cross-vendor low-latency network
    optimization, and reparse-point-safe C-drive cleanup with automatic UAC self-elevation,
    automatic timestamped backups, and full transcript logging.
.EXAMPLE
    # One-click full run (auto-elevates via UAC if not Admin):
    .\Invoke-WinOptToolkit.ps1
.EXAMPLE
    # Full preview (makes zero changes, no elevation needed):
    .\Invoke-WinOptToolkit.ps1 -DryRun -ScanTopHogs
#>
[CmdletBinding()]
param(
    [ValidateSet('Full', 'OptimizeOnly', 'HardwareOnly', 'NetworkOnly', 'CleanOnly')]
    [string]$Mode = 'Full',
    [switch]$DryRun,
    [switch]$ScanTopHogs,
    [switch]$TunePagefile,
    [switch]$ForceUltimateOnX3D,
    [switch]$SkipNicDriverTweaks,
    [switch]$SkipDism,
    [switch]$SkipServices,
    [switch]$SkipVisualTweaks,
    [switch]$SkipDevCaches,
    [switch]$NoAutoElevate,
    [switch]$PauseOnExit
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Built-in automatic UAC self-elevation when launched without Admin (unless -DryRun or -NoAutoElevate)
if (-not $DryRun -and -not $NoAutoElevate -and -not (Test-IsAdmin)) {
    Write-Host "[WIN-OPT] Requesting Administrator privileges via UAC..." -ForegroundColor Yellow
    $argList = New-Object System.Collections.Generic.List[string]
    $argList.Add('-NoProfile')
    $argList.Add('-ExecutionPolicy')
    $argList.Add('Bypass')
    $argList.Add('-File')
    $argList.Add("`"$($MyInvocation.MyCommand.Path)`"")
    $argList.Add('-Mode')
    $argList.Add($Mode)
    foreach ($swName in @('ScanTopHogs','TunePagefile','ForceUltimateOnX3D','SkipNicDriverTweaks','SkipDism','SkipServices','SkipVisualTweaks','SkipDevCaches','PauseOnExit')) {
        if ($PSBoundParameters.ContainsKey($swName) -and $PSBoundParameters[$swName]) {
            $argList.Add("-$swName")
        }
    }
    $argList.Add('-NoAutoElevate')
    try {
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList ($argList -join ' ') -Verb RunAs -Wait -PassThru
        exit $proc.ExitCode
    } catch {
        Write-Error "UAC elevation cancelled or failed: $($_.Exception.Message)"
        exit 1
    }
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$backupDir = Join-Path $env:USERPROFILE ".winopt-backups\$env:COMPUTERNAME-$stamp"
$transcriptStarted = $false
if (-not $DryRun) {
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
    try {
        Start-Transcript -Path (Join-Path $backupDir 'run.log') -Force | Out-Null
        $transcriptStarted = $true
    } catch {}
}

Write-Host "=================================================================" -ForegroundColor Red
Write-Host "  WIN-OPT UNIVERSAL TOOLKIT (Hardware + Network + Safe C-Clean)" -ForegroundColor White
Write-Host "  Mode=$Mode | DryRun=$DryRun | Admin=$(Test-IsAdmin) | Host=$env:COMPUTERNAME" -ForegroundColor DarkRed
Write-Host "=================================================================" -ForegroundColor Red

if (-not $DryRun -and -not (Test-IsAdmin)) {
    Write-Warning "Not running as Administrator! Hardware/Network/SystemTemp/DISM steps require elevation."
    if ($Mode -ne 'CleanOnly') {
        if ($transcriptStarted) { Stop-Transcript | Out-Null }
        exit 1
    }
}

if (-not $DryRun) {
    Write-Host "Backup & log directory: $backupDir" -ForegroundColor Yellow
}

$sw = [System.Diagnostics.Stopwatch]::StartNew()

if ($Mode -in @('Full', 'OptimizeOnly', 'HardwareOnly')) {
    & (Join-Path $root 'Optimize-SystemHardware.ps1') `
        -BackupDir $backupDir `
        -DryRun:$DryRun `
        -ForceUltimateOnX3D:$ForceUltimateOnX3D `
        -TunePagefile:$TunePagefile `
        -SkipVisualTweaks:$SkipVisualTweaks `
        -SkipServices:$SkipServices
}

if ($Mode -in @('Full', 'OptimizeOnly', 'NetworkOnly')) {
    & (Join-Path $root 'Optimize-NetworkStack.ps1') `
        -BackupDir $backupDir `
        -DryRun:$DryRun `
        -SkipNicDriverTweaks:$SkipNicDriverTweaks
}

if ($Mode -in @('Full', 'CleanOnly')) {
    & (Join-Path $root 'Clean-CDrive.ps1') `
        -DryRun:$DryRun `
        -ScanTopHogs:$ScanTopHogs `
        -SkipDism:$SkipDism `
        -SkipDevCaches:$SkipDevCaches
}

$sw.Stop()
Write-Host "`n=================================================================" -ForegroundColor Green
Write-Host ("  Completed Mode={0} (DryRun={1}) in {2:N1}s" -f $Mode, $DryRun, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
if (-not $DryRun) {
    Write-Host "  Backup & Log : $backupDir" -ForegroundColor Yellow
    Write-Host "  Rollback cmd : .\Restore-WinOptBackup.ps1 -BackupDir `"$backupDir`"" -ForegroundColor Yellow
    Write-Host "  Next step    : Restart Windows so HAGS, memory/NTFS & pagefile settings take full effect." -ForegroundColor Cyan
}
Write-Host "=================================================================" -ForegroundColor Green

if ($transcriptStarted) { Stop-Transcript | Out-Null }
if ($PauseOnExit) {
    Read-Host "Press Enter to exit"
}
