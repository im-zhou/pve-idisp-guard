#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
for script in runtime/*.sh scripts/*.sh tests/*.sh packaging/*.bash; do
    [[ -f $script ]] || continue
    bash -n "$script"
done
bash -n packaging/dkms.conf.in
grep -Fx 'PACKAGE_VERSION="@VERSION@"' packaging/dkms.conf.in >/dev/null
if find . -path './.git' -prune -o -path './build' -prune -o -name '*.py' -print | grep -q .; then
    echo 'Python source is not permitted in this repository' >&2; exit 1
fi
echo 'Shell syntax and source inventory checks passed'
