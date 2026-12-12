#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
kernel=${KERNEL_VERSION:-$(uname -r)}
[[ $kernel == 7.0.14-32-pve ]] || { echo 'Unsupported kernel; port and validate the private VFIO core before use' >&2; exit 1; }
out=$root/build/$kernel
mkdir -p "$out"
nice -n 19 ionice -c 3 make -C "/lib/modules/$kernel/build" M="$root/src/driver" CC="${KERNEL_CC:-gcc-14}" W=1 -j1 modules > "$out/driver-build.log" 2>&1
cp "$root/src/driver/pve_idisp_live.ko" "$out/"
nm -u "$out/pve_idisp_live.ko" > "$out/undefined-symbols.txt"
if grep -Eq ' U (_*vfio_pci_|vfio_config_|vfio_vga_)' "$out/undefined-symbols.txt"; then echo 'Unexpected shared VFIO PCI imports' >&2; exit 1; fi
(cd "$out" && sha256sum pve_idisp_live.ko > SHA256SUMS)
printf 'Build complete: %s. No module loaded.\n' "$out"
