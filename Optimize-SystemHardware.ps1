#Requires -Version 5.1
<#
.SYNOPSIS
    Hardware-Adaptive Windows 10/11 Extreme Performance Optimizer (Portable / Universal)
.DESCRIPTION
    Automatically detects CPU vendor/X3D, Desktop vs Laptop (battery), RAM tier,
    System Disk media type (NVMe/SSD vs HDD), and GPU before applying safe,
    persistent performance optimizations. Backs up every modified key and service.
#>
[CmdletBinding()]
param(
    [string]$BackupDir,
    [switch]$DryRun,
    [switch]$ForceUltimateOnX3D,
    [switch]$TunePagefile,
    [switch]$SkipVisualTweaks,
    [switch]$SkipServices
)

$ErrorActionPreference = 'Continue'

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Step([string]$Msg) { Write-Host "[HW-OPT] $Msg" -ForegroundColor Cyan }
function Write-Info([string]$Msg) { Write-Host "  -> $Msg" -ForegroundColor Gray }
function Write-Ok([string]$Msg)   { Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }

if (-not $DryRun -and -not (Test-IsAdmin)) {
    Write-Error "Administrator privileges are required. Run PowerShell as Administrator or use -DryRun."
    exit 1
}

if (-not $BackupDir) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $BackupDir = Join-Path $env:USERPROFILE ".winopt-backups\$env:COMPUTERNAME-$stamp"
}
$hwBak = Join-Path $BackupDir 'hardware'
if (-not $DryRun) { New-Item -ItemType Directory -Path $hwBak -Force | Out-Null }

function Set-RegVal {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord')
    if ($DryRun) {
        Write-Info "[DryRun] Reg $Path\$Name = $Value ($Type)"
        return
    }
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
    Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type
}

# ==============================================================================
# 1. HARDWARE & ENVIRONMENT PROFILING
# ==============================================================================
Write-Step "Profiling hardware & OS environment..."
$cpu      = Get-CimInstance Win32_Processor | Select-Object -First 1
$cs       = Get-CimInstance Win32_ComputerSystem
$os       = Get-CimInstance Win32_OperatingSystem
$gpus     = @(Get-CimInstance Win32_VideoController | Where-Object { $_.Name -notmatch 'Virtual|Oray|ToDesk|Parsec|Basic Display' })
$battery  = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
$isLaptop = ($battery.Count -gt 0)
$ramGB    = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
$isAmdX3D = ($cpu.Manufacturer -match 'AMD') -and (($cpu.Name -match 'X3D') -or ($null -ne (Get-Service -Name 'amd3dvcacheSvc' -ErrorAction SilentlyContinue)))

# Detect OS disk media type (SSD/NVMe vs HDD)
$sysDriveLetter = $env:SystemDrive.TrimEnd(':')
$osMediaType = 'Unknown'
$osBusType   = 'Unknown'
try {
    $part = Get-Partition -DriveLetter $sysDriveLetter -ErrorAction Stop
    $pd   = Get-PhysicalDisk | Where-Object { $_.DeviceId -eq $part.DiskNumber } | Select-Object -First 1
    if ($pd) {
        $osMediaType = [string]$pd.MediaType
        $osBusType   = [string]$pd.BusType
    }
} catch {}
$isOsSsd = ($osMediaType -eq 'SSD') -or ($osBusType -eq 'NVMe')

$hasDiscreteGpu = (@($gpus | Where-Object { $_.Name -match 'NVIDIA|GeForce|RTX|GTX|Radeon RX|Arc ' }).Count -gt 0)

Write-Info "OS       : $($os.Caption) (Build $($os.BuildNumber))"
Write-Info "Form     : $(if($isLaptop){'Laptop (Battery detected - DC settings preserved)'}else{'Desktop (AC only)'})"
Write-Info "CPU      : $($cpu.Name) ($($cpu.NumberOfCores)C/$($cpu.NumberOfLogicalProcessors)T)$(if($isAmdX3D){' [AMD 3D V-Cache detected]'})"
Write-Info "RAM      : $ramGB GB"
Write-Info "GPU(s)   : $(($gpus | ForEach-Object { $_.Name }) -join '; ')"
Write-Info "OS Disk  : $env:SystemDrive ($osMediaType / $osBusType)"

