#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
# The test binary dispatches here instead of invoking the installed runtime.
if (( $# )); then
    printf '%s\0' "$@" > "${IDISP_TEST_DISPATCH_FILE:?}"
    exit 0
fi
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
IDISP_HOME=$(mktemp -d "$PWD/build/cli.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
dir=$IDISP_HOME/dispatch
mkdir "$dir"
export IDISP_TEST_DISPATCH_FILE=$dir/actual
check() {
    local mode=$1; shift
    printf '%s\0' "$mode" "$@" > "$dir/expected"
    case $mode in
        admin|runtime) build/idisp-ctl-test "$@" ;;
        hook) build/idisp-ctl-test hook "$@" ;;
    esac
    cmp "$dir/expected" "$dir/actual"
}
# Metacharacters stay in argv; no shell command string is evaluated.
check admin re-enroll /fixture/guest.conf
check admin status 102
check admin status '/fixture/space and $(touch SHOULD_NOT_EXIST); quote".conf'
check runtime --config /fixture/guest.conf snapshot '/fixture/path with space'
check hook /fixture/guest.conf 9001 post-pci-prepare
check admin dkms-install '/fixture/source path'
check admin dkms-status
check admin hardware-check
check admin dkms-remove 0.4.0-rc4
check admin driver-update
check admin driver-update --check
check admin driver-update --force
check admin driver-update --force --check
check admin driver-update --check --force
for action in kernel-auto kernel-approve kernel-status rollback; do
    if build/idisp-ctl-test "$action" /fixture/guest.conf 2>/dev/null; then exit 1; fi
done
version=$(cat VERSION)
for name in idisp-ctl idisp-daemon; do
    bin=$PWD/build/$name
    "$bin" --help > "$dir/$name.help"
    grep -F "Usage: $name" "$dir/$name.help" >/dev/null
    grep -F -- '-v | --version' "$dir/$name.help" >/dev/null
    for alias in -h help; do "$bin" "$alias" | cmp - "$dir/$name.help"; done
    printf '%s %s\n' "$name" "$version" > "$dir/expected"
    for flag in -v --version; do
        (cd "$dir" && "$bin" "$flag") 2> "$dir/error" | cmp - "$dir/expected"
        [[ ! -s $dir/error ]]
        rc=0; "$bin" "$flag" extra > "$dir/out" 2> "$dir/error" || rc=$?
        [[ $rc == 2 && ! -s $dir/out ]]
    done
done
grep -F -- '--config FILE [--unlock [--reset-budget]]' "$dir/idisp-daemon.help" >/dev/null
rc=0; build/idisp-daemon > "$dir/out" 2> "$dir/error" || rc=$?
[[ $rc == 2 && ! -s $dir/out && -s $dir/error ]]
grep -F 'driver-update [--force] [--check]' "$dir/idisp-ctl.help" >/dev/null
grep -F '/opt/pve-idisp-guard/config/<VMID>.conf' "$dir/idisp-ctl.help" >/dev/null
build/idisp-ctl | cmp - "$dir/idisp-ctl.help"
for action in hardware-check dkms-install dkms-status dkms-remove driver-update; do
    build/idisp-ctl help "$action" > "$dir/driver"
    if grep -E 'CONFIG|VMID' "$dir/driver"; then exit 1; fi
    build/idisp-ctl "$action" --help | cmp - "$dir/driver"
done
build/idisp-ctl help dkms-status | grep -Fxq 'Usage: idisp-ctl dkms-status'
grep -Fxq '  idisp-ctl hardware-check' "$dir/idisp-ctl.help"
build/idisp-ctl help hardware-check > "$dir/hardware"
grep -Fxq 'Usage: idisp-ctl hardware-check' "$dir/hardware"
for item in 'PCI reset methods' 'display codec' 'PASS' 'FAIL' 'SKIP' 'Exit status'; do
    grep -Fq "$item" "$dir/hardware"
done
build/idisp-ctl hardware-check -h | cmp - "$dir/hardware"
build/idisp-ctl help unlock > "$dir/unlock"
grep -F 'unlock CONFIG [--reset-budget]' "$dir/unlock" >/dev/null
build/idisp-ctl unlock -h | cmp - "$dir/unlock"
build/idisp-ctl unlock --help | cmp - "$dir/unlock"
build/idisp-ctl-test unlock 102 --help | cmp - "$dir/unlock"
rc=0; build/idisp-ctl unlock 2> "$dir/missing" || rc=$?
[[ $rc == 2 ]]; cmp "$dir/unlock" "$dir/missing"
if build/idisp-ctl help unknown 2>/dev/null; then exit 1; fi
[[ $(build/idisp-ctl identity "$dir/absent.pid") == '0 0' ]]
if build/idisp-ctl unrecognised-action > "$dir/invalid" 2>&1; then echo 'invalid action accepted' >&2; exit 1; fi
grep -F 'idisp-ctl help' "$dir/invalid" >/dev/null
unset IDISP_TEST_DISPATCH_FILE
echo 'Control dispatch checks passed'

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
    local reason=$1 rc
    shift
    set +e
    ( set -e; cd "$IDISP_HOME"; admin_main "$@" ) > "$IDISP_HOME/out" 2> "$IDISP_HOME/error"
    rc=$?
    set -e
    [[ $rc != 0 && ! -s $IDISP_HOME/out ]]
    if [[ $1 == hardware-check ]]; then [[ $rc == 2 ]]; fi
    grep -Fq -- "$reason" "$IDISP_HOME/error"
}
for id in 0 99 0102 1000000; do reject 'invalid VMID' status "$id"; done
reject "configuration not found: $dir/103.conf" status 103
cp "$dir/102.conf" "$dir/105.conf"
reject 'VMID mismatch' status 105
ln -s "$dir/102.conf" "$dir/106.conf"
reject 'invalid configuration owner/type' status 106
echo VMID=107 > "$dir/107.conf"
chmod 0666 "$dir/107.conf"
reject 'configuration is writable' status 107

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
[[ $(suggest hard) == hardware-check && $(suggest help hard) == hardware-check ]]
[[ $(suggest hardware-check '') == $'-h\n--help' && $(suggest hardware-check --) == --help ]]
[[ $(suggest hardware-check -h) == -h && -z $(suggest hardware-check 10) && -z $(suggest hardware-check --help '') ]]
build/idisp-ctl help | awk '$2 == "CONFIG" || $1 ~ /^(hardware-check|dkms-|driver-update)/ { print $1 }' | sort > "$IDISP_HOME/actions"
suggest help '' | sort | cmp - "$IDISP_HOME/actions"
# Driver operations must reject extra positional arguments before reading any VM files.
for args in 'hardware-check 102' 'dkms-install 102 .' 'dkms-status 102' 'dkms-remove 102 1.2.3' \
            'driver-update 102' 'driver-update 102 --check' 'driver-update --bad' \
            'driver-update --force 102' 'driver-update --force --force' 'driver-update --check --check'; do
    reject 'usage: idisp-ctl' $args
