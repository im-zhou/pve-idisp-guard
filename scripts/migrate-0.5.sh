#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# One-time, offline handover of an already enrolled VM. Run after prepare.
set -Eeuo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../runtime/idisp-functions.sh"

migrate_vm() (
    require_root
    [[ $# == 2 ]] || fail 'usage: migrate-0.5.sh NEW_CONFIG OLD_STATE_DIR'
    local old=$2 unit before after args channel hook_id digest field
    load_config "$1"
    [[ $CONFIG == "$IDISP_HOME/config/$VMID.conf" ]] || fail 'configuration path and VMID must match'
    [[ $old == /* && $old != *..* && $old != "$STATE_DIR" ]] || fail 'invalid old state directory'
    trusted_tree "$old" "$old"
    exec 9<"$STATE_DIR"; flock -n 9 || fail 'administration busy'
    unit=pve-idisp-recover@$VMID.service
    [[ $(systemctl show "$unit" -p ActiveState --value) == inactive ]] || fail 'stop the controller first'
    [[ ! -e $STATE_DIR/expected-vm.conf && ! -e $STATE_DIR/recovery-state.json ]] || fail 'destination already enrolled'
    [[ $MODULE_ORIGIN == dkms-boot && -s $BOOT_STATE/seed.conf ]] || fail 'run prepare first'
    kernel_ok; profile_ok; artifact_ok; stopped; native_owners || fail 'native owners required'
    root_file_ok "$old/expected-vm.conf"
    root_file_ok "$old/recovery-state.json"
    [[ ! -e $old/auto-attempt.json ]] || fail 'automatic start pending'
    jq -e '.phase == "idle" or .phase == "locked"' "$old/recovery-state.json" >/dev/null ||
        fail 'old controller is not idle or locked'
    before=$(api_config)
    vm_config_matches "$old/expected-vm.conf" "$VM_CONFIG" runtime || fail 'unexpected configuration drift'
    jq -e --arg hook "$STORAGE:snippets/pve-idisp-guard-$VMID.sh" \
        '(has("lock")|not) and .hookscript==$hook' <<< "$before" >/dev/null || fail 'unexpected hook or VM lock'
    args=$(jq -er .args <<< "$before")
    channel="-qmp unix:/run/qemu-server/$VMID.idisp-qmp,server=on,wait=off"
    [[ $args == *"$channel"* && $args == *"-action reboot=shutdown"* ]] || fail 'unexpected original QMP channel'
    args=${args/"$channel"/"-qmp unix:$QMP_SOCKET,server=on,wait=off"}
    hook_id="$STORAGE:snippets/pve-idisp-guard-$VMID-v06.sh"
    install_hook "$hook_id"
    digest=$(jq -er .digest <<< "$before")
    stopped
    qm set "$VMID" --digest "$digest" --args "$args" --hookscript "$hook_id"
    after=$(api_config)
    jq -e --arg args "$args" --arg hook "$hook_id" '.args==$args and .hookscript==$hook' <<< "$after" >/dev/null ||
        fail 'migration verification failed, keep the VM stopped'
    for field in hostpci0 hostpci1; do
        [[ $(jq -er ".$field" <<< "$before") == "$(jq -er ".$field" <<< "$after")" ]] || fail 'PCI configuration changed'
    done
    if [[ -e $old/INHIBIT ]]; then touch "$STATE_DIR/INHIBIT"; fi
    install -m 0600 "$old/recovery-state.json" "$STATE_DIR/"
    install -m 0600 "$VM_CONFIG" "$STATE_DIR/expected-vm.conf"
    echo "VM $VMID migrated. VM and controller remain stopped."
)
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then migrate_vm "$@"; fi
