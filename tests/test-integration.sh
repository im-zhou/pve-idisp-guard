#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'integration fixtures require root-owned temporary files' >&2; exit 2; }
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
base=$(mktemp -d /var/tmp/idisp-integration.XXXXXXXX)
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
phase() { [[ -f $case_dir/state/recovery-state.json ]] && [[ $(jq -r .phase "$case_dir/state/recovery-state.json") == "$1" ]]; }
armed() { [[ $(grep -c '"event":"armed"' "$case_dir/log/events.jsonl" 2>/dev/null || true) -ge $1 ]]; }
starts() { [[ $(grep -c '^start$' "$case_dir/calls" || true) == "$1" ]]; }
setup() {
    case_dir=$base/$1; mkdir -m 700 -p "$case_dir/state" "$case_dir/log" "$case_dir/tasks"
    : > "$case_dir/tasks/active"; : > "$case_dir/tasks/index"; : > "$case_dir/calls"
    cat > "$case_dir/runtime" <<'STUB'
#!/bin/bash
set -euo pipefail
b=$(dirname -- "$3")
# argv: --config /case/config ACTION [ARG]
b=$(dirname -- "$2")
echo "$3" >> "$b/calls"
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
    "$FIXTURE_BINARY" "$b/idisp.sock" "$b/vm.pid" "$b/trigger" </dev/null >/dev/null 2>&1 &
    for i in {1..100}; do [[ ! -f $b/vm.pid ]] || exit 0; sleep .01; done
    exit 1
fi
STUB
    chmod 700 "$case_dir/runtime"
    cat > "$case_dir/config" <<CONFIG
VMID=9001
STATE_DIR=$case_dir/state
LOG_DIR=$case_dir/log
RUNTIME=$case_dir/runtime
QMP_SOCKET=$case_dir/idisp.sock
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
    export IDISP_TEST_TASK_DIR=$case_dir/tasks FIXTURE_BINARY=$root/build/qmp-fixture
    start_fixture
}
start_fixture() {
    "$FIXTURE_BINARY" "$case_dir/idisp.sock" "$case_dir/vm.pid" "$case_dir/trigger" </dev/null > "$case_dir/fixture.log" 2>&1 &
    fixture=$!
    wait_for test -f "$case_dir/vm.pid"
}
launch() {
    "$root/build/idisp-daemon-test" --config "$case_dir/config" > "$case_dir/controller.log" 2>&1 & controller=$!
    wait_for armed 1
}
setup normal; launch; echo normal > "$case_dir/trigger"; wait_for phase idle; starts 0; cleanup; controller=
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
grep -q 'pve-owns-reboot' "$case_dir/log/events.jsonl"
jq -e '.locked == false and (.attempts | length) == 0' "$case_dir/state/recovery-state.json" >/dev/null
cleanup; controller=
setup pve-backoff; launch; echo reset > "$case_dir/trigger"; wait_for phase backoff
touch "$case_dir/PVE_REBOOT"; wait_for phase idle; starts 0
grep -q 'pve-owns-reboot' "$case_dir/log/events.jsonl"
cleanup; controller=
setup pve-health; touch "$case_dir/PVE_REBOOT_AT_health"; launch
echo reset > "$case_dir/trigger"; wait_for phase idle; starts 0
jq -e '.locked == false and (.attempts | length) == 0' "$case_dir/state/recovery-state.json" >/dev/null
cleanup; controller=
# Cancellation at the final gate keeps the already persisted reservation.
setup pve-start; touch "$case_dir/PVE_REBOOT_AT_start"; launch
echo reset > "$case_dir/trigger"; wait_for phase idle; starts 1
[[ ! -f $case_dir/vm.pid ]]
jq -e '.locked == false and (.attempts | length) == 1' "$case_dir/state/recovery-state.json" >/dev/null
cleanup; controller=
setup live-failure; touch "$case_dir/PVE_REBOOT" "$case_dir/FAIL_LIVE"; launch
wait_for phase locked; starts 0
[[ $(jq -r .reason "$case_dir/state/recovery-state.json") == live-health-check-failed ]]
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
setup repeat; launch
echo reset > "$case_dir/trigger"; wait_for starts 1; wait_for armed 2
echo reset > "$case_dir/trigger"; wait_for starts 2; wait_for armed 3
echo reset > "$case_dir/trigger"; wait_for phase locked; starts 2
[[ $(jq -r .reason "$case_dir/state/recovery-state.json") == restart-rate-limit ]]
cleanup; controller=
"$root/build/idisp-daemon-test" --config "$case_dir/config" > "$case_dir/restart.log" 2>&1 & controller=$!
sleep 1; phase locked; starts 2; cleanup; controller=
"$root/build/idisp-daemon-test" --config "$case_dir/config" --unlock --reset-budget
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
[[ $(jq -r .reason "$case_dir/state/recovery-state.json") == interrupted-recovery ]]
cleanup; controller=
echo 'Integration scenarios passed: shutdown, EOF, repeated recovery, rate lock, persistent lock, explicit unlock, health failure, start failure, operator cancellation, interrupted recovery, rotated index recovery, rotated index cancellation'
