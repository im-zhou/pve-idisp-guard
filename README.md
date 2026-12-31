# pve-idisp-guard

pve-idisp-guard addresses display audio loss after an abrupt Windows VM restart on Proxmox VE. It coordinates resets of the Intel GPU and HDA controller passed through to the VM.

Typical triggers include an automatic restart after a Windows blue screen (BSOD), a forced reset (`qm reset`), or a hard stop (`qm stop`) followed by a manual start.

[中文说明](README.zh-CN.md) · [Installation](docs/first-install.md) · [Removal and cleanup](docs/uninstall.md) · [Example configuration](examples/adlp.conf) · [Validation](#validation)

**Target** — Alder Lake-P GPU `8086:46a6` and HDA `8086:51c8` on pipe A / DDI A / DP-SST

DKMS is required. Validate other hardware and kernels separately.

## Restarts and recovery

- When QMP reports a Windows restart request or `qm reset`, the controller waits for QEMU to exit, the GPU to idle and audio codecs to respond before cold-starting the VM.
- A blue screen without a restart request, a normal shutdown or a QMP disconnect will not trigger an automatic start.
- After `qm stop`, start the VM manually. PVE handles `qm reboot`.
- By default, recovery allows three starts per 600 seconds, 5–120 seconds apart. Unlock manually if a health check fails or the limit is exceeded.

## Operations

### Help

```sh
idisp-ctl help
```

Running `idisp-ctl` alone also lists commands. Use `idisp-ctl help unlock` for help with a single command.

### VM management

Replace VM 200 and driver version 0.7.0 with your own values.

```sh
idisp-ctl status 200
```

| Command | Purpose |
| --- | --- |
| `idisp-ctl dkms-status 200` | Show DKMS status and driver selection |
| `idisp-ctl dkms-remove 200 0.7.0` | Remove this version from all host kernels, including its managed source copy and symlink |
| `journalctl -u pve-idisp-recover@200.service -n 50` | Show the last 50 log entries |
| `idisp-ctl re-enroll 200` | Review changes with the VM stopped. Protected PCI, QEMU and hook settings must stay unchanged |
| `idisp-ctl unlock 200` | Unlock after troubleshooting, keeping the restart count by default |
| `idisp-ctl disable 200` | Disable the service and retain the hook and `reboot=shutdown` |

### Driver updates

Run `idisp-ctl dkms-install 200 .` from the new version's source directory to upgrade the driver.

The module takes its version from `VERSION`. Check the version installed for the running kernel with `modinfo -F version pve_idisp_live`. By default, the new driver takes effect on the next host boot.

To switch now, stop the VM and confirm the controller is `idle` and unlocked. Keep the VM stopped on failure.

```sh
idisp-ctl driver-update 200 --check && idisp-ctl driver-update 200
```

See [Removal and cleanup](docs/uninstall.md) to remove one driver version or uninstall the project.

### State and logs

The daemon writes one line per event to the journal. With default settings, `journalctl -u pve-idisp-recover@200.service -o cat` shows the following for a guest reset.

```text
VM 200 | QMP SHUTDOWN reason=guest-reset guest=true
VM 200 | Reset requested, waiting 5s (0/3 starts used in 600s)
```

For VM 200, state and history are in `/opt/pve-idisp-guard/vm/200/`. Scripts can read `runtime/events.jsonl` there. Each QMP entry keeps the full event in its `message` field.

`HISTORY_KEEP` defaults to three records per category and hook phase. Control and event logs rotate at 4 MiB.

Boot preparation and recovery snapshots each keep up to the last 256 KiB of kernel messages. Hooks save kernel messages only on failure. The `pre-stop` and `post-pci-prepare` phases create no records.

Recovery checks the host boot ID, configuration hashes and process identities of other VMs against `other-vms.txt`.

On startup the service checks this VM's temporary work directories and unfinished state, event and seed files. Only names containing the owner PID and a random suffix qualify for cleanup. If a hook, driver operation or configuration update holds the temporary directory lock, cleanup waits until the next service start. Files with a live owner PID or open handles are skipped.

Cleanup preserves published state and lock markers. If the check fails, startup continues and `runtime/control.log` contains the details.

## Validation

On Linux, run `make check` for recovery policy, configuration, CLI, hook and DKMS tests. Run `make check-integration` as root for simulated QMP events and PVE operations. Neither suite exercises physical passthrough devices.
