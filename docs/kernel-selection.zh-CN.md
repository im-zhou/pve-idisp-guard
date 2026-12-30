# 按内核自动选择模块

固定模式只接受配置中的内核和模块 SHA256。**自 `0.4.0-rc6` 起，已有和新启用的 `auto` 配置在没有当前内核登记目录时，都会尝试使用本项目已安装的 DKMS 模块。** 这允许首次在尚未完成硬件验收的新内核上尝试受保护启动。需要严格固定版本与哈希时，请使用固定模式。

## 启用

首次部署按[安装指南](first-install.zh-CN.md)完成目标 VM 的启动、停止和重启恢复测试。然后导入当前已登记的模块。

```sh
conf=/etc/pve-idisp-guard/200.conf
idisp-ctl kernel-auto "$conf"
idisp-ctl kernel-status "$conf"
```

命令备份配置，保存已验证副本与哈希，并将以下两项同时更新。已经是 `auto` 时，重复执行不会将自动发现的 DKMS 产物标记为管理员批准。

```ini
EXPECTED_KERNEL=auto
MODULE_SHA256=auto
```

操作不会重新加载驱动、启动 VM 或清空恢复预算。

## 选择和校验

`idisp-ctl kernel-status` 与 `idisp-ctl dkms-status` 的 `Selection source` 显示当前选择来源。固定模式显示 `pinned`。自动模式按 `uname -r` 取得当前完整 PVE 内核版本，依次检查下列来源。

| 顺序 | 来源 | 条件 |
| --- | --- | --- |
| 1 | `approved` | 当前内核已有管理员登记目录，使用 `kernels/<KERNEL>/approved.json` 指向的 `modules/<SHA256>.ko` |
| 2 | `dkms-boot` | 当前内核尚无登记目录，本次宿主启动已有专用副本，核对 `boot/<BOOT_ID>/dkms/selected.json` 和同目录的 `pve_idisp_live.ko` |
| 3 | `dkms-installed` | 前两项均不存在，从 DKMS 为当前内核和架构实际安装的模块中选择 |

上述相对路径位于每 VM 的 `STATE_DIR` 下。已有登记目录或本次启动副本残缺、记录损坏、profile 不符、权限不安全或哈希不匹配，都会中止选择。不会改写记录，也不会退回到优先级更低的来源。

首次选择 DKMS 产物时要求同时满足以下条件。

- 架构为 x86_64，活动版本链接指向本项目当前内核的构建目录，`dkms status` 显示该版本已安装且无差异警告。
- `modinfo` 解析到当前内核的 `updates/dkms` 或 `kernel/drivers/vfio`。安装文件和 DKMS 存档均由 root 拥有，权限安全，SHA256 相同。
- 模块名为 `pve_idisp_live`，vermagic 匹配当前完整内核版本，提供原生采样、故障状态和保护模式所需的参数。

首次受保护启动的 pre-start 会在 VM 停止、设备属原生驱动时保存本次启动副本。复制后再次核对哈希，必要时解压 `.ko.xz`、`.ko.gz` 或 `.ko.zst`，并校验实际加载的文件。查询状态不会写入副本。后续控制器检查、停止接回和恢复使用相同的字节，即使软件包在运行中发生更新。下次宿主开机使用新的 boot ID，重新检查安装结果。

要在本次开机期间更换 `dkms-boot` 副本，必须停止目标 VM 并显式执行 [driver-update](dkms.zh-CN.md#在当前内核切换私有模块)。该命令保留原副本供回退，拒绝更改固定配置或批准记录。

选择模块后仍需通过内核、设备、IOMMU 分组、原生引擎、codec 和显示路径等检查。系统还会执行自身的模块签名与符号版本检查。DKMS 构建成功无法证明直通和完整复位流程可用。请保留上次硬件验证通过的内核作为回退选项。

## 固定已验证的对象

新内核使用合格的 DKMS 安装产物时，无需提前创建批准记录。若要让一个已验证对象在后续启动时优先于同内核的 DKMS 更新，可以显式批准。先验证原生采样、受保护启动、停止、客体重启和冷恢复。停止目标 VM，确认设备接回原生且私有模块已卸载，然后使用已验证的未压缩 `.ko`。

```sh
idisp-ctl kernel-approve "$conf" /absolute/path/validated/pve_idisp_live.ko
```

命令检查当前内核、设备 profile、原生引擎和 codec，以及模块哈希、vermagic 和接口，保存模块和批准记录并启用 `auto`。VM 保持停止。替换同一内核的批准记录时，旧记录备份在 `install/kernel-approval-*/approved-before.json`，旧对象保留。

## 回滚

切换 `auto` 前的配置备份位于 `install/kernel-auto-*/config-before`。恢复固定配置前，确认其内核版本、哈希及固定副本一致。回滚批准记录时，旧记录引用的对象必须仍存在且通过哈希检查。仅在目标 VM 已停止、原生设备健康、私有模块未加载时更换运行对象。保留恢复预算和日志。

## 兼容性贡献与 PR

请分别说明源码和 ABI 基线、寄存器及电源流程、测试设备和显示连接方式。独立列出编译结果、模块选择测试、实机采样、关机、重启及冷恢复结果。涉及音频时区分设备枚举和实际播放。新硬件应扩展 profile。私钥、部署配置、批准记录和原始日志仅在本机保存。
