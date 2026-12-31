# 卸载与清理

[English](uninstall.md) · [返回 README](../README.zh-CN.md)

以 root 身份在宿主机的 Bash 中执行，示例中的 `200` 和 `0.7.1` 请替换为实际 VMID 和要卸载的版本号

仅卸载指定版本的驱动时执行第 1 节，完整卸载项目时从第 2 节开始

## 1. 卸载指定版本的驱动

`dkms-remove` 会从宿主机的**所有内核**卸载指定版本，无需 VM 配置

先检查已安装的版本，确认所有 VM 在当前内核和备用内核上都不再依赖该版本

```bash
uname -r
dkms status -m pve-idisp-guard
```

卸载指定版本并核对剩余登记

```bash
idisp-ctl dkms-remove 0.7.1
dkms status -m pve-idisp-guard
```

卸载时会删除该版本的 DKMS 登记、编译产物和以下两项

- 源码副本 `/opt/pve-idisp-guard/src/pve-idisp-guard-0.7.1`
- 软链接 `/usr/src/pve-idisp-guard-0.7.1`

Git 仓库、其他版本、VM 配置和宿主机本次启动的驱动缓存均保留，若仍需使用本项目，重启前请确认目标内核有可用的 `installed` 版本

## 2. 完整卸载前解除 VM 关联

每台已接入的 VM 都要执行本节，操作期间避免 HA 或其他任务自动启动 VM

正常关闭 VM，确认状态为 `stopped`，检查 GPU 和 HDA 已归还原生驱动，确认无待生效的 VM 配置变更

```bash
qm status 200
qm pending 200
idisp-ctl status 200
lspci -nnk -s 00:02.0
lspci -nnk -s 00:1f.3
```

核对无误后停用服务

```bash
idisp-ctl disable 200
```

### 手动恢复 VM 配置

`disable` 会保留 VM 配置，保持虚拟机关机，**仅移除本项目添加的参数**，保留其他直通选项和自定义 `args`

- **`hostpci0`、`hostpci1`**　移除项目添加的 `driver=keep`，若安装前已指定 `driver`，恢复原值，保留原有的 PCI 地址、`legacy-igd`、`romfile`、`pcie` 等设置
- **`args`**　只移除下列两段，保留其他参数，例如 `-set device.hostpci0.x-igd-lpc=on`，仅在没有剩余参数时删除 `args` 字段
  - `-qmp unix:/opt/pve-idisp-guard/vm/200/runtime/idisp-qmp,server=on,wait=off`（将路径中的 `200` 换成实际 VMID）
  - `-action reboot=shutdown`
- **`hookscript`**　解除本项目的 hook，若原有其他脚本则恢复原脚本，合并过的脚本只移除本项目的调用

### 删除项目 hook 软链接

先确认项目 hook、QMP 套接字和重启策略已移除，原有直通设置及自定义参数均已保留，以下示例使用默认的 `local` 存储，请按实际存储和路径核对软链接

```bash
qm config 200 --current 1
pvesm path local:snippets/pve-idisp-guard-200.sh
```

确认无误后执行

```bash
readlink /var/lib/vz/snippets/pve-idisp-guard-200.sh | grep -Fx '/opt/pve-idisp-guard/vm/200/runtime/hook.sh' && unlink /var/lib/vz/snippets/pve-idisp-guard-200.sh
```

## 3. 清理宿主机

仅当所有 VM 已解除关联，且宿主机不再需要本项目时执行，清理所有 DKMS 版本后再删除控制工具

确认没有设备绑定到私有驱动、模块引用数为零，若卸载失败立即停止，不要强制卸载

```bash
if [[ -d /sys/module/pve_idisp_live ]]; then
    ls -l /sys/bus/pci/drivers/pve-idisp-live/
    lsmod | grep '^pve_idisp_live '
fi
```

确认无占用后执行

```bash
if [[ -d /sys/module/pve_idisp_live ]]; then rmmod pve_idisp_live; fi
dkms status -m pve-idisp-guard
ls -l /opt/pve-idisp-guard/src/ /usr/src/
```

对清单中的每个版本分别执行，示例为 0.7.1，最后确认没有剩余登记、源码副本或项目版本链接

```bash
idisp-ctl dkms-remove 0.7.1
dkms status -m pve-idisp-guard
ls -la /opt/pve-idisp-guard/src/
find /usr/src -maxdepth 1 -name 'pve-idisp-guard-*' -ls
systemctl list-units --all 'pve-idisp-recover@*.service'
```

**以下命令会永久删除 `/opt/pve-idisp-guard/` 下的程序、配置、缓存和历史记录**，执行前确认目录中没有其他应用、Git 仓库或需要保留的文件

```bash
(
    set -eo pipefail
    test ! -d /sys/module/pve_idisp_live
    dkms status -m pve-idisp-guard | diff - /dev/null
    find /opt/pve-idisp-guard/src -mindepth 1 -maxdepth 1 -print -quit | diff - /dev/null
    readlink /usr/sbin/idisp-ctl | grep -Fx '/opt/pve-idisp-guard/bin/idisp-ctl'
    readlink /usr/lib/systemd/system/pve-idisp-recover@.service | grep -Fx '/opt/pve-idisp-guard/systemd/pve-idisp-recover@.service'
    readlink /usr/share/bash-completion/completions/idisp-ctl | grep -Fx '/opt/pve-idisp-guard/bin/idisp-ctl.bash'
    test ! -L /opt/pve-idisp-guard
    if mountpoint -q /opt/pve-idisp-guard; then exit 1; fi
    unlink /usr/sbin/idisp-ctl
    unlink /usr/lib/systemd/system/pve-idisp-recover@.service
    unlink /usr/share/bash-completion/completions/idisp-ctl
    rm -rf --one-file-system -- /opt/pve-idisp-guard
    systemctl daemon-reload
)
```

卸载完成后，确认 VM 在原有直通配置下正常启动
