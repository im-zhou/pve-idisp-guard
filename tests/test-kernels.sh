#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
directory=$(mktemp -d /var/tmp/idisp-kernel-test.XXXXXXXX)
export IDISP_TEST_REGISTRY=$directory
mkdir -m 700 -p "$directory/state/modules" "$directory/log"
printf 'validated fixture A\n' > "$directory/state/modules/pve_idisp_live.ko"
cat > "$directory/config" <<CONFIG
VMID=9001
EXPECTED_KERNEL=7.0.14-32-pve
MODULE_SHA256=$(sha256sum "$directory/state/modules/pve_idisp_live.ko" | cut -d' ' -f1)
STATE_DIR=$directory/state
LOG_DIR=$directory/log
CONFIG
chmod 0600 "$directory/config"
object_hash=$(sha256sum "$directory/state/modules/pve_idisp_live.ko" | cut -d' ' -f1)
export IDISP_TEST_OBJECT_HASH=$object_hash
cat > "$directory/fixture.sh" <<'FIXTURE'
set -Eeuo pipefail
source runtime/idisp-functions.sh
# Isolated policy fixture. Hardware and root ownership are mocked, never PCI.
uname() { if [[ $1 == -r ]]; then echo "${IDISP_TEST_KERNEL:-7.0.14-32-pve}"; else command uname "$@"; fi; }
stat() { if [[ $1 == -c && $2 == %u ]]; then echo "${IDISP_TEST_OWNER:-0}"; else command stat "$@"; fi; }
require_root() { :; }
profile_ok() { :; }
dkms_roots() { DKMS_ROOT=$IDISP_TEST_REGISTRY/dkms MODULES_ROOT=$IDISP_TEST_REGISTRY/modules; }
modinfo() {
    case $1 in
        -F) echo "${IDISP_TEST_VERMAGIC:-7.0.14-32-pve} SMP preempt mod_unload modversions " ;;
        -p) [[ ${IDISP_TEST_INTERFACE:-good} != good ]] || echo 'snapshot_sample:bool' ;;
    esac
}
CONFIG=$IDISP_TEST_REGISTRY/config
FIXTURE
run() { IDISP_TEST_ACTION=$1 bash -c 'source "$IDISP_TEST_REGISTRY/fixture.sh"; eval "$IDISP_TEST_ACTION"'; }
run 'admin_main kernel-auto "$CONFIG"' > "$directory/enable.log"
grep -Fx EXPECTED_KERNEL=auto "$directory/config" >/dev/null
grep -Fx MODULE_SHA256=auto "$directory/config" >/dev/null
run 'load_config "$CONFIG"; artifact_ok; [[ $EXPECTED_KERNEL == 7.0.14-32-pve && $MODULE_FILE == "$STATE_DIR/kernels/7.0.14-32-pve/modules/$IDISP_TEST_OBJECT_HASH.ko" ]]'
config_hash=$(sha256sum "$directory/config" | cut -d' ' -f1)
record=$directory/state/kernels/7.0.14-32-pve/approved.json
cp "$record" "$directory/good.json"
checks=2
reject() {
    local label=$1 action=$2
    if run "$action" > "$directory/$label.log" 2>&1; then echo "$label unexpectedly accepted" >&2; exit 1; fi
    ((checks+=1))
}
for change in '.kernel="7.0.14-31-pve"' '.profile="different-profile"' '.approval="compiled-only"' '.sha256="invalid"'; do
    jq "$change" "$directory/good.json" > "$record"
    reject "bad-record-$checks" 'load_config "$CONFIG"'
done
cp "$directory/good.json" "$record"
printf '{broken' > "$record"
reject malformed 'load_config "$CONFIG"'
cp "$directory/good.json" "$record"
printf 'tampered' >> "$directory/state/kernels/7.0.14-32-pve/modules/$object_hash.ko"
reject tamper 'load_config "$CONFIG"'
cp "$directory/state/modules/pve_idisp_live.ko" "$directory/state/kernels/7.0.14-32-pve/modules/$object_hash.ko"
chmod 0666 "$record"
reject writable-record 'load_config "$CONFIG"'
chmod 0600 "$record"
IDISP_TEST_OWNER=1000 reject wrong-owner 'load_config "$CONFIG"'
mv "$directory/state/kernels/7.0.14-32-pve/modules/$object_hash.ko" "$directory/saved.ko"
ln -s "$directory/saved.ko" "$directory/state/kernels/7.0.14-32-pve/modules/$object_hash.ko"
reject symlink 'load_config "$CONFIG"'
unlink "$directory/state/kernels/7.0.14-32-pve/modules/$object_hash.ko"
mv "$directory/saved.ko" "$directory/state/kernels/7.0.14-32-pve/modules/$object_hash.ko"
IDISP_TEST_VERMAGIC=7.0.14-31-pve reject vermagic 'load_config "$CONFIG"; artifact_ok'
IDISP_TEST_INTERFACE=bad reject interface 'load_config "$CONFIG"; artifact_ok'
IDISP_TEST_KERNEL=7.0.14-34-pve reject unapproved 'load_config "$CONFIG"'
reject overwrite 'load_config "$CONFIG"; kernel_record "$MODULE_FILE" attempt-overwrite'
reject busy-approval 'stopped() { return 1; }; admin_main kernel-approve "$CONFIG" "$IDISP_TEST_REGISTRY/state/modules/pve_idisp_live.ko"'
# A second approved kernel selects a different digest without editing config.
run 'load_config "$CONFIG" raw; EXPECTED_KERNEL=7.0.14-33-pve; printf "validated fixture B\n" > "$STATE_DIR/b.ko"; MODULE_SHA256=$(sha256sum "$STATE_DIR/b.ko" | cut -d" " -f1); kernel_record "$STATE_DIR/b.ko" isolated-validation'
IDISP_TEST_KERNEL=7.0.14-33-pve IDISP_TEST_VERMAGIC=7.0.14-33-pve run 'load_config "$CONFIG"; artifact_ok; [[ $EXPECTED_KERNEL == 7.0.14-33-pve && $MODULE_FILE == "$STATE_DIR/kernels/7.0.14-33-pve/modules/$MODULE_SHA256.ko" ]]'
[[ $(sha256sum "$directory/config" | cut -d' ' -f1) == "$config_hash" ]]
((checks+=1))
run 'load_config "$CONFIG"; previous=$MODULE_FILE; MODULE_SHA256=$(sha256sum "$STATE_DIR/b.ko" | cut -d" " -f1); kernel_record "$STATE_DIR/b.ko" explicit-tested-update replace; kernel_resolve; [[ -f $previous && $MODULE_FILE != "$previous" ]]'
[[ $(sha256sum "$directory/config" | cut -d' ' -f1) == "$config_hash" ]]
((checks+=1))
echo "Kernel selection checks passed: $checks; evidence: $directory"
