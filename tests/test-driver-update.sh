#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Sourced from test-dkms.sh with a valid boot selection, before approval.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "$0")/test-dkms.sh"
fi
boot=${cache%/dkms}
mkdir "$base/pci"
touch "$base/vm.lock"
printf 'PIN_VALUE=2954326295\nFREQ_VALUE=32784\n' > "$boot/seed.conf"
jq -n --arg boot "${boot##*/}" '{boot:$boot,locked:false,phase:"idle"}' > "$base/state/recovery-state.json"
echo 'candidate B' > "$tree/$module"
cp "$tree/$module" "$installed/$module"
run seed-live
old_id=$(cat "$base/live/srcversion")
new_id=$(sha256sum "$tree/$module" | cut -c1-24)
: > "$base/actions"
refuse_update() {
    local reason=$1
    shift
    if run update "$@" > "$base/update.log" 2>&1; then
        echo "driver update should have refused: $reason" >&2; exit 1
    fi
    grep -F "$reason" "$base/update.log" >/dev/null || { cat "$base/update.log" >&2; exit 1; }
}
assert_old() {
    cmp "$base/original" "$cache/$module"
    cmp "$base/selected.json" "$cache/selected.json"
    [[ $(cat "$base/live/srcversion") == "$old_id" ]]
}
refuse_update 'usage:' --bad
refuse_update 'usage:' --check --rollback
refuse_update 'no previous module' --rollback
sed -e "s/EXPECTED_KERNEL=auto/EXPECTED_KERNEL=$k/" -e "s/MODULE_SHA256=auto/MODULE_SHA256=$(sha256sum "$cache/$module" | cut -d' ' -f1)/" \
    "$base/before" > "$base/config"
refuse_update 'pinned'
cp "$base/before" "$base/config"
(
    exec 7<"$base/vm.lock"
    flock -n 7
    refuse_update 'configuration is busy'
)
touch "$base/running"; refuse_update 'VM running'; unlink "$base/running"
touch "$base/foreign"; refuse_update 'native drivers'; unlink "$base/foreign"
touch "$base/state/auto-attempt.json"; refuse_update 'automatic start pending'; unlink "$base/state/auto-attempt.json"
touch "$base/state/INHIBIT"; refuse_update 'recovery inhibited'; unlink "$base/state/INHIBIT"
sed -i 's/false/true/' "$base/state/recovery-state.json"; refuse_update 'idle and unlocked'
sed -i 's/true/false/' "$base/state/recovery-state.json"
sed -i 's/idle/watch/' "$base/state/recovery-state.json"; refuse_update 'idle and unlocked'
sed -i 's/watch/idle/' "$base/state/recovery-state.json"
echo 1 > "$base/live/refcnt"; refuse_update 'still referenced'; echo 0 > "$base/live/refcnt"
touch "$base/live/holders/other"; refuse_update 'has holders'; unlink "$base/live/holders/other"
touch "$base/pci/0000:00:02.0"; refuse_update 'still bound'; unlink "$base/pci/0000:00:02.0"
echo Y > "$base/live/parameters/faulted"; refuse_update 'healthy guard'; echo N > "$base/live/parameters/faulted"
echo bad > "$base/live/srcversion"; refuse_update 'srcversion differs'; echo "$old_id" > "$base/live/srcversion"
echo 42 > "$base/live/parameters/freq_value"; refuse_update 'seed differs'; echo 32784 > "$base/live/parameters/freq_value"
STATUS=built refuse_update 'clean installation'
NO_EXCHANGE=1 refuse_update 'atomic directory exchange unavailable'
run update --check
assert_old
[[ ! -s $base/actions && -z $(find "$boot" -name 'driver-*') ]]
REFUSE_UNLOAD=1 refuse_update 'unload failed'
assert_old
REFUSE_LOAD=1 refuse_update 'load failed'
grep -q 'module state restored' "$base/update.log"
assert_old
ACTIVE_AFTER_LOAD=1 refuse_update 'unexpected activity'
assert_old
REFUSE_PUBLISH=1 refuse_update 'publish failed'
assert_old
[[ -z $(find "$boot" -name 'driver-*') ]]
REFUSE_LOAD=1 REFUSE_RESTORE=1 refuse_update 'recovery incomplete'
[[ ! -d $base/live ]]
cmp "$base/original" "$cache/$module"
run seed-live
: > "$base/actions"
run update
cmp "$tree/$module" "$cache/$module"
[[ $(cat "$base/live/srcversion") == "$new_id" ]]
run update
[[ $(cat "$base/actions") == $'unload\nload candidate B' ]]
read -r previous digest < "$cache/previous"
echo tamper >> "$boot/$previous/$module"
refuse_update 'hash mismatch' --rollback
[[ $(cat "$base/live/srcversion") == "$new_id" ]]
cp "$base/original" "$boot/$previous/$module"
STATUS=broken run update --rollback
assert_old
cmp "$base/config" "$base/before"
cp "$base/original" "$installed/$module"
cp "$base/original" "$tree/$module"
echo 'Driver update checks passed: preflight, refusals, rollback, failure recovery and repeat update'
