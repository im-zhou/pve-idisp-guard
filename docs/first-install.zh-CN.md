# 首次安装

[English](first-install.md) · [返回 README](../README.zh-CN.md) · [WinRE DMAR](#winre-dmar)

适用于 PVE 9（x86_64）。安装前对照[实测环境](../README.zh-CN.md#实测环境)核对硬件和显示接线。下文将 `200` 换成实际 VMID。

| 设备 | PCI 地址 | 硬件 ID |
| --- | --- | --- |
| `hostpci0` GPU | `0000:00:02.0` | `8086:46a6` |
| `hostpci1` HDA | `0000:00:1f.3` | `8086:51c8` |

## 准备

- 关闭 VM，用 `qm config 200 --current 1` 按表核对直通配置，确认设备已归还宿主机原生驱动。每项只填一个完整 PCI 地址，可在逗号后附加选项。仅直通核显时，须先单独配置 `hostpci1`。
- HDA 的 IOMMU 组应仅含 `00:1f.0`、`.3`、`.4`、`.5`。直通期间会解绑 SMBus 和 SPI 驱动。
- `local` 存储须启用 `snippets` 并支持符号链接。已有 hook 需先整合。`activate` 会修改 `hostpci0`、`hostpci1`、`args` 和 `hookscript`。

### 显示限制

首次采样至少点亮一台显示器。支持 DDI A/B、TC1–TC4 上的独立 HDMI 和 DP-SST 输出。每次复位重新检测 Pipe A–D 的活动路径，换接口无需改配置。`idisp-ctl check` 不检查显示路径。

仅 Pipe A / DDI A 单路 DP-SST 可保留画面，其他活动输出需在 VM 退出时先关屏。MST、重复端口、路由切换、活动的内屏电源时序、PSR、DSC、FEC、端口同步和拼接管线都可能阻止复位。`snapshot_blank_check` 仅反映宿主机采样时的状态。

独立 DP-SST 启用可变刷新率（VRR）时，驱动仅在能识别时序配置且帧计数正常时尝试关闭 VRR。若 VRR 状态不一致、存在待处理的推送或关闭超时，驱动会拒绝复位。不支持 HDMI VRR 或同时启用 HDCP 和 VRR。

HDCP 信令活动时仍拒绝复位。若其余检查通过，驱动仅尝试停止光标和显示平面的取数，保留链路和 HDCP 状态。若日志显示 `pipes=0x3 hdcp=0x2 planes_off=0x3`，表示 A、B 两条管线的平面都已确认关闭，B 管线有 HDCP 信令。即使两个掩码相同，也不能据此认定 DMA 已停止或手动换绑。检查 `faulted`、核显的 DMAR 日志和中断计数是否持续增长。

出现 `display shutdown verified` 后，还需确认 `GPU close reset OK` 和 `faulted=0`。若失败，查看 `journalctl -k -b` 中的管线和寄存器值，保持设备隔离。

## 安装

在宿主机源码根目录以 root 执行，遇错停止。当前内核已安装同版本模块时跳过 `dkms-install`。

```bash
apt install --no-install-recommends "proxmox-headers-$(uname -r)" build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole jq dkms kmod psmisc zstd xz-utils gzip
make install CC=gcc-14
idisp-ctl hardware-check
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

确认当前内核显示 `installed`。[宿主机预检](../README.zh-CN.md#接入前检查宿主机)检查已启用的接口，无法确认管线路由。如需单独复查，运行 `idisp-ctl codec 0000:00:1f.3`，确认该控制器地址 2 的显示音频编解码器返回 `0x8086281c`，声卡编号不限。

### 接入虚拟机

每台 VM 单独配置，同一对设备一次只能交给一台 VM。如需[规避 WinRE 下的 DMAR 错误](#winre-dmar)，在 `activate` 前设置。

```bash
(
    set -e
    test ! -e /opt/pve-idisp-guard/config/200.conf
    test ! -L /opt/pve-idisp-guard/config/200.conf
    install -m 0600 examples/adlp.conf /opt/pve-idisp-guard/config/200.conf
    sed -i 's/^VMID=.*/VMID=200/' /opt/pve-idisp-guard/config/200.conf
)
```

```bash
idisp-ctl check 200
idisp-ctl prepare 200
idisp-ctl activate 200
idisp-ctl enable 200
```

## 验证

启动 VM，运行 `idisp-ctl status 200`，确认 `phase=watch`、`locked=false`。重启 Windows，确认 VM 只自动启动一次且音频正常。正常关机后应保持停机。

## WinRE DMAR

连续执行 `qm reset` 和蓝屏测试后，Windows 进入自动修复。直接启动 WinRE 也能复现核显 `00:02.0` 的短时 `DMA Read NO_PASID` 错误（原因码 `0x06`）。

WinRE 初始化 Hyper-V SynIC 事件页时，QEMU 拆分了内存区域。VFIO 撤销并重建映射，核显预留显存约有 17 毫秒无法访问，IOMMU 拦截了显示取数请求。实测新增 26 次 DMAR 中断后计数停止增长，GPU 复位成功。若错误持续出现或 `faulted=1`，先排查复位日志。

### 可选规避方法

1. 首次执行 `activate` 前关闭 VM，运行 `qm showcmd 200 --pretty`，完整复制最后一个 `-cpu` 参数。
2. 仅将 `hv_synic` 和 `hv_stimer` 改为 `hv_synic=off` 和 `hv_stimer=off`，保留其他 CPU 选项。
3. 打开 `/etc/pve/qemu-server/200.conf`，将修改后的整段 `-cpu` 追加到 `args:` 行。没有该行则新建，已有自定义 `-cpu` 则原位修改。

测试机的 QEMU 11.0.3 配置示例

```text
-cpu host,-cet-ibt,-cet-ss,hv_evmcs,hv_ipi,hv_relaxed,hv_reset,hv_runtime,hv_spinlocks=0x1fff,hv_stimer=off,hv_synic=off,hv_time,hv_vapic,hv_vpindex,+kvm_pv_eoi,+kvm_pv_unhalt
```

激活前和 PVE 升级后，核对 `qm showcmd` 中最后一个 `-cpu`。已接入的 VM 会校验 `args`，`disable` 和 `re-enroll` 都不能解除这项限制。

关闭两项后，实测 WinRE 新增 **0** 次 DMAR 中断。可对比启动前后的 `grep -i dmar /proc/interrupts`，并查看 `journalctl -k -b`。[Hyper-V 合成计时器](https://www.qemu.org/docs/master/system/i386/hyperv.html)依赖 SynIC，关闭后部分 Windows 版本的空闲 CPU 占用可能上升。

[运维](../README.zh-CN.md#运维) · [卸载](uninstall.zh-CN.md)