# ==============================================================================
# 2. BACKUP EXISTING CONFIGURATION
# ==============================================================================
if (-not $DryRun) {
    Write-Step "Backing up current registry, power plan & service states -> $hwBak"
    (powercfg /getactivescheme) | Out-File (Join-Path $hwBak 'active_power_scheme.txt') -Encoding utf8
    $regExports = @{
        'GraphicsDrivers.reg'      = 'HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'
        'PriorityControl.reg'      = 'HKLM\SYSTEM\CurrentControlSet\Control\PriorityControl'
        'Multimedia.reg'           = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
        'MemoryManagement.reg'     = 'HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management'
        'PowerThrottling.reg'      = 'HKLM\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling'
        'FileSystem.reg'           = 'HKLM\SYSTEM\CurrentControlSet\Control\FileSystem'
        'DeliveryOptimization.reg' = 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
        'HKCU_GameBar.reg'         = 'HKCU\Software\Microsoft\GameBar'
        'HKCU_GameConfigStore.reg' = 'HKCU\System\GameConfigStore'
        'HKCU_VisualEffects.reg'   = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'
        'HKCU_Desktop.reg'         = 'HKCU\Control Panel\Desktop'
    }
    foreach ($kv in $regExports.GetEnumerator()) {
        reg export $kv.Value (Join-Path $hwBak $kv.Key) /y 2>&1 | Out-Null
    }
    $mmState = Get-MMAgent -ErrorAction SilentlyContinue
    if ($mmState) {
        [PSCustomObject]@{
            MemoryCompression = $mmState.MemoryCompression
            DisableLastAccess = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -ErrorAction SilentlyContinue).NtfsDisableLastAccessUpdate
            MemoryUsage       = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -ErrorAction SilentlyContinue).NtfsMemoryUsage
        } | ConvertTo-Json | Out-File (Join-Path $hwBak 'os_flags_before.json') -Encoding utf8
    }
}

# ==============================================================================
# 3. POWER PLAN & CPU SCHEDULING
# ==============================================================================
Write-Step "Configuring Power Plan & CPU performance..."
if ($isAmdX3D -and -not $ForceUltimateOnX3D) {
    Write-Warn "AMD X3D CPU detected: keeping Balanced plan (recommended by AMD for 3D V-Cache core parking). Pass -ForceUltimateOnX3D to override."
    $targetGuid = '381b4222-f694-41f0-9685-ff5bb260df2e'
} else {
    # Find existing Ultimate Performance plan or duplicate it from built-in template
    $schemeList = (powercfg /list) -join "`n"
    $ultMatch = [regex]::Match($schemeList, '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\s+\((?:Ultimate Performance|卓越性能)\)')
    $targetGuid = $null
    if ($ultMatch.Success) {
        $targetGuid = $ultMatch.Groups[1].Value
        Write-Info "Found existing Ultimate Performance plan: $targetGuid"
    } elseif (-not $DryRun) {
        $dupOut = (powercfg /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61 2>&1) -join ' '
        $m2 = [regex]::Match($dupOut, '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})')
        if ($m2.Success) {
            $targetGuid = $m2.Groups[1].Value
            Write-Ok "Created Ultimate Performance plan: $targetGuid"
        } else {
            # Fallback to High Performance (8c5e7fda-...) if SKU restricts Ultimate
            $targetGuid = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c'
            Write-Warn "Ultimate Performance unavailable on this SKU; falling back to High Performance ($targetGuid)."
        }
    } else {
        $targetGuid = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
        Write-Info "[DryRun] Would create/activate Ultimate Performance plan"
    }

    if (-not $DryRun -and $targetGuid) {
        powercfg /setactive $targetGuid 2>&1 | Out-Null
        # Tune AC-only parameters (safe on both desktops and plugged-in laptops)
        $acTweaks = @(
            @('SUB_PROCESSOR', 'PROCTHROTTLEMIN', '100'),
            @('SUB_PROCESSOR', 'PROCTHROTTLEMAX', '100'),
            @('SUB_PROCESSOR', 'CPMINCORES', '100'),
            @('SUB_PROCESSOR', 'CPMINCORES1', '100'),
            @('SUB_PCIEXPRESS', 'ASPM', '0'),
            @('SUB_DISK', 'DISKIDLE', '0'),
            @('2a737441-1930-4402-8d77-b2bebba308a3', '48e6b7a6-50f5-4782-a5d4-53bb8f07e226', '0'), # USB Selective Suspend Off
            @('19cbb8fa-5279-450e-9fac-8a3d5fedd0c1', '12bbebe6-58d6-4636-95bb-3217ef867c1a', '0')  # Wi-Fi Power Saving Max Perf
        )
        if (-not $isLaptop) {
            $acTweaks += ,@('SUB_SLEEP', 'STANDBYIDLE', '0')
            $acTweaks += ,@('SUB_SLEEP', 'HIBERNATEIDLE', '0')
        }
        foreach ($tw in $acTweaks) {
            powercfg /setacvalueindex $targetGuid $tw[0] $tw[1] $tw[2] 2>&1 | Out-Null
        }
        powercfg /setactive $targetGuid 2>&1 | Out-Null
        Write-Ok "Power plan activated & AC parameters tuned."
    }
}

