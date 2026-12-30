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
- 整合已有 hook，备份 `activate` 将修改的 `hostpci0`、`hostpci1`、`args` 和 `hookscript`

## 安装

将 `200` 换成目标 VMID，以 root 身份在宿主机源码根目录执行

同一宿主机已登记该版本时，跳过 `dkms-install`

```bash
(
set -e
vm=200
conf=/opt/pve-idisp-guard/config/$vm.conf
[[ ! -e $conf && ! -L $conf ]] || { echo "配置已存在 $conf" >&2; exit 1; }

apt install --no-install-recommends build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole jq dkms kmod psmisc iproute2 zstd xz-utils gzip "proxmox-headers-$(uname -r)"
make install CC=gcc-14
install -m 0600 examples/adlp.conf "$conf"
sed -i "s/^VMID=.*/VMID=$vm/" "$conf"

idisp-ctl dkms-install "$vm" "$PWD"
idisp-ctl dkms-status "$vm"
idisp-ctl check "$vm"
idisp-ctl prepare "$vm"
idisp-ctl activate "$vm"
idisp-ctl enable "$vm"
)
```

## 验证

1. 确认 DKMS 显示 `installed`
2. 启动虚拟机，运行 `idisp-ctl status 200`，确认 `phase` 为 `watch`、`locked` 为 `false`
3. 重启 Windows，确认仅启动一次且音频正常
4. 正常关机后应保持停机

[运维](../README.zh-CN.md#运维)
