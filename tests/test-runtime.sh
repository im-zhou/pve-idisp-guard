#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
dir=$(mktemp -d /var/tmp/idisp-runtime-test.XXXXXXXX)
for base in 0x00002000 0x00022000 0x001c0000 0x001d0000 0x001c8000; do printf '\tMMIO base:  %s\nIdle? yes\n' "$base"; done > "$dir/engines"
run_engines() {
    IDISP_TEST_REPORT=$1 bash -c '
        source runtime/idisp-functions.sh
        GPU_BDF=0000:00:02.0
        owner() { echo i915; }
        find() { echo /fixture/i915_engine_info; }
        readlink() { echo /fixture/i915_engine_info; }
        timeout() { cat "$IDISP_TEST_REPORT"; }
        native_idle > /dev/null
    '
}
run_engines "$dir/engines"
sed 's/0x001d0000/0x001c4000/' "$dir/engines" > "$dir/wrong-engine"
if run_engines "$dir/wrong-engine" > "$dir/wrong-engine.log" 2>&1; then echo 'wrong physical VDBOX accepted' >&2; exit 1; fi
sed '0,/Idle? yes/s//Idle? no/' "$dir/engines" > "$dir/busy-engine"
if run_engines "$dir/busy-engine" > "$dir/busy-engine.log" 2>&1; then echo 'busy engine accepted' >&2; exit 1; fi
IDISP_TEST_COUNTER=$dir/counter bash -c '
    source runtime/idisp-functions.sh
    codec() {
        if [[ ! -f $IDISP_TEST_COUNTER ]]; then echo 1 > "$IDISP_TEST_COUNTER"; echo "[]"; return 1; fi
        echo 2 > "$IDISP_TEST_COUNTER"; echo "[{\"vendor_response\":\"0x14f11f87\"},{\"vendor_response\":\"0x8086281c\"}]"
    }
    sleep() { :; }
    codec_wait
' > "$dir/deferred-codec.json"
[[ $(cat "$dir/counter") == 2 ]]
jq -e 'length==2' "$dir/deferred-codec.json" > /dev/null
echo "Runtime regression checks passed; evidence: $dir"
