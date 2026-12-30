#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Finite validation helper. Stop by creating OUTPUT/watch.stop.
set -euo pipefail
LIB=${IDISP_LIBEXEC:-/opt/pve-idisp-guard/bin}
source "$LIB/idisp-functions.sh"
require_root
[[ $# == 1 ]] || exit 2
load_config "$1"
output=$(mktemp -d "$TMP_DIR/monitor.XXXXXXXX")
trap 'archive_record monitor "$output"' EXIT
echo "Monitoring. Stop with: touch $output/watch.stop"
scope_capture "$output/scope"
while [[ ! -e $output/watch.stop ]]; do
    scope_rc=0 ping_rc=0
    "$CTL" --config "$CONFIG" scope-check "$output/scope" > "$output/last-scope-check.txt" 2>&1 || scope_rc=$?
    if [[ -n $GATEWAY ]]; then ping -n -c 1 -W 1 "$GATEWAY" > /dev/null || ping_rc=$?; fi
    jq -cn --arg time "$(date --iso-8601=ns)" --argjson scope "$scope_rc" --argjson ping "$ping_rc" '{time:$time,scope_status:$scope,ping_status:$ping}' >> "$output/network.jsonl"
    if (( scope_rc || ping_rc )); then touch "$output/watch.failed"; exit 1; fi
    sleep 1
done