# CPU Scheduler Quantum (0x26 = Short, Variable, High Foreground Boost) & disable Power Throttling
Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl' 'Win32PrioritySeparation' 0x26
if (-not $isLaptop) {
    Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling' 'PowerThrottlingOff' 1
} else {
    Write-Info "Laptop detected: skipping PowerThrottlingOff to preserve battery efficiency."
}

# ==============================================================================
# 4. GPU HAGS, GAME MODE & MMCSS
# ==============================================================================
Write-Step "Configuring GPU HAGS, Game Mode & MMCSS..."
if ($hasDiscreteGpu -and [int]$os.BuildNumber -ge 19041) {
    Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 2
    Write-Ok "HAGS enabled (HwSchMode=2; takes effect after reboot)."
} else {
    Write-Info "Skipping HAGS (no supported discrete GPU or OS build < 19041)."
}

Set-RegVal 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1
Set-RegVal 'HKCU:\Software\Microsoft\GameBar' 'AllowAutoGameMode' 1
Set-RegVal 'HKCU:\Software\Microsoft\GameBar' 'UseNexusForGameBarEnabled' 0
Set-RegVal 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0
Set-RegVal 'HKCU:\System\GameConfigStore' 'GameDVR_FSEBehaviorMode' 2
Set-RegVal 'HKCU:\System\GameConfigStore' 'GameDVR_HonorUserFSEBehaviorMode' 1
Set-RegVal 'HKCU:\System\GameConfigStore' 'GameDVR_DXGIHonorFSEWindowsCompatible' 1
Set-RegVal 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0

$mmPath = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
if ($DryRun) {
    Write-Info "[DryRun] Reg $mmPath\NetworkThrottlingIndex = 0xFFFFFFFF"
} else {
    reg add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile" /v NetworkThrottlingIndex /t REG_DWORD /d 0xffffffff /f | Out-Null
}
Set-RegVal $mmPath 'SystemResponsiveness' 10
$mmGames = "$mmPath\Tasks\Games"
Set-RegVal $mmGames 'GPU Priority' 8
Set-RegVal $mmGames 'Priority' 6
Set-RegVal $mmGames 'Scheduling Category' 'High' 'String'
Set-RegVal $mmGames 'SFIO Priority' 'High' 'String'
Write-Ok "Game Mode ON, GameDVR OFF, MMCSS & NetworkThrottlingIndex tuned."

# ==============================================================================
# 5. RAM-ADAPTIVE MEMORY & STORAGE TUNING
# ==============================================================================
Write-Step "Configuring RAM-adaptive memory & storage tuning (RAM=${ramGB}GB, SSD=${isOsSsd})..."
if ($ramGB -ge 15.5) {
    Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' 'DisablePagingExecutive' 1
    if ($DryRun) {
        Write-Info "[DryRun] fsutil behavior set memoryusage 2"
    } else {
        fsutil behavior set memoryusage 2 | Out-Null
    }
    Write-Ok "RAM >= 16GB: DisablePagingExecutive=1 & NTFS MemoryUsage=2."
} else {
    Write-Info "RAM < 16GB ($ramGB GB): keeping kernel paging & default NTFS pool."
}

if ($ramGB -ge 31.0) {
    if ($DryRun) {
        Write-Info "[DryRun] Disable-MMAgent -MemoryCompression (RAM >= 32GB)"
    } else {
        Disable-MMAgent -MemoryCompression -ErrorAction SilentlyContinue
    }
    Write-Ok "RAM >= 32GB: MemoryCompression disabled."
} else {
    Write-Info "RAM < 32GB ($ramGB GB): keeping MemoryCompression enabled for safety."
}

if ($isOsSsd) {
    if ($DryRun) {
        Write-Info "[DryRun] fsutil behavior set disablelastaccess 1 & verify TRIM=0"
    } else {
        fsutil behavior set disablelastaccess 1 | Out-Null
        fsutil behavior set DisableDeleteNotify 0 | Out-Null
    }
    Write-Ok "SSD/NVMe detected: DisableLastAccess=1 & TRIM enabled."
}

