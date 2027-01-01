# First installation

[中文说明](first-install.zh-CN.md) · [Back to README](../README.md)

Proxmox VE 9 (x86_64), reference kernel `7.0.14-32-pve`

| Device | PCI address | Hardware ID |
| --- | --- | --- |
| `hostpci0` GPU | `0000:00:02.0` | `8086:46a6` |
| `hostpci1` HDA | `0000:00:1f.3` | `8086:51c8` |

## Preparation

- Configure PCI passthrough as shown above. Shut down the VM and confirm that the native drivers have reclaimed both devices.
- Once the control tool is installed, run `idisp-ctl codec 0000:00:1f.3` and verify that the HDMI/DP codec at address 2 returns `0x8086281c`. This command queries only display audio.
- The initial snapshot requires an active pipe A. If any output remains active at reset, the driver supports only pipe A / DDI A / DP-SST. `idisp-ctl check` does not verify display routing.
- The HDA IOMMU group should contain only `00:1f.0`, `00:1f.3`, `00:1f.4` and `00:1f.5`. The project unbinds the SMBus and SPI drivers during passthrough.
- Enable `snippets` on `local` storage and verify that it supports symlinks.
- Integrate any existing hook and review the settings that `activate` will change (`hostpci0`, `hostpci1`, `args` and `hookscript`).

Check the current VM configuration before installing. Replace `200` with your VMID.

```bash
qm config 200 --current 1
```

## Installation

Run these commands as root on the host from the project source root. Replace `200` with your VMID in all commands and file paths.

Install the build dependencies and the headers for the running kernel.

```bash
apt install --no-install-recommends "proxmox-headers-$(uname -r)" build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole jq dkms kmod psmisc zstd xz-utils gzip
```

### Install the host driver

Run each command separately and stop on error. The final `.` refers to the source directory. If DKMS already lists this version, skip `dkms-install` and verify that the running kernel shows `installed`.

```bash
make install CC=gcc-14
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

Programs, configuration, managed driver sources and runtime state live under `/opt/pve-idisp-guard/`. The command, Bash completion, systemd service and DKMS source entries are symlinks. DKMS manages its system build tree and kernel modules.

### Enroll a VM

Create a separate configuration for each guest. The block stops if the configuration path already exists.

```bash
(
    set -e
    test ! -e /opt/pve-idisp-guard/config/200.conf
    test ! -L /opt/pve-idisp-guard/config/200.conf
    install -m 0600 examples/adlp.conf /opt/pve-idisp-guard/config/200.conf
    sed -i 's/^VMID=.*/VMID=200/' /opt/pve-idisp-guard/config/200.conf
)
```

Run one command at a time. The first preparation caches the driver and samples the hardware for this host boot. Only one guest can use the device pair at a time.

```bash
idisp-ctl check 200
idisp-ctl prepare 200
idisp-ctl activate 200
idisp-ctl enable 200
```

## Verification

1. Confirm that DKMS reports `installed`.
2. Start the VM and run `idisp-ctl status 200`. Confirm that `phase` is `watch` and `locked` is `false`.
3. Restart Windows. Confirm that the VM starts exactly once and that audio works.
4. Shut down Windows normally and confirm that the VM stays stopped.

[Operations](../README.md#operations) · [Removal and cleanup](uninstall.md)
