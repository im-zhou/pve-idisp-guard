# 首次安装与编译向导

本文按执行顺序说明如何在一台符合支持条件的 PVE 上编译、安装和验收本项目。它是一份手动安装教程，没有交互式安装器。已有运行部署应按 [升级说明](../README.zh-CN.md#apt-升级与内核兼容性) 操作，不要重复首次登记。

本项目负责 GPU/HDA 复位保护和 VM 冷重启恢复。开始前，目标 Windows VM 应已能在干净硬件状态下正常使用核显与显示音频直通。PVE 安装、IOMMU 启用、VM 创建、固件及 Windows 驱动安装不属于本文流程；这些基础配置需要先完成。

## 1. 确认适用条件和操作位置

所有命令均在 **PVE 宿主机的 root Bash 终端**执行，可以使用 PVE 网页中的节点 Shell 或 SSH。不要在 Windows、网络虚拟机或本地 PowerShell 中执行。

| 项目 | 当前已验证条件 |
| --- | --- |
| 硬件 | i5-12600H / Alder Lake-P |
| GPU | `0000:00:02.0`，`8086:46a6` |
| HDA | `0000:00:1f.3`，`8086:51c8` |
| 显示路径 | pipe A / DDI A / DP-SST，DP 转 HDMI |
| 原生 codec | `14f11f87`、`8086281c` |
| 内核 | `7.0.14-32-pve`，x86_64 |
| 软件基线 | Debian 13 / PVE 9.3.1，QEMU 包 11.1.3-4，qemu-server 9.2.24 |

其他核显、内核、显示管线和 IOMMU 分组需要移植与验证。仅 CPU 同为 12 代或能成功编译，不能据此判断适用。实际显示管线由后面的原生采样验证。

下文用 **VM 200** 举例。先将下面的 `200` 改为自己的 Windows VM ID；不要选择负责网络的 VM。后续命令使用这些变量，需在同一终端会话执行；重开终端后重新设置它们。

```sh
IDISP_VM=200
IDISP_CONFIG=/etc/pve-idisp-guard/$IDISP_VM.conf
IDISP_KERNEL=$(uname -r)
uname -r
uname -m
pveversion
qm status "$IDISP_VM"
qm config "$IDISP_VM"
```

确认正在运行的内核和硬件符合上表。VM 配置必须已有 GPU `hostpci0` 和 HDA `hostpci1`，不能把其他直通设备误当作它们。保留本机已有的 ROM、固件和核显选项；仓库不分发 ROM，也没有要求所有机器使用同一个 ROM 文件名。

检查 PCI ID 和 HDA 的 IOMMU 分组：

```sh
for IDISP_DEVICE in 0000:00:02.0 0000:00:1f.3; do
    printf '\n%s\n' "$IDISP_DEVICE"
    cat "/sys/bus/pci/devices/$IDISP_DEVICE/vendor" "/sys/bus/pci/devices/$IDISP_DEVICE/device"
done
find -L /sys/bus/pci/devices/0000:00:1f.3/iommu_group/devices \
    -mindepth 1 -maxdepth 1 -printf '%f\n' | sort
```

两组 ID 应分别为 `0x8086 / 0x46a6` 和 `0x8086 / 0x51c8`。HDA 分组必须恰好包含 `0000:00:1f.0`、`.3`、`.4`、`.5` 四个功能。项目不操作 `.0`，运行目标 VM 时会临时解绑 `.4` 的 SMBus 和 `.5` 的 SPI。若分组不同或这些辅助设备承担本机其他任务，停止安装并先审阅适配条件。

整个流程不要求重启 PVE。编译可以在目标 VM 运行时进行；设备登记与测试安排在仅停止目标 VM 的维护窗口内。

## 2. 安装编译依赖

确认 Debian/PVE 软件源可用后，以 root 执行这一条命令：

```sh
apt update && apt install -y --no-install-recommends build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole git jq "proxmox-headers-$(uname -r)"
```

它安装 C/Shell 构建与测试所需的工具，不需要 Python。`apt install` 可能为满足依赖更新相关包，应先审阅安装计划；这里不执行系统全量升级。

headers 必须匹配 `uname -r` 的完整版本。找不到 `proxmox-headers-7.0.14-32-pve` 时，先解决软件源或取得对应的官方包，不要用其他版本的 headers 代替。运行还依赖 PVE 已提供的 VFIO/IOMMU、DRM/HDA、原生驱动、systemd 和管理工具，依赖说明见 [README](../README.zh-CN.md#构建与安装)。

## 3. 获取源码

任选一种方式，在一个新的源码目录中操作，不覆盖已有部署目录。

### 方式 A：Git 克隆

从项目实际 GitHub 页面复制克隆地址，执行后在提示处粘贴：

```sh
install -d -m 0700 /root/src
cd /root/src
read -r -p '仓库克隆地址: ' IDISP_REPO_URL
git clone "$IDISP_REPO_URL" pve-idisp-guard && cd pve-idisp-guard
```

### 方式 B：源码压缩包

将可信发布包和校验文件传到 PVE，核对 SHA256 后解压。以下文件名以 `0.4.0-rc6` 源码包为例，实际名称按下载文件调整。

```sh
install -d -m 0700 /root/src
cd /root/src
tar -xzf /root/pve-idisp-guard-0.4.0-rc6.tar.gz
cd pve-idisp-guard-0.4.0-rc6
```

源码包不含 `.git` 也可以编译和安装。进入源码根目录后，确认能看到 `Makefile`、`VERSION`、`src/`、`examples/` 和 `docs/`。下文的 `make`、`build/` 和 `examples/` 均以这个目录为起点。

## 4. 编译并检查产物

按顺序执行；任何一步失败都先解决错误，不继续安装：

```sh
make CC=gcc-14 &&
make check CC=gcc-14 &&
make check-integration CC=gcc-14 &&
make modules
```

用户态测试和 QMP 模拟测试使用临时目录，不接管 PCI 设备或实际 VM。集成测试需要 root。模块构建使用低调度优先级、单任务编译，不会加载模块。

成功后应有：

| 产物 | 用途 |
| --- | --- |
| `build/idisp-ctl` | 控制程序 |
| `build/idisp-daemon` | 常驻恢复进程 |
| `build/7.0.14-32-pve/pve_idisp_live.ko` | 本机内核模块 |
| `build/7.0.14-32-pve/driver-build.log` | 模块构建日志，失败时先看这里 |
| `build/7.0.14-32-pve/SHA256SUMS` | 本次模块校验值 |

核对模块版本和校验值：

```sh
modinfo -F vermagic "build/$IDISP_KERNEL/pve_idisp_live.ko"
(cd "build/$IDISP_KERNEL" && sha256sum -c SHA256SUMS)
IDISP_HASH=$(sha256sum "build/$IDISP_KERNEL/pve_idisp_live.ko" | cut -d' ' -f1)
printf '%s\n' "$IDISP_HASH"
```

vermagic 必须以当前完整内核版本开头，校验结果应为 `OK`。不要手动 `insmod` 或 `modprobe` 试加载，后面的控制程序负责按正确模式加载。

启用 Secure Boot 或强制模块签名的系统还需按本机信任链签名并信任该模块；手动构建不会自动完成密钥登记。应在签名后重新生成 `SHA256SUMS` 并计算 `IDISP_HASH`，然后再继续。DKMS 生成签名也不代表签名密钥已受信任，见 [签名说明](dkms.zh-CN.md#失败签名与移除)。

## 5. 安装程序并生成首次配置

执行前确认这是首次部署：如果 `idisp-ctl` 已安装，或 `/etc/pve-idisp-guard/`、目标 VM 的状态目录中已有登记资料，先检查现有版本与用途，转用升级流程。不要用下面的 `make install` 覆盖一套仍在运行的部署。

```sh
make install
idisp-ctl --help
```

默认安装控制程序、守护进程、内部 Shell 文件和 systemd 模板，不启动 VM、不加载模块、不修改 VM 配置。各文件路径和作用见 [安装验收目录](runtime-example.zh-CN.md#1-固定安装文件)。

以下命令由模板生成自己 VM 的配置，并写入刚编译的模块哈希。首次安装保持固定内核/哈希；验收后再启用 `auto`。这里使用防覆盖写入，已存在配置时会报错，不能删掉旧配置后强行继续：

```sh
install -d -m 0700 /etc/pve-idisp-guard
(
    set -eC
    umask 077
    test "${IDISP_KERNEL:?}" = "$(uname -r)"
    [[ $(modinfo -F vermagic "build/$IDISP_KERNEL/pve_idisp_live.ko") == "$IDISP_KERNEL "* ]]
    [[ ${IDISP_VM:?} =~ ^[1-9][0-9]{2,5}$ ]]
    [[ ${IDISP_HASH:?} =~ ^[0-9a-f]{64}$ ]]
    test "$IDISP_CONFIG" = "/etc/pve-idisp-guard/$IDISP_VM.conf"
    sed -e "s/^VMID=.*/VMID=$IDISP_VM/" \
        -e "s/^EXPECTED_KERNEL=.*/EXPECTED_KERNEL=$IDISP_KERNEL/" \
        -e "s#^STATE_DIR=.*#STATE_DIR=/var/lib/pve-idisp-guard/$IDISP_VM#" \
        -e "s#^LOG_DIR=.*#LOG_DIR=/var/log/pve-idisp-guard/$IDISP_VM#" \
        -e "s/^MODULE_SHA256=.*/MODULE_SHA256=$IDISP_HASH/" \
        examples/adlp.conf > "$IDISP_CONFIG"
)
stat -c '%U:%G %a %n' "$IDISP_CONFIG"
cat "$IDISP_CONFIG"
```

权限应为 `root:root 600`；确认 VM ID、状态/日志路径和哈希一致。配置格式是 `KEY=value`，不要给值添加引号、空格或 Shell 命令。

## 6. 保存基线，只停止目标 VM

先备份 VM 磁盘和 Windows 内的重要数据。项目保存的配置与日志不能替代磁盘备份。以下另外保存安装前配置和宿主日志，不修改其他 VM：

```sh
IDISP_BACKUP=/root/pve-idisp-first-install/$IDISP_VM/$(date +%Y%m%d-%H%M%S)
install -d -m 0700 "$IDISP_BACKUP"
qm config "$IDISP_VM" > "$IDISP_BACKUP/vm.conf"
cp "$IDISP_CONFIG" "$IDISP_BACKUP/project.conf"
dmesg > "$IDISP_BACKUP/dmesg.txt"
uname -r > "$IDISP_BACKUP/kernel.txt"
```

在 Windows 保存工作并正常关机，也可以向目标 VM 发出正常关机请求：

```sh
qm shutdown "$IDISP_VM" --timeout 60
qm status "$IDISP_VM"
```

已停止的 VM 可跳过关机命令。只有状态为 `stopped` 才继续；超时则先处理关机原因，不自动改用强停。

确认设备已归还原生驱动：

```sh
for IDISP_DEVICE in 0000:00:02.0 0000:00:1f.3 0000:00:1f.4 0000:00:1f.5; do
    printf '%s ' "$IDISP_DEVICE"
    readlink -f "/sys/bus/pci/devices/$IDISP_DEVICE/driver"
done
idisp-ctl codec 0000:00:1f.3 0x14f11f87 0x8086281c
```

四个驱动应依次为 `i915`、`snd_hda_intel`、`i801_smbus`、`intel-spi`，codec 查询应实际返回两个预期 vendor ID 且退出成功。声卡直通运行期间没有宿主 ALSA 设备是正常的，这项检查只在目标 VM 停止且 HDA 回到原生驱动后做。

仅停止使用普通 `vfio-pci` 的 VM，不保证设备会自动回到原生驱动。如果仍是 `vfio-pci`、没有驱动或 codec 不响应，先用本机原有设备管理流程恢复；不要继续 `prepare`，也不要卸载其他 VM 使用的共享 VFIO 模块或批量修改绑定规则。

原生 seed 采样需要活动的受支持显示路径和两个实际帧推进。首次登记前将显示器通电并接好 DP 转 HDMI，避免原生管线未启用。后续 `prepare` 还会核对五个原生引擎空闲、显示路径和内核健康；codec 成功不等于全部条件通过。

此外，在 PVE“数据中心 → 存储 → local → 编辑”中确认内容类型包含 **Snippets/片段**，保留原有其他内容类型。默认 hook 使用 `local:snippets`；选择其他支持片段的目录存储时，在项目配置中添加 `STORAGE=存储ID`。若 VM 已有 hook 或 QEMU action 参数，先完成职责合并和审阅，不能直接覆盖。

## 7. 登记原生状态和接入 hook

逐条执行并检查结果：

```sh
idisp-ctl check "$IDISP_CONFIG"
```

这一步检查内核、PCI ID 和分组，并打印 GPU/HDA 所属驱动；它不代替完整健康验证。

```sh
idisp-ctl prepare "$IDISP_CONFIG" "build/$IDISP_KERNEL"
```

成功应显示 `Prepared state: ... VM configuration unchanged.`。它复制模块、校验哈希/接口、保存原始配置和日志，并临时加载 `mode=snapshot` 只读采集原生 seed，随后卸载采样实例。此时不接管直通、不复位设备、不更改 VM 配置。

若失败，保存输出和状态目录后先排查。中途失败可能已经留下首次登记资料；不要删除 `install/original.json` 或反复重跑来绕过 `installation already prepared`。

```sh
idisp-ctl activate "$IDISP_CONFIG"
qm config "$IDISP_VM"
```

成功应显示 `Activated VM ... VM remains stopped.`。该步骤通过 PVE digest 更新本项目管理的四个字段：`hostpci0`、`hostpci1`、`hookscript`、`args`。GPU/HDA 增加 `driver=keep`；hook 指向生成入口；QEMU 增加独立事件 socket 和 `-action reboot=shutdown`。已有 PCI 选项及其他参数保留。VM 仍停止。

出现已有 hook、参数冲突或生成文件已存在时，应停止并检查。`--replace-hook` 是明确替换入口，不是通用安装选项。准备/接入失败不能一律使用完整回滚：完整回滚依赖成功保存的接入记录，应先确认失败发生在哪一步。

## 8. 启用恢复服务并首次启动

```sh
idisp-ctl enable "$IDISP_CONFIG"
systemctl is-enabled "pve-idisp-recover@$IDISP_VM.service"
systemctl is-active "pve-idisp-recover@$IDISP_VM.service"
idisp-ctl status "$IDISP_CONFIG"
```

服务应为 `enabled`、`active`，VM 停止时控制器处于 `idle`，不会自行启动 VM。然后手动启动：

```sh
qm start "$IDISP_VM"
qm status "$IDISP_VM"
idisp-ctl status "$IDISP_CONFIG"
journalctl -u "pve-idisp-recover@$IDISP_VM.service" -b -n 80 --no-pager
```

等待 Windows 启动，控制器应转为 `watch` 且 `locked=false`。GPU/HDA 此时由 `pve-idisp-live` 管理；`/sys/module/pve_idisp_live/parameters/mode` 应为 `guard`、`faulted` 为 `N`、`last_result` 为 `0`。实际查询命令及完整路径见 [运行验收](runtime-example.zh-CN.md)。

在 Windows 设备管理器确认核显正常、无代码 43，显示音频及对应显示器输出设备存在。有条件时再播放声音确认扬声器实际出声；设备枚举正常不能代替听音结果。

## 9. 分步验收重启和停止行为

每次只测试一个操作，待恢复稳定、检查设备和日志后再进行下一项。自动恢复默认在 600 秒内最多启动 3 次，连续测试可能用完预算。

1. **正常重启**：保存 Windows 工作，在 Windows 内选择一次“重启”。旧 QEMU 应完整退出，原生检查通过后自动冷启动新的进程；等待 `watch`，再检查核显和显示音频。恢复包含关闭、检查及退避，并非瞬时重启。
2. **正常关机**：在 Windows 内选择“关机”。VM 应保持停止，服务进入等待，不自动拉起。此时可重复第 6 步的原生所有权和 codec 检查，再手动 `qm start "$IDISP_VM"`。
3. **可选强停**：确认重要数据有备份且 Windows 无未保存工作后，执行下面命令。强停存在客体文件系统和数据风险，不属于首次安装的必需动作。

```sh
qm stop "$IDISP_VM"
qm status "$IDISP_VM"
idisp-ctl status "$IDISP_CONFIG"
```

等待退出清理完成，VM 应持续停止；原生检查通过后，再手动启动并检查设备。不要首次安装就用 NotMyFault 连续触发蓝屏。蓝屏恢复依赖明确的客体重启请求；停留在蓝屏且未发出该请求时，控制器不会主动强停它。

## 10. 验收后启用可选自动化

基础流程成功后，可导入当前已验证模块，避免以后手抄内核版本和哈希：

```sh
idisp-ctl kernel-auto "$IDISP_CONFIG"
idisp-ctl kernel-status "$IDISP_CONFIG"
```

该命令生成批准记录并把配置中的内核和哈希同时设为 `auto`，不重载驱动或重启 VM。原批准对象优先。没有当前内核登记目录时，会自动选择已安装且校验通过的 DKMS 模块，详见[模块选择](kernel-selection.zh-CN.md)。

需要随内核安装自动编译时，再接入 [DKMS](dkms.zh-CN.md)。DKMS 不覆盖已批准对象，也不会从 GitHub 更新项目源码。首次使用新内核时仍需验证设备和客体生命周期。

## 11. 常见问题与停止条件

| 现象 | 下一步 |
| --- | --- |
| `kernel differs` / `unsupported kernel release format` | 检查完整运行内核与固定配置是否一致，自动选择要求标准 PVE 内核版本格式 |
| headers 包不存在 / 模块构建失败 | 检查软件源、完整内核版本及 `driver-build.log`，不要继续安装 |
| `module artifact changed` / vermagic 不符 | 核对选中的文件、内核、签名后的哈希和批准记录，不将重新计算哈希作为绕过检查的手段 |
| `Key was rejected` / 签名相关拒绝 | 检查模块签名和内核信任链，按本机 Secure Boot 流程处理 |
| `native owners not restored` | 只检查目标设备归属；先恢复本机原生驱动，不卸载共享 VFIO |
| `engine register map differs` / 引擎忙 / codec 超时 | 保留 dmesg、引擎及 codec 证据，停止设备测试；codec 成功不足以忽略引擎检查 |
| seed、帧推进或显示路径检查失败 | 检查显示器连接、原生 i915 和实际管线；不要写入猜测的寄存器值 |
| `installation already prepared` / 已有 hook | 查看首次登记与接入记录，确认是否在现有部署上误跑；不要删除记录或盲目替换 hook |
| `VM configuration changed` | 停机后执行 `idisp-ctl re-enroll CONFIG` 审阅非保护字段，不覆盖 `expected-vm.conf` 以强行通过 |
| `auto` 找不到可用模块 | 检查已有登记目录是否完整，再用 `dkms status` 和 `modinfo` 核对当前内核的安装结果，参阅 [DKMS 排查](dkms.zh-CN.md) |
| 服务 active，但 `locked=true` | 查看持久状态中的锁定原因及日志，先排查；重启服务不会清锁或补发启动 |
| Windows 重启后只关机 | 检查控制器是否监控、锁定或被停用，以及是否收到重启意图、原生检查是否通过；不要反复强启 |

排查先使用 `idisp-ctl status "$IDISP_CONFIG"`、服务 journal 和配置中 `LOG_DIR` 下的本轮日志。确认原因解除、设备健康后才执行 `idisp-ctl unlock "$IDISP_CONFIG"`；默认保留已用预算，不为反复试错直接加 `--reset-budget`。

原始日志和 VM 配置可能含本机身份及私有信息，提交 issue 前应脱敏。当前软件测试、实机验证及覆盖限制见 [验证记录](validation.md)。

## 12. 停用和回滚

完整回滚适用于已经成功 `activate` 的部署。先保存 Windows 工作并正常关闭目标 VM，确认 `stopped` 且设备已回到健康原生状态，然后执行：

```sh
idisp-ctl disable "$IDISP_CONFIG"
idisp-ctl rollback "$IDISP_CONFIG"
qm config "$IDISP_VM"
```

回滚通过当前 PVE digest 恢复本项目管理的四个 VM 字段，保留后来其他字段的变更、程序、模块副本和日志。若受管字段已被其他操作改动，会拒绝覆盖，应先比较记录。不要把安装前的整个 VM 配置直接覆盖回去。

仅停用服务不会移除持久 QEMU 启动参数；在完成回滚前，新启动进程仍可能将客体重启转为关闭。回滚不会重启宿主或其他 VM，也不会修复已经失去响应的硬件。健康检查失败时应保存证据并停止测试，不通过删除 hook、故障标记或批准记录强行开机。
