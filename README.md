# WinOptToolkit — 通用 Windows 10/11 极致性能优化与安全 C 盘清理工具箱

零外部依赖、零路径/网卡硬编码、支持**双击一键自动 UAC 提权并全自动跑完所有操作**、全硬件自适应探测、自动时间戳备份 + 执行日志、`-DryRun` 只读预览与一键回滚。直接将整个 `WinOptToolkit` 文件夹拷到任意 Windows 10/11 机器即可运行（兼容自带 PowerShell 5.1）。

## 目录结构

| 文件 | 作用 |
| --- | --- |
| **`OneClick-RunAll.bat`** | **主入口：双击 → 点一次 UAC“是” → 零菜单免交互全自动跑完硬件优化 + 网络优化 + C 盘清理 + DISM + 自动备份与日志** |
| `Run-Toolkit.bat` | 可选高级交互菜单（支持只读预览 DryRun、跳过网卡刷新、仅清理、一键回滚） |
| `Invoke-WinOptToolkit.ps1` | 主控脚本（内置自动 UAC 提权与 `Start-Transcript` 全程日志） |
| `Optimize-SystemHardware.ps1` | 硬件自适应性能调优（电源/CPU/GPU HAGS/内存分级/NVMe/服务/UI/分页文件防膨胀） |
| `Optimize-NetworkStack.ps1` | 跨品牌网络协议栈、QoS、高并发端口池与物理网卡低延迟调优 |
| `Clean-CDrive.ps1` | 多线程 Win32 系统盘大文件扫描 + NTFS 联接点安全垃圾清理 + DISM WinSxS 清理 |
| `Restore-WinOptBackup.ps1` | 按备份目录一键回滚注册表、服务、电源方案、内存/NTFS 标志与网卡属性 |

## 一键使用方式（新机器上手）

1. 将整个 `WinOptToolkit` 目录复制到目标 Windows 10/11 电脑（任意路径或 U 盘均可）。
2. **双击 `OneClick-RunAll.bat`**，在 UAC 弹窗点一次 **“是”**，无需任何后续输入，自动顺序完成：
   - 自动探测硬件（台式机/笔记本、Intel/AMD/X3D、内存容量、SSD/HDD、独立显卡、全部物理网卡驱动上限）并备份原配置到 `%USERPROFILE%\.winopt-backups\<主机名>-<时间戳>\`。
   - 硬件极致性能调优（含分页文件防膨胀）。
   - 网络协议栈 + QoS 0% 保留 + 55,535 高并发端口 + `TIME_WAIT=30s` + 全物理网卡合并单次刷新低延迟优化（强制 `CUBIC`，绝不碰 `BBR2` / `WinHTTP` / 系统代理）。
   - 联接点安全的 C 盘垃圾清理 + `DISM` WinSxS 瘦身。
   - 完成后全程日志保存在备份目录的 `run.log`，末尾可按 `Y` 立即重启或按回车稍后手动重启。

## 硬件自适应与安全边界

1. **台式机 vs 笔记本（检测 `Win32_Battery`）**：台式机拉满 `卓越性能`、关闭电源节流与 Wi-Fi 漫游；笔记本仅调插电（AC）性能，保留电池（DC）省电、电源节流与 Wi-Fi 漫游。
2. **CPU 架构（Intel / AMD / AMD X3D）**：仅当 `Manufacturer` 为 AMD 且存在 X3D / `amd3dvcacheSvc` 时保留 AMD 推荐的 `平衡` 方案（可用 `-ForceUltimateOnX3D` 覆盖）；其它桌面 CPU 自动激活 `卓越性能`（SKU 不支持时回退 `高性能`）。
3. **内存分级**：`>= 32 GB` 关闭 `MemoryCompression` + `DisablePagingExecutive=1` + `NtfsMemoryUsage=2` + 分页文件限定 `4096–16384 MB`；`16 GB` 保留 `MemoryCompression`；`< 16 GB` 不做激进内存改动防 OOM。
4. **存储介质**：系统盘为 SSD/NVMe 时禁用 `SysMain`、启用 `DisableLastAccess=1` 与 TRIM；机械硬盘自动保留 `SysMain`。
5. **网络与清理红线**：严禁 `BBR2` 与 `WinHTTP`/全局代理劫持；Win32 `\\?\` 删除器严格识别 `FILE_ATTRIBUTE_REPARSE_POINT` 绝不顺联接点误删，且不碰用户文档/桌面/下载/源码/活跃版本。

## 命令行常用用法

```powershell
# 一键全自动执行（未提权时会自动弹 UAC 提权）
.\Invoke-WinOptToolkit.ps1 -Mode Full -TunePagefile

# 只读预览（零改动，不提权，先看将优化什么 + C盘大文件分布 + 预计清理大小）
.\Invoke-WinOptToolkit.ps1 -Mode Full -DryRun -ScanTopHogs -TunePagefile

# 远程桌面防断连模式（仅做零断网优化，不刷新网卡驱动）
.\Invoke-WinOptToolkit.ps1 -Mode OptimizeOnly -SkipNicDriverTweaks

# 一键回滚到最近一次备份
.\Restore-WinOptBackup.ps1
```
