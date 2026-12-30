#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'integration fixtures require root-owned temporary files' >&2; exit 2; }
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
base=$(mktemp -d "$PWD/build"/qmp.XXXXXXXX)
echo "Integration evidence: $base"
controller= fixture=
cleanup() {
    [[ -z $controller ]] || { kill -TERM "$controller" 2>/dev/null || true; wait "$controller" 2>/dev/null || true; }
    if [[ -n ${case_dir:-} && -f $case_dir/vm.pid ]]; then
        fixture=$(cat "$case_dir/vm.pid"); kill -TERM "$fixture" 2>/dev/null || true
    fi
}
trap cleanup EXIT
wait_for() {
    local n=0
    until "$@"; do ((n+=1)); (( n < 100 )) || { echo 'fixture wait timeout' >&2; return 1; }; sleep .1; done
}
phase() { [[ -f $case_dir/vm/9001/runtime/recovery-state.json ]] && [[ $(jq -r .phase "$case_dir/vm/9001/runtime/recovery-state.json") == "$1" ]]; }
armed() { [[ $(grep -c '"event":"armed"' "$case_dir/vm/9001/runtime/events.jsonl" 2>/dev/null || true) -ge $1 ]]; }
starts() { [[ $(grep -c '^start$' "$case_dir/calls" || true) == "$1" ]]; }
case_number=0
setup() {
    ((++case_number))
    export FIXTURE_SOCKET=$base/$case_number.sock
    case_dir=$base/$1; mkdir -m 700 -p "$case_dir/vm/9001/runtime" "$case_dir/vm/9001/snapshots/attempt" "$case_dir/tasks"
    : > "$case_dir/tasks/active"; : > "$case_dir/tasks/index"; : > "$case_dir/calls"
    cat > "$case_dir/runtime" <<'STUB'
#!/bin/bash
set -euo pipefail
b=$(dirname -- "$3")
# argv: --config /case/config ACTION [ARG]
b=$(dirname -- "$2")
echo "$3" >> "$b/calls"
if [[ ( $3 == expire-attempts || $3 == cleanup-temporary ) && -e $b/TEST_HISTORY ]]; then
    source "$FIXTURE_LIB"
    IDISP_HOME=$b
    runtime_main --config "$b/production.conf" "$3"
    exit 0
fi
if [[ $3 == live && -e $b/FAIL_LIVE ]]; then exit 1; fi
if [[ -e $b/PVE_REBOOT_AT_$3 ]]; then touch "$b/PVE_REBOOT"; fi
if [[ -e $b/PVE_REBOOT ]]; then
    case $3 in
        guard|live) [[ ${4:-} == watch ]] || exit 75 ;;
        health|start) exit 75 ;;
    esac
fi
if [[ $3 == health && -e $b/FAIL_HEALTH ]]; then exit 1; fi
if [[ $3 == start ]]; then
    [[ ! -e $b/FAIL_START ]] || exit 1
    "$FIXTURE_BINARY" "$FIXTURE_SOCKET" "$b/vm.pid" "$b/trigger" </dev/null >/dev/null 2>&1 &
    for i in {1..100}; do [[ ! -f $b/vm.pid ]] || exit 0; sleep .01; done
    exit 1
fi
STUB
    chmod 700 "$case_dir/runtime"
    cat > "$case_dir/config" <<CONFIG
VMID=9001
HISTORY_KEEP=3
RUNTIME=$case_dir/runtime
QMP_SOCKET=$FIXTURE_SOCKET
PID_FILE=$case_dir/vm.pid
RESTART_LIMIT=2
RESTART_WINDOW=600
BACKOFF_INITIAL=1
BACKOFF_MAX=3
STABLE_SECONDS=60
CLOSE_TIMEOUT=5
START_TIMEOUT=5
CONFIG
    chmod 600 "$case_dir/config"
    export IDISP_TEST_HOME=$case_dir IDISP_TEST_TASK_DIR=$case_dir/tasks FIXTURE_BINARY=$root/build/qmp-fixture
    start_fixture
}
start_fixture() {
    "$FIXTURE_BINARY" "$FIXTURE_SOCKET" "$case_dir/vm.pid" "$case_dir/trigger" </dev/null > "$case_dir/fixture.log" 2>&1 &
    fixture=$!
    wait_for test -f "$case_dir/vm.pid"
}
launch() {
    "$root/build/idisp-daemon-test" --config "$case_dir/config" > "$case_dir/controller.log" 2>&1 & controller=$!
    wait_for armed 1
}
setup normal
echo GATEWAY=localhost >> "$case_dir/config"  # Older installations may still set this.
for log in events.jsonl control.log; do
    truncate -s 4194304 "$case_dir/vm/9001/runtime/$log"
    for n in 1 2 3; do echo "$n" > "$case_dir/vm/9001/snapshots/$log.$n"; done
