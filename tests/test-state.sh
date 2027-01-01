#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
base=$(mktemp -d "$PWD/build/state.XXXXXXXX")
trap 'rm -rf -- "$base"' EXIT
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
require_root() { :; }

# Each case gets its own directories, mocks, locks and boot state.
setup() {
    IDISP_HOME=$base/$1
    load_config examples/adlp.conf raw
    init_dirs
}

test_history() (
    setup history
    [[ $VM_DIR == "$IDISP_HOME/vm/200" && $QMP_SOCKET == "$STATE_DIR/idisp-qmp" && $HISTORY_KEEP == 3 ]]
    touch "$STATE_DIR/INHIBIT" "$STATE_DIR/recovery-state.json"
    for kind in baseline dkms hook-pre-start hook-post-start hook-post-stop; do
        paths=$VM_DIR
        if [[ $kind == dkms ]]; then paths=$DRIVER_DIR; fi
        for n in {1..5}; do
            work=$(mktemp -d "$paths/tmp/test.$$.XXXXXXXX")
            echo "$n" > "$work/record"
            archive_record "$kind" "$work"
        done
        [[ $(cat "$paths/snapshots/$kind"/*/record) == $'3\n4\n5' ]]
    done
    for n in {1..5}; do
        mkdir "$SNAP_DIR/attempt/123456789012345678$n-idABC123"
        BOOT_ID="00000000-0000-0000-0000-00000000000$n"
        BOOT_STATE=$DRIVER_DIR/boot/$BOOT_ID
        begin_boot
        mkdir "$BOOT_STATE/dkms"
        echo "$n" > "$BOOT_STATE/seed.conf"
    done
    mkdir "$SNAP_DIR/attempt/unrelated"
    ln -s "$STATE_DIR" "$SNAP_DIR/attempt/0000000000000000000-idABC123"
    prune_records attempt
    [[ $(find "$SNAP_DIR/attempt" -mindepth 1 -maxdepth 1 -type d -name '1*' | wc -l) == 3 ]]
    [[ -d $SNAP_DIR/attempt/unrelated && -L $SNAP_DIR/attempt/0000000000000000000-idABC123 ]]
    [[ ! -e $SNAP_DIR/attempt/1234567890123456782-idABC123 ]]
    [[ $(cat "$DRIVER_DIR/snapshots"/boot/*/data/seed.conf) == $'3\n4' && $(cat "$BOOT_STATE/seed.conf") == 5 ]]
    [[ -z $(find "$DRIVER_DIR/snapshots"/boot -name dkms) && -d $BOOT_STATE/dkms ]]
    [[ -f $STATE_DIR/INHIBIT && -f $STATE_DIR/recovery-state.json ]]
    [[ -z $(find "$TMP_DIR" -mindepth 1) ]]
    HISTORY_KEEP=1
    prune_records boot
    [[ $(cat "$DRIVER_DIR"/snapshots/boot/*/data/seed.conf) == $'3\n4' && -f $BOOT_STATE/seed.conf ]]
    [[ ! -e $STATE_DIR/boot && ! -e $SNAP_DIR/boot && ! -e $SNAP_DIR/dkms ]]
    [[ -z $(find "$DRIVER_TMP" -mindepth 1) ]]
    for value in 0 100 -1 empty; do
        printf 'VMID=200\nHISTORY_KEEP=%s\n' "$value" > "$IDISP_HOME/bad.conf"
        set +e
        ( set -e; load_config "$IDISP_HOME/bad.conf" raw ) 2>/dev/null
        rc=$?
        set -e
        (( rc != 0 ))
    done
    echo 'History checks passed: isolation, retention, boot protection, unrelated entries and symlinks'
)

test_temporary() (
    setup temporary
    kernel_resolve() { :; }
    mkdir "$BOOT_STATE"
    attempt=$SNAP_DIR/attempt/1234567890123456789-idAB12CD
    mkdir "$attempt"
    touch "$STATE_DIR"/{INHIBIT,auto-attempt.json,recovery-state.json,expected-vm.conf} \
          "$BOOT_STATE"/{seed.conf,update-incomplete} "$attempt/trigger.json"

    dead=99999999
    for kind in hook boot re-enroll baseline dkms driver; do
        case $kind in
            hook|re-enroll|baseline) tmp=$TMP_DIR ;;
            *) tmp=$DRIVER_TMP ;;
        esac
        mkdir -p "$tmp/$kind.$dead.ABCD1234/data"
        touch "$tmp/$kind.$dead.ABCD1234/data/file"
    done
    touch "$STATE_DIR/recovery-state.json.tmp.$dead.qW1234" "$STATE_DIR/auto-attempt.json.tmp.$dead.qW1234" \
          "$BOOT_STATE/seed.conf.tmp.$dead.qW1234" "$attempt/trigger.json.tmp.$dead.qW1234"
    mkdir "$TMP_DIR/hook.ABCD1234" "$DRIVER_TMP/hook.$dead.ABCD1234" "$TMP_DIR/dkms.$dead.ABCD1234"
    touch "$STATE_DIR/auto-attempt.json.tmp" "$BOOT_STATE/seed.conf.tmp"

    # A running hook may have no open files between steps. Its shared lock
    # must prevent deletion throughout the operation, even across a restart.
    live() {
        cleanup_temporary
        [[ -d $run && -d $TMP_DIR/hook.$dead.ABCD1234 ]]
        [[ -d $DRIVER_TMP/boot.$dead.ABCD1234 && -e $BOOT_STATE/seed.conf.tmp.$dead.qW1234 ]]
    }
    hook_main examples/adlp.conf 200 post-start
    [[ -e $STATE_DIR/recovery-state.json.tmp.$dead.qW1234 ]]

    unrelated=$TMP_DIR/unrelated.$dead.ABCD1234
    other=$IDISP_HOME/vm/201/tmp/hook.$dead.ABCD1234
    mkdir -p "$unrelated" "$other" "$TMP_DIR/hook.$dead.short"
    ln -s "$STATE_DIR" "$DRIVER_TMP/boot.$dead.symlink1"
    ln -s "$STATE_DIR" "$DRIVER_TMP/driver.$dead.ABCD1234/link"
    ln -s "$STATE_DIR/INHIBIT" "$STATE_DIR/recovery-state.json.tmp.12345678.qW1234"
    ln "$STATE_DIR/INHIBIT" "$STATE_DIR/auto-attempt.json.tmp.12345678.qW1234"
    mkdir "$DRIVER_TMP/driver.$$.owner123"
    touch "$STATE_DIR/recovery-state.json.tmp.$$.qW1234" "$attempt/trigger.json.tmp.invalid"
    mkdir -p "$DRIVER_TMP/driver.$dead.mount123/nested"
    awk() {
        command awk "$@"
        if [[ $2 == /proc/self/mountinfo ]]; then
            echo "$DRIVER_TMP/driver.$dead.mount123/nested"
        fi
    }
    exec {reader}<"$DRIVER_TMP/dkms.$dead.ABCD1234/data/file"
    exec {json}<"$STATE_DIR/auto-attempt.json.tmp.$dead.qW1234"
    cleanup_temporary
    [[ ! -e $DRIVER_TMP/boot.$dead.ABCD1234 ]]
    for kind in hook re-enroll baseline; do
        [[ ! -e $TMP_DIR/$kind.$dead.ABCD1234 ]]
    done
    [[ ! -e $STATE_DIR/recovery-state.json.tmp.$dead.qW1234 && ! -e $attempt/trigger.json.tmp.$dead.qW1234 ]]
    [[ ! -e $BOOT_STATE/seed.conf.tmp.$dead.qW1234 && -e $STATE_DIR/auto-attempt.json.tmp.$dead.qW1234 ]]
    [[ -f $DRIVER_TMP/dkms.$dead.ABCD1234/data/file ]]
    exec {reader}<&-
    exec {json}<&-
    cleanup_temporary
    [[ ! -e $DRIVER_TMP/dkms.$dead.ABCD1234 && ! -e $STATE_DIR/auto-attempt.json.tmp.$dead.qW1234 ]]
    [[ -d $TMP_DIR/hook.ABCD1234 && -f $STATE_DIR/auto-attempt.json.tmp && -f $BOOT_STATE/seed.conf.tmp ]]
    [[ -d $DRIVER_TMP/hook.$dead.ABCD1234 && -d $TMP_DIR/dkms.$dead.ABCD1234 ]]
    [[ -d $unrelated && -d $other && -d $TMP_DIR/hook.$dead.short ]]
    [[ -d $DRIVER_TMP/driver.$dead.mount123/nested ]]
    [[ -L $DRIVER_TMP/boot.$dead.symlink1 && -L $DRIVER_TMP/driver.$dead.ABCD1234/link ]]
    [[ -L $STATE_DIR/recovery-state.json.tmp.12345678.qW1234 && -f $STATE_DIR/auto-attempt.json.tmp.12345678.qW1234 ]]
    [[ -d $DRIVER_TMP/driver.$$.owner123 && -f $STATE_DIR/recovery-state.json.tmp.$$.qW1234 && -f $attempt/trigger.json.tmp.invalid ]]
    for file in "$STATE_DIR"/{INHIBIT,auto-attempt.json,recovery-state.json,expected-vm.conf} \
                "$BOOT_STATE"/{seed.conf,update-incomplete} "$attempt/trigger.json"; do
        [[ -f $file ]]
    done
    # A failed probe must not be treated as evidence that a file is unused.
    touch "$STATE_DIR/recovery-state.json.tmp.$dead.ABCDEF"
    set +e
    (
        set -e
        fuser() { echo 'probe error' >&2; return 1; }
        cleanup_temporary
    ) 2>"$IDISP_HOME/probe.log"
    rc=$?
    set -e
    [[ $rc != 0 && -e $STATE_DIR/recovery-state.json.tmp.$dead.ABCDEF ]]
    grep -q 'probe error' "$IDISP_HOME/probe.log"
    cleanup_temporary
    [[ ! -e $STATE_DIR/recovery-state.json.tmp.$dead.ABCDEF ]]
    echo 'Temporary cleanup checks passed'
)

test_diagnostics() (
    setup diagnostics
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

    kernel_resolve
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
)

test_history
test_temporary
test_diagnostics
