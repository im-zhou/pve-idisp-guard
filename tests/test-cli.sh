#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
IDISP_HOME=$(mktemp -d "$PWD/build/cli.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
dir=$IDISP_HOME/config
mkdir -m 700 "$dir" "$IDISP_HOME/driver"
require_root() { :; }
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
systemctl() { printf '%s %s\n' "$*" "$CONFIG"; }
for id in 100 102 200 999999; do
    echo "VMID=$id" > "$dir/$id.conf"
    admin_main status "$id" > "$IDISP_HOME/short"
    admin_main status "$dir/$id.conf" > "$IDISP_HOME/long"
    cmp "$IDISP_HOME/short" "$IDISP_HOME/long"
    [[ $(cat "$IDISP_HOME/short") == "show pve-idisp-recover@$id.service "*" $dir/$id.conf" ]]
done
(
    kernel_resolve() { :; }
    guard() { :; }
    admin_main enable 102 > "$IDISP_HOME/short"
    admin_main enable "$dir/102.conf" > "$IDISP_HOME/long"
    cmp "$IDISP_HOME/short" "$IDISP_HOME/long"
    grep -F "enable --now pve-idisp-recover@102.service $dir/102.conf" "$IDISP_HOME/short" >/dev/null
)
cp "$dir/102.conf" "$IDISP_HOME/custom config"
(
    cd "$IDISP_HOME"
    cp 'custom config' 103
    [[ $(admin_main status './custom config') == 'show pve-idisp-recover@102.service '*' ./custom config' ]]
    [[ $(admin_main status ./103) == 'show pve-idisp-recover@102.service '*' ./103' ]]
)

# Keep errexit enabled in the actual dispatch, including for expected failures.
reject() {
    local rc=0
    set +e
    ( set -e; cd "$IDISP_HOME"; admin_main status "$1" ) > "$IDISP_HOME/out" 2> "$IDISP_HOME/error"
    rc=$?
    set -e
    [[ $rc != 0 && ! -s $IDISP_HOME/out ]]
    grep -F -- "$2" "$IDISP_HOME/error" >/dev/null
}
for id in 0 99 0102 1000000; do reject "$id" 'invalid VMID'; done
reject 103 "configuration not found: $dir/103.conf"
cp "$dir/102.conf" "$dir/105.conf"
reject 105 'VMID mismatch'
ln -s "$dir/102.conf" "$dir/106.conf"
reject 106 'invalid configuration owner/type'
echo VMID=107 > "$dir/107.conf"
chmod 0666 "$dir/107.conf"
reject 107 'configuration is writable'

# Redirect the completion script to the fixture, without changing the system installation.
source <(sed 's|/opt/pve-idisp-guard|$IDISP_HOME|' packaging/idisp-ctl.bash)
complete -p idisp-ctl | grep -F '_idisp_ctl' >/dev/null
compopt() { [[ $* == '-o filenames' ]]; }
suggest() {
    COMP_WORDS=(idisp-ctl "$@")
    COMP_CWORD=$#
    _idisp_ctl
    printf '%s\n' "${COMPREPLY[@]}"
}
touch "$dir"/{99,099,1000000,custom}.conf "$dir/103.conf.bak"
mkdir "$dir/108.conf" "$IDISP_HOME/source tree"
echo 'touch "$IDISP_HOME/unexpected"' > "$dir/105.conf"
[[ $(suggest status 10) == $'100\n102\n105\n107' && ! -e $IDISP_HOME/unexpected ]]
[[ $(suggest status '') == $'100\n102\n105\n107\n200\n999999' ]]
[[ $(suggest check 999) == 999999 && -z $(suggest status 8) ]]
[[ $(suggest status "$IDISP_HOME/cust") == "$IDISP_HOME/custom config" ]]
mkdir -p "$IDISP_HOME/src/pve-idisp-guard-1.2.3"
[[ $(suggest dkms-install "$IDISP_HOME/sour") == "$IDISP_HOME/source tree" ]]
[[ $(suggest dkms-remove 1) == 1.2.3 && -z $(suggest dkms-status '') ]]
[[ -z $(suggest driver-update 10) && -z $(suggest dkms-install 102 '') ]]
[[ $(suggest sta) == status && $(suggest help dri) == driver-update ]]
[[ $(suggest --) == $'--help\n--version' && $(suggest -v) == -v && $(suggest --v) == --version ]]
[[ $(suggest status --) == --help && -z $(suggest status -v) ]]
[[ $(suggest driver-update --f) == --force && $(suggest driver-update --check '') == --force ]]
[[ $(suggest driver-update --force --) == --check && -z $(suggest driver-update --force --check '') ]]
[[ $(suggest driver-update --c) == --check && $(suggest activate 102 --) == --replace-hook ]]
[[ $(suggest unlock "$dir/102.conf" --) == --reset-budget ]]
[[ -z $(suggest hook '') && -z $(suggest status 102 '') ]]
build/idisp-ctl help | awk '$2 == "CONFIG" || $1 ~ /^(dkms-|driver-update)/ { print $1 }' | sort > "$IDISP_HOME/actions"
suggest help '' | sort | cmp - "$IDISP_HOME/actions"
# Driver operations must reject extra positional arguments before reading any VM files.
for args in 'dkms-install 102 .' 'dkms-status 102' 'dkms-remove 102 1.2.3' \
            'driver-update 102' 'driver-update 102 --check' 'driver-update --bad' \
            'driver-update --force 102' 'driver-update --force --force' 'driver-update --check --check'; do
    set +e
    ( set -e; admin_main $args ) > "$IDISP_HOME/out" 2> "$IDISP_HOME/error"
    rc=$?
    set -e
    [[ $rc != 0 && ! -s $IDISP_HOME/out ]]
    grep -F 'usage: idisp-ctl' "$IDISP_HOME/error" >/dev/null
done
echo 'VMID, explicit path and Bash completion checks passed'

# Fresh enrollment and the generated hook run against a fake PVE layout.
(
    IDISP_HOME=$IDISP_HOME/new
    mkdir -p "$IDISP_HOME/config"
    conf=$IDISP_HOME/config/200.conf
    cp examples/adlp.conf "$conf"
    kernel_ok() { :; }; profile_ok() { :; }; artifact_ok() { :; }
    stopped() { [[ ! -e $IDISP_HOME/running ]]; }; native_owners() { :; }; codec() { :; }
    pvesm() { echo "$IDISP_HOME/snippet"; }
    api_config() { cat "$IDISP_HOME/api"; }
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
    touch "$IDISP_HOME/running"
    set +e
    ( set -e; admin_main prepare "$conf" ) >/dev/null 2>&1
    rc=$?
    set -e
    [[ $rc != 0 && ! -e $IDISP_HOME/snippet ]]
    unlink "$IDISP_HOME/running"
    admin_main prepare "$conf"
    admin_main activate 200
    load_config "$conf"
    cmp "$VM_CONFIG" "$STATE_DIR/expected-vm.conf"
    jq -e --arg socket "$QMP_SOCKET" '.hookscript=="local:snippets/pve-idisp-guard-200.sh" and
        .hostpci0=="0000:00:02.0,pcie=1,driver=keep" and
        .hostpci1=="0000:00:1f.3,driver=keep" and (.args|contains($socket)) and
        (.args|startswith("-cpu host "))' "$IDISP_HOME/api" >/dev/null
    [[ -L $IDISP_HOME/snippet && -x $STATE_DIR/hook.sh ]]
    grep -F " hook $(printf '%q' "$conf") " "$STATE_DIR/hook.sh" >/dev/null
    hook_main "$conf" 200 pre-stop
    hook_main "$conf" 200 post-pci-prepare
    [[ ! -e $SNAP_DIR/hook-pre-stop && ! -e $SNAP_DIR/hook-post-pci-prepare ]]
    echo 'Fresh enrollment and hook checks passed'
)
