#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
base=$(mktemp -d /var/tmp/idisp-dkms-test.XXXXXXXX)
trap 'rm -rf -- "$base"' EXIT
export base
k=7.3.11-1-pve
export k
version=$(cat VERSION)
export TEST_VERSION=$version
arch=x86_64
mkdir -m 700 -p "$base"/{state,log,bin,headers,src/driver}

# Stub only the Kbuild boundary and object inspection. Run the shipped
# DKMS command against a different series and make failures observable.
kernelver=$k kernel_source_dir=$base/headers
source packaging/dkms.conf
[[ $PACKAGE_VERSION == "$version" && $AUTOINSTALL == yes && $arch =~ $BUILD_EXCLUSIVE_ARCH ]]
[[ ! ${BUILD_EXCLUSIVE_KERNEL+x} && ! ${BUILD_EXCLUSIVE_KERNEL_MIN+x} && ! ${BUILD_EXCLUSIVE_KERNEL_MAX+x} ]]
mkdir "$base/packaging"
cp packaging/dkms.mk "$base/packaging/"
cat > "$base/headers/Makefile" <<'MAKE'
modules:
	@test -z "$(FAIL_BUILD)" || { echo "fixture Kbuild error" >&2; exit 2; }
	@echo module > "$(M)/pve_idisp_live.ko"
MAKE
cat > "$base/bin/modinfo" <<'SH'
#!/bin/bash
[[ $1 == -F && $2 == vermagic && -s $3 ]] || exit 3
echo "${MAGIC:-$k} SMP"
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
if IMPORT=vfio_pci_core_init_dev build > "$base/import.log" 2>&1; then exit 1; fi
grep -q 'Unexpected shared VFIO' "$base/import.log"
mkdir "$base/scripts"
cp scripts/build-modules.sh "$base/scripts/"
manual() {
    PATH="$base/bin:$PATH" KERNEL_VERSION="$k" KERNEL_SOURCE_DIR="$base/headers" bash "$base/scripts/build-modules.sh"
}
manual > "$base/manual.log" 2>&1
(cd "$base/build/$k"; sha256sum -c SHA256SUMS)
if FAIL_BUILD=yes manual > "$base/manual-error.log" 2>&1; then exit 1; fi
grep -q 'fixture Kbuild error' "$base/manual-error.log"
grep -q 'driver-build.log' "$base/manual-error.log"
if KERNEL_VERSION=../escape bash "$base/scripts/build-modules.sh" > "$base/invalid.log" 2>&1; then exit 1; fi
grep -q 'Invalid kernel release' "$base/invalid.log"

cat > "$base/config" <<CONFIG
VMID=9001
EXPECTED_KERNEL=auto
MODULE_SHA256=auto
STATE_DIR=$base/state
LOG_DIR=$base/log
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
uname() { case $1 in -r) echo "$k";; -m) echo "${TEST_ARCH:-x86_64}";; *) command uname "$@";; esac; }
stat() { if [[ $1 == -c && $2 == %u ]]; then echo "${OWNER:-0}"; else command stat "$@"; fi; }
require_root() { :; }; profile_ok() { :; }; kernel_ok() { :; }
dkms_roots() { DKMS_ROOT=$base/dkms MODULES_ROOT=$base/modules; }
dkms() {
    if [[ $1 == build ]]; then echo 'fixture dkms build failure'; return 10; fi
    if [[ $1 == install ]]; then touch "$base/unexpected-install"; exit 1; fi
    [[ $1 == status ]] || exit 1
    echo "pve-idisp-guard/$TEST_VERSION, $k, x86_64: ${STATUS:-installed}"
}
modinfo() {
    case "$1 $2" in
        "-k $k") echo "${LOCATION:-$base/modules/$k/updates/dkms/pve_idisp_live.ko}" ;;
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
        admin_main driver-update "$base/config" "$@" ;;
    failure) dkms_step "$base/registration.log" build; dkms_step "$base/registration.log" install ;;
    status) admin_main kernel-status "$base/config" ;;
    auto) admin_main kernel-auto "$base/config" ;;
    changed)
        load_config "$base/config"
        echo replaced > "$MODULE_FILE"
        cache_dkms_module ;;
    pin)
        load_config "$base/config"
        guard() { artifact_ok; }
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
    boot) load_config "$base/config"; [[ $MODULE_ORIGIN == dkms-boot ]]; artifact_ok; cmp "$MODULE_FILE" "$base/original" ;;
    approved) load_config "$base/config"; [[ $MODULE_ORIGIN == approved ]]; artifact_ok ;;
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
grep -q 'registration.log' "$base/cli.log"
cp "$base/config" "$base/before"
cp "$tree/$module" "$base/original"
run status > "$base/selected"
grep -q 'Selection source: dkms-installed' "$base/selected"
run auto
[[ ! -e $base/state/boot && ! -e $base/state/kernels ]]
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
[[ ! -e $base/state/boot/$(cat /proc/sys/kernel/random/boot_id)/dkms ]]
cp "$base/original" "$installed/$module"
gzip -c "$tree/$module" > "$tree/$module.gz"
cp "$tree/$module.gz" "$installed/$module.gz"
LOCATION=$installed/$module.gz run pin
echo changed > "$installed/$module"
STATUS=broken run boot
run auto
[[ ! -e $base/state/kernels ]]
cmp "$base/before" "$base/config"
cache=$(echo "$base/state/boot/"*/dkms)
cp "$cache/selected.json" "$base/selected.json"
jq '.boot="old-boot"' "$base/selected.json" > "$cache/selected.json"; reject wrong-boot
jq '.profile="other"' "$base/selected.json" > "$cache/selected.json"; reject wrong-profile
cp "$base/selected.json" "$cache/selected.json"
echo 'tamper' >> "$cache/$module"; reject damaged-cache
cp "$base/original" "$cache/$module"
cp "$base/original" "$installed/$module"

source tests/test-driver-update.sh

# A real approval always wins over both DKMS sources. A malformed record
# must never trigger fallback even if a fully usable DKMS copy is present.
directory=$base/state/kernels/$k
mkdir -m 700 -p "$directory/modules"
reject missing-approval-in-existing-registry
echo broken > "$directory/approved.json"; reject damaged-approval
echo approved > "$base/approved"
hash=$(sha256sum "$base/approved" | cut -d' ' -f1)
cp "$base/approved" "$directory/modules/$hash.ko"
jq -n --arg k "$k" --arg h "$hash" '{schema:1,kernel:$k,sha256:$h,approval:"operator",
    profile:"adlp-46a6-51c8",module:"pve_idisp_live.ko"}' > "$directory/approved.json"
STATUS=broken run approved
refuse_update 'found approved'
echo tamper >> "$directory/modules/$hash.ko"; reject altered-approval
echo "DKMS checks passed: new kernel series, build failures, automatic selection, boot copy, approval priority, $checks refusals"
