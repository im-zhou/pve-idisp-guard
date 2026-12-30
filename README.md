# pve-idisp-guard

Paired Intel GPU/HDA reset protection and bounded VM cold-reboot recovery for Proxmox VE.

The kernel driver targets **Alder Lake-P PCI IDs `8086:46a6` and `8086:51c8`**, with an active pipe A / DDI A DP-SST display path. The tested physical connection is DP to HDMI. VM IDs, installation paths, recovery limits and delays are configurable. Register sequences and the private VFIO core are hardware and kernel specific; this is not a general Intel GPU reset driver.

[中文说明](README.zh-CN.md)

New users should start with the [first installation and build guide (Chinese)](docs/first-install.zh-CN.md). It covers prerequisites, dependencies, compilation, enrollment, acceptance checks, common failures and rollback. Commands below serve as a quick reference.

[Maintainer's PVE environment and acceptance checklist](docs/runtime-example.zh-CN.md) documents the maintainer's own VM 102 installation. It is not a default configuration for other hosts.

## Components

| Component | Responsibility |
| --- | --- |
| `idisp-ctl` | C control entry point: administration, PVE hook, health checks and bounded native queries |
| `idisp-daemon` | C daemon: QMP events, persistent recovery budget, backoff and failure lock |
| `pve_idisp_live.ko` | One module with mutually exclusive native snapshot and paired VFIO modes |
| `idisp-functions.sh` | One internal Shell implementation shared by control operations |

Installation also includes one systemd template, a per-VM configuration and a generated short PVE hook. Build, packaging and optional scope-monitor scripts stay in the source tree. Source files remain separated by responsibility; they are not separate installed programs.

## Design

Display audio spans two PCI functions. The HDA controller transports commands and streams, while the display audio codec and its power/clock path belong to the GPU display subsystem. Resetting the GPU without first coordinating audio shutdown can leave the display codec unresponsive.

`pve_idisp_live` contains a namespaced VFIO PCI core and a paired reset guard. Necessary GPU function resets are retained. Before a reset, the guard excludes guest CPU MMIO access to both devices, stops GuC submission and five verified engines, stops HDA streams and CORB/RIRB, mutes display audio for two frame boundaries, then shuts down the audio power/link path and HDA CRST. After the real GPU FLR it restores the audio path and queries both codec vendor IDs. The driver does not perform PCH, bus or slot resets.

Windows orderly reboot powers devices down before QEMU closes their VFIO descriptors. HDA close therefore runs private-core runtime PM exit and PCI D0 wake before its MMIO stop checks. On GPU close, parent display/audio wells already powered off by the guest are resumed using the native fuse waits and Alder Lake-P PW1 workaround; the captured audio frequency is restored. The complete-close path can retain an existing `CRST=0` controller reset while checking engine/DMA state, pipes, external power requests and the final quiet power/pin state before the real GPU FLR. It does not interpret non-GCTL reset-default reads as live link state. Active scanout still requires two actual frame boundaries for audio muting. These close-time cases do not relax the restrictions on a running GPU-only reset.

The same binary captures the native seed with `mode=snapshot`: it uses referenced public DRM/HDA objects, bounded nonblocking modeset locks and read-only MMIO. This mode skips private VFIO initialization and PCI driver registration. The control program verifies capture and resource-release results, unloads the snapshot instance, then loads `mode=guard` for passthrough. Mode selection is read-only after insertion. No second project module is built or installed.

A running guest HDA command ring is not a safe boundary for an independent GPU reset. The driver therefore refuses that LIVE reset rather than discarding guest controller state. The recovery service handles guest reboot at an earlier QEMU boundary:

1. QEMU starts with `-action reboot=shutdown` and a dedicated local QMP socket. The policy is active before guest execution.
2. A guest reboot or explicit `qm reset` produces a reset-intent `SHUTDOWN`, without entering the device-reset callbacks. A QMP `RESET` event would be too late for this purpose.
3. PVE `qmeventd` closes the old QEMU process. The VM hook returns GPU/HDA to native drivers.
4. The controller waits for complete process exit, native ownership, five idle engines, actual codec responses, an unchanged configuration and an unchanged surrounding host/VM scope.
5. After backoff and a persistent budget reservation, it issues one `qm start` for that request, then monitors the new process.

Normal guest shutdown, `qm stop`, signals and connection loss do not authorize a start. The controller never starts a stopped VM merely because its service started. It never issues `qm stop` or signals a VM process.

PVE owns reboots requested through its UI or `qm reboot`. While `/run/qemu-server/<VMID>.reboot` exists, the controller continues monitoring device health and defers startup to PVE. It attaches to the new QEMU process after the restart.

PVE's primary QMP socket remains available to PVE. A long-lived listener must use the separate event socket.

## Recovery policy

Default values in `examples/adlp.conf`:

| Setting | Default | Meaning |
| --- | --- | --- |
| `RESTART_LIMIT` | 3 | Maximum automatic starts in a sliding window |
| `RESTART_WINDOW` | 600 s | Budget window |
| `BACKOFF_INITIAL` | 5 s | First recovery delay |
| `BACKOFF_MAX` | 120 s | Delay cap; each unstable recovery multiplies delay by 3 |
| `STABLE_SECONDS` | 300 s | Healthy running time that clears the backoff streak, not the window budget |
| `CLOSE_TIMEOUT` | 120 s | Maximum native-return wait, excluding the backoff delay |
| `START_TIMEOUT` | 180 s | Maximum wait for the owned CLI child |

Health failure, ambiguous start failure, rate exhaustion, invalid state or an interrupted recovery locks automatic recovery. State is atomically replaced and fsynced before a start. Restarting the service does not clear a lock or replay an interrupted request. An operator must inspect the evidence and explicitly unlock it. `--reset-budget` is a separate operator action.

PVE stop/shutdown task identifiers are checked while a reset is pending and again in the pre-start hook, under PVE's configuration lock. A stop request during backoff cancels the queued start. The hook associates automatic starts with the recovery launcher's PID and start time; an unrelated manual start is not mistaken for that attempt.

Task checks read the active list and available current/recent archives. A missing archive during rotation is allowed; a missing active list or an actual read error refuses recovery. Rotation therefore does not erase stop intent or require creating an empty PVE task index.

## Compatibility

| Component | Validated profile |
| --- | --- |
| CPU / display | i5-12600H / Alder Lake-P |
| GPU / HDA | `0000:00:02.0` / `0000:00:1f.3`, IDs above |
| Display path | pipe A, DDI A, DP-SST; DP to HDMI |
| Native codecs | `14f11f87`, `8086281c` |
| Kernel | `7.0.14-32-pve` |
| PVE / QEMU | PVE 9.3.1, QEMU package 11.1.3-4, qemu-server 9.2.24 |

Other PCI IDs, active pipes, MST, kernel VFIO interfaces and HDA IOMMU groups are rejected. Porting requires source review and hardware validation. Existing OVMF, ROM and guest driver configuration remains the operator's responsibility; firmware images are not distributed here.

## Build

Build dependencies: a C11 compiler, Make, libc/json-c development headers, binutils and matching PVE kernel headers. Runtime dependencies: Bash, json-c, jq, coreutils, findutils, grep, sed, awk, util-linux, iproute2, kmod, psmisc, systemd and PVE management tools. Kernel dependencies include VFIO/IOMMU, IRQ bypass, DRM/HDA and the native GPU/HDA/auxiliary drivers. PVE configuration and QEMU exit cleanup services must be healthy. These are system dependencies, not project installation files. Runtime and build scripts contain no Python dependency.

On Debian 13 / PVE 9 with working Debian and PVE repositories, install the build environment and test tools with one command as root:

```sh
apt update && apt install -y --no-install-recommends build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole git jq "proxmox-headers-$(uname -r)"
```

`build-essential` supplies the compiler, Make and libc development files; `gcc-14` matches the scripts' default compiler. json-c is used by userspace, ELF/OpenSSL development files and pahole support kernel tooling/debug information, Git supports source retrieval/packaging, and jq supports tests and runtime checks. Headers must match the full running release; the validated host resolves to `proxmox-headers-7.0.14-32-pve`. `linux-libc-dev` supplies userspace API headers, and a default headers metapackage may select another release. If matching headers are unavailable, obtain the official package for that release rather than substituting another kernel's headers.

This command does not perform a full system upgrade, but dependency resolution can update related packages. Review the plan before running it. Installing headers for another kernel does not add support for that kernel.

```sh
make CC=gcc-14
make check CC=gcc-14
make check-integration CC=gcc-14
make modules
```

Unit and QMP fixture tests do not access PCI devices or PVE VM configuration. Integration fixtures require root-owned temporary configuration and use a separate test binary; the installed daemon has no fixture task-log override. Kernel compilation does not load a module. A newly built module has its own checksum and must be validated on the target host.

## Install

Back up the VM configuration and stop only the intended VM through its existing device-management procedure. The enrollment commands never stop or start a VM.

```sh
make install
install -d -m 0700 /etc/pve-idisp-guard
install -m 0600 examples/adlp.conf /etc/pve-idisp-guard/200.conf
```

Edit the configuration: set the VM ID and matching paths, select the validated kernel, and set `MODULE_SHA256` to the SHA256 of the chosen `pve_idisp_live.ko`. `hostpci0` must be the GPU and `hostpci1` the HDA controller.

After hardware validation, `idisp-ctl kernel-auto CONFIG` imports the enrolled artifact and sets both fields to `auto`. **Starting with rc6, existing `auto` configurations also accept a verified DKMS installation for a running PVE kernel with no enrollment directory.** An explicit approval takes priority. A damaged record blocks startup. Keep a fixed release and hash to require that exact artifact. See [kernel selection](docs/kernel-selection.zh-CN.md).

```sh
idisp-ctl check /etc/pve-idisp-guard/200.conf
idisp-ctl prepare /etc/pve-idisp-guard/200.conf "build/$(uname -r)"
idisp-ctl activate /etc/pve-idisp-guard/200.conf
idisp-ctl enable /etc/pve-idisp-guard/200.conf
qm start 200
```

`prepare` requires native GPU/HDA/SMBus/SPI ownership, no kernel Oops, an idle native GPU and responsive codecs. It captures a read-only native audio seed. `activate` updates only the two PCI fields, hook and QEMU arguments through a PVE digest-checked update. Existing hooks require explicit integration or `--replace-hook`; do not discard unrelated hook responsibilities.

The hook checks the selected module and captures a fresh native seed before the first protected start on each host boot. PVE controls guest startup through `onboot` and `startup`.

## System update compatibility

Userspace programs are installed through `make install`. Optional [DKMS integration](docs/dkms.zh-CN.md) attempts a build on x86_64 with matching headers for the target kernel, without a kernel version allowlist. Kbuild errors, a vermagic mismatch or unexpected shared VFIO PCI imports fail the build. Upgrading an existing deployment requires installing userspace and registering the new source version with `dkms-install`. Neither Git checkout nor apt upgrades refresh the registered source.

When the new DKMS module is already installed for the **running kernel**, stop the VM and check that the selection is `dkms-boot`. Run `idisp-ctl driver-update CONFIG --check` before `idisp-ctl driver-update CONFIG` to reload only the private guard and refresh this boot's copy. The command leaves the VM stopped. See the [update and rollback procedure](docs/dkms.zh-CN.md#在当前内核切换私有模块).

After the base installation and VM enrollment, optional DKMS registration is:

```sh
apt install --no-install-recommends dkms "proxmox-headers-$(uname -r)" proxmox-default-headers
idisp-ctl dkms-install /etc/pve-idisp-guard/200.conf "$PWD"
idisp-ctl dkms-status /etc/pve-idisp-guard/200.conf
```

Use a matching series headers package for an opt-in kernel. System hooks can skip a build if headers are absent. Verify `dkms status -m pve-idisp-guard -k TARGET_RELEASE` reports the expected version as `installed` before booting it. See [validation results](docs/validation.md) for the difference between build coverage and hardware testing. The validated runtime kernel remains `7.0.14-32-pve`. Secure Boot also requires trust in the module signing key.

| Update | Effect |
| --- | --- |
| `apt update` | Refreshes package indexes only |
| Compiler, development packages, headers | Kernel hooks can trigger DKMS builds when matching headers are present. Compiler-only updates may leave an installed module unchanged |
| libc, json-c, Bash, jq, systemd | Compatible updates usually work; restarted services and later commands use the updated dependencies and need verification |
| `pve-qemu-kvm`, `qemu-server`, PVE management | Can change QMP, hook, ownership or cleanup behavior; validate stop/start and automatic cold recovery with the new QEMU process |
| Kernel, native i915/HDA drivers, GPU firmware | Installing a kernel normally leaves the running kernel in place. A different boot kernel or later native driver/firmware initialization needs validation |

In `auto` mode, the guard checks for an approved object, then a copy selected during this boot, then an active DKMS installation. The last option requires an exact release and architecture match, clean DKMS status, identical installed and archived bytes, compatible module parameters and matching vermagic. Pre-start retains a private copy for the boot so package updates cannot change a running VM's module. Device and health checks still apply. A new kernel may require porting and hardware validation because Linux has no stable internal module interface. [Kernel interface documentation](https://docs.kernel.org/process/stable-api-nonsense.html)

Before updates, retain a backup of project files, enrollment records and logs, and keep the validated kernel and headers. Review apt's proposed changes. Package maintenance scripts can restart services, so the absence of a host reboot is not a zero-impact guarantee. A host reboot also interrupts any network VM on that host and needs its own maintenance window.

An administrator can temporarily retain the validated boot kernel with the commands below. This changes boot selection, does not reboot, and does not prevent installation of other kernels:

```sh
proxmox-boot-tool kernel pin 7.0.14-32-pve
proxmox-boot-tool refresh
```

After porting and validating the new kernel, remove the pin with `proxmox-boot-tool kernel unpin` and refresh boot configuration. Keep pinning temporary so kernel security updates can be applied. [Proxmox boot selection documentation](https://pve.proxmox.com/pve-docs/chapter-sysadmin.html#sysboot_kernel_pin)

After an update, check `uname -r`, `idisp-ctl check <CONFIG>`, status, module parameters and service logs. In a maintenance window, validate native sampling and the target VM's start/stop/cold-recovery cycle. Replacing an enrolled module requires preserving enrollment records and updating its selected hash; do not rerun initial `prepare`/`activate` over an existing installation. Never unload shared VFIO modules used by other VMs.

## Kernel logging

Starting with `0.5.0`, a typical startup produces four `pve_idisp_live` summaries. GPU and HDA open each produce one, and a successful GPU reset ioctl reports the reset and codec rebuild. A normal stop produces three summaries covering HDA wake and stop, the GPU close reset, and the fault state after both devices close. Additional reset ioctls produce additional summaries. Other kernel components log independently.

Failures and unexpected reset notifications remain visible by default. On kernels with Dynamic Debug, run the following as root while the module is loaded to trace register, power well, pipe and snapshot details for subsequent operations.

```sh
echo 'module pve_idisp_live file pair_*.c +p' > /proc/dynamic_debug/control
# Disable tracing after reproducing the issue and collecting dmesg.
echo 'module pve_idisp_live file pair_*.c -p' > /proc/dynamic_debug/control
```

Re-enable tracing after a module reload if needed. Counters and last results remain available under `/sys/module/pve_idisp_live/parameters/`.

## Operations and rollback

```sh
idisp-ctl status /etc/pve-idisp-guard/200.conf
journalctl -u pve-idisp-recover@200.service
idisp-ctl inhibit /etc/pve-idisp-guard/200.conf
# After investigating the lock and confirming device health:
idisp-ctl unlock /etc/pve-idisp-guard/200.conf
# Explicitly clear the budget only when appropriate:
idisp-ctl unlock /etc/pve-idisp-guard/200.conf --reset-budget
```

The guard compares active keys independent of order and leaves the baseline unchanged. The following keys may also appear in a PVE `[PENDING]` section, including ordinary deletion requests.

- VM metadata and management include `name`, comments, `description`, `tags`, `protection` and `agent`.
- Host scheduling and migration settings include `onboot`, `startup`, `autostart`, `migrate_speed`, `migrate_downtime` and `vmstatestorage`.
- Resource settings include `cores`, `sockets`, `smp`, `vcpus`, `affinity`, `cpulimit`, `cpuunits`, `memory`, `balloon`, `shares` and `allow-ksm`.
- Input and clock settings include `keyboard`, `tablet`, `localtime` and `startdate`.

In the active section only, the guard also allows IDE/SATA/SCSI CD-ROM changes and corresponding boot entries for added or removed drives, `unusedN`, disk `size`, `backup` and `replicate`, numeric `meta` timestamps (`ctime`, `rtime`) and changes to disk, network, USB and Cloud-Init hotplug switches. Other boot devices retain their order. Volume identity, I/O settings, guest UID, creation QEMU version, CPU and memory hotplug, and passthrough definitions remain protected. Duplicate keys, forced deletions, other pending changes and snapshot differences fail the comparison. PVE still enforces its own configuration and resource checks.

Updates and re-enrollment preserve existing locks. Check `locked` and `phase` with `idisp-ctl status`. After resolving the cause, explicitly unlock as shown above. For a running VM, verify `locked=false`, `phase=watch` and a fresh `armed` event.

With the VM stopped, run `idisp-ctl re-enroll CONFIG` for other changes. Review the full diff locally (it may contain secrets) and type `yes` to back up and atomically replace the baseline. Changes to hostpci devices, args, hookscript, machine, BIOS or snapshot sections cannot be approved this way. Resolve pending changes first. Avoid concurrent PVE edits and starts during review.

Logs and original owned fields are retained under the configured state/log paths. These directories can contain host and guest identifiers and are excluded from source distributions.

```sh
idisp-ctl disable /etc/pve-idisp-guard/200.conf
# Stop the VM when ready; wait for native device return.
qm stop 200
idisp-ctl rollback /etc/pve-idisp-guard/200.conf
```

Disabling restores the current process's live reboot action where reachable. The persistent QEMU launch arguments remain until rollback; a newly started VM will still turn a reboot into shutdown while those arguments remain. Full rollback requires the VM to be stopped and native devices healthy, restores only owned fields, and preserves later unrelated VM changes. No host reboot, shared VFIO replacement or network reconfiguration is performed.

## Validation and limitations

Build, software tests and target-host verification are documented in [docs/validation.md](docs/validation.md). The environment checklist provides installation paths, expected ownership and service checks.

Actual speaker playback, sustained PCM, all bugcheck types, multi-display hotplug and long-duration stability require separate validation. If HDA shutdown or native GPU initialization fails, recovery locks and leaves the VM stopped. Responsive codecs alone do not establish GPU health. A guest that stays on its bugcheck screen without issuing a reboot request does not trigger automatic recovery.

## Source layout

- `src/driver`: single-module paired VFIO driver and native seed capture.
- `src/userspace`: control program, daemon and shared C implementation.
- `runtime/idisp-functions.sh`: internal administration, hook and hardware operations.
- `scripts`: module build, packaging, source checks and optional scope monitoring.
- `tests`: C policy tests and isolated QMP lifecycle fixtures.

`make dist` creates a source archive, a Git bundle and SHA256 checksums from a clean commit. Module binaries, runtime state, private configuration and raw host logs are not committed. See [THIRD_PARTY.md](THIRD_PARTY.md) for kernel source provenance.
