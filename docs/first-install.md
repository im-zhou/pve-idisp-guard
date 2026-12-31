# First installation

[中文说明](first-install.zh-CN.md) · [Back to README](../README.md)

Proxmox VE 9 (x86_64), reference kernel `7.0.14-32-pve`

| Device | PCI address | Hardware ID |
| --- | --- | --- |
| `hostpci0` GPU | `0000:00:02.0` | `8086:46a6` |
| `hostpci1` HDA | `0000:00:1f.3` | `8086:51c8` |

## Preparation

- Configure PCI passthrough as shown above. Shut down the VM and confirm that the native drivers have reclaimed both devices.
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

Install the programs and create the VM configuration. The block stops if the configuration path already exists to avoid overwriting it.

```bash
(
    set -e
    test ! -e /opt/pve-idisp-guard/config/200.conf
    test ! -L /opt/pve-idisp-guard/config/200.conf
    make install CC=gcc-14
    install -m 0600 examples/adlp.conf /opt/pve-idisp-guard/config/200.conf
    sed -i 's/^VMID=.*/VMID=200/' /opt/pve-idisp-guard/config/200.conf
)
```

Install the driver from the project source root. The final `.` refers to the current directory. Skip this step if DKMS already lists this version on the host.

```bash
idisp-ctl dkms-install 200 .
```

Run the checks and enable the service one command at a time. Stop at the first error.

```bash
idisp-ctl dkms-status 200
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
