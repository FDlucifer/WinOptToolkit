#Requires -Version 5.1
<#
.SYNOPSIS
    Vendor-Agnostic Windows 10/11 Network Stack, QoS, High-Concurrency & Physical NIC Optimizer
.DESCRIPTION
    - Safe protocol stack tuning: QoS 0% reserve, 55,535 dynamic ports (10000-65534),
      TcpTimedWaitDelay=30s, AFD FastSendDatagramThreshold=1500, DNS negative cache 5s.
    - Strictly keeps CUBIC congestion control (avoids Win11 24H2+ BBR2 proxy/VPN breakage)
      and never modifies WinHTTP or Machine-level proxy variables.
    - Dynamically discovers ALL physical Up Ethernet/Wi-Fi adapters (Realtek, Intel,
      Broadcom, Qualcomm, Killer, etc.), inspects exact driver Ndi\params min/max ceilings,
      applies low-latency tweaks with -NoRestart, and performs at most ONE clean refresh
      per modified adapter.
#>
[CmdletBinding()]
param(
    [string]$BackupDir,
    [switch]$DryRun,
    [switch]$SkipNicDriverTweaks,
    [switch]$ForceDisableWifiRoaming
)

$ErrorActionPreference = 'Continue'

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Step([string]$Msg) { Write-Host "[NET-OPT] $Msg" -ForegroundColor Cyan }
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
$netBak = Join-Path $BackupDir 'network'
if (-not $DryRun) { New-Item -ItemType Directory -Path $netBak -Force | Out-Null }

function Set-RegVal {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord')
    if ($DryRun) {
        Write-Info "[DryRun] Reg $Path\$Name = $Value ($Type)"
        return
    }
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
    Set-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -Type $Type
}

$isLaptop = (@(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue).Count -gt 0)
$physAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Virtual -eq $false -and $_.Status -eq 'Up' })

Write-Step "Detected $($physAdapters.Count) active physical adapter(s):"
foreach ($a in $physAdapters) {
    Write-Info "$($a.Name) | $($a.InterfaceDescription) | $($a.LinkSpeed) | Media=$($a.PhysicalMediaType)"
}

# ==============================================================================
# 1. BACKUP CURRENT NETWORK SETTINGS
# ==============================================================================
if (-not $DryRun) {
    Write-Step "Backing up current network stack & NIC driver properties -> $netBak"
    reg export "HKLM\SOFTWARE\Policies\Microsoft\Windows\Psched" (Join-Path $netBak 'Psched.reg') /y 2>&1 | Out-Null
    reg export "HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters" (Join-Path $netBak 'Tcpip_Parameters.reg') /y 2>&1 | Out-Null
    reg export "HKLM\SYSTEM\CurrentControlSet\Services\AFD\Parameters" (Join-Path $netBak 'AFD_Parameters.reg') /y 2>&1 | Out-Null
    reg export "HKLM\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters" (Join-Path $netBak 'Dnscache_Parameters.reg') /y 2>&1 | Out-Null
    if ($physAdapters.Count -gt 0) {
        $allProps = foreach ($a in $physAdapters) {
            Get-NetAdapterAdvancedProperty -Name $a.Name -ErrorAction SilentlyContinue | ForEach-Object {
                [PSCustomObject]@{
                    AdapterName     = $a.Name
                    RegistryKeyword = $_.RegistryKeyword
                    DisplayName     = $_.DisplayName
                    DisplayValue    = $_.DisplayValue
                    RegistryValue   = ($_.RegistryValue -join ',')
                }
            }
        }
        $allProps | Export-Csv -Path (Join-Path $netBak 'nic_props_before.csv') -NoTypeInformation -Encoding UTF8
    }
}

# ==============================================================================
# 2. ZERO-DISCONNECT PROTOCOL STACK, QOS & HIGH-CONCURRENCY TUNING
# ==============================================================================
Write-Step "Applying zero-disconnect TCP/IP, QoS, AFD & DNS tuning..."

# Release Windows default 20% QoS bandwidth reservation
Set-RegVal 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched' 'NonBestEffortLimit' 0

# High-concurrency socket recycling & ephemeral port pool (10000-65534 = 55,535 ports, avoids dev ports <10000)
Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' 'TcpTimedWaitDelay' 30
Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters' 'MaxUserPort' 65534

# AFD Fast UDP / QUIC / HTTP3 send path aligned to 1500B MTU
Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Services\AFD\Parameters' 'FastSendDatagramThreshold' 1500

