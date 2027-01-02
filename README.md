# pve-idisp-guard

[中文](README.zh-CN.md) · [Install](docs/first-install.md) · [Uninstall](docs/uninstall.md) · [VM config](examples/adlp.conf) · [WinRE workaround](docs/first-install.md#winre-dmar)

Keeps HDMI/DP audio working across Windows VM resets on Proxmox VE. The driver resets the passed-through Intel iGPU and HDA controller together.

Targets Alder Lake-P `8086:46a6` + `8086:51c8` with DKMS. Use independent HDMI or DP-SST outputs. A single DP-SST link on pipe A / DDI A can stay lit during reset. Other supported routes may briefly blank at VM exit. [Display limits](docs/first-install.md#displays)

## Validation

**0.8.1** adds VRR shutdown for supported DP-SST links, one retry for unconfirmed plane updates and additional fault containment. These changes passed [offline replay](tests/test-display.c). They cannot guarantee that DMA stops if the display hardware hangs. The hardware results below cover earlier versions.

**0.8.0** passed isolated DKMS builds against both sets of PVE headers. On each host, diskless QEMU instances exited normally without a restart, cold-started once on `system_reset` and locked recovery on a simulated start failure. These tests used a stand-in for the PVE start command and left passthrough devices in place.

| PVE | Kernel | pve-qemu-kvm | Hardware checks |
| --- | --- | --- | --- |
| 9.3.1 | `7.0.14-37-pve` | `11.1.3-7` | Single DP-SST (DDI A). The running 0.7.2 driver passed the new live check. Windows reported healthy display and audio devices |
| 9.2.21 | `7.0.14-25-pve` | `11.0.3-4` | USB-C DP-SST (TC3) and HDMI dummy plug (DDI A). Native drivers bound, both ELDs valid, codec returned `0x8086281c` |

The following Windows 11 passthrough tests ran on the second host with **0.7.7**. The kernel reset code is unchanged in 0.8.0.

| Dual-display test | Result |
| --- | --- |
| Normal shutdown | Both outputs and both audio links returned to the host |
| `qm stop` with both displays active | Both pipes shut down (`pipes=0x3`), GPU reset passed, `faulted=0` |
| `qm reset` and a separate BSOD (`0xD1`) | VM restarted automatically in each test. Windows detected both displays and played 48,000 silent PCM frames per endpoint |
| Windows Recovery Environment (WinRE) | 26 new DMAR interrupts with PVE defaults, 0 with `hv-synic` and `hv-stimer` off |

No new DMAR faults in the first three tests. Audio checks measured PCM progress, without listening tests. [WinRE diagnosis and workaround](docs/first-install.md#winre-dmar)

On Linux, `make check` covers simulated display and reset paths, policy, CLI, hooks and DKMS. Run `make check-integration` as root for simulated QMP and PVE operations.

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
