#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
base=$(mktemp -d "$PWD/build/dkms-source.XXXXXXXX")
trap 'rm -rf -- "$base"' EXIT
export base
mkdir -p "$base"/{home,usr/src,dkms,checkout}
cp -r src packaging VERSION LICENSE THIRD_PARTY.md "$base/checkout/"
version=$(cat VERSION)
dir=$base/home/src/pve-idisp-guard-$version
link=$base/usr/src/pve-idisp-guard-$version
reg=$base/dkms/$version

# A separate shell preserves errexit even for the expected failures below.
cat > "$base/run" <<'SH'
source runtime/idisp-functions.sh
IDISP_HOME=$base/home
require_root() { :; }; profile_ok() { :; }; kernel_ok() { :; }
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
dkms_roots() { DKMS_ROOT=$base/dkms DKMS_SOURCE_ROOT=$base/usr/src; }
dkms() {
    local v=${5:-}
    [[ $TMPDIR == "$base/home/driver/tmp" ]]
    if [[ $1 == build ]]; then
        [[ ! -e /proc/self/fd/7 && ! -e /proc/self/fd/$tmpfd ]] || exit 11
        if flock -n "$TMPDIR" true; then exit 13; fi
    fi
    case $1 in
        add) [[ ! ${FAIL_ADD:-} ]] || return 9; mkdir "$base/dkms/$v" ;;
        build) test -f "$base/usr/src/pve-idisp-guard-$v/dkms.conf" ;;
        install) echo "$v" > "$base/installed" ;;
        status) cat "$base/installed" ;;
        remove)
            [[ $* == "remove -m pve-idisp-guard -v $v --all" ]]
            [[ -f $base/usr/src/pve-idisp-guard-$v/dkms.conf ]]
            # A lingering DKMS progress timer must not keep the source lock.
            [[ ! -e /proc/self/fd/7 ]] || exit 11
            if flock -n "$base/home/src" true; then exit 12; fi
            [[ ! ${FAIL_REMOVE:-} ]] || return 10
            rmdir "$base/dkms/$v" ;;
        *) exit 1 ;;
    esac
}
dkms_candidate() { MODULE_FILE=$base/installed; }
modinfo() { if [[ $1 == -F ]]; then cat "$3"; else echo "$base/installed"; fi; }
admin_main "$@"
SH
install_driver() { bash "$base/run" dkms-install "$base/checkout"; }
remove_driver() { bash "$base/run" dkms-remove "$1"; }
reject() {
    if "$@" > "$base/out" 2>&1; then echo "unexpected success: $*" >&2; exit 1; fi
    grep -q 'idisp:' "$base/out"
}
install_driver
[[ -d $reg && -L $link && $link -ef $dir ]]
reject install_driver
reject remove_driver '../bad'
[[ ! -e $base/home/vm && ! -e $base/home/config ]]
[[ $(cat "$base"/home/driver/snapshots/dkms/*/version) == "$version" ]]
cache=$base/home/driver/boot/keep
touch "$cache"
echo 9.8.7 > "$base/checkout/VERSION"
install_driver
echo "$version" > "$base/checkout/VERSION"
rc=0
FAIL_REMOVE=1 remove_driver "$version" || rc=$?
[[ $rc == 10 && -d $reg && -L $link && -f $dir/VERSION ]]
ln -sfnT "$base/checkout" "$link"
reject remove_driver "$version"
ln -sfnT "$dir" "$link"
mkdir "$dir/.git"
reject remove_driver "$version"
rmdir "$dir/.git"
echo 8.8.8 > "$dir/VERSION"
reject remove_driver "$version"
echo "$version" > "$dir/VERSION"
[[ -d $reg && -L $link && -f $dir/VERSION ]]
remove_driver "$version"
[[ ! -e $reg && ! -L $link && ! -e $dir && -f $cache ]]
[[ -f $base/usr/src/pve-idisp-guard-9.8.7/dkms.conf && -d $base/dkms/9.8.7 ]]
# An interrupted installation must be removable even if dkms add failed.
rc=0
FAIL_ADD=1 install_driver > "$base/out" 2>&1 || rc=$?
[[ $rc == 9 && ! -e $reg && -L $link && -f $dir/VERSION ]]
remove_driver "$version"
[[ ! -L $link && ! -e $dir && -f $base/checkout/VERSION && -f $cache ]]
install_driver
[[ -d $reg && -L $link && $link -ef $dir ]]
[[ ! -e $base/home/vm && -z $(find "$base/home/driver/tmp" -mindepth 1) ]]
echo 'DKMS source checks passed'
