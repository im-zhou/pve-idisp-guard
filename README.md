# pve-idisp-guard

[中文](README.zh-CN.md) · [Install](docs/first-install.md) · [Uninstall](docs/uninstall.md) · [VM config](examples/adlp.conf) · [WinRE workaround](docs/first-install.md#winre-dmar)

Keeps HDMI/DP audio working across Windows VM resets on Proxmox VE. The driver resets the passed-through Intel iGPU and HDA controller together.

The driver installs through DKMS and supports independent HDMI and DP-SST outputs. A single DP-SST link on pipe A / DDI A can stay lit during reset. Other supported routes may briefly blank at VM exit. [Display limits](docs/first-install.md#displays)

## CPU compatibility

| Evidence | Intel Core processors |
| --- | --- |
| Tested with Windows 11 passthrough | **i5-12600H** on the two systems below |
| Theoretical compatibility only | i5-12500H, i7-12700H, i9-12900H, i9-12900HK and i7-1260P. These are candidates for testing with the same device pair |

The driver checks the hardware on the host. CPU names and the Iris Xe label alone cannot establish compatibility. For example, [Intel lists different GPU IDs for the i7-12700H and i9-13900H](https://www.intel.com/content/www/us/en/products/compare.html?productIds=232135,132228). The i9-13900H GPU (`8086:a7a0`) falls outside the current profile.

### Check a host before enrollment

After `make install`, run `idisp-ctl hardware-check` as root. No VM configuration or DKMS module is required. Stop guests using the pair, restore native drivers and light an external display first. The command queries the codec and reads host state without resetting devices or changing driver bindings.

- The profile requires GPU `8086:46a6` at `00:02.0`, HDA `8086:51c8` at `00:1f.3` and display codec `0x8086281c` at address 2 on that controller. **As of 0.8.2, any ALSA card number works.**
- The report covers the kernel, PCI IDs, HDA IOMMU group, native drivers, PCI reset methods, codec, render node and enabled DRM connectors. A nonzero exit means a prerequisite failed. Resolve `FAIL` entries and rerun to check skipped items.
- A pass covers the current host setup only. `prepare` samples live hardware. The driver checks the actual display route again at reset. Verify guest restarts and audio on each new system. See [installation and display limits](docs/first-install.md#displays).

## Tested systems

Both systems used an Intel Core i5-12600H (Alder Lake-P) and passed the Iris Xe GPU (`8086:46a6`) and HDA controller (`8086:51c8`) through to Windows 11. Both reported HDMI/DP audio codec `0x8086281c` at address 2.

| Component | MINISFORUM M1 Plus | MINISFORUM MS-01 |
| --- | --- | --- |
| Product family (DMI) | EliteMini Series | Venus Series |
| Board / BIOS | RPBSH / 1.03 | AHWSA / 1.27 |
| Memory | 64 GB DDR5-4800 | 32 GB DDR5-4800 |
| Onboard analog audio | Conexant SN6140 (`0x14f11f87`) | Realtek ALC269VC (`0x10ec0269`) |
| PVE / kernel | 9.3.1 / `7.0.14-37-pve` | 9.2.21 / `7.0.14-25-pve` |
| pve-qemu-kvm | `11.1.3-7` | `11.0.3-4` |
| VM machine type | `pc-i440fx-10.1` | `pc-i440fx-11.0+pve2` |

### Display paths and connections

| System and setup | GPU output path | Connector and display |
| --- | --- | --- |
| M1 Plus, single | Pipe A → DDI A → DP-SST | DP-to-HDMI adapter → Samsung monitor at 4K 60 Hz |
| MS-01, single | Pipe A → TC1 → DP-SST | `DP-1` → USB-C monitor |
| MS-01, dual | Pipe A → TC3 → DP-SST | `DP-3` → USB-C monitor (`RTK2560`) |
| MS-01, dual | Pipe B → DDI A → HDMI | `HDMI-A-1` → HDP-V105 dummy plug (`BBC0105`) |

The single- and dual-display tests on the MS-01 used different USB-C ports. The host i915 driver ran each active output at 1920×1080 at 60 Hz. Windows also reported 2560×1440 at 59 Hz in the single-display test.

### Hardware test results

- On the **M1 Plus with one display**, Windows detected the GPU and Samsung audio endpoint after a normal shutdown and power-on, a manual start after a forced stop, and automatic recovery from a BSOD.
- The **MS-01 with one or two displays** passed normal shutdown, Windows restart, `qm stop` with active displays, `qm reset` and a separate BSOD (`0xD1`).
- On the **MS-01 with two displays**, a forced stop shut down both pipes (`pipes=0x3`) and the GPU reset succeeded with `faulted=0`. Each audio endpoint played 48,000 silent PCM frames after `qm reset` and again after BSOD recovery. The test measured playback progress without checking audible output.

A reset followed by a BSOD can start Windows Automatic Repair. See the [WinRE diagnosis and workaround](docs/first-install.md#winre-dmar) for the transient DMAR faults seen during recovery.

## Restarts and recovery

- On a Windows restart request or `qm reset`, the daemon waits for QEMU to exit, the GPU to idle and the HDMI/DP codec at address 2 to return `0x8086281c`, then cold-starts the VM.
- Normal shutdown, QMP disconnect and a BSOD without a restart request do not trigger recovery. Start manually after `qm stop`. PVE handles `qm reboot`.
- The default limit is three starts in 600 seconds, with 5–120 seconds of backoff. A failed health check or an exhausted budget locks recovery.

If reset fails, devices remain open or guard status is unknown, the hook keeps the devices isolated and blocks the next start. Starting a VM cannot clear a driver fault, even if the owner marker is missing. The host display may stay dark. Check `journalctl -k -b` and `hook-post-stop` before unlocking. Leave the owner marker and driver bindings intact.

## Operations

### Host driver

From the source root, install each version once per host. All VMs using the pair share the driver cache.

```sh
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

The first `prepare` or start of an enrolled VM caches the module for this boot. To switch before rebooting, stop all VMs using the pair. Confirm native ownership and `idle`, unlocked controllers.

```sh
idisp-ctl driver-update --check && idisp-ctl driver-update
```

The update reloads an idle module or refreshes the existing cache. Without a cache, selection waits until first use. If `update-incomplete` remains, keep the VMs stopped, check DKMS and the loaded module, fix the error and retry.

### VM commands

Replace `200` with the VMID. See `idisp-ctl help` for all commands.

| Command | Use |
| --- | --- |
| `idisp-ctl status 200` | Service and recovery state |
| `journalctl -u pve-idisp-recover@200.service -n 50 -o cat` | Recent QMP events and recovery decisions |
| `idisp-ctl re-enroll 200` | Review changes while stopped. PCI passthrough, `args`, hook, BIOS and machine type are protected |
| `idisp-ctl unlock 200` | Unlock after troubleshooting. Keeps the restart count by default |
| `idisp-ctl disable 200` | Stop and disable recovery. The hook and `reboot=shutdown` stay in place |

### State and logs

Paths are relative to `/opt/pve-idisp-guard/`.

- `driver/boot/<boot-id>/` holds the module, hardware seed, native driver settings and owner marker. Driver snapshots retain three DKMS records and two previous boots.
- `vm/200/runtime/` holds `recovery-state.json`, `events.jsonl` and `control.log`. Event and control logs rotate at 4 MiB. VM snapshots default to three per category and hook phase (`HISTORY_KEEP`). Boot and recovery snapshots include up to 256 KiB of kernel logs. Hooks capture them only on failure.

Recovery checks the host boot ID, target VM and device pair. Unrelated VMs can start and stop independently. Startup cleanup skips live files and locks. Check `control.log` for cleanup errors.
