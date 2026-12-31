#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Sourced by the DKMS fixture. All device and module operations stay in $base.
driver_paths() { sys=$base/live; pci=$base/pci; }
CTL=fixture_identity
fixture_identity() {
    [[ $1 == identity && $2 == /run/qemu-server/9001.pid ]]
    if [[ -e $base/running ]]; then echo '42 123'; else echo '0 0'; fi
}
native_owners() { [[ ! -e $base/foreign ]]; }
native_idle() { [[ ! ${GPU_BUSY:-} ]] || fail 'native GPU engines busy'; }
codec() { [[ ! ${CODEC_BUSY:-} ]] || fail 'codec busy'; }
snapshot_render() { [[ ! ${NO_RENDER:-} ]] && echo /dev/dri/fixture || fail 'native render node missing'; }
kernel_log_tail() { : > "$1"; }
capture_native_policy() { mkdir "$BOOT_STATE/native"; echo fresh > "$BOOT_STATE/native/policy"; }
rmmod() {
    [[ $# == 1 && $1 == pve_idisp_live && $sys == "$base/live" && -d $sys ]]
    echo unload >> "$base/actions"
    [[ ! ${REFUSE_UNLOAD:-} ]] || fail 'unload failed'
    rm -rf -- "$base/live"
}
modprobe() { [[ $# == 1 && $1 == vfio ]]; }
insmod() {
    [[ $# == 5 && $1 == "$MODULE_FILE" && $2 == confirm=0x51c846a6 ]]
    [[ ! -e $sys && $sys == "$base/live" ]]
    local value p
    if [[ $3 == mode=snapshot ]]; then
        [[ $4 == snapshot_sample=1 && $5 == snapshot_render_path=/dev/dri/fixture ]]
        echo snapshot >> "$base/actions"
    else
        [[ $3 == mode=guard && $4 == "pin_value=$pin" && $5 == freq_value=32784 ]]
        value=$(cat "$MODULE_FILE")
        echo "load $value" >> "$base/actions"
        [[ ! ${REFUSE_LOAD:-} ]] || fail 'load failed'
    fi
    mkdir -p "$sys/holders" "$sys/parameters"
    modinfo -F srcversion "$MODULE_FILE" > "$sys/srcversion"
    echo "${LOADED_VERSION:-$TEST_VERSION}" > "$sys/version"
    echo 0 > "$sys/refcnt"
    if [[ $3 == mode=snapshot ]]; then
        echo "${SNAPSHOT_REFS:-0}" > "$sys/refcnt"
        echo snapshot > "$sys/parameters/mode"
        echo "${SNAPSHOT_RESULT:-0}" > "$sys/parameters/snapshot_last_result"
        echo 3 > "$sys/parameters/snapshot_samples"
        echo 2 > "$sys/parameters/snapshot_frames_advanced"
        echo 1 > "$sys/parameters/snapshot_locks_acquired"
        echo 1 > "$sys/parameters/snapshot_locks_released"
        for p in all_locks_released codec_pm_put gpu_pm_put mode_config_released; do
            echo Y > "$sys/parameters/snapshot_$p"
        done
        echo 2954326294 > "$sys/parameters/snapshot_seed_pin"
        echo 32784 > "$sys/parameters/snapshot_seed_freq"
        return
    fi
    echo guard > "$sys/parameters/mode"
    echo N > "$sys/parameters/faulted"
    echo "$pin" > "$sys/parameters/pin_value"
    echo "$freq" > "$sys/parameters/freq_value"
    for p in gpu_opens hda_opens real_reset_passes unexpected_notifies; do
        echo 0 > "$sys/parameters/$p"
    done
    if [[ $value == 'candidate B' && ${ACTIVE_AFTER_LOAD:-} ]]; then
        echo 1 > "$sys/parameters/gpu_opens"
    fi
}
# Older CI images lack mv --exchange. Only the isolated fixture may emulate it.
if ! mv --help | grep -F -- '--exchange' >/dev/null; then
    driver_exchange() {
        mv -T "$1" "$base/swap" && mv -T "$2" "$1" && mv -T "$base/swap" "$2"
    }
fi
if [[ ${REFUSE_PUBLISH:-} ]]; then
    driver_exchange() { [[ $1 == */a ]] || fail 'publish failed'; }
fi
if [[ ${NO_EXCHANGE:-} ]]; then
    driver_exchange() { return 1; }
fi
