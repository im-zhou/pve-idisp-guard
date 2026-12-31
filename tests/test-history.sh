#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
IDISP_HOME=$(mktemp -d "$PWD/build/history.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
load_config examples/adlp.conf raw
init_dirs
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
