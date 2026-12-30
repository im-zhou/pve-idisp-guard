# 本机环境示例与安装验收

首次安装请先阅读 [首次安装与编译向导](first-install.zh-CN.md)，再用本文核对文件作用和运行状态。

本文使用维护者自己的 VM **102** 举例。硬件为 i5-12600H，GPU `8086:46a6` 位于 `0000:00:02.0`，HDA `8086:51c8` 位于 `0000:00:1f.3`；pipe A / DDI A / DP-SST，经 DP 转 HDMI；内核为 `7.0.14-32-pve`。其他机器应从 [`examples/adlp.conf`](../examples/adlp.conf) 配置自己的 VM ID 和路径。

本文按当前部署列出本项目安装或生成的文件。系统自带组件统一列为依赖，不计入项目安装目录。

## 依赖

构建需要 C11 编译器、Make、libc/json-c 开发文件及匹配的 PVE 内核 headers。运行需要 Bash、json-c、jq、coreutils、findutils、grep、sed、awk、util-linux、iproute2、kmod、psmisc、systemd 和 PVE 管理工具。

一条 apt 依赖安装命令见 [构建与安装](../README.zh-CN.md#构建与安装)，软件包和内核升级的边界见 [apt 升级与内核兼容性](../README.zh-CN.md#apt-升级与内核兼容性)。本机匹配的 headers 包为 `proxmox-headers-7.0.14-32-pve`。

本机已登记可选 [DKMS 自动构建](dkms.zh-CN.md)，并安装 `dkms` 和 `proxmox-headers-7.0` 依赖。同时已启用 [按内核自动选择](kernel-selection.zh-CN.md)，导入的对象与已验证副本逐字节相同，设备归属未改变。

内核需要 VFIO/IOMMU、IRQ bypass、DRM 和 HDA 支持，具体依赖以 `modinfo -F depends` 为准。原生接回依赖 i915、snd_hda_intel、i801_smbus 和 intel-spi。PVE 的集群配置和 QEMU 退出清理服务必须正常。本机已有核显 ROM、QEMU 启动设置和 Windows 驱动也是部署依赖，仓库不提供固件。

不要为验收卸载共享 VFIO 模块、重启 PVE 全局服务或调整网络。

## 1. 固定安装文件

默认 `make install` 只安装前四项；配置由管理员创建，hook 由 `activate` 生成，模块由 `prepare` 复制。

| 路径 | 权限 | 作用 |
| --- | --- | --- |
| `/usr/sbin/idisp-ctl` | root:root，0755，ELF | 唯一控制入口；登记、状态、解锁、回滚、hook、健康检查和受限原生查询 |
| `/usr/libexec/pve-idisp-guard/idisp-daemon` | root:root，0755，ELF | 常驻事件监听、进程身份校验、限次、退避和失败锁定 |
| `/usr/libexec/pve-idisp-guard/idisp-functions.sh` | root:root，0644 | 控制程序内部调用的 Shell 实现；所有权切换、日志和 PVE 配置操作 |
| `/usr/lib/systemd/system/pve-idisp-recover@.service` | root:root，0644 | 守护进程实例模板 |
| `/etc/pve-idisp-guard/102.conf` | root:root，0600 | 本机 profile、路径、模块哈希和恢复策略 |
| `/var/lib/vz/snippets/pve-idisp-guard-102.sh` | root:root，0755 | 指定本机配置的 PVE 短入口 |
| `/var/lib/pve-idisp-guard/102/kernels/<KERNEL>/approved.json` | root:root，0600 | 当前内核的批准记录、硬件 profile 和模块哈希 |
| `/var/lib/pve-idisp-guard/102/kernels/<KERNEL>/modules/<SHA256>.ko` | root:root，0600 | 自动模式选中的内核模块对象，含两种互斥加载模式 |

启用 DKMS 后，另外存在以下本项目源码和产物：

| 路径 | 作用 |
| --- | --- |
| `/usr/src/pve-idisp-guard-<VERSION>/` | 已登记版本的项目内核源码、构建配置和许可证 |
| `/var/lib/dkms/pve-idisp-guard/<VERSION>/` | 本项目的 DKMS 构建状态、签名产物和日志 |
| `/lib/modules/7.0.14-32-pve/updates/dkms/pve_idisp_live.ko` | DKMS 安装的候选产物，不覆盖上面的运行副本 |
| `/var/lib/pve-idisp-guard/102/boot/<BOOT_ID>/dkms/` | 无批准记录并自动选用 DKMS 时，首次受保护启动保存的选择记录和模块副本 |

```sh
idisp-ctl dkms-status /etc/pve-idisp-guard/102.conf
dkms status -m pve-idisp-guard
```

```sh
stat -c '%U:%G %a %n' /usr/sbin/idisp-ctl \
  /usr/libexec/pve-idisp-guard/idisp-daemon \
  /usr/libexec/pve-idisp-guard/idisp-functions.sh \
  /etc/pve-idisp-guard/102.conf
idisp-ctl --help
cat /var/lib/vz/snippets/pve-idisp-guard-102.sh
```

hook 应等价于下面的内容；Shell 实现文件不作为另一个管理程序执行。

```sh
#!/bin/bash
exec /usr/sbin/idisp-ctl hook /etc/pve-idisp-guard/102.conf "$@"
```

## 2. 管理员配置

本例中当前内核已有批准记录。切换到没有登记目录的新内核后，自动模式会检查本次启动副本和 [DKMS 安装结果](kernel-selection.zh-CN.md)。初次安装的固定配置仍按通用模板登记，验收后再使用 `kernel-auto` 转换。

```ini
VMID=102
PROFILE=adlp-46a6-51c8
EXPECTED_KERNEL=auto
GPU_BDF=0000:00:02.0
HDA_BDF=0000:00:1f.3
STATE_DIR=/var/lib/pve-idisp-guard/102
LOG_DIR=/var/log/pve-idisp-guard/102
RUNTIME=/usr/sbin/idisp-ctl
MODULE_SHA256=auto
RESTART_LIMIT=3
RESTART_WINDOW=600
BACKOFF_INITIAL=5
BACKOFF_MAX=120
STABLE_SECONDS=300
CLOSE_TIMEOUT=120
START_TIMEOUT=180
```

配置使用 `KEY=value`，不含 Shell 命令、引号或带空格的路径。默认 snippets 存储为 `local`；`GATEWAY` 是可选健康检查地址。光驱等允许项见 README，其他 VM 参数变化请停机后用 `idisp-ctl re-enroll CONFIG` 审阅，不能编辑 `expected-vm.conf` 绕过漂移检查。

本机 `7.0.14-32-pve` 的批准对象 SHA256 为 `80cd29a64e574c263c9c1901b1f0e4f7ae8d578b00fd87d2371ec7e797a3a939`。通过 `idisp-ctl kernel-status /etc/pve-idisp-guard/102.conf` 查看实际解析结果。

## 3. 项目管理的 VM 字段

本机相关字段如下，其他字段保留。ROM 和 `x-igd-lpc` 为本机已有依赖设置。

```text
hostpci0: 0000:00:02.0,legacy-igd=1,romfile=q10.rom,driver=keep
hostpci1: 0000:00:1f.3,driver=keep
hookscript: local:snippets/pve-idisp-guard-102.sh
args: -set device.hostpci0.x-igd-lpc=on -qmp unix:/run/qemu-server/102.idisp-qmp,server=on,wait=off -action reboot=shutdown
```

`driver=keep` 保留 hook 完成的私有绑定；额外 QMP 通道用于事件监听；`reboot=shutdown` 在设备 reset 回调前转换整机重启请求。

```sh
qm config 102 | sed -n '/^hostpci[01]:/p; /^hookscript:/p; /^args:/p'
test -S /run/qemu-server/102.idisp-qmp
qm status 102
```

socket 存在不能证明 QEMU 存活；守护进程还校验 PID、starttime 和 Unix peer credentials。PVE 主管理通道不用于常驻监听。

## 4. 项目模块与设备归属

```sh
lsmod | grep '^pve_idisp_live '
selection=$(idisp-ctl kernel-status /etc/pve-idisp-guard/102.conf)
printf '%s\n' "$selection"
artifact=$(printf '%s\n' "$selection" | sed -n 's/^Selected module: //p')
test -f "$artifact"
modinfo -F vermagic "$artifact"
modinfo -F depends "$artifact"
sha256sum "$artifact"
cat /sys/module/pve_idisp_live/parameters/{mode,faulted,last_result,real_reset_passes}
```

运行期应为 `mode=guard`、`faulted=N`、`last_result=0`。计数不设固定值，私有实例安全重建后会从零开始。

正常 Windows 重启的关闭阶段可额外检查电源诊断参数：

```sh
cat /sys/module/pve_idisp_live/parameters/{hda_close_power_before,hda_close_power_after,hda_close_wake_result}
cat /sys/module/pve_idisp_live/parameters/{live_close_parent_wakes,live_close_parent_wake_result,hw_close_reset_holds,hw_prepare_result}
```

本机正常重启样本中，HDA 电源为 `3 -> 0`（D3hot 到 D0），唤醒结果为 0；父电源井唤醒及已有复位态处理计数增加，硬件准备结果为 0。未经过对应关闭路径时，诊断值可能仍为初始值，不能按固定计数判定成功。

同一模块以 `mode=snapshot` 加载时只读采集原生 seed，不注册 PCI 驱动，也不初始化私有 VFIO core。结果通过 `snapshot_*` 参数提供；脚本核对三次采样、两个帧边界及锁/PM 归还后卸载实例，再以 `mode=guard` 加载。模式在加载后不可修改，两种功能不能同时运行。

| 设备 | VM 102 运行时 | 完整停止、原生接回后 |
| --- | --- | --- |
| `0000:00:02.0` | `pve-idisp-live` | 原生 GPU 驱动 |
| `0000:00:1f.3` | `pve-idisp-live` | 原生 HDA 驱动 |
| `0000:00:1f.4`、`0000:00:1f.5` | 临时解绑 | 原生辅助驱动 |

```sh
for device in 0000:00:02.0 0000:00:1f.3 0000:00:1f.4 0000:00:1f.5; do
    printf '%s ' "$device"
    readlink -f "/sys/bus/pci/devices/$device/driver" || true
done
# 仅在目标 VM 停止、HDA 归还原生后查询：
idisp-ctl codec 0000:00:1f.3 0x14f11f87 0x8086281c
```

应收到两个实际 vendor response，还必须验证原生 GPU 五个引擎空闲。模块已加载、设备已绑定或 codec 应答正确，都不能单独证明 GPU 健康。

## 5. 自动生成的状态与日志

下表路径相对于状态或日志目录，无需手工创建。不要删除锁、修改预算或抄写 seed。

| 路径 | 作用 |
| --- | --- |
| `expected-vm.conf` | 登记后的 VM 配置基线 |
| `install/original.json`、`original.conf` | 首次登记备份 |
| `install/before-activate.json`、`owned.json` | 四个自有字段的回滚依据 |
| `install/kernel-auto-*/`、`install/kernel-approval-*/` | 自动模式配置和批准记录变更前的备份 |
| `modules/pve_idisp_live.ko` | 初始登记保留的固定副本；自动模式使用已批准对象 |
| `boot/<boot-id>/seed.conf` | 当前宿主启动周期的原生音频 seed |
| `boot/<boot-id>/snapshot-parameters/` | 卸载采样实例前保存的诊断参数，拒绝记录也保留 |
| `boot/<boot-id>/native/<BDF>/` | 原始 override、电源策略和 reset method |
| `recovery-state.json`、`recoverd.lock` | 持久预算/失败锁定，以及单实例进程锁 |
| 日志目录 `events.jsonl`、`control.log` | 事件和控制器记录 |
| 日志目录 `attempt-*/`、`hook-*/` | 各轮 dmesg、codec、引擎、范围检查和 hook 记录 |

```sh
jq . /var/lib/pve-idisp-guard/102/recovery-state.json
tail -n 20 /var/log/pve-idisp-guard/102/events.jsonl
```

原始日志和配置可能包含主机身份，不提交公共仓库。

## 6. 项目服务

```sh
systemctl is-enabled pve-idisp-recover@102.service
systemctl is-active pve-idisp-recover@102.service
systemctl show pve-idisp-recover@102.service -p MainPID -p ActiveState -p SubState -p ExecStart
idisp-ctl status /etc/pve-idisp-guard/102.conf
journalctl -u pve-idisp-recover@102.service --no-pager -n 50
```

ExecStart 应指向 `idisp-daemon --config /etc/pve-idisp-guard/102.conf`。服务应为 `active/running`：VM 运行时通常为 `watch`，正常停止后为 `idle`，不自动拉起。服务 active 仍可能存在失败锁，必须同时检查 `locked` 和 `reason`。

## 7. 锁定与回滚

`native-health-check-failed` 表示自动恢复已拒绝启动。检查本轮 codec、五引擎报告、驱动故障参数及内核日志；HDA 能应答不能单独证明 GPU 健康。确认设备健康后显式解锁，默认保留已用预算：

```sh
idisp-ctl unlock /etc/pve-idisp-guard/102.conf
# 解锁本身不会启动已停止的 VM。
qm start 102
```

完整撤销项目管理的 VM 字段：

```sh
idisp-ctl disable /etc/pve-idisp-guard/102.conf
# 保存客体工作后，只停止目标 VM，等待原生驱动接回。
qm shutdown 102
idisp-ctl rollback /etc/pve-idisp-guard/102.conf
```

回滚只恢复本项目管理的四个 VM 字段，不覆盖整份 VM 配置，保留登记资料和日志。停用时在可达情况下恢复当前进程的 reboot action；持久 QEMU 启动参数在完整回滚后移除。更换运行文件前应另外备份程序、配置、hook、服务和模块，不能用过期预算文件解除失败锁。

若设备无法通过原生健康检查，应保留失败状态排查，不能删除锁、直接清除 `faulted` 或无限重试。
