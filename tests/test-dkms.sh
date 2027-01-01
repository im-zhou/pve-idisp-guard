#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
base=$(mktemp -d "$PWD/build"/idisp-dkms-test.XXXXXXXX)
trap 'rm -rf -- "$base"' EXIT
export base
version=$(cat VERSION)
grep -Fxq 'PACKAGE_VERSION="@VERSION@"' packaging/dkms.conf.in

# Registration and removal use an independent tree, without a live module.
(
base=$base/registration
mkdir -p "$base"/{home,usr/src,dkms,checkout}
cp -r src packaging VERSION LICENSE THIRD_PARTY.md "$base/checkout/"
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
)

k=7.3.11-1-pve
export k
export TEST_VERSION=$version
arch=x86_64
mkdir -m 700 -p "$base"/{bin,headers,src/driver,vm/9001/runtime,vm/9001/tmp,vm/9001/snapshots}

# Stub only the Kbuild boundary and object inspection. Run the shipped
# DKMS command against a different series and make failures observable.
kernelver=$k kernel_source_dir=$base/headers
sed "s/@VERSION@/$version/g" packaging/dkms.conf.in > "$base/dkms.conf"
source "$base/dkms.conf"
[[ $PACKAGE_VERSION == "$version" && $AUTOINSTALL == yes && $arch =~ $BUILD_EXCLUSIVE_ARCH ]]
[[ ! ${BUILD_EXCLUSIVE_KERNEL+x} && ! ${BUILD_EXCLUSIVE_KERNEL_MIN+x} && ! ${BUILD_EXCLUSIVE_KERNEL_MAX+x} ]]
mkdir "$base/packaging"
cp packaging/dkms.mk "$base/packaging/"
cp VERSION "$base/"
cat > "$base/headers/Makefile" <<'MAKE'
modules:
	@test -z "$(FAIL_BUILD)" || { echo "fixture Kbuild error" >&2; exit 2; }
	@echo module > "$(M)/pve_idisp_live.ko"
MAKE
cat > "$base/bin/modinfo" <<'SH'
#!/bin/bash
[[ $1 == -F && -s $3 ]] || exit 3
case $2 in
    vermagic) echo "${MAGIC:-$k} SMP" ;;
    version) echo "${MODULE_VERSION-$TEST_VERSION}" ;;
    *) exit 3 ;;
esac
SH
cat > "$base/bin/nm" <<'SH'
#!/bin/bash
echo "                 U ${IMPORT:-vfio_device_get}"
SH
chmod 700 "$base/bin/"*
build() (cd "$base"; PATH="$base/bin:$PATH" bash -ec "${MAKE[0]}")
build > "$base/build.log" 2>&1
if FAIL_BUILD=yes build > "$base/fail.log" 2>&1; then exit 1; fi
grep -q 'fixture Kbuild error' "$base/fail.log"
if MAGIC=wrong build > "$base/mismatch.log" 2>&1; then exit 1; fi
grep -q 'vermagic' "$base/mismatch.log"
for bad in '' 0.0.0; do
    if MODULE_VERSION=$bad build > "$base/version.log" 2>&1; then exit 1; fi
    grep -q 'Module version does not match' "$base/version.log"
done
if IMPORT=vfio_pci_core_init_dev build > "$base/import.log" 2>&1; then exit 1; fi
grep -q 'Unexpected shared VFIO' "$base/import.log"
for symbol in pci_reset_bus pci_reset_slot dma_buf_export pcim_p2pdma_init pci_enable_sriov; do
    if IMPORT=$symbol build > "$base/import.log" 2>&1; then exit 1; fi
    grep -Fq "Unexpected driver import $symbol" "$base/import.log"
