# Validation

## 0.6.4

The following checks passed in isolated x86_64 Linux guests with GCC 14.

| Check | Coverage |
| --- | --- |
| Journal output | `systemd-cat` sent daemon output to `systemd-journald` 257. For a simulated guest reset followed by a normal shutdown, `journalctl` showed nine single-line summaries matching nine JSONL records |
| `make check-integration` | QMP events with missing, malformed and multiline fields, full JSONL and trigger records, recovery, cancellation, rate limits, locks, unlock and log rotation |
| `make check` and installation | Policy, configuration, CLI, history and DKMS fixtures, staged installation and installed version output |

The driver source is unchanged from 0.6.3. These checks used simulated QMP and PVE operations and did not exercise physical devices.

## 0.6.3

The following checks passed in an isolated x86_64 Linux guest with GCC 14.

| Check | Coverage |
| --- | --- |
| `make check` | Help aliases, version output, invalid arguments and Bash completion |
| Installation | An unprivileged user ran both installed programs outside the source tree and checked help and version output without supplying a VM configuration |
| Incremental build | Changing only `VERSION` rebuilt both programs and their test variants. The previously installed copies still reported `0.6.3` |
| `make check-integration` | QMP recovery, PVE reboot handoff, cancellation, restart limits and failure locks |

The driver code is unchanged from 0.6.2. These checks did not exercise a live PVE host or physical devices.

## 0.6.2

These checks ran in an isolated x86_64 Linux guest with GCC 14, DKMS 3.2.2 and Proxmox `7.0.14-37-pve` headers.

| Check | Coverage |
| --- | --- |
| Driver upgrade | Module version reported by `modinfo` and preservation of the current boot cache |
| Driver removal | Removal of the selected version, cleanup of its source and symlink, and same-version reinstallation |
| `make check` | Version checks, removal safeguards, checkout protection and isolation across versions |
| `make check-integration` | QMP recovery and PVE reboot fixtures, cancellation, rate limits and fault handling |
| Installation and documentation | Staged installation, CLI dispatch, Bash completion and VM configuration restoration with and without pre-existing QEMU arguments and hooks |

The driver test supplied the target kernel release and skipped hardware checks. The removal guide was checked with simulated PVE commands. Live PCI handoff, host reboot and removal on a production host remain untested.

## 0.6.1

The control changes passed the following checks in an isolated x86_64 Linux guest with GCC 14 and Bash 5.2.

| Check | Coverage |
| --- | --- |
| `make check` | Help aliases and command usage, VMID limits, missing and mismatched configurations, permission and symlink checks, full and relative paths and the absolute path in generated hooks |
| `make check-integration` | QMP recovery, PVE reboot handoff, cancellation, failure locks, restart limits and log rotation |
| `make install-control` and `make install` | Staged installation, CLI and systemd links, identical service queries by VMID and full path |

The installed CLI used a stand-in for `systemctl`. These checks did not exercise live PVE services, physical PCI devices or GPU/HDA resets. The driver and daemon source are unchanged from 0.6.0.

## 0.6.0

The following checks passed in an isolated x86_64 Linux guest with GCC 14.

| Check | Coverage |
| --- | --- |
| `make check` | Recovery policy, PVE task history, configuration and hook fixtures, retention, DKMS selection and failed driver updates |
| `make check-integration` | QMP reset intent, cancellation, PVE reboot handoff, failure locks, restart limits and log rotation |
| Installation | Staged binaries, systemd and CLI links, installed control dispatch |
| DKMS 3.2.2 | Build, sign, install and verify against `7.0.14-32-pve` headers, then validate the boot copy |

The DKMS fixture supplied the target kernel release and skipped physical PCI checks. Version 0.6.0 still needs live PVE testing of systemd startup, snippet resolution, passthrough and GPU/HDA resets.

## Hardware baseline

Earlier builds ran on an i5-12600H with PVE 9.3.1, kernel `7.0.14-32-pve`, QEMU 11.1.3-4 and DP-to-HDMI on pipe A / DDI A. The native codecs reported `14f11f87` and `8086281c`. Guest shutdown, a Windows reboot and `qm reset` exercised native device return and cold recovery.

GPU DMAR faults were observed during startup and teardown. Sustained audio playback, long-term stability, other display paths and guest crashes without reset intent remain unverified.
