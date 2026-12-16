#Requires -Version 5.1
<#
.SYNOPSIS
    Universal Reparse-Point-Safe System Drive Scanner & Junk Cleaner (Windows 10/11)
.DESCRIPTION
    - Uses multi-threaded Win32 APIs (\\?\ long-path safe, never follows NTFS junctions/symlinks).
    - Cleans only reproducible temp files, caches, old updater installers, crash dumps,
      and (when elevated) SystemTemp/Windows Temp/NVIDIA OTA/WinSxS via DISM.
    - Never touches user Documents, Desktop, Downloads, project code, or active toolchains.
    - Supports -DryRun (preview exact sizes without deleting) and -ScanTopHogs (fast space audit).
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$ScanTopHogs,
    [switch]$SkipDism,
    [switch]$SkipDevCaches
)

$ErrorActionPreference = 'Continue'

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Step([string]$Msg) { Write-Host "[C-CLEAN] $Msg" -ForegroundColor Cyan }
function Write-Info([string]$Msg) { Write-Host "  -> $Msg" -ForegroundColor Gray }
function Write-Ok([string]$Msg)   { Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "  [WARN] $Msg" -ForegroundColor Yellow }

$isAdmin = Test-IsAdmin
$sysLetter = $env:SystemDrive.TrimEnd(':')
$sysRoot   = "$env:SystemDrive\"