done
echo 'VMID, explicit path and Bash completion checks passed'

# Fresh enrollment and the generated hook run against a fake PVE layout.
(
    IDISP_HOME=$IDISP_HOME/new
    mkdir -p "$IDISP_HOME/config"
    conf=$IDISP_HOME/config/200.conf
    cp examples/adlp.conf "$conf"
    kernel_ok() { :; }; profile_ok() { :; }; artifact_ok() { :; }
    pci_id() {
        case $1 in
            "$GPU_BDF") echo "$GPU_ID" ;;
            "$HDA_BDF") echo "$HDA_ID" ;;
            0000:03:00.0) echo 8086:2725 ;;
            *) return 1 ;;
        esac
    }
    pci_group_number() {
        case $1 in
            "$GPU_BDF") echo 1 ;;
            "$HDA_BDF") echo 2 ;;
            0000:03:00.0) echo "${WIFI_GROUP:-3}" ;;
            *) return 1 ;;
        esac
    }
    stopped() { [[ ! -e $IDISP_HOME/running ]] || fail 'VM still running'; }
    native_owners() { :; }; codec() { :; }
    pvesm() { echo "$IDISP_HOME/snippet"; }
    api_config() { cat "$IDISP_HOME/api"; }
    kernel_resolve() { MODULE_ORIGIN=dkms-installed; VM_CONFIG=$IDISP_HOME/current; [[ ! -d $BOOT_STATE/dkms ]] || MODULE_ORIGIN=dkms-boot; }
    cache_dkms_module() { begin_boot; mkdir "$BOOT_STATE/dkms"; }
    prepare_boot() { [[ $MODULE_ORIGIN == dkms-boot ]]; echo seed > "$BOOT_STATE/seed.conf"; }
    qm() {
        [[ $1 == set && $2 == 200 && $3 == --digest && $4 == abc && $5 == --hostpci11 &&
           $7 == --hostpci4 && $9 == --args && ${11} == --hookscript ]]
        jq --arg gpu "$6" --arg hda "$8" --arg args "${10}" --arg hook "${12}" \
            'del(.digest) | .hostpci11=$gpu | .hostpci4=$hda | .args=$args | .hookscript=$hook' \
            "$IDISP_HOME/api" > "$IDISP_HOME/new-api"
        mv "$IDISP_HOME/new-api" "$IDISP_HOME/api"
        jq -r 'to_entries[] | "\(.key): \(.value)"' "$IDISP_HOME/api" > "$VM_CONFIG"
    }
    echo '{"digest":"abc","hostpci0":"03:00.0,pcie=1","hostpci11":"0000:00:02.0,pcie=1","hostpci4":"00:1f.3","args":"-cpu host"}' > "$IDISP_HOME/api"
    touch "$IDISP_HOME/running"
    reject 'VM still running' prepare "$conf"
    [[ ! -L $IDISP_HOME/snippet ]]
    unlink "$IDISP_HOME/running"
    admin_main prepare "$conf"
    load_config "$conf"
    cp "$IDISP_HOME/api" "$IDISP_HOME/original"
    WIFI_GROUP=1 reject 'conflicts with protected' activate 200
    for change in 'del(.hostpci4)' '.hostpci11="0000:00:02.0;0000:01:00.0"' '.hostpci4="0000:00:1f.30"'; do
        jq "$change" "$IDISP_HOME/original" > "$IDISP_HOME/api"
        reject 'must specify' activate 200
        [[ ! -L $IDISP_HOME/snippet && ! -e $STATE_DIR/expected-vm.conf ]]
    done
    jq '.hostpci11 += ",driver=default"' "$IDISP_HOME/original" > "$IDISP_HOME/api"
    jq -r 'del(.digest) | to_entries[] | "\(.key): \(.value)"' "$IDISP_HOME/api" > "$VM_CONFIG"
    printf '[PENDING]\nhostpci3: 05:00.0\n' >> "$VM_CONFIG"
    reject 'changes are pending' activate 200
    sed -i '/^\[PENDING\]/,$d' "$VM_CONFIG"
    admin_main activate 200
    cmp "$VM_CONFIG" "$STATE_DIR/expected-vm.conf"
    jq -e --arg socket "$QMP_SOCKET" '.hookscript=="local:snippets/pve-idisp-guard-200.sh" and
        .hostpci0=="03:00.0,pcie=1" and .hostpci11=="0000:00:02.0,pcie=1,driver=keep" and
        .hostpci4=="00:1f.3,driver=keep" and (.args|contains($socket)) and
        (.args|startswith("-cpu host "))' "$IDISP_HOME/api" >/dev/null
    [[ -L $IDISP_HOME/snippet && -x $STATE_DIR/hook.sh ]]
    grep -F " hook $(printf '%q' "$conf") " "$STATE_DIR/hook.sh" >/dev/null
    hook_main "$conf" 200 pre-stop
    hook_main "$conf" 200 post-pci-prepare
    handoff() { touch "$IDISP_HOME/started"; }
    WIFI_GROUP=2
    set +e
    (set -e; hook_main "$conf" 200 pre-start) > "$IDISP_HOME/log" 2>&1
    rc=$?
    set -e
    [[ $rc != 0 && ! -e $IDISP_HOME/started ]]
    grep -Fq 'conflicts with protected' "$IDISP_HOME/log"
    unset WIFI_GROUP
    hook_main "$conf" 200 pre-start
    [[ -e $IDISP_HOME/started ]]
    [[ ! -e $SNAP_DIR/hook-pre-stop && ! -e $SNAP_DIR/hook-post-pci-prepare ]]
    echo 'Fresh enrollment and hook checks passed'
)
