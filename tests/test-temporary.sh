#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
IDISP_HOME=$(mktemp -d "$PWD/build/temporary.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
require_root() { :; }
kernel_resolve() { :; }
load_config examples/adlp.conf raw
init_dirs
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
