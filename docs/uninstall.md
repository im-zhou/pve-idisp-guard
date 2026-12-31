# Removal and cleanup

[中文说明](uninstall.zh-CN.md) · [Back to README](../README.md)

Run the commands as root in Bash on the host. Replace `200` with your VMID and `0.7.1` with the version to remove.

Use section 1 to remove one driver version. For a full uninstall, start at section 2.

## 1. Remove one driver version

`dkms-remove` removes the selected version from **all kernels on the host**. No VM configuration is required.

Check the installed versions first. Verify that no VM needs this version on the running kernel or a fallback kernel.

```bash
uname -r
dkms status -m pve-idisp-guard
```

Remove the selected version and check the remaining registrations.

```bash
idisp-ctl dkms-remove 0.7.1
dkms status -m pve-idisp-guard
```

Removal deletes the DKMS registration, build artifacts and these two paths for the selected version.

- Source copy at `/opt/pve-idisp-guard/src/pve-idisp-guard-0.7.1`
- Symlink at `/usr/src/pve-idisp-guard-0.7.1`

The Git checkout, other versions, VM configuration and host boot cache remain intact. If you still use the driver, confirm that a version shows `installed` for the target kernel before rebooting.

## 2. Detach each VM before a full uninstall

Repeat this section for every enrolled VM. Prevent HA and other tasks from starting the VM during maintenance.

Shut down the VM normally. Confirm it is `stopped`, the native drivers own the GPU and HDA again, and there are no pending VM changes.

```bash
qm status 200
qm pending 200
idisp-ctl status 200
lspci -nnk -s 00:02.0
lspci -nnk -s 00:1f.3
```

After reviewing the checks, disable the service.

```bash
idisp-ctl disable 200
```

### Restore the VM configuration manually

`disable` leaves the VM configuration in place. Keep the VM stopped while editing its settings. **Remove only the options added by this project.** Keep all other passthrough options and custom QEMU arguments.

- **`hostpci0` and `hostpci1`** — Remove the project's `driver=keep` and restore the previous `driver` value if one was set. Preserve the PCI addresses and existing options such as `legacy-igd`, `romfile` and `pcie`.
- **`args`** — Remove only the two entries below. Keep all other arguments, including any custom settings such as `-set device.hostpci0.x-igd-lpc=on`. Delete the `args` field only if it is empty afterward.
  - `-qmp unix:/opt/pve-idisp-guard/vm/200/runtime/idisp-qmp,server=on,wait=off` (replace `200` in the path with the actual VMID)
  - `-action reboot=shutdown`
- **`hookscript`** — Detach the project hook and restore the original hook if one existed. In a combined script, remove only the call to this project.

### Remove the project hook symlink

Verify that the project hook, QMP socket and reboot policy are gone and that the original passthrough options and custom arguments remain. The example uses default `local` storage. Check the symlink using the actual storage and path.

```bash
qm config 200 --current 1
pvesm path local:snippets/pve-idisp-guard-200.sh
```

After checking the configuration, remove the verified link.

```bash
readlink /var/lib/vz/snippets/pve-idisp-guard-200.sh | grep -Fx '/opt/pve-idisp-guard/vm/200/runtime/hook.sh' && unlink /var/lib/vz/snippets/pve-idisp-guard-200.sh
```

## 3. Clean up the host

Continue only after detaching all VMs and retiring the project on this host. Keep the control tool until DKMS cleanup finishes.

Check that the private driver has no bound PCI devices and the module has no users. Stop if removal fails. Never force the module to unload.

```bash
if [[ -d /sys/module/pve_idisp_live ]]; then
    ls -l /sys/bus/pci/drivers/pve-idisp-live/
    lsmod | grep '^pve_idisp_live '
fi
```

Once the driver is unused, run the following commands.

```bash
if [[ -d /sys/module/pve_idisp_live ]]; then rmmod pve_idisp_live; fi
dkms status -m pve-idisp-guard
ls -l /opt/pve-idisp-guard/src/ /usr/src/
```

Run the removal command once per listed version. The example uses 0.7.1. Check for remaining registrations, source copies and version links afterward.

```bash
idisp-ctl dkms-remove 0.7.1
dkms status -m pve-idisp-guard
ls -la /opt/pve-idisp-guard/src/
find /usr/src -maxdepth 1 -name 'pve-idisp-guard-*' -ls
systemctl list-units --all 'pve-idisp-recover@*.service'
```

**These commands permanently delete the program, configuration, cache and history under `/opt/pve-idisp-guard/`.** Check that the directory contains no other applications, Git checkouts or files you need.

```bash
(
    set -eo pipefail
    test ! -d /sys/module/pve_idisp_live
    dkms status -m pve-idisp-guard | diff - /dev/null
    find /opt/pve-idisp-guard/src -mindepth 1 -maxdepth 1 -print -quit | diff - /dev/null
    readlink /usr/sbin/idisp-ctl | grep -Fx '/opt/pve-idisp-guard/bin/idisp-ctl'
    readlink /usr/lib/systemd/system/pve-idisp-recover@.service | grep -Fx '/opt/pve-idisp-guard/systemd/pve-idisp-recover@.service'
    readlink /usr/share/bash-completion/completions/idisp-ctl | grep -Fx '/opt/pve-idisp-guard/bin/idisp-ctl.bash'
    test ! -L /opt/pve-idisp-guard
    if mountpoint -q /opt/pve-idisp-guard; then exit 1; fi
    unlink /usr/sbin/idisp-ctl
    unlink /usr/lib/systemd/system/pve-idisp-recover@.service
    unlink /usr/share/bash-completion/completions/idisp-ctl
    rm -rf --one-file-system -- /opt/pve-idisp-guard
    systemctl daemon-reload
)
```

Verify that each VM starts with its original passthrough settings.