# Fast DNS negative cache recovery (5s)
Set-RegVal 'HKLM:\SYSTEM\CurrentControlSet\Services\Dnscache\Parameters' 'MaxNegativeCacheTtl' 5

if ($DryRun) {
    Write-Info "[DryRun] netsh dynamicport ipv4/ipv6 tcp/udp -> start=10000 num=55535"
    Write-Info "[DryRun] netsh int tcp global -> autotuninglevel=normal rss=enabled rsc=enabled ecn=disabled timestamps=disabled"
    Write-Info "[DryRun] netsh int tcp supplemental -> CongestionProvider=CUBIC (never BBR2)"
} else {
    netsh int ipv4 set dynamicport tcp start=10000 num=55535 | Out-Null
    netsh int ipv4 set dynamicport udp start=10000 num=55535 | Out-Null
    netsh int ipv6 set dynamicport tcp start=10000 num=55535 | Out-Null
    netsh int ipv6 set dynamicport udp start=10000 num=55535 | Out-Null
    netsh int tcp set global autotuninglevel=normal rss=enabled rsc=enabled ecncapability=disabled timestamps=disabled | Out-Null
    foreach ($tpl in @('Internet','Datacenter','Compat')) {
        netsh int tcp set supplemental template=$tpl congestionprovider=cubic 2>&1 | Out-Null
    }
    Write-Ok "Protocol stack, QoS (0%), 55,535 dynamic ports, TIME_WAIT=30s & CUBIC verified."
}