done
IMPORT=pci_probe_reset_bus build > "$base/probe.log" 2>&1
cat > "$base/config" <<CONFIG
VMID=9001
HISTORY_KEEP=3
CONFIG
chmod 600 "$base/config"
installed=$base/modules/$k/updates/dkms
tree=$base/dkms/$version/$k/$arch/module
module=pve_idisp_live.ko
mkdir -m 700 -p "$installed" "$tree"
ln -s "$version/$k/$arch" "$base/dkms/kernel-$k-$arch"
echo 'candidate A' > "$tree/$module"
cp "$tree/$module" "$installed/$module"
cat > "$base/fixture.sh" <<'FIXTURE'
source runtime/idisp-functions.sh
IDISP_HOME=$base
uname() { case $1 in -r) echo "$k";; -m) echo "${TEST_ARCH:-x86_64}";; *) command uname "$@";; esac; }
stat() { if [[ $1 == -c && $2 == %u ]]; then echo "${OWNER:-0}"; else command stat "$@"; fi; }
require_root() { :; }; profile_ok() { :; }; kernel_ok() { :; }
dkms_roots() { DKMS_ROOT=$base/dkms MODULES_ROOT=$base/modules; }
dkms() {
    if [[ $1 == build ]]; then echo 'fixture dkms build failure'; return 10; fi
    if [[ $1 == install ]]; then touch "$base/unexpected-install"; exit 1; fi
    [[ $1 == status ]] || exit 1
    if [[ ${EMPTY:-} ]]; then return 0; fi
    echo "pve-idisp-guard/$TEST_VERSION, $k, x86_64: ${STATUS:-installed}"
}
modinfo() {
    case "$1 $2" in
        "-k $k") [[ ! ${EMPTY:-} ]] || return 1; echo "${LOCATION:-$base/modules/$k/updates/dkms/pve_idisp_live.ko}" ;;
        '-F version') echo "${MODULE_VERSION-$TEST_VERSION}" ;;
        '-F name') echo "${MODNAME:-pve_idisp_live}" ;;
        '-F srcversion') sha256sum "$3" | cut -c1-24 ;;
        '-F vermagic') echo "${MAGIC:-$k} SMP modversions" ;;
        '-p '*) printf '%s:\n' mode confirm pin_value freq_value snapshot_sample snapshot_render_path
            if [[ ! ${NO_FAULT_PARAM:-} ]]; then echo 'faulted:'; fi ;;
        *) exit 1 ;;
    esac
}
case $1 in
    seed-live)
        source tests/driver-update-fixture.sh
        load_config "$base/config"
        driver_paths
        load_module "$sys" ;;
    update)
        shift
        source tests/driver-update-fixture.sh
        admin_main driver-update "$@" ;;
    failure) load_driver; dkms_step "$base/registration.log" build; dkms_step "$base/registration.log" install ;;
    status) source tests/driver-update-fixture.sh; admin_main dkms-status ;;
    changed)
        load_config "$base/config"
        echo replaced > "$MODULE_FILE"
        cache_dkms_module ;;
    pin)
        load_config "$base/config"
        stopped() { :; }; native_owners() { :; }
        # End at the seed boundary before any device operation.
        prepare_boot() {
            [[ $MODULE_ORIGIN == dkms-boot && $MODULE_FILE == "$BOOT_STATE/dkms/$MODULE.ko" ]]
            artifact_ok
            cmp "$MODULE_FILE" "$base/original"
            exit 0
        }
        handoff
        exit 1 ;;
    boot-second) load_config "$base/second"; [[ $MODULE_FILE == "$base/driver/boot/$BOOT_ID/dkms/$MODULE.ko" ]]; cmp "$MODULE_FILE" "$base/original" ;;
    boot) load_config "$base/config"; [[ $MODULE_ORIGIN == dkms-boot ]]; artifact_ok; cmp "$MODULE_FILE" "$base/original" ;;
    *) exit 2 ;;
esac
FIXTURE
run() { bash -e "$base/fixture.sh" "$@"; }
checks=0
reject() {
    if run status > "$base/refusal.log" 2>&1; then echo "unexpected DKMS selection: $1" >&2; exit 1; fi
    ((checks+=1))
}
rc=0; run failure > "$base/cli.log" 2>&1 || rc=$?
[[ $rc == 10 && ! -e $base/unexpected-install ]]
grep -q 'fixture dkms build failure' "$base/cli.log"
grep -q 'snapshots/dkms' "$base/cli.log"
cp "$base/config" "$base/before"
cp "$tree/$module" "$base/original"
EMPTY=yes run status > "$base/empty"
grep -Fxq 'Selection source: none' "$base/empty"
run status > "$base/selected"
grep -q 'Selection source: dkms-installed' "$base/selected"
grep -Fq "Installed version: $version" "$base/selected"
grep -Fq 'Loaded module: none' "$base/selected"
run update --check
run update
[[ ! -e $base/live && ! -e $base/vm/9001/runtime/boot ]]
[[ -z $(find "$base/driver/boot" -mindepth 1) ]]
STATUS=built reject not-installed
TEST_ARCH=aarch64 reject wrong-architecture
STATUS='installed (WARNING! Diff)' reject inconsistent
MAGIC=7.0.14-32-pve reject wrong-abi
MODNAME=other reject wrong-name
NO_FAULT_PARAM=1 reject missing-interface
LOCATION=$base/original reject wrong-path
chmod 666 "$installed/$module"; reject unsafe-file; chmod 644 "$installed/$module"
chmod 777 "$tree"; reject unsafe-directory; chmod 755 "$tree"
echo 'other' > "$installed/$module"; reject mismatched-copy
unlink "$installed/$module"; ln -s "$tree/$module" "$installed/$module"; reject symlink
unlink "$installed/$module"; cp "$tree/$module" "$installed/$module"
link=$base/dkms/kernel-$k-$arch
mv "$link" "$base/dkms/inactive"; reject unregistered
mv "$base/dkms/inactive" "$link"
if run changed > "$base/changed.log" 2>&1; then exit 1; fi
grep -q 'changed during selection' "$base/changed.log"
[[ ! -e $base/driver/boot/$(cat /proc/sys/kernel/random/boot_id)/dkms ]]
cp "$base/original" "$installed/$module"
gzip -c "$tree/$module" > "$tree/$module.gz"
cp "$tree/$module.gz" "$installed/$module.gz"
LOCATION=$installed/$module.gz run pin
echo changed > "$installed/$module"
STATUS=broken run boot
sed 's/9001/9002/' "$base/config" > "$base/second"
run boot-second
cmp "$base/before" "$base/config"
cache=$(echo "$base/driver/boot/"*/dkms)
cp "$cache/selected.json" "$base/selected.json"
jq '.boot="old-boot"' "$base/selected.json" > "$cache/selected.json"; reject wrong-boot
jq '.profile="other"' "$base/selected.json" > "$cache/selected.json"; reject wrong-profile
cp "$base/selected.json" "$cache/selected.json"
echo 'tamper' >> "$cache/$module"; reject damaged-cache
cp "$base/original" "$cache/$module"
cp "$base/original" "$installed/$module"

source tests/test-driver-update.sh

echo "DKMS checks passed: build failures, selection and boot copy, $checks refusals"
