#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Sourced from test-dkms.sh with a valid boot selection, after caching.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(dirname -- "$0")/test-dkms.sh"
fi
boot=${cache%/dkms}
mkdir "$base/pci"
touch "$base/vm/9001/runtime/expected-vm.conf"
printf 'PIN_VALUE=2954326295\nFREQ_VALUE=32784\n' > "$boot/seed.conf"
jq -n --arg boot "${boot##*/}" '{boot:$boot,locked:false,phase:"idle"}' > "$base/vm/9001/runtime/recovery-state.json"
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
refuse_update 'usage:' --rollback
# No VM configuration is needed, even with several enrolled guests.
mv "$base/config" "$base/saved-config"
run status > "$base/loaded"
grep -Fq "Loaded version: $TEST_VERSION" "$base/loaded"
grep -Fq "Selection source: dkms-boot" "$base/loaded"
(
    exec 8<"$base/driver"
    flock -n 8
    refuse_update 'host driver busy'
)
(
    exec 8<"$base/src"
    flock -n 8
    refuse_update 'DKMS source registration busy'
)
echo 9002 > "$boot/owner"; refuse_update 'still assigned'; unlink "$boot/owner"
mkdir -p "$base/vm/9002/runtime"
touch "$base/vm/9002/runtime/auto-attempt.json"
refuse_update 'VM 9002: automatic start pending'
unlink "$base/vm/9002/runtime/auto-attempt.json"
touch "$base/running"; refuse_update 'VM 9001 is running'; unlink "$base/running"
touch "$base/foreign"; refuse_update 'native drivers'; unlink "$base/foreign"
touch "$base/vm/9001/runtime/auto-attempt.json"; refuse_update 'automatic start pending'; unlink "$base/vm/9001/runtime/auto-attempt.json"
touch "$base/vm/9001/runtime/INHIBIT"; refuse_update 'recovery inhibited'; unlink "$base/vm/9001/runtime/INHIBIT"
sed -i 's/false/true/' "$base/vm/9001/runtime/recovery-state.json"; refuse_update 'idle and unlocked'
sed -i 's/true/false/' "$base/vm/9001/runtime/recovery-state.json"
sed -i 's/idle/watch/' "$base/vm/9001/runtime/recovery-state.json"; refuse_update 'idle and unlocked'
sed -i 's/watch/idle/' "$base/vm/9001/runtime/recovery-state.json"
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
[[ -f $boot/update-incomplete ]]
REFUSE_LOAD=1 refuse_update 'load failed'
[[ ! -d $base/live && -f $boot/update-incomplete ]]
cmp "$base/original" "$cache/$module"
[[ $(cat "$base/actions") == $'unload\nunload\nload candidate B' ]]
mv "$base/saved-config" "$base/config"
ACTIVE_AFTER_LOAD=1 refuse_update 'unexpected activity'
[[ -f $boot/update-incomplete && $(cat "$base/live/srcversion") == "$new_id" ]]
refuse_update 'srcversion differs'
rm -rf -- "$base/live"
REFUSE_PUBLISH=1 refuse_update 'publish failed'
[[ -f $boot/update-incomplete && $(cat "$base/live/srcversion") == "$new_id" ]]
cmp "$base/original" "$cache/$module"
rm -rf -- "$base/live"
run seed-live
: > "$base/actions"
run update
cmp "$tree/$module" "$cache/$module"
[[ $(cat "$base/live/srcversion") == "$new_id" && ! -e $boot/update-incomplete ]]
run update
[[ $(cat "$base/actions") == $'unload\nload candidate B' ]]
[[ ! -e $cache/previous && -z $(find "$base/vm/9001/tmp" -mindepth 1) ]]
cmp "$base/config" "$base/before"
# An unloaded module stays unloaded. Only the shared selection changes.
rm -rf -- "$base/live"
echo 'candidate C' > "$tree/$module"
cp "$tree/$module" "$installed/$module"
: > "$base/actions"
run update --check
[[ ! -e $base/live && ! -s $base/actions ]]
run update
cmp "$tree/$module" "$cache/$module"
[[ ! -e $base/live && ! -s $base/actions && -z $(find "$base/driver/tmp" -mindepth 1) ]]
echo 'Driver update checks passed: preflight, refusals, failure latch and repeat update'
