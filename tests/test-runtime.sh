#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
dir=$(mktemp -d "$PWD/build"/idisp-runtime-test.XXXXXXXX)
for base in 0x00002000 0x00022000 0x001c0000 0x001d0000 0x001c8000; do printf '\tMMIO base:  %s\nIdle? yes\n' "$base"; done > "$dir/engines"
run_engines() {
    IDISP_TEST_REPORT=$1 bash -c '
        source runtime/idisp-functions.sh
        GPU_BDF=0000:00:02.0
        owner() { echo i915; }
        find() { echo /fixture/i915_engine_info; }
        readlink() { echo /fixture/i915_engine_info; }
        timeout() { cat "$IDISP_TEST_REPORT"; }
        native_idle > /dev/null
    '
}
run_engines "$dir/engines"
sed 's/0x001d0000/0x001c4000/' "$dir/engines" > "$dir/wrong-engine"
if run_engines "$dir/wrong-engine" > "$dir/wrong-engine.log" 2>&1; then echo 'wrong physical VDBOX accepted' >&2; exit 1; fi
sed '0,/Idle? yes/s//Idle? no/' "$dir/engines" > "$dir/busy-engine"
if run_engines "$dir/busy-engine" > "$dir/busy-engine.log" 2>&1; then echo 'busy engine accepted' >&2; exit 1; fi
IDISP_TEST_COUNTER=$dir/counter bash -c '
    source runtime/idisp-functions.sh
    codec() {
        if [[ ! -f $IDISP_TEST_COUNTER ]]; then echo 1 > "$IDISP_TEST_COUNTER"; echo "[]"; return 1; fi
        echo 2 > "$IDISP_TEST_COUNTER"; echo "[{\"vendor_response\":\"0x14f11f87\"},{\"vendor_response\":\"0x8086281c\"}]"
    }
    sleep() { :; }
    codec_wait
' > "$dir/deferred-codec.json"
[[ $(cat "$dir/counter") == 2 ]]
jq -e 'length==2' "$dir/deferred-codec.json" > /dev/null
# Exercise the real shell dispatch with a temporary marker and fake hardware.
# Use a child shell so errexit still applies inside guard/live.
touch "$dir/current" "$dir/expected-vm.conf" "$dir/reboot"
run_reboot_check() {
    bash -ec '
        source runtime/idisp-functions.sh
        STATE_DIR=$1 VM_CONFIG=$1/current BOOT_STATE=$1/boot
        DRIVER=test MODULE=idisp_test_fixture GPU_BDF=gpu HDA_BDF=hda
        require_root() { :; }; load_config() { :; }
        pve_reboot_pending() { [[ -e $STATE_DIR/reboot ]]; }
        kernel_ok() { :; }; profile_ok() { :; }; artifact_ok() { :; }
        owner() { echo test; }
        cat() {
            case $1 in
                */parameters/mode) echo guard ;;
                */parameters/faulted) echo "${TEST_FAULT:-N}" ;;
                *) exit 2 ;;
            esac
        }
        shift
        runtime_main --config /fixture "$@"
    ' _ "$dir" "$@"
}
run_reboot_check guard watch
run_reboot_check live watch
for action in guard live health start unlock-check; do
    rc=0
    run_reboot_check "$action" > "$dir/$action.log" 2>&1 || rc=$?
    [[ $rc == 75 ]]
done
rc=0
TEST_FAULT=Y run_reboot_check live watch > "$dir/fault.log" 2>&1 || rc=$?
[[ $rc == 1 ]]
grep -q 'private driver fault latch set' "$dir/fault.log"
unlink "$dir/reboot"
run_reboot_check guard
run_reboot_check live
echo "Runtime regression checks passed; evidence: $dir"

mkdir -m 700 "$dir/boot"
touch "$dir/boot/update-incomplete"
if run_reboot_check guard > "$dir/blocked" 2>&1; then exit 1; fi
grep -q 'update incomplete' "$dir/blocked"
