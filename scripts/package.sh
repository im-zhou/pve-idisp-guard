#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
version=$(cat VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]] || exit 1
[[ -z $(git status --porcelain) ]] || { echo 'Commit source changes before packaging' >&2; exit 1; }
bash scripts/check-public.sh
mkdir -p dist
git archive --format=tar --prefix="pve-idisp-guard-$version/" HEAD | gzip -n > "dist/pve-idisp-guard-$version.tar.gz"
git bundle create "dist/pve-idisp-guard-$version.bundle" --all
(cd dist && sha256sum "pve-idisp-guard-$version.tar.gz" "pve-idisp-guard-$version.bundle" > SHA256SUMS)
printf 'Source archives written to %s/dist\n' "$root"