done
launch
for log in events.jsonl control.log; do
    [[ $(stat -c %s "$case_dir/vm/9001/snapshots/$log.1") == 4194304 ]]
    [[ $(cat "$case_dir/vm/9001/snapshots/$log.3") == 2 && ! -e $case_dir/vm/9001/snapshots/$log.4 ]]
done
echo normal > "$case_dir/trigger"; wait_for phase idle; starts 0; cleanup; controller=
grep -Fxq 'VM 9001 | QMP SHUTDOWN reason=guest-shutdown guest=true' "$case_dir/controller.log"
grep -Fxq 'VM 9001 | Shutdown without a reset request, skipping restart' "$case_dir/controller.log"
# Only selected QMP fields reach the journal, even for unexpected payloads.
setup mixed; launch; echo mixed > "$case_dir/trigger"
wait_for grep -Fxq 'VM 9001 | QMP unknown' "$case_dir/controller.log"
phase watch; starts 0; cleanup; controller=
cmp <(grep -F ' | QMP ' "$case_dir/controller.log") - <<'LOG'
VM 9001 | QMP STOP
VM 9001 | QMP RESET reason=host-qmp-system-reset guest=false
VM 9001 | QMP RESUME
VM 9001 | QMP unknown
LOG
if grep -Ev '^VM 9001 \| [^{}]+$' "$case_dir/controller.log"; then exit 1; fi
jq -se 'all(.[]; .vmid == 9001 and (.time | type) == "number" and (.boottime | type) == "number")
    and ([.[] | select(.event == "qmp-event") | .message | fromjson] |
        length == 4 and .[1].data.extra == "file-only" and .[2].data.reason == "bad\nline"
        and .[3].data.reason.private == 1)' "$case_dir/vm/9001/runtime/events.jsonl" >/dev/null
echo 'Journal summaries and full JSONL events passed'
# A PVE-initiated reboot can span the first arm and a periodic live probe.
# qmeventd starts the replacement. The next guest reset still recovers once.
setup pve-reboot; touch "$case_dir/PVE_REBOOT"; launch
wait_for grep -qx live "$case_dir/calls"
echo normal > "$case_dir/trigger"; wait_for phase idle; wait "$fixture"; starts 0
unlink "$case_dir/PVE_REBOOT"; start_fixture; wait_for armed 2
echo reset > "$case_dir/trigger"; wait_for armed 3; starts 1
phase watch; cleanup; controller=
# A reset-intent event racing a pending qm reboot must not consume a start.
setup pve-reset-race; launch; touch "$case_dir/PVE_REBOOT"
echo reset > "$case_dir/trigger"; wait_for phase idle; starts 0
grep -q 'pve-owns-reboot' "$case_dir/vm/9001/runtime/events.jsonl"
grep -Fxq 'VM 9001 | Restart cancelled, PVE is handling the reboot' "$case_dir/controller.log"
jq -e '.locked == false and (.attempts | length) == 0' "$case_dir/vm/9001/runtime/recovery-state.json" >/dev/null
cleanup; controller=
setup pve-backoff; launch; echo reset > "$case_dir/trigger"; wait_for phase backoff
touch "$case_dir/PVE_REBOOT"; wait_for phase idle; starts 0
grep -q 'pve-owns-reboot' "$case_dir/vm/9001/runtime/events.jsonl"
cleanup; controller=
setup pve-health; touch "$case_dir/PVE_REBOOT_AT_health"; launch
echo reset > "$case_dir/trigger"; wait_for phase idle; starts 0
jq -e '.locked == false and (.attempts | length) == 0' "$case_dir/vm/9001/runtime/recovery-state.json" >/dev/null
cleanup; controller=
# Cancellation at the final gate keeps the already persisted reservation.
setup pve-start; touch "$case_dir/PVE_REBOOT_AT_start"; launch
echo reset > "$case_dir/trigger"; wait_for phase idle; starts 1
[[ ! -f $case_dir/vm.pid ]]
jq -e '.locked == false and (.attempts | length) == 1' "$case_dir/vm/9001/runtime/recovery-state.json" >/dev/null
cleanup; controller=
setup live-failure; touch "$case_dir/PVE_REBOOT" "$case_dir/FAIL_LIVE"; launch
wait_for phase locked; starts 0
[[ $(jq -r .reason "$case_dir/vm/9001/runtime/recovery-state.json") == live-health-check-failed ]]
cleanup; controller=
echo 'PVE reboot checks passed: monitor, external restart, guest recovery, reset race, cancellation at backoff/health/start, live fault lock'
setup rotated-index; mv "$case_dir/tasks/index" "$case_dir/tasks/index.1"
launch; echo reset > "$case_dir/trigger"; wait_for starts 1; wait_for armed 2
phase watch; cleanup; controller=
setup stop-during-rotated-backoff; mv "$case_dir/tasks/index" "$case_dir/tasks/index.1"
launch; echo reset > "$case_dir/trigger"; wait_for phase backoff
echo 'UPID:fixture:00000010:00000020:6FFFFFFF:qmstop:9001:root@pam: 0' > "$case_dir/tasks/active"
wait_for phase idle; starts 0; cleanup; controller=
setup eof; launch; echo eof > "$case_dir/trigger"; wait_for phase idle; starts 0; cleanup; controller=
setup repeat
export FIXTURE_LIB=$root/runtime/idisp-functions.sh
touch "$case_dir/TEST_HISTORY"
echo VMID=9001 > "$case_dir/production.conf"
history=$case_dir/vm/9001/snapshots/attempt
for n in {1..4}; do mkdir "$history/123456789012345678$n-idABC123"; done
tmp=$case_dir/vm/9001/tmp
mkdir -p "$tmp/hook.99999999.ABC12345"
touch "$case_dir/vm/9001/runtime/recovery-state.json.tmp.99999999"
launch
[[ ! -e $tmp/hook.99999999.ABC12345 && ! -e $case_dir/vm/9001/runtime/recovery-state.json.tmp.99999999 ]]
mkdir "$tmp/driver.99999999.ABC12345"
exec {busy}<"$tmp"
flock -s "$busy"
echo reset > "$case_dir/trigger"; wait_for starts 1; wait_for armed 2
echo reset > "$case_dir/trigger"; wait_for starts 2; wait_for armed 3
echo reset > "$case_dir/trigger"; wait_for phase locked; starts 2
[[ $(jq -r .reason "$case_dir/vm/9001/runtime/recovery-state.json") == restart-rate-limit ]]
history_done() { [[ $(find "$history" -mindepth 1 -maxdepth 1 -type d | wc -l) == 3 ]]; }
wait_for history_done
cleanup; controller=
[[ $(grep -cx cleanup-temporary "$case_dir/calls") == 1 ]]
[[ $(find "$history" -mindepth 1 -maxdepth 1 -type d | wc -l) == 3 ]]
[[ $(find "$history" -name trigger.json | wc -l) == 3 ]]
grep -Fxq 'VM 9001 | QMP SHUTDOWN reason=guest-reset guest=true' "$case_dir/controller.log"
grep -Fxq 'VM 9001 | Reset requested, waiting 1s (0/2 starts used in 600s)' "$case_dir/controller.log"
grep -Fxq 'VM 9001 | Recovery locked (reason=restart-rate-limit)' "$case_dir/controller.log"
jq -se 'any(.[]; .event == "reset-request" and .message == "delay=1 recent=0 limit=2")' \
    "$case_dir/vm/9001/runtime/events.jsonl" >/dev/null
