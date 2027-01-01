# pve-idisp-guard

本项目通过协调直通的 Intel 核显与 HDA 复位，解决 Proxmox VE 上 Windows 虚拟机异常重启后显示器无声的问题

典型场景包括 Windows 蓝屏后自动重启、直接重置虚拟机（`qm reset`）和强制停止（`qm stop`）后重新开机

[English](README.md) · [安装](docs/first-install.zh-CN.md) · [卸载与清理](docs/uninstall.zh-CN.md) · [配置模板](examples/adlp.conf) · [测试范围](#测试范围)

**适用范围**　Alder Lake-P 核显 `8086:46a6`、HDA `8086:51c8`，pipe A / DDI A / DP-SST

仅支持 DKMS，其他硬件和内核需单独验证

## 重启与恢复

- 控制器通过 QMP 识别 Windows 重启请求和 `qm reset`，待 QEMU 退出、GPU 空闲且地址 2 的 HDMI/DP 编解码器返回 `0x8086281c` 后冷启动虚拟机
- 蓝屏后未发出重启请求、正常关机或 QMP 断开，均不会触发自动启动
- `qm stop` 后需手动开机，`qm reboot` 由 PVE 处理
- 默认 600 秒内最多自动启动 3 次，间隔 5–120 秒，超限或健康检查失败后需手动解锁

## 运维

### 帮助

```sh
idisp-ctl help
```

直接运行 `idisp-ctl` 也会列出命令，使用 `idisp-ctl help unlock` 查看单个命令的用法

### 管理宿主机驱动

在项目源码根目录执行。每个版本在一台宿主机上只需安装一次。使用同一对 GPU 和 HDA 的所有 VM 共用驱动和启动缓存

```sh
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

`dkms-install` 读取源码目录的 `VERSION`，为当前内核编译并安装模块。`dkms-status` 列出 DKMS 登记、当前内核已安装的模块、本次启动选用的驱动和实际加载的版本

宿主机每次启动后，首次执行 `prepare` 或首次启动已接入的 VM 时会缓存驱动。之后安装新版本会保留这份缓存，默认在宿主机下次启动后使用新版本

如需立即切换，先关闭使用这对设备的所有 VM，等待设备归还原生驱动，确认各恢复控制器处于 `idle` 且未锁定

```sh
idisp-ctl driver-update --check && idisp-ctl driver-update
```

`--check` 只做预检。正式切换时会重新检查设备归属、模块引用和恢复状态。驱动已加载且空闲时会重新加载并验证，未加载时只更新已有缓存。若尚未建立缓存，命令会验证已安装的驱动，留待首次使用时选择

切换中断并留下 `update-incomplete` 时，所有使用这对设备的 VM 都应保持停机。检查已加载模块和 DKMS 状态，排除故障后重新执行切换。若上次重新加载失败，重试时会验证驱动能否正常加载，成功后才清除标记

`idisp-ctl dkms-remove 0.7.1` 从宿主机所有内核卸载指定版本。请先确认没有 VM 依赖该版本，详见[卸载与清理](docs/uninstall.zh-CN.md)

### 管理虚拟机

示例中的 `200` 请替换为实际 VMID

| 命令 | 用途 |
| --- | --- |
| `idisp-ctl status 200` | 查看服务和恢复状态 |
| `journalctl -u pve-idisp-recover@200.service -n 50` | 查看最近 50 条服务日志 |
| `idisp-ctl re-enroll 200` | 停机后确认配置变更，受保护的直通、QEMU 参数和 hook 不可改 |
| `idisp-ctl unlock 200` | 排障后解锁，默认保留重启计数 |
| `idisp-ctl disable 200` | 停用服务，保留 hook 和 `reboot=shutdown` |

### 状态与日志

用 `journalctl -u pve-idisp-recover@200.service -o cat` 查看服务日志，每条事件一行

默认配置下，虚拟机请求重启时会看到

```text
VM 200 | QMP SHUTDOWN reason=guest-reset guest=true
VM 200 | Reset requested, waiting 5s (0/3 starts used in 600s)
```

宿主机驱动状态位于 `/opt/pve-idisp-guard/driver/`。其中 `boot/<启动 ID>/` 保存模块缓存、硬件初始化参数、原生驱动设置和设备占用标记。`snapshots/dkms/` 保留最近 3 次安装记录，`snapshots/boot/` 保留前 2 次启动的诊断记录

VM 200 的状态和历史记录位于 `/opt/pve-idisp-guard/vm/200/`

脚本可读取该目录下的 `runtime/events.jsonl`，其中 QMP 记录的 `message` 字段保留完整事件

每台 VM 的各类记录和每个 hook 阶段默认保留 3 份（`HISTORY_KEEP`），控制日志和事件日志按 4 MiB 轮转

启动准备和恢复快照各保存最近最多 256 KiB 的内核日志，hook 仅在失败时保存内核日志。`pre-stop` 和 `post-pci-prepare` 不生成记录

恢复前后通过 `other-vms.txt` 核对宿主机启动 ID、其他 VM 的配置摘要和进程标识

服务启动时分别检查当前 VM 和宿主机驱动的临时目录，清理带进程号和随机后缀的遗留工作目录及未写完的状态、事件和驱动种子文件。目录被锁定时跳过本次清理，仍有对应进程或被打开的文件会保留

清理不删除正式状态或锁定标记。若检查失败，服务继续启动，详情见 `runtime/control.log`

## 测试范围

在 Linux 下运行 `make check` 检查恢复策略、配置、命令行、hook 和 DKMS 流程。以 root 运行 `make check-integration` 模拟 QMP 事件和 PVE 操作。两者均不操作真实直通设备
