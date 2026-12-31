#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
dir=$(mktemp -d "$PWD/build"/idisp-control-test.XXXXXXXX)
export IDISP_TEST_DISPATCH_FILE=$dir/actual
check() {
    local mode=$1; shift
    printf '%s\0' "$mode" "$@" > "$dir/expected"
    case $mode in
        admin|runtime) build/idisp-ctl-test "$@" ;;
        hook) build/idisp-ctl-test hook "$@" ;;
    esac
    cmp "$dir/expected" "$dir/actual"
}
# Metacharacters stay in argv; no shell command string is evaluated.
check admin re-enroll /fixture/guest.conf
check admin status 102
check admin status '/fixture/space and $(touch SHOULD_NOT_EXIST); quote".conf'
check runtime --config /fixture/guest.conf snapshot '/fixture/path with space'
check hook /fixture/guest.conf 9001 post-pci-prepare
check admin dkms-install '/fixture/source path'
check admin dkms-status
check admin dkms-remove 0.4.0-rc4
check admin driver-update
check admin driver-update --check
check admin driver-update --force
check admin driver-update --force --check
check admin driver-update --check --force
for action in kernel-auto kernel-approve kernel-status rollback; do
    if build/idisp-ctl-test "$action" /fixture/guest.conf 2>/dev/null; then exit 1; fi
done
version=$(cat VERSION)
for name in idisp-ctl idisp-daemon; do
    bin=$PWD/build/$name
    "$bin" --help > "$dir/$name.help"
    grep -F "Usage: $name" "$dir/$name.help" >/dev/null
    grep -F -- '-v | --version' "$dir/$name.help" >/dev/null
    for alias in -h help; do "$bin" "$alias" | cmp - "$dir/$name.help"; done
    printf '%s %s\n' "$name" "$version" > "$dir/expected"
    for flag in -v --version; do
        (cd "$dir" && "$bin" "$flag") 2> "$dir/error" | cmp - "$dir/expected"
        [[ ! -s $dir/error ]]
        rc=0; "$bin" "$flag" extra > "$dir/out" 2> "$dir/error" || rc=$?
        [[ $rc == 2 && ! -s $dir/out ]]
    done
done
grep -F -- '--config FILE [--unlock [--reset-budget]]' "$dir/idisp-daemon.help" >/dev/null
rc=0; build/idisp-daemon > "$dir/out" 2> "$dir/error" || rc=$?
[[ $rc == 2 && ! -s $dir/out && -s $dir/error ]]
grep -F 'driver-update [--force] [--check]' "$dir/idisp-ctl.help" >/dev/null
grep -F '/opt/pve-idisp-guard/config/<VMID>.conf' "$dir/idisp-ctl.help" >/dev/null
build/idisp-ctl | cmp - "$dir/idisp-ctl.help"
for action in dkms-install dkms-status dkms-remove driver-update; do
    build/idisp-ctl help "$action" > "$dir/driver"
    if grep -E 'CONFIG|VMID' "$dir/driver"; then exit 1; fi
    build/idisp-ctl "$action" --help | cmp - "$dir/driver"
done
build/idisp-ctl help dkms-status | grep -Fxq 'Usage: idisp-ctl dkms-status'
build/idisp-ctl help unlock > "$dir/unlock"
grep -F 'unlock CONFIG [--reset-budget]' "$dir/unlock" >/dev/null
build/idisp-ctl unlock -h | cmp - "$dir/unlock"
build/idisp-ctl unlock --help | cmp - "$dir/unlock"
build/idisp-ctl-test unlock 102 --help | cmp - "$dir/unlock"
rc=0; build/idisp-ctl unlock 2> "$dir/missing" || rc=$?
[[ $rc == 2 ]]; cmp "$dir/unlock" "$dir/missing"
if build/idisp-ctl help unknown 2>/dev/null; then exit 1; fi
[[ $(build/idisp-ctl identity "$dir/absent.pid") == '0 0' ]]
if build/idisp-ctl unrecognised-action > "$dir/invalid" 2>&1; then echo 'invalid action accepted' >&2; exit 1; fi
grep -F 'idisp-ctl help' "$dir/invalid" >/dev/null
echo "Control dispatch checks passed; evidence: $dir"
