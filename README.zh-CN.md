# pve-idisp-guard

用于 Proxmox VE 的 Intel 核显与 HDA 配对复位保护，以及带限次、退避和失败锁定的虚拟机冷重启恢复。

首次使用请从 [首次安装与编译向导](docs/first-install.zh-CN.md) 开始：包括适用条件、依赖安装、源码编译、首次配置、分步验收、常见错误和回滚。本文中的命令作为速查。

[本机环境示例与安装验收](docs/runtime-example.zh-CN.md) 记录维护者自己的 VM 102 安装；它不是其他机器的默认配置。目录只列项目文件，系统组件统一列为依赖。

## 组成

| 组件 | 职责 |
| --- | --- |
| `idisp-ctl` | C 控制程序，统一管理、PVE hook、健康检查和受限原生查询 |
| `idisp-daemon` | C 守护进程，负责事件、持久预算、退避和失败锁定 |
| `pve_idisp_live.ko` | 一个内核模块，提供互斥的原生采样及配对 VFIO 模式 |
| `idisp-functions.sh` | 一个内部 Shell 实现文件，供控制程序调用 |

另需一个 systemd 模板、每 VM 配置和自动生成的 PVE 短入口。构建、打包和可选范围监测脚本留在源码中。C 源文件按职责组织，不分别安装为程序。

## 实现原理

显示音频跨越两个 PCI 功能：HDA 控制器负责命令和音频流传输，显示音频 codec 的供电、时钟和链路位于 GPU 显示子系统。只复位 GPU 而不协调 HDA，可能导致显示音频 codec 后续不再应答。

内核模块 `pve_idisp_live` 包含独立命名空间的 VFIO PCI core。GPU 的 OPEN、RESET ioctl、配置空间 FLR 和最终 close 均经过配对保护。它排除两个设备的客体 CPU MMIO 访问，停止 GuC 提交和五个实际引擎，停止 HDA stream/CORB/RIRB，跨两个实际帧边界静默音频，再按顺序关闭音频电源、显示音频链路与 HDA CRST。必要的真实 GPU FLR 完成后，重建音频路径并实际查询两个 codec 的 vendor ID。驱动不执行 PCH、总线或插槽复位，也不替换共享 VFIO 模块。

Windows 正常重启会先执行设备省电关闭，状态与宿主 `qm stop` 不同。关闭 HDA 前，驱动先通过私有 VFIO 的 runtime PM 和 PCI 电源流程将其从 D3 恢复到 D0，再做排除客体 MMIO 后的停止检查。GPU 关闭时，若显示/音频父电源井已关闭，则按 i915 的 fuse 等待顺序和 Alder Lake-P PW1 workaround 唤醒父电源井、恢复已采集的音频频率。只有完整关闭路径允许处理已处于 `CRST=0` 的控制器：保持复位，不把其他 HDA 寄存器的复位默认值当成实际链路状态，核对引擎、DMA、管线、外部电源请求及静默后的电源/引脚状态后，再执行真实 GPU FLR。活动输出的静默仍需跨两个实际帧边界。这些处理不放宽运行中 GPU-only reset 的限制。

同一模块通过 `mode=snapshot` 只读采集原生 seed：引用公开 DRM/HDA 对象，使用有界非阻塞 modeset 锁，只读 MMIO；该模式不初始化私有 VFIO core、不注册 PCI 驱动。控制程序核对采样和资源归还结果，卸载采样实例后才以 `mode=guard` 加载直通保护实例。模式在加载后不可修改，不再构建或安装第二个项目模块。

运行中的 HDA 命令 ring 不能被一次独立的 GPU 复位直接丢弃，因此这类 LIVE 复位仍被拒绝。常驻恢复通过更早的 QEMU 边界处理 Windows 重启：

