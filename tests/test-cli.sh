#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
IDISP_HOME=$(mktemp -d "$PWD/build/cli.XXXXXXXX")
trap 'rm -rf -- "$IDISP_HOME"' EXIT
dir=$IDISP_HOME/config
mkdir -m 700 "$dir"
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
[[ $(suggest dkms-install 102 "$IDISP_HOME/sour") == "$IDISP_HOME/source tree" ]]
[[ $(suggest sta) == status && $(suggest help dri) == driver-update ]]
[[ $(suggest --) == $'--help\n--version' && $(suggest -v) == -v && $(suggest --v) == --version ]]
[[ $(suggest status --) == --help && -z $(suggest status -v) ]]
[[ $(suggest driver-update 102 --) == --check && $(suggest activate 102 --) == --replace-hook ]]
[[ $(suggest unlock "$dir/102.conf" --) == --reset-budget ]]
[[ -z $(suggest hook '') && -z $(suggest status 102 '') ]]
build/idisp-ctl help | awk '$2 == "CONFIG" { print $1 }' | sort > "$IDISP_HOME/actions"
suggest help '' | sort | cmp - "$IDISP_HOME/actions"
echo 'VMID, explicit path and Bash completion checks passed'