jq -se 'all(.[]; .event == "SHUTDOWN" and .data.reason == "guest-reset" and .data.guest == true)' \
    "$history"/*/trigger.json >/dev/null
"$root/build/idisp-daemon-test" --config "$case_dir/config" > "$case_dir/restart.log" 2>&1 & controller=$!
sleep 1; phase locked; starts 2; cleanup; controller=
[[ -d $tmp/driver.99999999.ABC12345 ]]
exec {busy}<&-
"$root/build/idisp-daemon-test" --config "$case_dir/config" --unlock --reset-budget > "$case_dir/unlock.log"
grep -Fxq 'VM 9001 | Recovery unlocked, restart count reset' "$case_dir/unlock.log"
[[ $(grep -cx cleanup-temporary "$case_dir/calls") == 2 && -d $tmp/driver.99999999.ABC12345 ]]
phase idle
setup health-failure; touch "$case_dir/FAIL_HEALTH"; launch; echo reset > "$case_dir/trigger"; wait_for phase locked; starts 0; cleanup; controller=
setup start-failure; touch "$case_dir/FAIL_START"; launch; echo reset > "$case_dir/trigger"; wait_for phase locked; starts 1; cleanup; controller=
setup manual-stop; launch; echo reset > "$case_dir/trigger"; wait_for phase backoff
echo 'UPID:fixture:00000010:00000020:6FFFFFFF:qmstop:9001:root@pam: 0' > "$case_dir/tasks/active"
wait_for phase idle; starts 0; cleanup; controller=
setup interrupted; launch; echo reset > "$case_dir/trigger"; wait_for phase backoff
kill -KILL "$controller"; wait "$controller" 2>/dev/null || true; controller=
"$root/build/idisp-daemon-test" --config "$case_dir/config" > "$case_dir/restart.log" 2>&1 & controller=$!
wait_for phase locked; starts 0
[[ $(jq -r .reason "$case_dir/vm/9001/runtime/recovery-state.json") == interrupted-recovery ]]
cleanup; controller=
echo 'Integration scenarios passed: shutdown, EOF, repeated recovery, rate lock, persistent lock, explicit unlock, health failure, start failure, operator cancellation, interrupted recovery, rotated index recovery, rotated index cancellation'
