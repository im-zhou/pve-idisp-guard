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
native_idle() { :; }
codec() { :; }
rmmod() {
    [[ $1 == pve_idisp_live && $sys == "$base/live" && -d $sys ]]
    echo unload >> "$base/actions"
    [[ ! ${REFUSE_UNLOAD:-} ]] || fail 'unload failed'
    rm -rf -- "$base/live"
}
modprobe() { [[ $# == 1 && $1 == vfio ]]; }
insmod() {
    [[ $1 == "$MODULE_FILE" && $2 == confirm=0x51c846a6 && $3 == mode=guard &&
       $4 == pin_value=2954326295 && $5 == freq_value=32784 ]]
    [[ ! -e $sys && $sys == "$base/live" ]]
    local value p
    value=$(cat "$MODULE_FILE")
    echo "load $value" >> "$base/actions"
    [[ $value != 'candidate B' || ! ${REFUSE_LOAD:-} ]] || fail 'load failed'
    mkdir -p "$sys/holders" "$sys/parameters"
    modinfo -F srcversion "$MODULE_FILE" > "$sys/srcversion"
    echo "$TEST_VERSION" > "$sys/version"
    echo 0 > "$sys/refcnt"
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
