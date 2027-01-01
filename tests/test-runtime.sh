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
    HDA_BDF=0000:00:1f.3
    timeout() {
        [[ $# == 4 && $1 == 18 && $2 == "$CTL" && $3 == codec && $4 == "$HDA_BDF" ]] || exit 90
        if [[ ! -f $IDISP_TEST_COUNTER ]]; then echo 1 > "$IDISP_TEST_COUNTER"; echo "[]"; return 1; fi
        echo 2 > "$IDISP_TEST_COUNTER"; echo "[{\"device\":\"/dev/snd/hwC0D2\",\"vendor_response\":\"0x8086281c\"}]"
    }
    sleep() { :; }
    codec_wait
' > "$dir/deferred-codec.json"
[[ $(cat "$dir/counter") == 2 ]]
jq -e 'length == 1 and .[0].vendor_response == "0x8086281c"' "$dir/deferred-codec.json" > /dev/null
(
    source runtime/idisp-functions.sh
    HDA_BDF=0000:00:1f.3
    timeout() { echo '[]'; return 1; }
    sleep() { :; }
    if codec_wait > "$dir/missing.json" 2> "$dir/missing.log"; then exit 1; fi
    jq -e '. == []' "$dir/missing.json" > /dev/null
)
# Exercise the real shell dispatch with a temporary marker and fake hardware.
# Use a child shell so errexit still applies inside guard/live.
touch "$dir/current" "$dir/expected-vm.conf" "$dir/reboot"
run_reboot_check() {
    bash -ec '
        source runtime/idisp-functions.sh
        STATE_DIR=$1 VM_CONFIG=$1/current BOOT_STATE=$1/boot
        DRIVER=test MODULE=idisp_test_fixture GPU_BDF=gpu HDA_BDF=hda
        require_root() { :; }; load_config() { :; }; kernel_resolve() { :; }
        DRIVER_DIR=$STATE_DIR IDISP_HOME=$STATE_DIR
        stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
        pair_owned() { :; }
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

# Two independent VM hooks face the same host claim and failure latch.
(
    source runtime/idisp-functions.sh
    IDISP_HOME=$dir/host
    require_root() { :; }
    stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
    kernel_ok() { :; }; stopped() { :; }
    kernel_resolve() {
        # No hook can resolve its boot selection outside the host lock.
        if flock -n "$DRIVER_DIR" true; then exit 90; fi
    }
    guard() { update_complete; }
    handoff() { echo "$VMID" > "$BOOT_STATE/owner"; }
    restore_devices() { echo "$VMID" > "$dir/restored"; }
    kernel_log_tail() { :; }
    for id in 200 201; do
        echo "VMID=$id" > "$dir/$id.conf"
        load_config "$dir/$id.conf" raw
        init_dirs
    done
    begin_boot
    hook_main "$dir/200.conf" 200 pre-start
    [[ $(cat "$BOOT_STATE/owner") == 200 ]]
    refuse_hook() {
        local rc
        set +e
        ( set -e; hook_main "$dir/201.conf" 201 "$1" ) > "$dir/refused" 2>&1
        rc=$?
        set -e
        [[ $rc == 1 ]]
        grep -Fq "$2" "$dir/refused"
    }
    refuse_hook pre-start 'still assigned'
    refuse_hook post-stop 'not assigned to VM 201'
    [[ $(cat "$BOOT_STATE/owner") == 200 && ! -e $dir/restored ]]
    hook_main "$dir/200.conf" 200 post-stop
    [[ ! -e $BOOT_STATE/owner && $(cat "$dir/restored") == 200 ]]
    handoff() { echo "$VMID" > "$BOOT_STATE/owner"; fail 'handoff failed'; }
    refuse_hook pre-start 'handoff failed'
    [[ ! -e $BOOT_STATE/owner && $(cat "$dir/restored") == 201 ]]
    touch "$BOOT_STATE/update-incomplete"
    refuse_hook pre-start 'driver update incomplete'
    [[ ! -e $BOOT_STATE/owner ]]
    unlink "$BOOT_STATE/update-incomplete"

    # Recovery writes its intent under the lock, then qm must be able to
    # acquire the same lock in pre-start without inheriting the reader.
    CTL=fixture_ctl
    fixture_ctl() {
        case $1 in
            stop-token) echo token ;;
            proc) echo '42 123' ;;
            *) exit 93 ;;
        esac
    }
    native_owners() { :; }
    qm() {
        [[ $1 == start && $2 == 201 && -f $STATE_DIR/auto-attempt.json ]] || exit 94
        flock -n "$DRIVER_DIR" true || exit 95
    }
    ( runtime_main --config "$dir/201.conf" start token )
    [[ ! -e $STATE_DIR/auto-attempt.json ]]
    echo 'Host driver lock, VM ownership and update gate checks passed'
)
