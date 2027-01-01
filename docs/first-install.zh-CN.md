# 首次安装

PVE 9（x86_64），参考内核 `7.0.14-32-pve`

| 设备 | PCI 地址 | 硬件 ID |
| --- | --- | --- |
| `hostpci0` GPU | `0000:00:02.0` | `8086:46a6` |
| `hostpci1` HDA | `0000:00:1f.3` | `8086:51c8` |

## 准备

- 按表配置直通，关闭虚拟机，确认设备由原生驱动接管
- 安装控制工具后，用 `idisp-ctl codec 0000:00:1f.3` 确认 HDMI/DP 编解码器（地址 2）返回 `0x8086281c`。此命令只查询显示音频
- 首次采样需要 Pipe A 活跃。复位时若仍有显示输出，驱动只支持 Pipe A / DDI A / DP-SST。`idisp-ctl check` 不检查显示路径
- HDA 的 IOMMU 组应仅含 `00:1f.0`、`.3`、`.4`、`.5`，直通期间会解绑 SMBus 和 SPI
- `local` 存储须启用 `snippets` 并支持符号链接
- 整合已有 hook，核对 `activate` 将修改的 `hostpci0`、`hostpci1`、`args` 和 `hookscript`

安装前查看 VM 当前配置，把 `200` 换成实际 VMID

```bash
qm config 200 --current 1
```

## 安装

以 root 身份在宿主机的项目源码根目录执行，将命令和文件路径中的 `200` 换成实际 VMID

安装编译依赖和当前内核的头文件

```bash
apt install --no-install-recommends "proxmox-headers-$(uname -r)" build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole jq dkms kmod psmisc zstd xz-utils gzip
```

### 安装宿主机驱动

以下命令逐条执行，遇到错误先停止。末尾的 `.` 表示当前源码目录。若宿主机已登记该版本，跳过 `dkms-install`，确认当前内核的状态为 `installed`

```bash
make install CC=gcc-14
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

程序、配置、驱动源码副本和运行状态统一存放在 `/opt/pve-idisp-guard/`。命令、Bash 补全、systemd 服务和 DKMS 源码入口使用软链接。DKMS 管理系统的构建目录和内核模块

### 接入虚拟机

每台 VM 单独创建配置，若配置已存在则停止，避免覆盖

```bash
(
    set -e
    test ! -e /opt/pve-idisp-guard/config/200.conf
    test ! -L /opt/pve-idisp-guard/config/200.conf
    install -m 0600 examples/adlp.conf /opt/pve-idisp-guard/config/200.conf
    sed -i 's/^VMID=.*/VMID=200/' /opt/pve-idisp-guard/config/200.conf
)
```

逐条检查、准备并启用服务。首次准备会为本次宿主机启动缓存驱动并采集硬件参数。同一对设备一次只能由一台 VM 使用

```bash
idisp-ctl check 200
idisp-ctl prepare 200
idisp-ctl activate 200
idisp-ctl enable 200
```

## 验证

1. 确认 DKMS 显示 `installed`
2. 启动虚拟机，运行 `idisp-ctl status 200`，确认 `phase` 为 `watch`、`locked` 为 `false`
3. 重启 Windows，确认仅启动一次且音频正常
4. 正常关机后应保持停机

[运维](../README.zh-CN.md#运维) · [卸载与清理](uninstall.zh-CN.md)