1. QEMU 启动参数包含 `-action reboot=shutdown`，从客体执行前就将整机重启请求转换为关闭。
2. 仅将 `SHUTDOWN` 中明确的 `guest-reset` 或 `host-qmp-system-reset` 视为重启意图。QMP `RESET` 在设备复位后才发出，不能作为复位前保护入口。
3. PVE `qmeventd` 退出旧 QEMU，原生驱动通过 VM hook 接回设备。
4. 控制器等待旧进程完全退出，验证原生所有权、五引擎空闲、真实 codec 应答、配置和宿主/其他 VM 范围。
5. 退避结束并持久化一次启动预算后，只为该请求执行一次 `qm start`，随后继续监控新进程。

普通 Windows 关机、`qm stop`、信号退出或 QMP 连接断开均不构成自动启动依据。服务启动时发现 VM 已停止，只进入等待状态。控制器不会主动强停 VM，也不会向 VM 进程发送信号。

PVE 界面“重启”或 `qm reboot` 由 PVE 接管。存在 `/run/qemu-server/<VMID>.reboot` 时，控制器继续监听并检查设备，自动恢复让出启动权。PVE 完成重启后，控制器会监听新的 QEMU 进程。

事件监听使用专用 Unix QMP socket，避免占用 PVE 主管理通道。

## 恢复策略

默认在滚动 600 秒内最多自动启动 3 次。退避从 5 秒开始，每次不稳定恢复乘 3，最高 120 秒；连续正常运行 300 秒清除退避计数，但不清除窗口内已使用的预算。

设备健康验证失败、启动失败或结果不明确、超过限次、状态损坏、恢复过程被中断，都会锁定自动恢复。状态文件在启动前通过原子替换和 fsync 落盘。重启服务不会清除锁，也不会重放中断的启动请求。解锁必须由管理员执行；清空预算需要另外指定 `--reset-budget`。

控制器在退避期间检查 PVE 的停止任务标识，启动 hook 在 PVE 配置锁内再次检查。退避期间的 `qm stop` 或关机请求会取消排队的启动；与自动启动并发的停止操作按 PVE 的配置锁顺序处理。自动请求通过 launcher 的 PID 和 starttime 识别，不将其他手工启动误判为该请求。

任务检查读取活动列表及可用的当前、最近归档。轮转期间归档暂不存在是正常情况；活动列表缺失或实际读取错误则拒绝恢复。程序无需创建空的 PVE 索引文件，轮转也不会丢弃停止意图。

## 支持范围

当前内核实现仅验证了 i5-12600H / Alder Lake-P：GPU `8086:46a6` 位于 `0000:00:02.0`，HDA `8086:51c8` 位于 `0000:00:1f.3`，活动路径为 pipe A / DDI A / DP-SST，经 DP 转 HDMI。原生 codec 为 `14f11f87` 和 `8086281c`。内核为 `7.0.14-32-pve`，PVE 9.3.1，QEMU 包 11.1.3-4，qemu-server 9.2.24。

VM ID、安装路径和恢复策略可配置；寄存器流程和私有 VFIO core 不适用于任意核显或内核。其他 PCI ID、活动 pipe、MST、VFIO 接口或 IOMMU 分组必须先移植和验证。仓库不分发 OVMF、GOP 或 ROM 固件。

## 构建与安装

源码仅使用 C 和 Shell。构建依赖 C11 编译器、Make、libc/json-c 开发文件、binutils 和匹配的 PVE 内核 headers。运行依赖 Bash、json-c、jq、coreutils、findutils、grep、sed、awk、util-linux、iproute2、kmod、psmisc、systemd 及 PVE 管理工具。内核依赖 VFIO/IOMMU、IRQ bypass、DRM/HDA 和原生 GPU/HDA/辅助驱动；PVE 配置和 QEMU 退出清理服务须正常。这些系统组件不计入项目安装目录。

在已配置 Debian 13 / PVE 9 软件源的目标机上，以 root 执行一条命令安装构建环境和测试所需的工具：

```sh
apt update && apt install -y --no-install-recommends build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole git jq "proxmox-headers-$(uname -r)"
```

