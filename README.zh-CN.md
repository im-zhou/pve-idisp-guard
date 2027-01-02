# pve-idisp-guard

[English](README.md) · [安装](docs/first-install.zh-CN.md) · [卸载](docs/uninstall.zh-CN.md) · [配置模板](examples/adlp.conf) · [WinRE 规避方法](docs/first-install.zh-CN.md#winre-dmar)

协调直通的 Intel 核显和 HDA 控制器复位，解决 PVE 上 Windows 虚拟机异常重启后 HDMI/DP 无声的问题。

适用于 Alder Lake-P `8086:46a6` + `8086:51c8`，使用 DKMS。支持独立 HDMI 和 DP-SST 输出。仅 Pipe A / DDI A 单路 DP-SST 可在复位时保留画面，其他受支持的路径在 VM 退出时可能短暂黑屏。[显示限制](docs/first-install.zh-CN.md#显示限制)

## 测试范围

**0.8.1** 支持在部分 DP-SST 配置下关闭可变刷新率（VRR），对未确认关闭的显示平面重试一次，并加强故障隔离。改动已通过[离线回放](tests/test-display.c)，显示硬件卡死时仍无法保证 DMA 停止。下方实机结果来自早期版本。

**0.8.0** 使用两套 PVE 内核头文件分别完成 DKMS 构建。两台宿主机都用独立的无盘 QEMU 进程验证了退出与复位。普通退出不重启，`system_reset` 只冷启动一次，启动失败后锁定。测试模拟了 PVE 启动命令，未切换直通设备。

| PVE | 内核 | pve-qemu-kvm | 实机检查 |
| --- | --- | --- | --- |
| 9.3.1 | `7.0.14-37-pve` | `11.1.3-7` | 单屏 DP-SST（DDI A）。运行中的 0.7.2 驱动通过新版检查，Windows 显示和音频设备正常 |
| 9.2.21 | `7.0.14-25-pve` | `11.0.3-4` | Type-C DP-SST（TC3）和 HDMI 欺骗器（DDI A）。原生驱动接管，双路 ELD 有效，codec 返回 `0x8086281c` |

以下为 **0.7.7** 在第二套环境中的 Windows 11 直通实测。0.8.0 沿用该版本的内核复位代码。

| 双屏测试 | 结果 |
| --- | --- |
| 正常关机 | 两路显示和音频均归还宿主机 |
| 双屏亮屏 `qm stop` | 两条管线均已关闭（`pipes=0x3`），GPU 复位成功，`faulted=0` |
| `qm reset`、单独蓝屏（`0xD1`） | 两次均自动重启，Windows 重新识别双屏，两个音频端点各播完 48,000 帧静音 PCM |
| Windows 恢复环境（WinRE） | 默认新增 26 次 DMAR 中断，关闭 `hv-synic` 和 `hv-stimer` 后新增 0 次 |

前三项均无新增 DMAR 错误。音频测试只检查 PCM 播放进度，未验证实际出声。[WinRE 原因及规避方法](docs/first-install.zh-CN.md#winre-dmar)

Linux 下运行 `make check` 测试显示寄存器回放、复位、恢复策略、命令行、hook 和 DKMS。以 root 运行 `make check-integration` 模拟 QMP 和 PVE 操作。

## 重启与恢复

- 收到 Windows 重启请求或 `qm reset` 后，守护进程等待 QEMU 退出、GPU 空闲、HDMI/DP 编解码器（地址 2）返回 `0x8086281c`，再冷启动 VM。
- 正常关机、QMP 断开、蓝屏后未请求重启均不触发自动启动。`qm stop` 后需手动开机，`qm reboot` 由 PVE 处理。
- 默认 600 秒内最多自动启动 3 次，间隔 5–120 秒。超限或健康检查失败后锁定恢复。

复位失败、设备仍被占用或驱动状态无法确认时，hook 保持设备隔离并阻止再次启动，即使占用标记缺失，启动 VM 也不会自动清除模块故障。宿主机可能持续黑屏。先查 `journalctl -k -b` 和 `hook-post-stop` 日志，勿删除占用标记或强制换绑。

## 运维

### 宿主机驱动

在源码根目录执行。同一版本在每台宿主机上只需安装一次，所有使用这对设备的 VM 共享驱动缓存。

```sh
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

宿主机启动后，首次执行 `prepare` 或启动已接入的 VM 时会缓存驱动。若要在重启宿主机前切换版本，先关闭使用这对设备的所有 VM，确认设备已归还原生驱动，各恢复控制器均为 `idle` 且未锁定。

```sh
idisp-ctl driver-update --check && idisp-ctl driver-update
```

切换时会重载空闲模块或刷新已有缓存。尚无缓存时留待首次使用再选定版本。若留下 `update-incomplete`，保持相关 VM 停机，检查 DKMS 和已加载的模块，排障后重试。

### 虚拟机命令

将 `200` 换成实际 VMID。完整命令见 `idisp-ctl help`。

| 命令 | 用途 |
| --- | --- |
| `idisp-ctl status 200` | 查看服务和恢复状态 |
| `journalctl -u pve-idisp-recover@200.service -n 50 -o cat` | 查看近期 QMP 事件和恢复记录 |
| `idisp-ctl re-enroll 200` | 停机后确认配置变更。直通设备、`args`、hook、BIOS 和机型受保护 |
| `idisp-ctl unlock 200` | 排障后解锁，默认保留重启计数 |
| `idisp-ctl disable 200` | 停用恢复服务，保留 hook 和 `reboot=shutdown` |

### 状态与日志

以下路径均相对于 `/opt/pve-idisp-guard/`。

- `driver/boot/<boot-id>/` 保存模块、硬件初始化参数、原生驱动设置和占用标记。驱动快照保留最近 3 次 DKMS 记录和前 2 次启动记录。
- `vm/200/runtime/` 保存 `recovery-state.json`、`events.jsonl` 和 `control.log`。事件和控制日志按 4 MiB 轮转。VM 快照按类别和 hook 阶段各保留 3 份（`HISTORY_KEEP` 默认值）。启动准备和恢复快照最多保存 256 KiB 内核日志，hook 仅在失败时保存。

恢复时检查宿主机启动 ID、目标 VM 和直通设备，其他 VM 可独立启停。启动清理会跳过使用中的文件和锁，异常见 `control.log`。
