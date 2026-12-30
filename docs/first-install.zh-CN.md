# 首次安装

PVE 9（x86_64），参考内核 `7.0.14-32-pve`

| 设备 | PCI 地址 | 硬件 ID |
| --- | --- | --- |
| `hostpci0` GPU | `0000:00:02.0` | `8086:46a6` |
| `hostpci1` HDA | `0000:00:1f.3` | `8086:51c8` |

## 准备

- 按表配置直通，关闭虚拟机，确认设备由原生驱动接管
- HDA 的 IOMMU 组应仅含 `00:1f.0`、`.3`、`.4`、`.5`，直通期间会解绑 SMBus 和 SPI
- `local` 存储须启用 `snippets` 并支持符号链接
- 整合已有 hook，核对 `activate` 将修改的 `hostpci0`、`hostpci1`、`args` 和 `hookscript`

安装前查看 VM 当前配置，把 `200` 换成实际 VMID

```bash
qm config 200 --current 1
```

## 安装

以 root 身份在宿主机的项目源码根目录执行，将命令和文件路径中的 `200` 换成实际 VMID

先确认运行中的内核版本，安装对应头文件和编译依赖

```bash
uname -r
```

以下以 `7.0.14-32-pve` 为例，头文件包名中的内核版本须与 `uname -r` 输出一致

```bash
apt install --no-install-recommends build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole jq dkms kmod psmisc iproute2 zstd xz-utils gzip proxmox-headers-7.0.14-32-pve
```

安装程序并创建 VM 配置，若配置已存在则停止，避免覆盖

```bash
(
    set -e
    test ! -e /opt/pve-idisp-guard/config/200.conf
    test ! -L /opt/pve-idisp-guard/config/200.conf
    make install CC=gcc-14
    install -m 0600 examples/adlp.conf /opt/pve-idisp-guard/config/200.conf
    sed -i 's/^VMID=.*/VMID=200/' /opt/pve-idisp-guard/config/200.conf
)
```

在源码根目录安装驱动，末尾的 `.` 表示当前目录，同一宿主机已登记该版本时跳过这一步

```bash
idisp-ctl dkms-install 200 .
```

逐条检查并启用服务，遇到错误先停止

```bash
idisp-ctl dkms-status 200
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
