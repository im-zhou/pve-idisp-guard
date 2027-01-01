#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
IDISP_HOME=$(mktemp -d "$PWD/build/diagnostics.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
require_root() { :; }
kernel_resolve() { VM_CONFIG=$IDISP_HOME/pve/$VMID.conf; }
guard() { :; }
stopped() { :; }
native_owners() { :; }
native_idle() { echo idle; }
codec() { echo '[]'; }
CTL=false
dmesg() { head -c 300000 /dev/zero; echo final-line; }
journalctl() { exit 99; }
ip() { exit 98; }
ping() { exit 97; }

# Run outside a conditional so errexit applies inside health and hooks.
reject() {
    local expected=$1 rc
    shift
    set +e
    ( set -e; "$@" ) > "$IDISP_HOME/error" 2>&1
    rc=$?
    set -e
    [[ $rc != 0 ]]
    grep -Fq "$expected" "$IDISP_HOME/error"
}

load_config examples/adlp.conf
init_dirs
mkdir "$IDISP_HOME/pve"
touch "$VM_CONFIG"
echo private-config > "$IDISP_HOME/pve/201.conf"
dest=$SNAP_DIR/attempt/1234567890123456789-idABC123
(
    shopt -s nullglob
    MODULE=idisp_test_absent DEVICES=()
    snapshot "$dest"
)
[[ ! -e $dest/kernel-journal.txt && ! -e $dest/scope-before ]]
[[ $(stat -c %s "$dest/dmesg.txt") == 262144 ]]
tail -c 11 "$dest/dmesg.txt" | grep -Fxq final-line
[[ $(cat "$dest/boot-id") == "$BOOT_ID" && ! -e $dest/other-vms.txt ]]
cmp "$VM_CONFIG" "$dest/vm.conf"
health "$dest"
[[ ! -e $SNAP_DIR/scope ]]
# Unrelated guests may be edited, created or removed during recovery.
echo change > "$IDISP_HOME/pve/201.conf"
touch "$IDISP_HOME/pve/202.conf"
health "$dest"
unlink "$IDISP_HOME/pve/201.conf"
health "$dest"
BOOT_ID=changed reject 'cannot verify host boot ID' health "$dest"
unlink "$dest/boot-id"
reject 'cannot verify host boot ID' health "$dest"

live() { echo 'post-start probe'; return "${probe_rc:-0}"; }
hook_main examples/adlp.conf 200 post-start
[[ -z $(find "$SNAP_DIR/hook-post-start" -name 'dmesg*') ]]
probe_rc=7 reject 'post-start probe' hook_main examples/adlp.conf 200 post-start
[[ $(stat -c %s "$SNAP_DIR"/hook-post-start/*/dmesg.txt) == 262144 ]]
[[ -z $(find "$TMP_DIR" -mindepth 1) ]]
echo 'Diagnostic retention and target VM recovery checks passed'
