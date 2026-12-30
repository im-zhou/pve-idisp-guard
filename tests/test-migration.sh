#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source scripts/migrate-0.5.sh
IDISP_HOME=$(mktemp -d "$PWD/build/migration.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
require_root() { :; }; kernel_ok() { :; }; profile_ok() { :; }; artifact_ok() { :; }
kernel_resolve() { MODULE_ORIGIN=dkms-boot; VM_CONFIG=$IDISP_HOME/current; }
stopped() { [[ ! -e $IDISP_HOME/running ]]; }; native_owners() { :; }
systemctl() { echo inactive; }
pvesm() { echo "$IDISP_HOME/snippet"; }
api_config() { cat "$IDISP_HOME/api"; }
qm() {
    [[ $1 == set && $2 == 200 && $3 == --digest && $4 == abc && $5 == --args && $7 == --hookscript ]]
    jq --arg args "$6" --arg hook "$8" '.args=$args | .hookscript=$hook' "$IDISP_HOME/api" > "$IDISP_HOME/after"
    mv "$IDISP_HOME/after" "$IDISP_HOME/api"
    printf 'hostpci0: gpu\nhostpci1: hda\nargs: %s\nhookscript: %s\n' "$6" "$8" > "$VM_CONFIG"
}
old=$IDISP_HOME/old
mkdir -p "$IDISP_HOME/config" "$old"
conf=$IDISP_HOME/config/200.conf
cp examples/adlp.conf "$conf"
load_config "$conf"
init_dirs; begin_boot
echo seed > "$BOOT_STATE/seed.conf"
touch "$old/INHIBIT"
echo '{"version":1,"phase":"locked","locked":true,"boot":"fixture","reason":"fixture","streak":1,"attempts":[17]}' > "$old/recovery-state.json"
args='-qmp unix:/run/qemu-server/200.idisp-qmp,server=on,wait=off -action reboot=shutdown'
printf 'hostpci0: gpu\nhostpci1: hda\nargs: %s\nhookscript: local:snippets/pve-idisp-guard-200.sh\n' "$args" > "$old/expected-vm.conf"
cp "$old/expected-vm.conf" "$VM_CONFIG"
jq -n --arg args "$args" '{digest:"abc",args:$args,hostpci0:"gpu",hostpci1:"hda",hookscript:"local:snippets/pve-idisp-guard-200.sh"}' > "$IDISP_HOME/api"
# Run the refusals outside if/! so Bash cannot disable errexit in the function.
touch "$IDISP_HOME/running"
set +e
( set -e; migrate_vm "$conf" "$old" ) >/dev/null 2>&1
rc=$?
set -e
[[ $rc != 0 && ! -e $IDISP_HOME/snippet ]]
unlink "$IDISP_HOME/running"
migrate_vm "$conf" "$old"
cmp "$STATE_DIR/recovery-state.json" "$old/recovery-state.json"
cmp "$STATE_DIR/expected-vm.conf" "$VM_CONFIG"
[[ -f $STATE_DIR/INHIBIT && -L $IDISP_HOME/snippet && -x $STATE_DIR/hook.sh ]]
grep -F "$QMP_SOCKET" "$VM_CONFIG" >/dev/null
echo 'Offline migration checks passed'

# Fresh installation uses the same hook and symlink layout without legacy files.
(
    IDISP_HOME=$IDISP_HOME/new
    mkdir -p "$IDISP_HOME/config"
    conf=$IDISP_HOME/config/200.conf
    cp examples/adlp.conf "$conf"
    codec() { :; }
    kernel_resolve() { MODULE_ORIGIN=dkms-installed; VM_CONFIG=$IDISP_HOME/current; [[ ! -d $BOOT_STATE/dkms ]] || MODULE_ORIGIN=dkms-boot; }
    cache_dkms_module() { begin_boot; mkdir "$BOOT_STATE/dkms"; }
    prepare_boot() { [[ $MODULE_ORIGIN == dkms-boot ]]; echo seed > "$BOOT_STATE/seed.conf"; }
    qm() {
        [[ $1 == set && $2 == 200 && $3 == --digest && $4 == abc && $5 == --hostpci0 &&
           $7 == --hostpci1 && $9 == --args && ${11} == --hookscript ]]
        jq -n --arg gpu "$6" --arg hda "$8" --arg args "${10}" --arg hook "${12}" \
            '{hostpci0:$gpu,hostpci1:$hda,args:$args,hookscript:$hook}' > "$IDISP_HOME/api"
        jq -r 'to_entries[] | "\(.key): \(.value)"' "$IDISP_HOME/api" > "$VM_CONFIG"
    }
    echo '{"digest":"abc","hostpci0":"0000:00:02.0,pcie=1","hostpci1":"0000:00:1f.3","args":"-cpu host"}' > "$IDISP_HOME/api"
    admin_main prepare "$conf"
    admin_main activate 200
    load_config "$conf"
    cmp "$VM_CONFIG" "$STATE_DIR/expected-vm.conf"
    jq -e --arg socket "$QMP_SOCKET" '.hostpci0=="0000:00:02.0,pcie=1,driver=keep" and
        .hostpci1=="0000:00:1f.3,driver=keep" and (.args|contains($socket)) and
        (.args|startswith("-cpu host "))' "$IDISP_HOME/api" >/dev/null
    [[ -L $IDISP_HOME/snippet && -x $STATE_DIR/hook.sh ]]
    grep -F " hook $(printf '%q' "$conf") " "$STATE_DIR/hook.sh" >/dev/null
    hook_main "$conf" 200 pre-stop
    hook_main "$conf" 200 post-pci-prepare
    [[ ! -e $SNAP_DIR/hook-pre-stop && ! -e $SNAP_DIR/hook-post-pci-prepare ]]
    echo 'Fresh enrollment and hook checks passed'
)