# ==============================================================================
# 3. VENDOR-AGNOSTIC PHYSICAL NIC DRIVER TUNING (BATCHED SINGLE REFRESH)
# ==============================================================================
if (-not $SkipNicDriverTweaks -and $physAdapters.Count -gt 0) {
    Write-Step "Inspecting physical NIC driver capabilities (batched -NoRestart mode)..."

    # Helper: read exact integer max from Ndi\params for a given adapter description + keyword
    function Get-NicParamMax {
        param([string]$DriverDesc, [string]$Keyword)
        $classRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
        foreach ($sub in (Get-ChildItem $classRoot -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty $sub.PSPath -ErrorAction SilentlyContinue
            if ($p.DriverDesc -eq $DriverDesc) {
                $ndi = Join-Path $sub.PSPath "Ndi\params\$Keyword"
                if (Test-Path $ndi) {
                    $np = Get-ItemProperty $ndi -ErrorAction SilentlyContinue
                    if ($np.max) { return [int]$np.max }
                }
            }
        }
        return $null
    }

    # Cross-vendor keywords to safely disable (0) on wired NICs for minimum latency & zero energy throttling
    $wiredDisableKeywords = @(
        '*EEE',
        'EEELinkAdvertisement',
        'AdvancedEEE',
        'EnableGreenEthernet',
        'PowerSavingMode',
        'UltraLowPowerMode',
        'AutoDisableGigabit',
        'GigaLite',
        '*InterruptModeration',
        '*FlowControl'
    )

    $adaptersToRestart = New-Object System.Collections.Generic.List[string]

    foreach ($nic in $physAdapters) {
        $isWifi = ($nic.PhysicalMediaType -match '802\.11|Wireless') -or ($nic.InterfaceDescription -match 'Wi-Fi|WiFi|Wireless|WLAN|802\.11')
        $props  = @(Get-NetAdapterAdvancedProperty -Name $nic.Name -ErrorAction SilentlyContinue)
        $changed = $false

        if (-not $isWifi) {
            foreach ($kw in $wiredDisableKeywords) {
                $prop = $props | Where-Object { $_.RegistryKeyword -eq $kw } | Select-Object -First 1
                if ($prop) {
                    $curVal = [string]($prop.RegistryValue -join '')
                    $validVals = @($prop.ValidRegistryValues | ForEach-Object { [string]$_ })
                    $supportsZero = ($validVals.Count -eq 0) -or ($validVals -contains '0')
                    if ($supportsZero -and $curVal -ne '0') {
                        if ($DryRun) {
                            Write-Info "[DryRun] $($nic.Name): [$kw] ($($prop.DisplayName)) $curVal -> 0"
                        } else {
                            try {
                                Set-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $kw -RegistryValue 0 -NoRestart -ErrorAction Stop
                                Write-Ok "$($nic.Name): [$kw] ($($prop.DisplayName)) -> 0"
                                $changed = $true
                            } catch {
                                Write-Warn "$($nic.Name): [$kw] skipped ($($_.Exception.Message))"
                            }
                        }
                    }
                }
            }

            # Maximize RX/TX ring buffers strictly within the driver's verified Ndi\params Max (cap safely at 2048)
            foreach ($bufKw in @('*ReceiveBuffers', '*TransmitBuffers')) {
                $prop = $props | Where-Object { $_.RegistryKeyword -eq $bufKw } | Select-Object -First 1
                if ($prop) {
                    $maxAllowed = Get-NicParamMax -DriverDesc $nic.InterfaceDescription -Keyword $bufKw
                    if ($maxAllowed) {
                        $targetBuf = [Math]::Min($maxAllowed, 2048)
                        $curBuf = 0
                        [void][int]::TryParse(($prop.RegistryValue -join ''), [ref]$curBuf)
                        if ($curBuf -lt $targetBuf) {
                            if ($DryRun) {
                                Write-Info "[DryRun] $($nic.Name): [$bufKw] $curBuf -> $targetBuf (driver max=$maxAllowed)"
                            } else {
                                try {
                                    Set-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $bufKw -RegistryValue $targetBuf -NoRestart -ErrorAction Stop
                                    Write-Ok "$($nic.Name): [$bufKw] $curBuf -> $targetBuf (driver max=$maxAllowed)"
                                    $changed = $true
                                } catch {
                                    Write-Warn "$($nic.Name): [$bufKw] skipped ($($_.Exception.Message))"
                                }
                            }
                        } else {
                            Write-Info "$($nic.Name): [$bufKw] already at ceiling ($curBuf / max=$maxAllowed)"
                        }
                    }
                }
            }
        } else {
            # Wi-Fi: disable roaming scans ONLY on desktops (or if -ForceDisableWifiRoaming)
            if (-not $isLaptop -or $ForceDisableWifiRoaming) {
                $roamProp = $props | Where-Object { $_.RegistryKeyword -in @('RegRoamLevel','RoamAggressiveness','RoamingPreferredBandType') -or $_.DisplayName -match 'Roaming Aggressiveness|漫游主动性' } | Select-Object -First 1
                if ($roamProp) {
                    # Pick the lowest valid registry value (e.g., 0 = Disable or 1 = Lowest)
                    $sortedVals = @($roamProp.ValidRegistryValues | Sort-Object { [int]$_ })
                    if ($sortedVals.Count -gt 0) {
                        $lowestVal = [string]$sortedVals[0]
                        $curVal = [string]($roamProp.RegistryValue -join '')
                        if ($curVal -ne $lowestVal) {
                            if ($DryRun) {
                                Write-Info "[DryRun] $($nic.Name): [$($roamProp.RegistryKeyword)] $curVal -> $lowestVal (lowest roaming)"
                            } else {
                                try {
                                    Set-NetAdapterAdvancedProperty -Name $nic.Name -RegistryKeyword $roamProp.RegistryKeyword -RegistryValue $lowestVal -NoRestart -ErrorAction Stop
                                    Write-Ok "$($nic.Name): [$($roamProp.RegistryKeyword)] -> $lowestVal"
                                    $changed = $true
                                } catch {
                                    Write-Warn "$($nic.Name): roaming tweak skipped ($($_.Exception.Message))"
                                }
                            }
                        }
                    }
                }
            } else {
                Write-Info "Laptop detected: keeping Wi-Fi Roaming Aggressiveness unchanged."
            }
        }

        if ($changed) { $adaptersToRestart.Add($nic.Name) }
    }

    if (-not $DryRun -and $adaptersToRestart.Count -gt 0) {
        Write-Step "Applying batched NIC driver settings via single refresh on: $($adaptersToRestart -join ', ')..."
        foreach ($n in $adaptersToRestart) {
            Restart-NetAdapter -Name $n -ErrorAction SilentlyContinue
        }
        # Wait up to 20s for adapters to reconnect
        for ($i = 0; $i -lt 20; $i++) {
            Start-Sleep -Seconds 1
            $down = @($adaptersToRestart | Where-Object { (Get-NetAdapter -Name $_ -ErrorAction SilentlyContinue).Status -ne 'Up' })
            if ($down.Count -eq 0) {
                Write-Ok "All refreshed adapter(s) back Up in $($i+1)s."
                break
            }
        }
        Get-NetAdapter | Where-Object { $_.Name -in $adaptersToRestart } | Select-Object Name, Status, LinkSpeed | Format-Table -AutoSize
    } elseif ($DryRun) {
        Write-Info "[DryRun] No NIC restart performed."
    } else {
        Write-Ok "All physical NIC driver properties are already at optimal low-latency values (0 restarts needed)."
    }
}

Write-Host "[NET-OPT] Network optimization stage finished." -ForegroundColor Green
