# Third-party source

The files named `vfio_pci_*.c`, `vfio_pci_priv.h`, and related VFIO headers under `src/driver` derive from the Linux VFIO PCI implementation. Original copyright notices and SPDX identifiers are retained. The local changes namespace the implementation, provide paired reset guards and restrict operations to the documented hardware profile. This is a private implementation, not a replacement for the system's shared `vfio_pci` or `vfio_pci_core` module.

Source baseline:

- Ubuntu kernel revision: `d28b7c099eda89b057b35f9d60cfa230ace3adb4`.
- Proxmox kernel source revision: `96e00c2c33d0d5f20381742dd88096c1038fdb55`.
- Reviewed kernel ABI: `7.0.14-32-pve`.

The private driver rejects PCI hot reset, IOEVENTFD and device feature requests, including DMA-BUF export. Only the hot reset information query remains available for bus and slot resets.

The repository is licensed under GPL-2.0-only unless an individual source file states otherwise. json-c is linked as a system library and is not vendored. Firmware and kernel binary modules are not included in the public source tree.

QEMU reset/reboot behavior was reviewed against submodule revision `005c61c0ef6f6ae615283440b4bb7be51b2c6ddd` in Proxmox QEMU package `11.1.3-4`; PVE shutdown task and cleanup behavior against qemu-server `9.2.24`.
