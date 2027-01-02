# pve-idisp-guard

[English](README.md) · [安装](docs/first-install.zh-CN.md) · [卸载](docs/uninstall.zh-CN.md) · [配置模板](examples/adlp.conf) · [WinRE 规避方法](docs/first-install.zh-CN.md#winre-dmar)

协调直通的 Intel 核显和 HDA 控制器复位，解决 PVE 上 Windows 虚拟机异常重启后 HDMI/DP 无声的问题。

驱动通过 DKMS 安装，支持独立 HDMI 和 DP-SST 输出。仅 Pipe A / DDI A 单路 DP-SST 可在复位时保留画面，其他受支持的路径在 VM 退出时可能短暂黑屏。[显示限制](docs/first-install.zh-CN.md#显示限制)

## CPU 兼容性

| 验证情况 | Intel Core 处理器 |
| --- | --- |
| 已实测 Windows 11 直通 | **i5-12600H**，下方两台主机 |
| 理论兼容，尚未实测 | i5-12500H、i7-12700H、i9-12900H、i9-12900HK、i7-1260P，需核对整机的设备组合 |

项目按宿主机硬件判断兼容性。仅凭 CPU 型号或 Iris Xe 名称无法确认支持。例如，[Intel 官方规格对比](https://www.intel.com/content/www/us/en/products/compare.html?productIds=232135,132228)显示，i7-12700H 和 i9-13900H 的核显设备 ID 不同。当前版本不支持 i9-13900H 的核显（`8086:a7a0`）。

### 接入前检查宿主机

执行 `make install` 后，可用 root 运行 `idisp-ctl hardware-check`，无需配置 VM 或安装 DKMS 模块。先关闭使用这对设备的 VM，确认设备已归还原生驱动，并点亮一台外接显示器。命令读取宿主机状态并查询编解码器，不复位设备，也不改变驱动绑定。

- 核显须为 `00:02.0` 的 `8086:46a6`，HDA 须为 `00:1f.3` 的 `8086:51c8`，该控制器地址 2 的显示音频编解码器须为 `0x8086281c`。**从 0.8.2 起，ALSA 声卡编号不再限定为 0。**
- 报告列出内核、PCI ID、HDA 的 IOMMU 分组、原生驱动、PCI 复位方式、编解码器、渲染节点和已启用的 DRM 接口。返回非零表示有前置条件未满足。处理 `FAIL` 项后重新运行，核对之前跳过的项目。
- 通过预检仅表示当前宿主机满足已检查的条件。`prepare` 会采样实际硬件，驱动在复位时再次检查显示路径。新主机仍需验证虚拟机重启和音频恢复。详见[安装与显示限制](docs/first-install.zh-CN.md#显示限制)。

## 实测环境

两台主机均使用 Intel Core i5-12600H（Alder Lake-P），将 Iris Xe 核显（`8086:46a6`）和 HDA 控制器（`8086:51c8`）直通给 Windows 11 虚拟机。HDMI/DP 音频编解码器均位于地址 2，ID 为 `0x8086281c`。

| 项目 | 铭凡 M1 Plus | 铭凡 MS-01 |
| --- | --- | --- |
| 产品系列（DMI） | EliteMini Series | Venus Series |
| 主板 / BIOS | RPBSH / 1.03 | AHWSA / 1.27 |
| 内存 | 64 GB DDR5-4800 | 32 GB DDR5-4800 |
| 板载模拟音频 | Conexant SN6140（`0x14f11f87`） | Realtek ALC269VC（`0x10ec0269`） |
| PVE / 内核 | 9.3.1 / `7.0.14-37-pve` | 9.2.21 / `7.0.14-25-pve` |
| pve-qemu-kvm | `11.1.3-7` | `11.0.3-4` |
| 虚拟机机型 | `pc-i440fx-10.1` | `pc-i440fx-11.0+pve2` |

### 显示管线与接线

| 主机与接法 | 核显输出路径 | 接口与屏幕 |
| --- | --- | --- |
| M1 Plus 单屏 | Pipe A → DDI A → DP-SST | DP 转 HDMI → 三星显示器，4K 60 Hz |
| MS-01 单屏 | Pipe A → TC1 → DP-SST | `DP-1` → USB-C 一线通显示器 |
| MS-01 双屏 | Pipe A → TC3 → DP-SST | `DP-3` → USB-C 一线通显示器（`RTK2560`） |
| MS-01 双屏 | Pipe B → DDI A → HDMI | `HDMI-A-1` → HDP-V105 欺骗器（`BBC0105`） |

MS-01 单屏和双屏测试使用了不同的 USB-C 接口。宿主机 i915 驱动下各路均为 1920×1080 60 Hz，Windows 单屏测试还记录到 2560×1440 59 Hz。

### 实测结果

- **M1 Plus 单屏**在正常关机后开机、强停后手动开机和蓝屏后自动重启三种场景下，Windows 均能识别核显和三星显示器音频端点。
- **MS-01 单屏和双屏**均通过正常关机、Windows 重启、亮屏 `qm stop`、`qm reset` 和单独触发蓝屏（`0xD1`）测试。
- **MS-01 双屏**强停时两条管线均已关闭（`pipes=0x3`），GPU 复位成功，`faulted=0`。分别从 `qm reset` 和蓝屏恢复后，两个音频端点各播完 48,000 帧静音 PCM。仅核对播放进度，未验证扬声器出声。

连续重置和蓝屏可能使 Windows 进入自动修复。相关的短时 DMAR 错误见 [WinRE 原因及规避方法](docs/first-install.zh-CN.md#winre-dmar)。

## 重启与恢复

- 收到 Windows 重启请求或 `qm reset` 后，守护进程等待 QEMU 退出、GPU 空闲、HDMI/DP 编解码器（地址 2）返回 `0x8086281c`，再冷启动 VM。
- 正常关机、QMP 断开、蓝屏后未请求重启均不触发自动启动。`qm stop` 后需手动开机，`qm reboot` 由 PVE 处理。
- 默认 600 秒内最多自动启动 3 次，间隔 5–120 秒。超限或健康检查失败后锁定恢复。

复位失败、设备仍被占用或驱动状态无法确认时，hook 保持设备隔离并阻止再次启动，即使占用标记缺失，启动 VM 也不会自动清除模块故障。宿主机可能持续黑屏。先查 `journalctl -k -b` 和 `hook-post-stop` 日志，勿删除占用标记或强制换绑。

## 运维

### 宿主机驱动

在源码根目录执行。同一版本在每台宿主机上只需安装一次，所有使用这对设备的 VM 共享驱动缓存。

```sh
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

宿主机启动后，首次执行 `prepare` 或启动已接入的 VM 时会缓存驱动。若要在重启宿主机前切换版本，先关闭使用这对设备的所有 VM，确认设备已归还原生驱动，各恢复控制器均为 `idle` 且未锁定。

```sh
idisp-ctl driver-update --check && idisp-ctl driver-update
```

切换时会重载空闲模块或刷新已有缓存。尚无缓存时留待首次使用再选定版本。若留下 `update-incomplete`，保持相关 VM 停机，检查 DKMS 和已加载的模块，排障后重试。

### 虚拟机命令

将 `200` 换成实际 VMID。完整命令见 `idisp-ctl help`。

| 命令 | 用途 |
| --- | --- |
| `idisp-ctl status 200` | 查看服务和恢复状态 |
| `journalctl -u pve-idisp-recover@200.service -n 50 -o cat` | 查看近期 QMP 事件和恢复记录 |
| `idisp-ctl re-enroll 200` | 停机后确认配置变更。直通设备、`args`、hook、BIOS 和机型受保护 |
| `idisp-ctl unlock 200` | 排障后解锁，默认保留重启计数 |
| `idisp-ctl disable 200` | 停用恢复服务，保留 hook 和 `reboot=shutdown` |

### 状态与日志

以下路径均相对于 `/opt/pve-idisp-guard/`。

- `driver/boot/<boot-id>/` 保存模块、硬件初始化参数、原生驱动设置和占用标记。驱动快照保留最近 3 次 DKMS 记录和前 2 次启动记录。
- `vm/200/runtime/` 保存 `recovery-state.json`、`events.jsonl` 和 `control.log`。事件和控制日志按 4 MiB 轮转。VM 快照按类别和 hook 阶段各保留 3 份（`HISTORY_KEEP` 默认值）。启动准备和恢复快照最多保存 256 KiB 内核日志，hook 仅在失败时保存。

恢复时检查宿主机启动 ID、目标 VM 和直通设备，其他 VM 可独立启停。启动清理会跳过使用中的文件和锁，异常见 `control.log`。
