# First installation

[中文](first-install.zh-CN.md) · [README](../README.md) · [WinRE DMAR](#winre-dmar)

Proxmox VE 9 (x86_64). Compare your hardware and display connections with the [tested systems](../README.md#tested-systems). Replace `200` with your VMID.

| Device | PCI address | Hardware ID |
| --- | --- | --- |
| `hostpci0` GPU | `0000:00:02.0` | `8086:46a6` |
| `hostpci1` HDA | `0000:00:1f.3` | `8086:51c8` |

## Preparation

- Stop the VM. Check `qm config 200 --current 1` against the table and confirm native driver ownership on the host. Use one full PCI address per entry, optionally followed by comma-separated options. If only the GPU is configured, add `hostpci1` first.
- The HDA IOMMU group should contain only `00:1f.0`, `.3`, `.4` and `.5`. SMBus and SPI drivers are unbound during passthrough.
- Enable `snippets` on `local` storage with symlink support. Integrate any existing hook before `activate`, which changes `hostpci0`, `hostpci1`, `args` and `hookscript`.

### Displays

Keep at least one display active for the initial snapshot. Use independent HDMI or DP-SST outputs on DDI A/B or TC1–TC4. The driver checks active pipes A–D at each reset. Switching ports needs no config change. `idisp-ctl check` skips display routing.

A single DP-SST link on pipe A / DDI A can stay active. Other active routes require blanking at VM exit. MST, duplicate or unstable routes, active panel power sequencing, PSR, DSC, FEC, port sync and joined pipes can block reset. `snapshot_blank_check` covers only the host at capture time.

On independent DP-SST links, the driver attempts to disable variable refresh rate (VRR) only when it recognizes the timing controls and the frame counter advances. Inconsistent VRR state, pending pushes and timeouts block reset. HDMI VRR and simultaneous HDCP and VRR are unsupported.

Active HDCP signalling still blocks reset. If the remaining checks pass, the driver attempts to stop cursor and plane fetches while leaving the links and HDCP signalling intact. For example, `pipes=0x3 hdcp=0x2 planes_off=0x3` means plane shutdown was verified for A and B, with HDCP signalling on B. Matching masks do not prove DMA is idle or permit a manual rebind. Check `faulted`, GPU DMAR messages and whether interrupt counts keep rising.

After `display shutdown verified`, look for `GPU close reset OK` and `faulted=0`. On failure, inspect the pipe and register values in `journalctl -k -b`. Leave the devices isolated.

## Installation

Run as root from the source root on the host. Stop on error. Skip `dkms-install` if this version is already installed for the running kernel.

```bash
apt install --no-install-recommends "proxmox-headers-$(uname -r)" build-essential gcc-14 libjson-c-dev libelf-dev libssl-dev pahole jq dkms kmod psmisc zstd xz-utils gzip
make install CC=gcc-14
idisp-ctl hardware-check
idisp-ctl dkms-install .
idisp-ctl dkms-status
```

Check for `installed` on the running kernel. [Host preflight](../README.md#check-a-host-before-enrollment) checks the enabled connectors but cannot verify pipe routing. To repeat just the codec query, run `idisp-ctl codec 0000:00:1f.3` and look for `0x8086281c` at address 2 on any ALSA card number.

### Enroll a VM

Use one config per VM. Only one VM can own the pair at a time. Apply the optional [WinRE workaround](#winre-dmar) before `activate`.

```bash
(
    set -e
    test ! -e /opt/pve-idisp-guard/config/200.conf
    test ! -L /opt/pve-idisp-guard/config/200.conf
    install -m 0600 examples/adlp.conf /opt/pve-idisp-guard/config/200.conf
    sed -i 's/^VMID=.*/VMID=200/' /opt/pve-idisp-guard/config/200.conf
)
```

```bash
idisp-ctl check 200
idisp-ctl prepare 200
idisp-ctl activate 200
idisp-ctl enable 200
```

## Verification

Start the VM. Check `idisp-ctl status 200` for `phase=watch` and `locked=false`. Restart Windows once and verify audio after a single automatic start. A normal shutdown should leave the VM stopped.

## WinRE DMAR

After `qm reset` followed by a BSOD, Windows entered automatic repair. Booting WinRE directly reproduced the same burst of `DMA Read NO_PASID` faults from `00:02.0` (reason `0x06`).

When WinRE set up a Hyper-V SynIC event page, QEMU split a RAM region. VFIO briefly unmapped the iGPU's reserved memory (about 17 ms). The IOMMU blocked reads during scanout. The host logged 26 DMAR interrupts, then the count stopped rising. GPU reset succeeded. If faults continue or `faulted=1`, check the reset logs before restarting.

### Optional workaround

1. Stop the VM before the first `activate`. Run `qm showcmd 200 --pretty` and copy the last complete `-cpu` argument.
2. Replace `hv_synic` and `hv_stimer` with `hv_synic=off` and `hv_stimer=off`. Keep the other CPU flags.
3. In `/etc/pve/qemu-server/200.conf`, append the modified `-cpu` argument to `args:`. Add the line if missing. If `args:` already contains `-cpu`, edit it in place.

The test host used this override with QEMU 11.0.3.

```text
-cpu host,-cet-ibt,-cet-ss,hv_evmcs,hv_ipi,hv_relaxed,hv_reset,hv_runtime,hv_spinlocks=0x1fff,hv_stimer=off,hv_synic=off,hv_time,hv_vapic,hv_vpindex,+kvm_pv_eoi,+kvm_pv_unhalt
```

Check the final `-cpu` in `qm showcmd` before activation and after PVE upgrades. Once enrolled, the VM's `args` are protected. Neither `disable` nor `re-enroll` permits changing them in place.

With both options off, WinRE added **0** DMAR interrupts. Compare `grep -i dmar /proc/interrupts` before and after boot and check `journalctl -k -b`. [QEMU synthetic timers](https://www.qemu.org/docs/master/system/i386/hyperv.html) require SynIC. Disabling them can increase idle CPU usage on Windows.

[Operations](../README.md#operations) · [Uninstall](uninstall.md)
