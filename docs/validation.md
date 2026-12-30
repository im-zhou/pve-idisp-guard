# Validation

## 0.5.0 kernel logging, 2026-12-30

An isolated Linux build with GCC 14 and `7.0.14-32-pve` headers passed Kbuild with `W=1`, the vermagic check and the private VFIO symbol check. The module contained Dynamic Debug entries. Kbuild skipped optional BTF generation because the build environment lacked `vmlinux`.

A local C harness exercised the driver callbacks with simulated VFIO and hardware results. Opening both devices and completing one GPU reset ioctl produced four summaries. Closing in either order produced three, with the pair summary last. The harness also checked a partial open, the reset exercise, failures during preparation, reset, restore and HDA wake, and an unexpected reset notification.

The module was not loaded on a host. To verify on hardware, capture the new kernel messages across a normal start and stop, count the `pve_idisp_live:` summaries, and check that register and power-well details appear only with [Dynamic Debug](../README.md#kernel-logging) enabled. Record any additional reset ioctls separately.

## Release candidate 0.4.0-rc6, 2026-12-30

The kernel and DKMS checks below used private mount namespaces, separate module trees and temporary signing keys. The host stayed on `7.0.14-32-pve`. No new kernel was booted and no test module was loaded into the live kernel.

| Check | Result |
| --- | --- |
| Upgrade from rc4 | On a copy of the existing DKMS tree, rc6 built, signed and installed for `7.0.14-32-pve`. The original approved object and configuration matched their pre-upgrade checksums |
| New PVE releases | The PVE DKMS post-install hook chose rc6 with both versions registered. It built, signed and installed the module for `7.0.14-37-pve` and `7.3.11-1-pve` using matching kernel packages and headers |
| Automatic selection | With the running release simulated, both real installations passed the DKMS status, file, hash and interface checks and produced a boot-specific copy. No operator approval was generated |
| Failure propagation | On `6.17.13-21-pve` headers, `vfio_device_ops.get_region_info_caps` is unavailable. DKMS build returned 10, the kernel hook returned 1, and no module was installed |
| Controller and configuration | Isolated tests cover PVE reboot handoff, guest recovery, cancellation races, live fault locking, active and pending PVE field comparisons, and rejection of protected device changes |

The newer kernels still need hardware testing. The previous version's build whitelist and approval-only selection below describe historical results.

## Original hardware validation

Recorded on 2026-12-12. Target profile: i5-12600H / Alder Lake-P, GPU `8086:46a6`, HDA `8086:51c8`, pipe A / DDI A DP-SST through DP to HDMI. Kernel `7.0.14-32-pve`, PVE 9.3.1, QEMU package 11.1.3-4 and qemu-server 9.2.24.

## Software checks

| Check | Result |
| --- | --- |
| Userspace build | GCC 14.2, C11, warnings treated as errors; passed |
| Policy tests | 37 checks covering event intent, budget/window, delay growth/cap, process identity and persistent lock |
| Task reader | 10 checks for archive rotation, active-only history, other VM exclusion and read failures |
| Kernel selection | 18 isolated checks: approved-kernel switching without config edits, malformed/missing approvals, tamper/permissions/type rejection, ABI/interface mismatch, busy-boundary refusal and retained objects during approved updates |
| Shell regressions | Engine address normalization, wrong engine rejection, busy engine rejection and deferred codec probe; passed |
| Control dispatch | Administration, runtime and hook arguments preserved without command-string evaluation; passed |
| Isolated QMP lifecycle | Twelve scenarios: normal shutdown, EOF, repeated recovery, rate lock, persistent lock, explicit unlock, health/start failure, operator cancellation, interrupted recovery, rotated-index recovery and rotated-index cancellation |
| Kernel module | Matching PVE headers, `W=1`, one module output and private VFIO symbol check; passed |
| Installation | Two ELF programs, one internal Shell file and one systemd template |
| Service configuration | Template verified against its staged executable, then activated on the target host |
| DKMS | DKMS 3.2.2 add/build/sign/install passed for `7.0.14-32-pve`; real header post-install hook completed; an out-of-range `7.1` autoinstall request was skipped |
| DKMS runtime isolation | Enrolled module/hash/configuration, VM process identity, protected reset count and daemon identity unchanged; surrounding VM/network scope unchanged |
| Live automatic-selection enrollment | Existing tested artifact imported; configuration converted to `auto`; selected bytes/hash identical, daemon remained in `watch`, and VM identity, reset count, recovery budget and host scope unchanged |
| Source packaging | C/Shell source; no Python, module binaries, runtime state or raw host logs included |

Kbuild reports compiler and pahole version differences from the kernel build environment. These toolchain notices are retained in the build log; they are not treated as proof of ABI compatibility beyond the documented kernel and target-host checks.

## Target-host checks

The installed components are `idisp-ctl`, `idisp-daemon`, `idisp-functions.sh` and `pve_idisp_live.ko`.

DKMS builds the same kernel source into a separately signed artifact. The target VM continues using the enrolled hardware-tested private copy; the DKMS artifact was not hot-loaded or adopted for this validation. No new kernel was booted. The automatic-build range is broader than the hardware-validated range and must not be read as proof of compatibility with every PVE `7.0.x` kernel.

Cross-kernel automatic selection was checked with isolated registry fixtures. Live enrollment used the existing tested kernel and module only. At that time, an operator-approved artifact was required. See the [current selection rules](kernel-selection.zh-CN.md) for rc6 and later.

| Check | Result |
| --- | --- |
| Native snapshot mode | Three samples and two actual frame transitions; capture returned zero |
| Snapshot resource release | Modeset locks released, GPU/codec PM references returned, snapshot instance unloaded |
| Native state after snapshot | Five idle engines; actual codec responses `14f11f87` and `8086281c` |
| Service starts with VM stopped | Remains stopped; controller enters `idle` |
| Protected VM startup | `mode=guard`, both devices bound to the private driver, two protected real GPU resets, no fault latch |
| Forced `qm stop` | Protected close succeeds; native engines and codecs healthy; VM remains stopped with unchanged recovery budget |
| Manual start after forced stop | Guest starts; controller attaches and enters `watch` |
| Controlled `qm reset` | Complete QEMU exit, native health checks, budget reservation, automatic new process and successful re-arming |
| Actual archive rotation | Recovery and re-arming succeed while the current task index is absent and the rotated archive is present |
| Windows after automatic recovery | Operator confirmed GPU normal without code 43 and display-audio device present |
| Windows orderly reboot | Actual guest `guest-reset`; HDA D3hot to D0 wake succeeded, parent-well wake succeeded, existing CRST=0 hold retained, protected close FLR completed, native health checks passed and guest restarted automatically |
| Windows after orderly reboot | Operator confirmed GPU and display-audio device normal |
| Host scope | No host reboot; other VM process identities/configuration and host networking unchanged |

See the [maintainer environment checklist](runtime-example.zh-CN.md) for installed files, permissions, configuration and acceptance commands. Raw logs, VM configuration, task identifiers and process identities are retained outside the public repository.

## Coverage limits

Successful native codec commands do not prove speaker playback. Sustained PCM, actual audible output, all bugcheck types, MST, other display pipes, multi-display hotplug and long-duration stability require separate tests. The module only supports the documented hardware and kernel profile.

GPU DMAR faults were recorded during startup/teardown intervals. Their logs are retained. Successful device enumeration and cold recovery do not establish that every DMA teardown path is free of faults. The orderly Windows reboot result is one observed sample, not a sustained reliability result. A fresh NotMyFault bugcheck was not triggered for the close-power changes; tested triggers are a controlled QMP reset and an orderly Windows reboot.

The close path distinguishes three guest teardown states: HDA in D3, display/audio parent wells off, and HDA already held in controller reset. Diagnostic parameters record the D3-to-D0 transition and successful reset-hold preparation. Recovery still requires actual native engine and codec checks; a refusal is not bypassed by clearing a fault flag.

HDA stop refusal or native GPU initialization failure prevents further automatic starts. The controller preserves a failure lock rather than issuing repeated resets or ignoring engine health. Manual repair must establish native GPU and codec health before unlock. This is not a general repair mechanism for every already-unresponsive GPU or codec.

Automatic recovery requires a positively observed reset-intent event. Ordinary shutdown, forced stop, signal exit and QMP disconnection do not authorize a restart. A guest that stays on its bugcheck screen without issuing a reboot request is not automatically restarted.