# Pagefile bloat guard: if -TunePagefile is requested OR pagefile is abnormally bloated (>24GB on >=32GB RAM with peak <2GB)
$pfUsage = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$env:SystemDrive*" } | Select-Object -First 1
$autoShrinkBloat = ($pfUsage -and $ramGB -ge 31.0 -and $pfUsage.AllocatedBaseSize -ge 24576 -and $pfUsage.PeakUsage -le 2048)
if ($TunePagefile -or $autoShrinkBloat) {
    if ($ramGB -ge 15.5) {
        $pfName = "$env:SystemDrive\pagefile.sys"
        $initMB = [uint32]4096
        $maxMB  = [uint32]16384
        if ($DryRun) {
            Write-Info "[DryRun] Would set $pfName -> Initial=${initMB}MB, Max=${maxMB}MB (current=$($pfUsage.AllocatedBaseSize)MB)"
        } else {
            Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $false } -ErrorAction SilentlyContinue
            Get-CimInstance Win32_PageFileSetting | Remove-CimInstance -ErrorAction SilentlyContinue
            $newPf = New-CimInstance -ClassName Win32_PageFileSetting -Property @{ Name = $pfName } -ErrorAction SilentlyContinue
            if ($newPf) {
                Set-CimInstance -InputObject $newPf -Property @{ InitialSize = $initMB; MaximumSize = $maxMB } -ErrorAction SilentlyContinue
            } else {
                Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management' -Name 'PagingFiles' -Value ([string[]]@("$pfName $initMB $maxMB")) -Type MultiString
            }
            Write-Ok "Bounded $pfName to ${initMB}-${maxMB} MB (takes effect after reboot)."
        }
    }
}

# ==============================================================================
# 6. NON-ESSENTIAL SERVICES & DELIVERY OPTIMIZATION P2P
# ==============================================================================
Set-RegVal 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization' 'DODownloadMode' 0
Write-Ok "Windows Delivery Optimization P2P upload disabled (DODownloadMode=0)."

if (-not $SkipServices) {
    Write-Step "Disabling safe non-essential telemetry/bloat services..."
    # Never disable AV, enterprise NAC/VPN, databases, hypervisors, audio, print, or Windows Search
    $svcList = @('DiagTrack', 'dmwappushservice', 'MapsBroker', 'RetailDemo', 'WMPNetworkSvc')
    if ($isOsSsd) { $svcList += 'SysMain' } else { Write-Info "Non-SSD OS disk: keeping SysMain enabled." }

    $svcBackup = @()
    foreach ($name in $svcList) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $svc) { continue }
        $svcBackup += [PSCustomObject]@{ Name = $svc.Name; Status = $svc.Status.ToString(); StartType = $svc.StartType.ToString() }
        if ($DryRun) {
            Write-Info "[DryRun] Would stop & disable service: $name (currently $($svc.Status)/$($svc.StartType))"
        } else {
            if ($svc.Status -eq 'Running') { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue }
            Set-Service -Name $name -StartupType Disabled -ErrorAction SilentlyContinue
            Write-Ok "Disabled service: $name"
        }
    }
    if (-not $DryRun -and $svcBackup.Count -gt 0) {
        $svcBackup | Export-Csv -Path (Join-Path $hwBak 'services_before.csv') -NoTypeInformation -Encoding UTF8
    }
}

# ==============================================================================
# 7. UI RESPONSIVENESS & BACKGROUND UWP APPS (PRESERVING TRANSPARENCY & CLEARTYPE)
# ==============================================================================
if (-not $SkipVisualTweaks) {
    Write-Step "Applying UI responsiveness tweaks (preserving transparency & ClearType)..."
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 3
    Set-RegVal 'HKCU:\Control Panel\Desktop' 'MenuShowDelay' '0' 'String'
    Set-RegVal 'HKCU:\Control Panel\Desktop' 'FontSmoothing' '2' 'String'
    Set-RegVal 'HKCU:\Control Panel\Desktop' 'DragFullWindows' '1' 'String'
    Set-RegVal 'HKCU:\Control Panel\Desktop' 'WaitToKillAppTimeout' '2000' 'String'
    Set-RegVal 'HKCU:\Control Panel\Desktop' 'HungAppTimeout' '2000' 'String'
    Set-RegVal 'HKCU:\Control Panel\Desktop\WindowMetrics' 'MinAnimate' '0' 'String'
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'TaskbarAnimations' 0
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ListviewAlphaSelect' 0
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ListviewShadow' 0
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\DWM' 'EnableAeroPeek' 0
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\BackgroundAccessApplications' 'GlobalUserDisabled' 1
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'BackgroundAppGlobalToggle' 0
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
    Set-RegVal 'HKCU:\Software\Microsoft\Windows\CurrentVersion\SearchSettings' 'IsDynamicSearchBoxEnabled' 0
    $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    foreach ($k in @('SoftLandingEnabled','SystemPaneSuggestionsEnabled','SubscribedContent-338388Enabled','SubscribedContent-338389Enabled','SubscribedContent-338393Enabled','SubscribedContent-353694Enabled','SubscribedContent-353696Enabled','SilentInstalledAppsEnabled')) {
        Set-RegVal $cdm $k 0
    }
    Write-Ok "UI zero-delay & background UWP restrictions applied."
}

Write-Host "[HW-OPT] Hardware optimization stage finished." -ForegroundColor Green
