# DKMS 自动构建

从 `0.4.0-rc6` 起，DKMS 和 `make modules` 都使用目标内核的 headers 构建，不再按内核版本跳过。目标架构仍为 x86_64。编译器默认使用 `gcc-14`。构建会检测目标头文件中 DMA-BUF 通知接口的名称，并核对产物的 vermagic 与未解析符号。

| 场景 | 行为 |
| --- | --- |
| PVE 内核安装钩子运行，匹配的 headers 已就绪 | DKMS 尝试编译、签名和安装已登记的项目版本 |
| 编译、vermagic 或私有 VFIO 符号检查失败 | 返回非零，终止这次模块构建，输出失败阶段和日志位置 |
| 系统钩子找不到 headers | 可能跳过构建且返回成功，必须检查新内核的安装状态 |
| 只升级 GCC、QEMU 或其他用户态依赖 | 不保证触发 DKMS，已登记的源码也不会自动更新 |
| 正在运行的 VM | 项目不会热替换当前驱动、解绑设备或重启 VM |
| 切换到新 PVE 内核，配置已启用 `auto` | 优先使用批准对象。没有该内核登记目录时，允许自动选用通过校验的 DKMS 安装产物 |

实机硬件验证范围见[验证记录](validation.md)。每个新内核仍需在维护窗口检查原生采样、直通、正常关机、Windows 重启和冷恢复。请保留上一个可用内核、对应 headers 和项目的批准对象。

## 安装与登记

先完成 [基础安装和目标 VM 登记](first-install.zh-CN.md)。以 root 在项目根目录操作，示例 VM ID 为 200。默认系列可安装以下包。

```sh
apt install --no-install-recommends dkms "proxmox-headers-$(uname -r)" proxmox-default-headers
```

完整版本包供当前内核构建，元包负责跟踪后续版本。使用特定系列时，检查对应元包，例如 `proxmox-headers-7.0` 或 `proxmox-headers-7.3`。默认元包不一定覆盖另行选用的内核系列。检查软件源和拟安装版本后再继续。

```sh
conf=/etc/pve-idisp-guard/200.conf
idisp-ctl dkms-install "$conf" "$PWD"
idisp-ctl dkms-status "$conf"
```

登记会将必要源码复制到 `/usr/src/pve-idisp-guard-<VERSION>` 并依次执行 `dkms add`、`build`、`install`。日志、配置副本和状态保存在 `<STATE_DIR>/install/dkms-<VERSION>-*/`。同版本源码目录已存在时拒绝覆盖。固定模式需要匹配当前运行内核。已有 `auto` 配置可在当前内核尚无可用模块时登记新版。

## 升级已有部署

先确认没有正在执行的恢复、启动或停止任务。保留当前程序、配置、基准、批准记录和旧 DKMS 源码。使用干净的新版本检出目录。下面以已启用守护服务的 VM 102 为例，其他部署替换 VM ID。服务重启期间请避免客体重启。

```sh
set -e
conf=/etc/pve-idisp-guard/102.conf
unit=pve-idisp-recover@102.service
make check CC=gcc-14
make check-integration CC=gcc-14
idisp-ctl status "$conf"
```

确认上述检查正常，再安装新版。可在安装用户态文件前从新检出目录执行登记，这样构建失败会先中止，当前服务继续工作。

```sh
set -e
bash runtime/idisp-functions.sh admin dkms-install "$conf" "$PWD"
systemctl stop "$unit"
make install CC=gcc-14
systemctl daemon-reload
systemctl start "$unit"
idisp-ctl dkms-status "$conf"
idisp-ctl kernel-status "$conf"
idisp-ctl status "$conf"
```

若安装文件时失败，恢复已备份的用户态文件和服务模板，重新加载 systemd 并启动服务。运行中的 VM 应回到 `locked=false`、`phase=watch`，并在日志出现新的 `armed` 事件。已有锁定不会自动清除。升级不需要重复执行 `prepare`、`activate` 或修改 VM 基准。已启用 `auto` 时也无需重复执行 `kernel-auto`。

从 rc4 升级后，同一内核可能同时显示 rc4 为 `built`、rc6 为 `installed`。检查活动安装版本即可。当前内核仍可使用原批准对象。没有验证其他内核的可用性之前请保留旧版本，详见[模块选择顺序](kernel-selection.zh-CN.md)。

## 在当前内核切换私有模块

适用于当前运行内核已装好新 DKMS 模块，`kernel-status` 仍显示 `dkms-boot` 的情况。只更换本次开机的模块副本，无需重启宿主机。若要切换到另一个 PVE 内核，仍需安排引导新内核。固定配置、批准对象和首次启动前的 `dkms-installed` 均不适用。