# Compile native Win32 multi-threaded scanner + reparse-point-safe deleter once per session
if (-not ('WinOptFsEngine' -as [type])) {
    $csCode = @"
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

public class WinOptFsEngine {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct WIN32_FIND_DATAW {
        public uint dwFileAttributes;
        public System.Runtime.InteropServices.ComTypes.FILETIME ftCreationTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME ftLastAccessTime;
        public System.Runtime.InteropServices.ComTypes.FILETIME ftLastWriteTime;
        public uint nFileSizeHigh;
        public uint nFileSizeLow;
        public uint dwReserved0;
        public uint dwReserved1;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string cFileName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)] public string cAlternateFileName;
    }

    const uint FILE_ATTRIBUTE_READONLY      = 0x1;
    const uint FILE_ATTRIBUTE_DIRECTORY     = 0x10;
    const uint FILE_ATTRIBUTE_NORMAL        = 0x80;
    const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
    const uint INVALID_FILE_ATTRIBUTES      = 0xFFFFFFFF;
    static readonly IntPtr INVALID_HANDLE_VALUE = new IntPtr(-1);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstFileExW(string lpFileName, int fInfoLevelId, out WIN32_FIND_DATAW lpFindFileData, int fSearchOp, IntPtr lpSearchFilter, int dwAdditionalFlags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextFileW(IntPtr hFindFile, out WIN32_FIND_DATAW lpFindFileData);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FindClose(IntPtr hFindFile);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFileAttributesW(string lpFileName);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool SetFileAttributesW(string lpFileName, uint dwFileAttributes);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool DeleteFileW(string lpFileName);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool RemoveDirectoryW(string lpPathName);

    static string LongPath(string p) { return p.StartsWith(@"\\?\") ? p : @"\\?\" + p; }
    static long ToSize(uint hi, uint lo) { return ((long)hi << 32) | lo; }

    public static long MeasurePath(string path, out long fileCount, string[] skipSubstrings) {
        fileCount = 0;
        string lp = LongPath(path);
        uint attr = GetFileAttributesW(lp);
        if (attr == INVALID_FILE_ATTRIBUTES || (attr & FILE_ATTRIBUTE_REPARSE_POINT) != 0) return 0;
        if ((attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            try { fileCount = 1; return new FileInfo(path).Length; } catch { return 0; }
        }
        long total = 0; long cnt = 0;
        var st = new Stack<Tuple<string, bool>>();
        st.Push(Tuple.Create(path, true));
        while (st.Count > 0) {
            var item = st.Pop();
            string cur = item.Item1;
            bool isRoot = item.Item2;
            WIN32_FIND_DATAW fd;
            IntPtr h = FindFirstFileExW(LongPath(cur) + @"\*", 1, out fd, 0, IntPtr.Zero, 2);
            if (h == INVALID_HANDLE_VALUE) continue;
            do {
                string n = fd.cFileName;
                if (n == "." || n == "..") continue;
                if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                if (isRoot && skipSubstrings != null && skipSubstrings.Any(s => n.IndexOf(s, StringComparison.OrdinalIgnoreCase) >= 0)) continue;
                string full = cur + @"\" + n;
                if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) st.Push(Tuple.Create(full, false));
                else { total += ToSize(fd.nFileSizeHigh, fd.nFileSizeLow); cnt++; }
            } while (FindNextFileW(h, out fd));
            FindClose(h);
        }
        fileCount = cnt;
        return total;
    }

    public class DelStats {
        public long DeletedFiles;
        public long DeletedDirs;
        public long UnlinkedReparse;
        public long DeletedBytes;
        public long Failed;
    }

    static void DeleteRecursive(string path, uint attr, long size, DelStats st, int parDepth, bool childrenOnly, string[] skipSubstrings) {
        string lp = LongPath(path);
        if ((attr & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
            bool ok = ((attr & FILE_ATTRIBUTE_DIRECTORY) != 0) ? RemoveDirectoryW(lp) : DeleteFileW(lp);
            if (ok) Interlocked.Increment(ref st.UnlinkedReparse); else Interlocked.Increment(ref st.Failed);
            return;
        }
        if ((attr & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            if ((attr & FILE_ATTRIBUTE_READONLY) != 0) SetFileAttributesW(lp, FILE_ATTRIBUTE_NORMAL);
            if (DeleteFileW(lp)) {
                Interlocked.Increment(ref st.DeletedFiles);
                Interlocked.Add(ref st.DeletedBytes, size);
            } else {
                Interlocked.Increment(ref st.Failed);
            }
            return;
        }
        var kids = new List<Tuple<string, uint, long>>();
        WIN32_FIND_DATAW fd;
        IntPtr h = FindFirstFileExW(lp + @"\*", 1, out fd, 0, IntPtr.Zero, 2);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                string n = fd.cFileName;
                if (n == "." || n == "..") continue;
                if (childrenOnly && skipSubstrings != null && skipSubstrings.Any(s => n.IndexOf(s, StringComparison.OrdinalIgnoreCase) >= 0)) continue;
                kids.Add(Tuple.Create(path + @"\" + n, fd.dwFileAttributes, ToSize(fd.nFileSizeHigh, fd.nFileSizeLow)));
            } while (FindNextFileW(h, out fd));
            FindClose(h);
        }
        if (parDepth > 0 && kids.Count > 1) {
            Parallel.ForEach(kids, new ParallelOptions { MaxDegreeOfParallelism = Environment.ProcessorCount }, k => {
                DeleteRecursive(k.Item1, k.Item2, k.Item3, st, parDepth - 1, false, null);
            });
        } else {
            foreach (var k in kids) DeleteRecursive(k.Item1, k.Item2, k.Item3, st, 0, false, null);
        }
        if (!childrenOnly) {
            if ((attr & FILE_ATTRIBUTE_READONLY) != 0) SetFileAttributesW(lp, FILE_ATTRIBUTE_NORMAL);
            if (RemoveDirectoryW(lp)) Interlocked.Increment(ref st.DeletedDirs);
            else {
                Thread.Sleep(15);
                if (RemoveDirectoryW(lp)) Interlocked.Increment(ref st.DeletedDirs);
                else Interlocked.Increment(ref st.Failed);
            }
        }
    }

    public static DelStats CleanPath(string path, bool childrenOnly, string[] skipSubstrings) {
        var st = new DelStats();
        string lp = LongPath(path);
        uint attr = GetFileAttributesW(lp);
        if (attr == INVALID_FILE_ATTRIBUTES) return st;
        long sz = 0;
        if ((attr & FILE_ATTRIBUTE_DIRECTORY) == 0 && (attr & FILE_ATTRIBUTE_REPARSE_POINT) == 0) {
            try { sz = new FileInfo(path).Length; } catch {}
        }
        DeleteRecursive(path, attr, sz, st, 2, childrenOnly, skipSubstrings);
        return st;
    }

    public static void ScanTopHogs(string driveRoot) {
        var dirTotals = new ConcurrentDictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        var bigFiles  = new ConcurrentBag<Tuple<long, string>>();
        var topDirs   = new List<string>();
        WIN32_FIND_DATAW fd;
        IntPtr h = FindFirstFileExW(LongPath(driveRoot.TrimEnd('\\')) + @"\*", 1, out fd, 0, IntPtr.Zero, 2);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                string n = fd.cFileName;
                if (n == "." || n == "..") continue;
                if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                string full = driveRoot.TrimEnd('\\') + @"\" + n;
                if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) topDirs.Add(full);
                else {
                    long sz = ToSize(fd.nFileSizeHigh, fd.nFileSizeLow);
                    if (sz >= 524288000L) bigFiles.Add(Tuple.Create(sz, full));
                }
            } while (FindNextFileW(h, out fd));
            FindClose(h);
        }
        var work = new List<Tuple<string, int>>();
        foreach (var td in topDirs) {
            WIN32_FIND_DATAW f2;
            IntPtr h2 = FindFirstFileExW(LongPath(td) + @"\*", 1, out f2, 0, IntPtr.Zero, 2);
            if (h2 == INVALID_HANDLE_VALUE) continue;
            long selfB = 0;
            do {
                string n = f2.cFileName;
                if (n == "." || n == "..") continue;
                if ((f2.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                string c = td + @"\" + n;
                if ((f2.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) work.Add(Tuple.Create(c, 2));
                else {
                    long sz = ToSize(f2.nFileSizeHigh, f2.nFileSizeLow);
                    selfB += sz;
                    if (sz >= 524288000L) bigFiles.Add(Tuple.Create(sz, c));
                }
            } while (FindNextFileW(h2, out f2));
            FindClose(h2);
            if (selfB > 0) dirTotals.AddOrUpdate(td, selfB, (k, v) => v + selfB);
        }
        Parallel.ForEach(work, new ParallelOptions { MaxDegreeOfParallelism = Environment.ProcessorCount }, item => {
            var local = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
            var st = new Stack<Tuple<string, int>>();
            st.Push(item);
            while (st.Count > 0) {
                var cur = st.Pop();
                WIN32_FIND_DATAW f;
                IntPtr hh = FindFirstFileExW(LongPath(cur.Item1) + @"\*", 1, out f, 0, IntPtr.Zero, 2);
                if (hh == INVALID_HANDLE_VALUE) continue;
                long b = 0;
                do {
                    string n = f.cFileName;
                    if (n == "." || n == "..") continue;
                    if ((f.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                    string full = cur.Item1 + @"\" + n;
                    if ((f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) st.Push(Tuple.Create(full, cur.Item2 + 1));
                    else {
                        long sz = ToSize(f.nFileSizeHigh, f.nFileSizeLow);
                        b += sz;
                        if (sz >= 524288000L) bigFiles.Add(Tuple.Create(sz, full));
                    }
                } while (FindNextFileW(hh, out f));
                FindClose(hh);
                if (b > 0) {
                    string p = cur.Item1; int d = cur.Item2;
                    while (d >= 1 && !string.IsNullOrEmpty(p)) {
                        if (d <= 3) { long v; local.TryGetValue(p, out v); local[p] = v + b; }
                        if (d == 1) break;
                        p = Path.GetDirectoryName(p); d--;
                    }
                }
            }
            foreach (var kv in local) dirTotals.AddOrUpdate(kv.Key, kv.Value, (k, v) => v + kv.Value);
        });
        Func<string, int> depth = p => p.TrimEnd('\\').Split('\\').Length - 1;
        Console.WriteLine("\n  --- Top Directories (Depth <= 3, >= 1.0 GB) ---");
        foreach (var kv in dirTotals.Where(k => depth(k.Key) == 3 && k.Value >= 1073741824L).OrderByDescending(k => k.Value).Take(15)) {
            Console.WriteLine(string.Format("  {0,8:F2} GB | {1}", kv.Value / 1073741824.0, kv.Key));
        }
        Console.WriteLine("\n  --- Largest Single Files (>= 500 MB, Top 15) ---");
        foreach (var f in bigFiles.OrderByDescending(x => x.Item1).Take(15)) {
            Console.WriteLine(string.Format("  {0,8:F2} GB | {1}", f.Item1 / 1073741824.0, f.Item2));
        }
    }
}
"@
    Add-Type -TypeDefinition $csCode
}

$volBefore = Get-Volume -DriveLetter $sysLetter
$freeBeforeGB = [math]::Round($volBefore.SizeRemaining / 1GB, 2)
$usedBeforeGB = [math]::Round(($volBefore.Size - $volBefore.SizeRemaining) / 1GB, 2)
$sizeGB       = [math]::Round($volBefore.Size / 1GB, 2)
Write-Step "System drive $env:SystemDrive BEFORE: Used=$usedBeforeGB GB / $sizeGB GB | Free=$freeBeforeGB GB (Admin=$isAdmin)"

if ($ScanTopHogs) {
    Write-Step "Scanning $sysRoot top space consumers (multi-threaded Win32)..."
    [WinOptFsEngine]::ScanTopHogs($sysRoot)
}

# Build dynamic cleanup target list (zero hardcoded usernames or paths)
$targets = New-Object System.Collections.Generic.List[object]

function Add-Target {
    param([string]$Label, [string]$Path, [bool]$ChildrenOnly = $true, [string[]]$Skip = @(), [bool]$RequiresAdmin = $false)
    if ($RequiresAdmin -and -not $isAdmin) { return }
    if (Test-Path -LiteralPath $Path) {
        $targets.Add([PSCustomObject]@{ Label=$Label; Path=$Path; ChildrenOnly=$ChildrenOnly; Skip=$Skip })
    }
}

# 1. OS & User Temp / Crash Dumps / WER / NVIDIA OTA
Add-Target 'User Temp'          $env:TEMP                                                                           $true  @('BITS') $false
Add-Target 'Windows Temp'       (Join-Path $env:WINDIR 'Temp')                                                      $true  @()       $true
Add-Target 'Windows SystemTemp' (Join-Path $env:WINDIR 'SystemTemp')                                                $true  @()       $true
Add-Target 'User CrashDumps'    (Join-Path $env:LOCALAPPDATA 'CrashDumps')                                          $true  @()       $false
Add-Target 'WER ReportArchive'  (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive')                  $true  @()       $true
Add-Target 'WER ReportQueue'    (Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue')                    $true  @()       $true
Add-Target 'NVIDIA Downloader'  (Join-Path $env:ProgramData 'NVIDIA Corporation\Downloader')                        $true  @()       $true
Add-Target 'NVIDIA App OTA'     (Join-Path $env:ProgramData 'NVIDIA Corporation\NVIDIA App\UpdateFramework\ota-artifacts') $true @() $true

$wuSvc = Get-Service -Name 'wuauserv' -ErrorAction SilentlyContinue
if ($isAdmin -and $wuSvc -and $wuSvc.Status -ne 'Running') {
    Add-Target 'Windows Update Download Cache' (Join-Path $env:WINDIR 'SoftwareDistribution\Download') $true @() $true
}

# 2. Safe Developer & App Caches (only when respective tool is not locking)
if (-not $SkipDevCaches) {
    Add-Target 'pip Cache'       (Join-Path $env:LOCALAPPDATA 'pip')                                 $true @() $false
    Add-Target 'npm Cache Local' (Join-Path $env:LOCALAPPDATA 'npm-cache')                           $true @() $false
    Add-Target 'npm Cache Roam'  (Join-Path $env:APPDATA 'npm-cache')                                $true @() $false
    Add-Target 'Yarn Cache'      (Join-Path $env:LOCALAPPDATA 'Yarn\Cache')                          $true @() $false
    Add-Target 'Electron Cache'  (Join-Path $env:LOCALAPPDATA 'electron\Cache')                      $true @() $false
    Add-Target 'VSCode VSIX Cache' (Join-Path $env:APPDATA 'Code\CachedExtensionVSIXs')              $true @() $false
    Add-Target 'VSCode Crashpad'   (Join-Path $env:APPDATA 'Code\Crashpad')                          $true @() $false

    if (-not (Get-Process -Name 'cpptools*' -ErrorAction SilentlyContinue)) {
        Add-Target 'VSCode C/C++ IntelliSense Cache' (Join-Path $env:LOCALAPPDATA 'Microsoft\vscode-cpptools') $false @() $false
    }
    if (-not (Get-Process -Name 'jadx*' -ErrorAction SilentlyContinue)) {
        Add-Target 'JADX Decompiler Cache' (Join-Path $env:LOCALAPPDATA 'skylot\jadx\cache\projects') $false @() $false
    }
    # JetBrains IDE caches (only if no JetBrains IDE is currently running)
    $jbRunning = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(idea64|pycharm64|clion64|goland64|webstorm64|rider64|studio64|phpstorm64|datagrip64)$' }
    if (-not $jbRunning) {
        $jbRoot = Join-Path $env:LOCALAPPDATA 'JetBrains'
        if (Test-Path -LiteralPath $jbRoot) {
            Get-ChildItem -LiteralPath $jbRoot -Directory -ErrorAction SilentlyContinue | ForEach-Object {
                foreach ($sub in @('index','caches','log','jcef_cache','tmp')) {
                    $p = Join-Path $_.FullName $sub
                    Add-Target "JetBrains $($_.Name)\$sub" $p $false @() $false
                }
            }
        }
    }

    # Stale Electron *-updater installers
    Get-ChildItem -LiteralPath $env:LOCALAPPDATA -Directory -Filter '*-updater' -ErrorAction SilentlyContinue | ForEach-Object {
        $inst = Join-Path $_.FullName 'installer.exe'
        if (Test-Path -LiteralPath $inst) { Add-Target "Updater $($_.Name)" $inst $false @() $false }
        $pend = Join-Path $_.FullName 'pending'
        if (Test-Path -LiteralPath $pend) { Add-Target "UpdaterPending $($_.Name)" $pend $true @() $false }
    }

    # Old non-current Codex releases (strictly preserves whatever 'current' junction points to)
    foreach ($pkgKind in @('standalone','app-server-daemon')) {
        $pkgDir  = Join-Path $env:USERPROFILE ".codex\packages\$pkgKind"
        $curLink = Join-Path $pkgDir 'current'
        $relDir  = Join-Path $pkgDir 'releases'
        if ((Test-Path -LiteralPath $curLink) -and (Test-Path -LiteralPath $relDir)) {
            $allRels = @(Get-ChildItem -LiteralPath $relDir -Directory -ErrorAction SilentlyContinue)
            if ($allRels.Count -gt 1) {
                $curTargets = @((Get-Item -LiteralPath $curLink -Force -ErrorAction SilentlyContinue).Target)
                $rawTarget  = if ($curTargets.Count -gt 0) { ([string]$curTargets[0]).TrimEnd('\', '/') } else { '' }
                $activeLeaf = if ($rawTarget) { Split-Path -Path $rawTarget -Leaf } else { $null }
                # Only prune old releases if activeLeaf genuinely matches one of the release directories
                if ($activeLeaf -and ($allRels.Name -contains $activeLeaf)) {
                    $allRels | Where-Object { $_.Name -ne $activeLeaf } | ForEach-Object {
                        Add-Target "Old Codex $pkgKind ($($_.Name))" $_.FullName $false @() $false
                    }
                }
            }
        }
    }
    # Old Grok downloaded installers & .old binaries
    Add-Target 'Grok Downloads' (Join-Path $env:USERPROFILE '.grok\downloads') $true @() $false
    Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE '.grok\bin') -Filter '*.old' -File -ErrorAction SilentlyContinue | ForEach-Object {
        Add-Target "Grok Backup $($_.Name)" $_.FullName $false @() $false
    }
}

Write-Step "Evaluating $($targets.Count) safe cleanup target(s)..."
[long]$totalEstBytes = 0
[long]$totalFreedBytes = 0
[long]$totalFilesDeleted = 0

foreach ($t in $targets) {
    [long]$fc = 0
    [long]$sz = [WinOptFsEngine]::MeasurePath($t.Path, [ref]$fc, $t.Skip)
    if ($sz -lt 1048576 -and $fc -eq 0) { continue }
    $totalEstBytes += $sz
    $mb = [math]::Round($sz / 1MB, 1)
    if ($DryRun) {
        Write-Info ("[DryRun] {0,-34} | {1,8:N1} MB | {2,7} files | {3}" -f $t.Label, $mb, $fc, $t.Path)
    } else {
        $res = [WinOptFsEngine]::CleanPath($t.Path, $t.ChildrenOnly, $t.Skip)
        $totalFreedBytes += $res.DeletedBytes
        $totalFilesDeleted += $res.DeletedFiles
        $freedMB = [math]::Round($res.DeletedBytes / 1MB, 1)
        if ($freedMB -ge 0.1 -or $res.DeletedFiles -gt 0) {
            Write-Ok ("{0,-34} | freed {1,8:N1} MB | {2,7} files | skipped/locked={3}" -f $t.Label, $freedMB, $res.DeletedFiles, $res.Failed)
        }
    }
}

# Clean old log files (strictly older than today) in common verbose app log folders
$today = (Get-Date).Date
$oldLogDirs = @(
    (Join-Path $env:LOCALAPPDATA 'ToDesk\Logs'),
    (Join-Path $env:APPDATA 'Code\logs'),
    (Join-Path $env:APPDATA 'DingTalk\log'),
    (Join-Path $env:APPDATA 'NeoRead\logs')
)
foreach ($ld in $oldLogDirs) {
    if (-not (Test-Path -LiteralPath $ld)) { continue }
    $oldItems = @(Get-ChildItem -LiteralPath $ld -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $today })
    if ($oldItems.Count -eq 0) { continue }
    [long]$lb = 0
    foreach ($it in $oldItems) {
        [long]$c = 0
        $lb += [WinOptFsEngine]::MeasurePath($it.FullName, [ref]$c, @())
    }
    if ($lb -lt 1048576) { continue }
    if ($DryRun) {
        Write-Info ("[DryRun] Old Logs (< today)                 | {0,8:N1} MB | {1,7} items | {2}" -f ($lb/1MB), $oldItems.Count, $ld)
        $totalEstBytes += $lb
    } else {
        [long]$delB = 0
        foreach ($it in $oldItems) {
            $r = [WinOptFsEngine]::CleanPath($it.FullName, $false, @())
            $delB += $r.DeletedBytes
            $totalFilesDeleted += $r.DeletedFiles
        }
        $totalFreedBytes += $delB
        Write-Ok ("Old Logs (< today)                 | freed {0,8:N1} MB | {1}" -f ($delB/1MB), $ld)
    }
}

# 3. DISM WinSxS Component Store Cleanup (when elevated)
if (-not $SkipDism -and $isAdmin) {
    if ($DryRun) {
        Write-Info "[DryRun] Would run: Dism.exe /Online /Cleanup-Image /StartComponentCleanup"
    } else {
        Write-Step "Running DISM WinSxS component store cleanup..."
        Dism.exe /Online /Cleanup-Image /StartComponentCleanup
    }
}

# 4. Advisory Bloat Checks (report-only, never auto-deleted)
Write-Step "Checking advisory large system/dev items (report-only)..."
$pf = Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$env:SystemDrive*" } | Select-Object -First 1
if ($pf -and $pf.AllocatedBaseSize -ge 20480) {
    Write-Warn "Bloated pagefile detected: $($pf.Name) = $([math]::Round($pf.AllocatedBaseSize/1024,1)) GB (PeakUsage=$($pf.PeakUsage) MB). Run with -TunePagefile + reboot to reclaim."
}
$hib = Join-Path $sysRoot 'hiberfil.sys'
if (Test-Path -LiteralPath $hib) {
    $hibGB = [math]::Round((Get-Item -LiteralPath $hib -Force).Length / 1GB, 2)
    if ($hibGB -ge 4) { Write-Warn "Hibernation file $hib = $hibGB GB (disable with 'powercfg /h off' on desktops if unused)." }
}

$volAfter = Get-Volume -DriveLetter $sysLetter
$freeAfterGB = [math]::Round($volAfter.SizeRemaining / 1GB, 2)
$deltaGB     = [math]::Round($freeAfterGB - $freeBeforeGB, 2)

if ($DryRun) {
    Write-Host ("[C-CLEAN] [DryRun] Estimated safe reclaimable (excl. DISM WinSxS): {0:N2} GB" -f ($totalEstBytes / 1GB)) -ForegroundColor Yellow
} else {
    Write-Host ("[C-CLEAN] Done! Deleted {0} files ({1:N2} GB logical) | Drive {2} Free: {3} GB -> {4} GB (+{5} GB)" -f $totalFilesDeleted, ($totalFreedBytes / 1GB), $env:SystemDrive, $freeBeforeGB, $freeAfterGB, $deltaGB) -ForegroundColor Green
}
