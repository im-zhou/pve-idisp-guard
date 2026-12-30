#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
dir=$(mktemp -d /var/tmp/idisp-control-test.XXXXXXXX)
export IDISP_TEST_DISPATCH_FILE=$dir/actual
check() {
    local mode=$1; shift
    printf '%s\0' "$mode" "$@" > "$dir/expected"
    case $mode in
        admin) build/idisp-ctl-test "$@" ;;
        runtime) build/idisp-ctl-test "$@" ;;
        hook) build/idisp-ctl-test hook "$@" ;;
    esac
    cmp "$dir/expected" "$dir/actual"
}
# Metacharacters stay in argv; no shell command string is evaluated.
check admin re-enroll /fixture/guest.conf
check admin status '/fixture/space and $(touch SHOULD_NOT_EXIST); quote".conf'
check runtime --config /fixture/guest.conf snapshot '/fixture/path with space'
check hook /fixture/guest.conf 9001 post-pci-prepare
check admin dkms-install /fixture/guest.conf '/fixture/source path'
check admin dkms-status /fixture/guest.conf
check admin dkms-remove /fixture/guest.conf 0.4.0-rc4
check admin driver-update /fixture/guest.conf
check admin driver-update /fixture/guest.conf --check
check admin driver-update /fixture/guest.conf --rollback
check admin kernel-auto /fixture/guest.conf
check admin kernel-status /fixture/guest.conf
check admin kernel-approve /fixture/guest.conf /fixture/validated.ko
build/idisp-ctl --help > "$dir/help"
grep -F 'driver-update CONFIG' "$dir/help" >/dev/null
[[ $(build/idisp-ctl identity "$dir/absent.pid") == '0 0' ]]
if build/idisp-ctl unrecognised-action > "$dir/invalid" 2>&1; then echo 'invalid action accepted' >&2; exit 1; fi
echo "Control dispatch checks passed; evidence: $dir"