如果本次只更新控制工具，在源码目录以 root 执行以下命令。它们更新 `idisp-ctl` 和 `idisp-functions.sh`，保留守护进程、服务配置和 DKMS 登记。请勿重复执行同版本的 `dkms-install`。

```bash
make check CC=gcc-14 && make install-control CC=gcc-14
idisp-ctl --help | grep driver-update
```

先正常关闭目标 VM，等待设备回到原生驱动，恢复状态为 `idle` 且未锁定。确认没有其他维护任务，再执行预检。

```bash
conf=/etc/pve-idisp-guard/102.conf
idisp-ctl kernel-status "$conf"
idisp-ctl driver-update "$conf" --check
```

预检会在当前启动目录临时解压并校验候选模块，检测文件系统与 GNU `mv --exchange --no-copy` 能力，退出时清理临时副本。它不会卸载、加载模块或替换当前选择。核对目标 SHA256 和 srcversion 后执行切换。

```bash
idisp-ctl driver-update "$conf" &&
    idisp-ctl kernel-status "$conf" &&
    cat /sys/module/pve_idisp_live/srcversion &&
    modinfo -F srcversion pve_idisp_live
```

命令会再次检查条件，持有 PVE 的 VM 配置锁，只重载未被引用、没有绑定设备的 `pve_idisp_live`。它复用本次开机的显示参数，确认新模块处于 guard 模式、计数器为零、原生设备正常后，才原子交换副本。相同哈希会跳过重载。成功后选择来源仍为 `dkms-boot`，上面两个 srcversion 应一致。确认输出正确后再手动启动 VM。

切换出错时命令会尝试恢复原状态。若提示 `recovery incomplete`，保持 VM 停止，检查报错所列目录及内核日志。成功切换后也可在本次开机内、VM 停止且满足同样检查时执行 `idisp-ctl driver-update "$conf" --rollback`，恢复上次副本。该操作保留磁盘上的 DKMS 安装，下次开机重新按[选择顺序](kernel-selection.zh-CN.md)解析。单独的 `idisp-ctl rollback` 用于撤销 VM 部署，切勿混用。

## APT 升级后、切换内核前

`apt update` 只刷新索引。完成内核包升级后，按**新安装的完整内核版本**检查，不能只看当前的 `uname -r`。以下版本仅为示例。

```sh
target=7.0.14-37-pve
test -f "/lib/modules/$target/build/Makefile"
dkms status -m pve-idisp-guard -k "$target"
modinfo -k "$target" -n pve_idisp_live
modinfo -k "$target" -F vermagic pve_idisp_live
dpkg --audit
```

确认预期版本显示 `installed` 且没有差异警告，vermagic 的第一个字段等于目标内核版本，dpkg 没有未完成配置的包。若缺少 headers，安装准确匹配的 `proxmox-headers-$target` 后执行 `dkms autoinstall -k "$target"`，再重复检查。单独安装 headers 时不能假定所有发行版都会重跑钩子。

切换内核后，以 `idisp-ctl kernel-status "$conf"` 查看实际选择。首次受保护启动前可能显示 `dkms-installed`，此后通常显示 `dkms-boot`。运行副本与安装文件的哈希可能因压缩或原有批准记录不同而有差异。

## 失败、签名与移除

DKMS 返回构建错误时，PVE 内核安装钩子可以使对应包配置失败。APT 可能在处理其他已排队的包后返回错误，已安装的包不会自动回滚。请保留当前运行内核，先查看以下日志。

- 登记失败看 `<STATE_DIR>/install/dkms-<VERSION>-*/dkms.log`。
- 编译失败看 `/var/lib/dkms/pve-idisp-guard/<VERSION>/build/make.log`。
- 已完成的构建看 `/var/lib/dkms/pve-idisp-guard/<VERSION>/<KERNEL>/x86_64/log/make.log`。

若源码已经登记且仅缺构建依赖，补齐后可运行 `dkms build -m pve-idisp-guard -v "$version" -k "$target"`，成功后再执行相同参数的 `dkms install`。将 `version` 设为实际登记版本。若需移植驱动，使用新版本重新登记。确认模块安装正常后再处理尚未配置完成的软件包。

DKMS 按系统配置签名。Secure Boot 或强制签名环境需要内核信任对应密钥。项目不会导入 MOK、修改启动设置或 DKMS 全局配置。自定义 `modprobe_on_install` 或事务钩子需单独核对。

移除前确认没有其他内核依赖该版本。以下命令按指定版本移除全部 DKMS 安装记录和产物，保留源码目录、每 VM 的独立副本、配置、恢复预算和日志。

```sh
idisp-ctl dkms-remove "$conf" "$version"
```

参阅 [Debian DKMS 手册](https://manpages.debian.org/trixie/dkms/dkms.8.en.html) 和 [Linux 内核接口说明](https://docs.kernel.org/process/stable-api-nonsense.html)。
