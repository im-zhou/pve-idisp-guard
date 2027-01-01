# pve-idisp-guard

pve-idisp-guard addresses display audio loss after an abrupt Windows VM restart on Proxmox VE. It coordinates resets of the Intel GPU and HDA controller passed through to the VM.

Typical triggers include an automatic restart after a Windows blue screen (BSOD), a forced reset (`qm reset`), or a hard stop (`qm stop`) followed by a manual start.

[中文说明](README.zh-CN.md) · [Installation](docs/first-install.md) · [Removal and cleanup](docs/uninstall.md) · [Example configuration](examples/adlp.conf) · [Validation](#validation)

**Target** — Alder Lake-P GPU `8086:46a6` and HDA `8086:51c8` on pipe A / DDI A / DP-SST

DKMS is required. Validate other hardware and kernels separately.

## Restarts and recovery

- When QMP reports a Windows restart request or `qm reset`, the controller waits for QEMU to exit, the GPU to idle and the HDMI/DP codec (address 2) to return `0x8086281c` before cold-starting the VM.
- A blue screen without a restart request, a normal shutdown or a QMP disconnect will not trigger an automatic start.
- After `qm stop`, start the VM manually. PVE handles `qm reboot`.
- By default, recovery allows three starts per 600 seconds, 5–120 seconds apart. Unlock manually if a health check fails or the limit is exceeded.

## Operations

### Help

```sh
idisp-ctl help
```

Running `idisp-ctl` alone also lists commands. Use `idisp-ctl help unlock` for help with a single command.

### Host driver management

Run these commands from the project source root. Install each driver version once per host. All guests using the GPU and HDA pair share the same driver and boot cache.

```sh
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

`dkms-install` reads `VERSION` and builds and installs the module for the running kernel. `dkms-status` lists DKMS registrations, the installed module for this kernel, the selection for this boot and the loaded version.

After a host reboot, the first call to `prepare` or the first start of an enrolled VM caches the driver. Installing a new version leaves that cache intact until the next host reboot or an explicit switch.

To switch now, stop all guests using the pair. Wait for the native drivers to reclaim the devices and for each recovery controller to be `idle` and unlocked.

```sh
idisp-ctl driver-update --check && idisp-ctl driver-update
```

`--check` runs a preflight. The update rechecks device ownership, module references and recovery state. If the module is loaded and idle, the command reloads and verifies it. If the module is unloaded, it refreshes the cache without loading the driver. If no cache exists yet, it verifies the installed driver and defers selection until first use.

If a failed switch leaves `update-incomplete`, keep all guests using the pair stopped. Inspect the loaded module and DKMS status, resolve the failure and retry the update. A retry after a failed reload verifies that the driver can load before clearing the marker.

`idisp-ctl dkms-remove 0.7.1` removes that version from every kernel on the host. Check that no VM relies on it first. See [Removal and cleanup](docs/uninstall.md).

### VM management

Replace `200` with your VMID.

| Command | Purpose |
| --- | --- |
| `idisp-ctl status 200` | Show service and recovery state |
| `journalctl -u pve-idisp-recover@200.service -n 50` | Show the last 50 log entries |
| `idisp-ctl re-enroll 200` | Review changes with the VM stopped. Protected PCI, QEMU and hook settings must stay unchanged |
| `idisp-ctl unlock 200` | Unlock after troubleshooting, keeping the restart count by default |
| `idisp-ctl disable 200` | Disable the service and retain the hook and `reboot=shutdown` |

### State and logs

The daemon writes one line per event to the journal. With default settings, `journalctl -u pve-idisp-recover@200.service -o cat` shows the following for a guest reset.

```text
VM 200 | QMP SHUTDOWN reason=guest-reset guest=true
VM 200 | Reset requested, waiting 5s (0/3 starts used in 600s)
```

Host driver state lives in `/opt/pve-idisp-guard/driver/`. Each `boot/<boot-id>/` holds the module cache, hardware seed, native driver settings and device ownership marker. The host keeps the last three installation records in `snapshots/dkms/` and diagnostics from the previous two boots in `snapshots/boot/`.

For VM 200, state and history are in `/opt/pve-idisp-guard/vm/200/`. Scripts can read `runtime/events.jsonl` there. Each QMP entry keeps the full event in its `message` field.

Each VM's `HISTORY_KEEP` defaults to three records per category and hook phase. Control and event logs rotate at 4 MiB.

Boot preparation and recovery snapshots each keep up to the last 256 KiB of kernel messages. Hooks save kernel messages only on failure. The `pre-stop` and `post-pci-prepare` phases create no records.

Recovery checks the host boot ID, configuration hashes and process identities of other VMs against `other-vms.txt`.

At startup, the service checks the temporary directories for the VM and the host driver separately. It looks for abandoned work directories and incomplete state, event and seed files with an owner PID and a random suffix. It skips busy directories and preserves files with a live owner PID or open handles.

Cleanup preserves published state and lock markers. If the check fails, startup continues and `runtime/control.log` contains the details.

## Validation

On Linux, run `make check` for recovery policy, configuration, CLI, hook and DKMS tests. Run `make check-integration` as root for simulated QMP events and PVE operations. Neither suite exercises physical passthrough devices.
