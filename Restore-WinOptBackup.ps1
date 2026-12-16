#Requires -Version 5.1
<#
.SYNOPSIS
    Universal Rollback Script for WinOptToolkit
.DESCRIPTION
    Automatically finds the latest backup under %USERPROFILE%\.winopt-backups\ (or uses -BackupDir)
    and restores registry keys, service StartTypes, active power plan, memory/NTFS flags,
    and physical NIC driver properties.
#>
[CmdletBinding()]
param(
    [string]$BackupDir,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

if (-not $DryRun -and -not (Test-IsAdmin)) {
    Write-Error "Administrator privileges are required to restore backups."
    exit 1
}

if (-not $BackupDir) {
    $base = Join-Path $env:USERPROFILE '.winopt-backups'
    if (Test-Path -LiteralPath $base) {
        $latest = Get-ChildItem -LiteralPath $base -Directory | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($latest) { $BackupDir = $latest.FullName }
    }
}

if (-not $BackupDir -or -not (Test-Path -LiteralPath $BackupDir)) {
    Write-Error "Backup directory not found. Pass -BackupDir explicitly."
    exit 1
}

Write-Host "[ROLLBACK] Restoring from: $BackupDir (DryRun=$DryRun)" -ForegroundColor Yellow

# 1. Restore Hardware & OS Registry Exports
$hwBak = Join-Path $BackupDir 'hardware'
if (Test-Path -LiteralPath $hwBak) {
    Get-ChildItem -LiteralPath $hwBak -Filter '*.reg' -File | ForEach-Object {
        if ($DryRun) { Write-Host "  [DryRun] reg import $($_.FullName)" }
        else { reg import $_.FullName 2>&1 | Out-Null; Write-Host "  [OK] Imported $($_.Name)" -ForegroundColor Green }
    }

    # Restore previous power scheme
    $psTxt = Join-Path $hwBak 'active_power_scheme.txt'
    if (Test-Path -LiteralPath $psTxt) {
        $raw = Get-Content -LiteralPath $psTxt -Raw
        $m = [regex]::Match($raw, '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})')
        if ($m.Success) {
            $prevGuid = $m.Groups[1].Value
            if ($DryRun) { Write-Host "  [DryRun] powercfg /setactive $prevGuid" }
            else { powercfg /setactive $prevGuid 2>&1 | Out-Null; Write-Host "  [OK] Restored power plan: $prevGuid" -ForegroundColor Green }
        }
    }

    # Restore OS flags (MemoryCompression, DisableLastAccess, MemoryUsage)
    $flagsFile = Join-Path $hwBak 'os_flags_before.json'
    if (Test-Path -LiteralPath $flagsFile) {
        $flags = Get-Content -LiteralPath $flagsFile -Raw | ConvertFrom-Json
        if ($flags.MemoryCompression -eq $true) {
            if ($DryRun) { Write-Host "  [DryRun] Enable-MMAgent -MemoryCompression" }
            else { Enable-MMAgent -MemoryCompression -ErrorAction SilentlyContinue; Write-Host "  [OK] Re-enabled MemoryCompression" -ForegroundColor Green }
        }
        if ($null -ne $flags.MemoryUsage) {
            if ($DryRun) { Write-Host "  [DryRun] fsutil behavior set memoryusage $($flags.MemoryUsage)" }
            else { fsutil behavior set memoryusage $flags.MemoryUsage | Out-Null }
        }
        if ($DryRun) { Write-Host "  [DryRun] fsutil behavior set disablelastaccess 2" }
        else { fsutil behavior set disablelastaccess 2 | Out-Null }
    }

    # Restore services
    $svcCsv = Join-Path $hwBak 'services_before.csv'
    if (Test-Path -LiteralPath $svcCsv) {
        Import-Csv -Path $svcCsv | ForEach-Object {
            if ($DryRun) {
                Write-Host "  [DryRun] Service $($_.Name) -> $($_.StartType) ($($_.Status))"
            } else {
                Set-Service -Name $_.Name -StartupType $_.StartType -ErrorAction SilentlyContinue
                if ($_.Status -eq 'Running') { Start-Service -Name $_.Name -ErrorAction SilentlyContinue }
                Write-Host "  [OK] Restored service $($_.Name) -> $($_.StartType)" -ForegroundColor Green
            }
        }
    }
}

# 2. Restore Network Stack & Physical NIC Driver Properties
$netBak = Join-Path $BackupDir 'network'
if (Test-Path -LiteralPath $netBak) {
    Get-ChildItem -LiteralPath $netBak -Filter '*.reg' -File | ForEach-Object {
        if ($DryRun) { Write-Host "  [DryRun] reg import $($_.FullName)" }
        else { reg import $_.FullName 2>&1 | Out-Null; Write-Host "  [OK] Imported $($_.Name)" -ForegroundColor Green }
    }
    if (-not $DryRun) {
        netsh int tcp set global timestamps=allowed | Out-Null
        foreach ($tpl in @('Internet','Datacenter','Compat')) {
            netsh int tcp set supplemental template=$tpl congestionprovider=cubic 2>&1 | Out-Null
        }
    }
    $nicCsv = Join-Path $netBak 'nic_props_before.csv'
    if (Test-Path -LiteralPath $nicCsv) {
        $rows = @(Import-Csv -Path $nicCsv)
        $restarted = New-Object System.Collections.Generic.HashSet[string]
        foreach ($r in $rows) {
            if (-not $r.RegistryKeyword -or $r.RegistryValue -eq '') { continue }
            $cur = Get-NetAdapterAdvancedProperty -Name $r.AdapterName -RegistryKeyword $r.RegistryKeyword -ErrorAction SilentlyContinue
            if ($cur -and ($cur.RegistryValue -join ',') -ne $r.RegistryValue) {
                if ($DryRun) {
                    Write-Host "  [DryRun] $($r.AdapterName) [$($r.RegistryKeyword)] -> $($r.RegistryValue)"
                } else {
                    try {
                        Set-NetAdapterAdvancedProperty -Name $r.AdapterName -RegistryKeyword $r.RegistryKeyword -RegistryValue $r.RegistryValue -NoRestart -ErrorAction Stop
                        [void]$restarted.Add($r.AdapterName)
                    } catch {}
                }
            }
        }
        if (-not $DryRun -and $restarted.Count -gt 0) {
            foreach ($n in $restarted) { Restart-NetAdapter -Name $n -ErrorAction SilentlyContinue }
            Write-Host "  [OK] Restored & refreshed NIC(s): $($restarted -join ', ')" -ForegroundColor Green
        }
    }
}

Write-Host "[ROLLBACK] Finished. Restart Windows to complete restoration." -ForegroundColor Yellow
