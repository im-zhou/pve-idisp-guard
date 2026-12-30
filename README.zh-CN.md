# pve-idisp-guard

本项目通过协调直通的 Intel 核显与 HDA 复位，解决 Proxmox VE 上 Windows 虚拟机异常重启后显示器无声的问题

典型场景包括 Windows 蓝屏后自动重启、直接重置虚拟机（`qm reset`）和强制停止（`qm stop`）后重新开机

[English](README.md) · [安装](docs/first-install.zh-CN.md) · [卸载与清理](docs/uninstall.zh-CN.md) · [配置模板](examples/adlp.conf) · [测试范围](docs/validation.md)

**适用范围**　Alder Lake-P 核显 `8086:46a6`、HDA `8086:51c8`，pipe A / DDI A / DP-SST

仅支持 DKMS，其他硬件和内核需单独验证

## 重启与恢复

- 控制器通过 QMP 识别 Windows 重启请求和 `qm reset`，待 QEMU 退出、GPU 空闲且音频编解码器响应正常后冷启动虚拟机
- 蓝屏后未发出重启请求、正常关机或 QMP 断开，均不会触发自动启动
- `qm stop` 后需手动开机，`qm reboot` 由 PVE 处理
- 默认 600 秒内最多自动启动 3 次，间隔 5–120 秒，超限或健康检查失败后需手动解锁

## 运维

### 帮助与版本

两个程序均可用 `help`、`-h` 或 `--help` 查看帮助，用 `-v` 或 `--version` 查看当前可执行文件的版本。这些查询无需 root 或 VM 配置

```sh
idisp-ctl help
idisp-ctl -v
/opt/pve-idisp-guard/bin/idisp-daemon --help
/opt/pve-idisp-guard/bin/idisp-daemon -v
```

直接运行 `idisp-ctl` 也会列出命令，使用 `idisp-ctl help unlock` 查看单个命令的用法

### 管理虚拟机

示例使用 VM 200 和驱动版本 0.6.2，请按实际情况替换，以下两种配置写法等效

```sh
idisp-ctl status 200
idisp-ctl status /opt/pve-idisp-guard/config/200.conf
```

VMID 为 100–999999 的整数，不能有前导零，须与配置一致

纯数字文件名请加 `./` 前缀，`activate` 和 `enable` 仅支持默认配置路径

| 命令 | 用途 |
| --- | --- |
| `idisp-ctl dkms-status 200` | 查看 DKMS 状态和所选驱动 |
| `idisp-ctl dkms-remove 200 0.6.2` | 从宿主机所有内核卸载指定版本，清理对应的源码副本和软链接 |
| `journalctl -u pve-idisp-recover@200.service -n 50` | 查看最近 50 条服务日志 |
| `idisp-ctl re-enroll 200` | 停机后确认配置变更，受保护的直通、QEMU 参数和 hook 不可改 |
| `idisp-ctl unlock 200` | 排障后解锁，默认保留重启计数 |
| `idisp-ctl disable 200` | 停用服务，保留 hook 和 `reboot=shutdown` |

### 更新驱动

在新版本源码目录执行 `idisp-ctl dkms-install 200 .` 即可升级，无需先卸载旧版

模块版本取自 `VERSION`，用 `modinfo -F version pve_idisp_live` 查看当前内核已安装的版本，新驱动默认在宿主机下次启动时生效

如需立即切换，先关闭虚拟机并确认控制器处于 `idle` 且未锁定，切换失败时保持停机

```sh
idisp-ctl driver-update 200 --check && idisp-ctl driver-update 200
```

卸载指定版本或移除整套程序，见[卸载与清理](docs/uninstall.zh-CN.md)

### 状态与日志

用 `journalctl -u pve-idisp-recover@200.service -o cat` 查看服务日志，每条事件一行

默认配置下，虚拟机请求重启时会看到

```text
VM 200 | QMP SHUTDOWN reason=guest-reset guest=true
VM 200 | Reset requested, waiting 5s (0/3 starts used in 600s)
```

VM 200 的状态和历史记录位于 `/opt/pve-idisp-guard/vm/200/`

脚本可读取该目录下的 `runtime/events.jsonl`，其中 QMP 记录的 `message` 字段保留完整事件

每类记录和每个 hook 阶段默认保留 3 份（`HISTORY_KEEP`），控制日志和事件日志按 4 MiB 轮转

启动准备和恢复快照各保存最近最多 256 KiB 的内核日志，hook 仅在失败时保存内核日志。`pre-stop` 和 `post-pci-prepare` 不生成记录

恢复前后通过 `other-vms.txt` 核对宿主机启动 ID、其他 VM 的配置摘要和进程标识。恢复流程不检查宿主机网络，旧配置中的 `GATEWAY` 已忽略，可删除

服务启动时只清理当前 VM 的临时工作目录和未写完的状态、触发事件及驱动种子文件。hook、驱动维护或配置更新占用临时目录时，本次清理跳过，等下次服务启动再检查。仍有对应进程或被打开的文件会保留，旧版未加锁的临时目录和无进程号的临时文件只清理宿主机本次开机前的残留

清理不删除正式状态或锁定标记。若检查失败，服务继续启动，详情见 `runtime/control.log`
