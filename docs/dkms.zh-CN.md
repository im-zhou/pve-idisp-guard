# DKMS 自动构建

DKMS 在安装内核或匹配 headers 时调用构建流程，将成功的模块安装到对应内核的模块目录。本项目支持 DKMS 登记、状态查询和移除，入口仍为 `idisp-ctl`。

## 自动化范围

| 操作 | 本项目行为 |
| --- | --- |
| 安装 PVE `7.0.x-N-pve` 内核及其 headers | DKMS 自动尝试编译、签名和安装模块 |
| 安装其他内核系列或架构 | DKMS 跳过，不执行不适用的构建 |
| 只升级 GCC、json-c、QEMU 等用户态包 | 不保证触发 DKMS；DKMS 不是通用软件升级或源码更新服务 |
| 当前 VM 正在运行 | 不停止 VM，不卸载私有模块，不修改设备归属 |
| DKMS 生成新模块 | 不覆盖已批准的运行对象。启用 `auto` 后，从当前内核的批准记录自动读取版本及哈希，无需手抄 |
| 启动未经验证的新内核 | 原有 hook 仍拒绝受保护启动，不能用“编译成功”绕过检查 |

`7.0.x` 是构建尝试范围，**实机验证范围仍为 `7.0.14-32-pve`**。私有 VFIO core、DRM/HDA 接口、复位和原生驱动接回行为都可能随内核变化。编译成功只提供一个候选模块，不等于具备新内核的运行支持。其他系列需要先移植源码，再调整构建范围并验证。

DKMS 管理的文件与运行文件分开保存。运行期通过 `insmod` 加载固定副本或当前内核的已批准对象，继续核对完整内核版本、vermagic 和 SHA256。包更新不会在 VM 运行中自动切换到 DKMS 产物。[自动选择和批准记录](kernel-selection.zh-CN.md) 可省去后续手动填写版本和哈希。

## 安装与登记

先完成 README 的基础安装和目标 VM 登记。以 root 安装 DKMS 及当前系列的 headers 跟踪元包：

```sh
apt update && apt install -y --no-install-recommends dkms proxmox-headers-7.0
```

基础构建环境仍按 [README 的一条 apt 命令](../README.zh-CN.md#构建与安装) 安装。`proxmox-headers-7.0` 用于跟随该系列的新 headers；仅安装某个固定版本的 headers 不会自动跟随后续版本。软件源须提供对应包，执行前审阅 apt 的安装计划。

在仓库根目录执行，替换配置中的 VM ID：

```sh
idisp-ctl dkms-install /etc/pve-idisp-guard/200.conf "$PWD"
idisp-ctl dkms-status /etc/pve-idisp-guard/200.conf
```

登记命令将必要源码复制到 `/usr/src/pve-idisp-guard-<VERSION>`，然后为配置中的内核执行 DKMS add/build/install。记录保存在目标状态目录的 `install/dkms-<VERSION>-*/` 下。若同版本源码目录已存在，命令拒绝覆盖；先检查 DKMS 状态和日志。

本项目没有安装会自动加载模块的钩子，也不会修改 DKMS 全局配置。管理员若自行启用了 DKMS 的全局 `modprobe_on_install` 或自定义 post-transaction 操作，应另行核对其行为。当前登记不更改已运行的控制器或 QEMU 的动作策略。

## 查看结果

```sh
dkms status -m pve-idisp-guard
modinfo -k "$(uname -r)" -n pve_idisp_live
modinfo -k "$(uname -r)" -F vermagic pve_idisp_live
idisp-ctl dkms-status /etc/pve-idisp-guard/200.conf
```

DKMS 安装通常显示为：

```text
pve-idisp-guard/<VERSION>, <KERNEL>, x86_64: installed
```

构建日志位于 `/var/lib/dkms/pve-idisp-guard/<VERSION>/<KERNEL>/x86_64/log/make.log`。Debian/PVE 的安装文件通常位于 `/lib/modules/<KERNEL>/updates/dkms/pve_idisp_live.ko`，也可能按内核配置压缩；以 `modinfo -k <KERNEL> -n pve_idisp_live` 的结果为准。

`dkms-status` 会同时列出 DKMS 安装位置与每 VM 已登记的副本和哈希。两者不同是正常情况：DKMS 可能签名、压缩或使用不同构建目录；运行副本不会因此被自动替换。

## 升级和启用候选模块

内核或 headers 包安装时，系统 DKMS 钩子自动处理已登记的源码版本。源码本身不会从 GitHub 自动更新；项目发布新源码后，需要重新登记对应版本。只更新工具链也不保证重建已安装模块，必要时在维护环境显式执行 `dkms build`/`install`，不对运行中的设备做热替换。

新内核投入使用前，需检查构建日志和私有 VFIO 符号、审阅接口差异，并在维护环境验证原生采样、启动、强停、正常 Windows 重启及冷恢复。匹配 headers 和编译成功不能替代这些检查。不要直接修改版本检查来宣称兼容。

更换本机运行副本要在目标 VM 完整停止后操作：保存模块、配置、原生 seed、登记记录和日志，确认五个原生引擎及两个 codec 健康；停止目标控制器，核对私有模块无引用、无绑定设备后才卸载该实例。选择经验证且匹配当前内核的 DKMS 产物，核对签名和 SHA256，更新副本及配置，再验收。此流程不属于 DKMS 自动安装的一部分，也不能卸载其他 VM 使用的共享 VFIO 模块。

当前已部署机器保持已验证副本继续运行。内核切换和 PVE 重启仍需要独立维护窗口；DKMS 不会消除宿主重启对网络虚拟机的中断。

## 失败、签名与移除

范围内的编译失败会在 DKMS/apt 日志中报告，并可能使对应内核包保留未完成配置状态。先处理源码或构建依赖，不把失败伪装成成功。范围外的内核由 `BUILD_EXCLUSIVE_KERNEL` 跳过。

DKMS 按系统配置对模块签名。Secure Boot 开启时，还需要将对应签名密钥加入信任链；生成签名不等于固件或内核已信任该密钥。登记命令不会关闭 Secure Boot、导入 MOK 或改变启动设置。

移除指定 DKMS 版本：

```sh
idisp-ctl dkms-remove /etc/pve-idisp-guard/200.conf <VERSION>
```

该命令移除 DKMS 管理的安装记录和内核目录中的产物，保留源码目录、每 VM 运行副本、配置、预算和日志。它不执行项目的设备解绑、模块卸载或 VM 重启。禁用 DKMS 后，该版本不再参与后续自动构建；需要恢复时，从保留的源码重新登记。完整撤销目标 VM 保护仍使用项目的标准回滚流程。

参考：[Debian DKMS 手册](https://manpages.debian.org/trixie/dkms/dkms.8.en.html)、[Linux 内核接口说明](https://docs.kernel.org/process/stable-api-nonsense.html)。
