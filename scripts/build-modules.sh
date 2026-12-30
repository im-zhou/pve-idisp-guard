#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
kernel=${KERNEL_VERSION:-$(uname -r)}
[[ $kernel =~ ^[a-zA-Z0-9][a-zA-Z0-9._+~-]*$ && $kernel != *..* ]] || { echo 'Invalid kernel release' >&2; exit 1; }
out=$root/build/$kernel
mkdir -p "$out"
if ! make -C "$root" -f packaging/dkms.mk KERNEL_VERSION="$kernel" \
        KERNEL_SOURCE_DIR="${KERNEL_SOURCE_DIR:-/lib/modules/$kernel/build}" \
        SYMBOLS_FILE="$out/undefined-symbols.txt" > "$out/driver-build.log" 2>&1; then
    tail -n 30 "$out/driver-build.log" >&2
    echo "Module build failed for $kernel. See $out/driver-build.log" >&2
    exit 1
fi
cp "$root/src/driver/pve_idisp_live.ko" "$out/"
(cd "$out" && sha256sum pve_idisp_live.ko > SHA256SUMS)
printf 'Build complete: %s. No module loaded.\n' "$out"