`build-essential` 会带入 GCC、Make 和 libc 开发文件；显式安装 `gcc-14` 与脚本默认编译器对应。`libjson-c-dev` 用于用户态程序，`libelf-dev`、`libssl-dev` 和 `pahole` 用于内核构建工具及调试信息处理，Git 用于获取和打包源码，jq 用于测试及运行检查。headers 必须对应正在运行的完整内核版本；本机解析为 `proxmox-headers-7.0.14-32-pve`。`linux-libc-dev` 提供用户态接口头文件，默认 headers 元包也不保证选择当前运行的版本。如果软件源已经不提供匹配版本，应先取得对应的官方 headers 包，不能改用其他内核的 headers。

这条命令不执行系统全量升级，但 `apt install` 可能为满足依赖更新相关软件包，执行前应审阅安装计划。当前完成硬件验证的内核为 `7.0.14-32-pve`。其他版本可尝试构建，实测范围见[验证记录](docs/validation.md)。

```sh
make CC=gcc-14
make check CC=gcc-14
make check-integration CC=gcc-14
make modules
make install
```

单元和 QMP 模拟测试不访问 PCI 或实际 VM 配置。集成测试使用独立的测试二进制和临时目录。模块编译不会加载模块。首次固定登记时，将产物的 SHA256 写入目标配置并在目标机器验证。

将 `examples/adlp.conf` 复制到 `/etc/pve-idisp-guard/<VMID>.conf`，设置 VM ID、对应路径、内核和模块 SHA256，权限设为 root:root、0600。示例 VM ID `200` 必须替换为目标 VM。`hostpci0` 必须为 GPU，`hostpci1` 必须为 HDA。

初始验收完成后，可启用[按内核自动选择模块](docs/kernel-selection.zh-CN.md)。`idisp-ctl kernel-auto CONFIG` 导入当前已验证模块，将内核和哈希设为 `auto`。**从 rc6 起，已有的 `auto` 配置也会在新内核没有登记目录时自动选择合格的 DKMS 安装产物。** 原批准记录优先，记录损坏或设备检查失败时仍会拒绝启动。若希望只加载指定版本与哈希，请保留固定配置。

仅停止目标 VM，确认 GPU/HDA/SMBus/SPI 归还原生驱动后执行：

```sh
idisp-ctl check /etc/pve-idisp-guard/200.conf
idisp-ctl prepare /etc/pve-idisp-guard/200.conf "build/$(uname -r)"
idisp-ctl activate /etc/pve-idisp-guard/200.conf
idisp-ctl enable /etc/pve-idisp-guard/200.conf
qm start 200
```

`prepare` 保存早期日志、配置和原生 seed；`activate` 通过 PVE digest 只修改两个 PCI 字段、hook 和 QEMU 参数。已有 hook 需要先合并其职责，或明确使用 `--replace-hook`。安装命令不会自行启停 VM。

每次宿主开机后的首次受保护启动都由 hook 重新验证原生硬件并采集 seed。内核或显示状态不符合时拒绝启动。开机自启由 PVE 的 `onboot` 和 `startup` 控制。

## apt 升级与内核兼容性

用户态程序通过 `make install` 安装。可选的 [DKMS 自动构建](docs/dkms.zh-CN.md) 在 x86_64 上按目标内核和匹配的 headers 尝试构建，已取消内核版本白名单。编译、vermagic 或私有 VFIO 符号检查失败会报错并中止本次构建。缺少 headers 时，系统钩子可能跳过构建。切换内核前必须确认对应版本显示 `installed`。

已有部署请按[版本升级步骤](docs/dkms.zh-CN.md#升级已有部署)安装用户态文件并登记新版源码。仅拉取 Git 或升级 APT 包不会更新已登记的 DKMS 源码。

如果**当前运行内核**已装好新版 DKMS 模块，且选择来源是 `dkms-boot`，可在目标 VM 停止后先运行 `idisp-ctl driver-update CONFIG --check`，再用 `idisp-ctl driver-update CONFIG` 切换本次开机的私有模块。宿主机无需重启，VM 保持停止。详见[更新与回退步骤](docs/dkms.zh-CN.md#在当前内核切换私有模块)。

基础安装完成后，可选 DKMS 登记方式如下：

```sh
apt install --no-install-recommends dkms "proxmox-headers-$(uname -r)" proxmox-default-headers
idisp-ctl dkms-install /etc/pve-idisp-guard/200.conf "$PWD"
idisp-ctl dkms-status /etc/pve-idisp-guard/200.conf
```

| 更新内容 | 对当前运行和后续使用的影响 |
| --- | --- |
| `apt update` | 只刷新软件包索引，不安装软件或切换内核 |
| 编译器、开发包、headers | 登记 DKMS 后，系统内核钩子在匹配 headers 可用时尝试自动构建。单独升级编译器不保证重建已安装模块 |
| libc、json-c、Bash、jq、systemd 等依赖 | 兼容更新通常可继续使用；服务重启或下次执行会使用更新后的依赖，需检查控制器状态和动态库依赖 |
| `pve-qemu-kvm`、`qemu-server`、PVE 管理组件 | 可能改变 QMP、hook、设备接管或退出清理行为；新启动的 QEMU 使用新程序，需要验证强停、再启动和自动冷恢复 |
| 内核及原生 i915/HDA 驱动、GPU 固件 | 安装新内核通常不立即替换运行中的内核；切换内核或下次原生驱动/固件初始化时可能改变行为，必须重新验证 |

运行时按完整的 PVE 内核版本选择模块，核对 vermagic、接口和哈希。`auto` 优先使用当前内核的批准对象，其次是本次宿主启动已选定的副本，最后检查已安装的 DKMS 模块。首次受保护启动时会保存该副本，防止软件更新改变运行中的选择。更换内核后仍需验证私有 VFIO core、DRM/HDA、复位与恢复流程，详见 [Linux 内核接口说明](https://docs.kernel.org/process/stable-api-nonsense.html)。

升级前保存配置、程序、hook、模块、状态和日志，审阅 apt 的变更列表，并保留已验证内核及其 headers。软件包维护脚本可能重启服务，不能仅凭“尚未重启 PVE”判断升级对运行完全无影响。内核切换要安排独立维护窗口；重启宿主机会中断本机承载网络的虚拟机。

需要临时继续使用已验证内核时，可由管理员选择固定启动版本；以下操作修改启动选择，不会立即重启，也不阻止 apt 安装其他内核：

```sh
proxmox-boot-tool kernel pin 7.0.14-32-pve
proxmox-boot-tool refresh
```

新内核完成移植、构建和实机验收后，再使用 `proxmox-boot-tool kernel unpin` 并同步启动配置。固定版本应作为过渡措施，不应长期替代内核安全更新。[Proxmox 内核启动选择说明](https://pve.proxmox.com/pve-docs/chapter-sysadmin.html#sysboot_kernel_pin)

升级后先检查 `uname -r`、`idisp-ctl check <CONFIG>`、`idisp-ctl status <CONFIG>`、模块参数和服务日志，再在维护窗口对目标 VM 验证原生采样、启动、停止和冷恢复。若需要更换已登记的模块，保留现有登记和回滚资料，核对新哈希；不要对现有部署重复执行初始 `prepare`/`activate`，也不要在其他 VM 使用共享 VFIO 时卸载它们的模块。

## 内核日志

从 `0.5.0` 起，正常启动时，`pve_idisp_live` 在 GPU 和 HDA 打开后各记录一条摘要，成功的 GPU 复位 ioctl 再记录复位和 codec 重建结果。典型的一次启动共 4 条。正常停止时共 3 条，分别记录 HDA 唤醒与停止、GPU 关闭复位和两台设备全部关闭后的故障状态。额外的复位 ioctl 会产生额外摘要，其他内核组件的输出单独计算。

故障和异常通知默认可见。寄存器、电源井、管线和采样明细默认关闭。内核支持 Dynamic Debug 时，可在模块已加载期间以 root 执行以下命令，按需查看后续操作的明细。

```sh
echo 'module pve_idisp_live file pair_*.c +p' > /proc/dynamic_debug/control
# 复现问题并收集 dmesg 后关闭明细
echo 'module pve_idisp_live file pair_*.c -p' > /proc/dynamic_debug/control
```

模块重新加载后需要重新开启。详细计数和最近一次结果仍可从 `/sys/module/pve_idisp_live/parameters/` 读取。

## 状态、解锁和回滚

```sh
idisp-ctl status /etc/pve-idisp-guard/200.conf
journalctl -u pve-idisp-recover@200.service
idisp-ctl inhibit /etc/pve-idisp-guard/200.conf
# 检查日志及设备健康后解锁，默认保留已用预算
idisp-ctl unlock /etc/pve-idisp-guard/200.conf
# 仅在明确需要时清除预算
idisp-ctl unlock /etc/pve-idisp-guard/200.conf --reset-budget
```

### 哪些 VM 配置变化可以直接生效

守护程序按键比较当前配置，忽略字段顺序，不会自动改写基准。以下选项可增删或调整，也允许出现在 PVE 的 `[PENDING]` 中，包括普通的 `delete` 请求。

| 类别 | 选项 |
| --- | --- |
| 标识与管理 | `name`、备注、`description`、`tags`、`protection`、`agent` |
| 宿主调度与迁移参数 | `onboot`、`startup`、`autostart`、`migrate_speed`、`migrate_downtime`、`vmstatestorage` |
| CPU 与内存 | `cores`、`sockets`、`smp`、`vcpus`、`affinity`、`cpulimit`、`cpuunits`、`memory`、`balloon`、`shares`、`allow-ksm` |
| 输入和时钟 | `keyboard`、`tablet`、`localtime`、`startdate` |

对已生效配置，还允许以下变化。

- 增删 IDE、SATA、SCSI 光驱、更换 ISO，以及同步增删对应的启动项。其余启动设备顺序必须保持一致。
- 调整未挂载的 `unusedN`、磁盘容量记录 `size`、`backup`、`replicate` 和 `meta` 的 `ctime`、`rtime`。卷标识、I/O 参数、`creation-qemu` 和 UID 仍需匹配。
- 调整 `hotplug` 中的磁盘、网络、USB、Cloud-Init 开关，保留 CPU 和内存热插拔设置。实际设备定义仍按原规则检查。

PVE 仍会校验参数、资源和配置锁。上述范围仅说明哪些变化不会触发本项目的配置漂移保护。未知选项、重复键、强制删除、其他待生效变更和快照差异仍会拦截。

更新程序或重新登记配置后，已有锁定仍会保留。用 `idisp-ctl status` 检查 `locked` 和 `phase`。确认故障已排除后，按上面的步骤显式解锁。正在运行的 VM 应显示 `locked=false`、`phase=watch`，并在日志中出现新的 `armed` 事件。

其他变更请在停机后执行 `idisp-ctl re-enroll /etc/pve-idisp-guard/200.conf`（替换 VMID）。在本机审阅完整差异，可能包含敏感信息。输入 `yes` 后备份旧基准并原子替换。该命令拒绝接受 hostpci 设备、args、hookscript、machine、bios 或快照区段的变化。请先处理待生效配置，审阅期间避免并发编辑或启动。

状态目录保存原始自有字段，日志目录保存每轮触发事件、dmesg、codec、引擎和范围检查。原始日志可能包含主机身份和 VM 配置，不应提交到公共仓库。

```sh
idisp-ctl disable /etc/pve-idisp-guard/200.conf
# 准备好后，仅停止目标 VM 并等待原生驱动接回
qm stop 200
idisp-ctl rollback /etc/pve-idisp-guard/200.conf
```

停用服务会在可达时恢复当前进程的 reboot action。持久化的启动参数需在 VM 停止后回滚；在移除前，新进程仍会将重启转为关闭。完整回滚只恢复本项目管理的四个 VM 字段，保留其后其他配置变化及所有日志，不重启宿主、不替换共享 VFIO、不更改网络。

构建、软件测试和本机运行验证见 [验证记录](docs/validation.md)。实际扬声器出声、持续 PCM、所有 bugcheck 类型和长期稳定性需单独验证。HDA 停止或原生 GPU 初始化失败时，控制器保持 VM 停止并锁定；codec 应答不能单独证明 GPU 健康。客体停留在蓝屏而未发出重启请求时，不会触发自动恢复。
