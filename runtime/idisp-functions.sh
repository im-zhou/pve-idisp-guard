#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -Eeuo pipefail
umask 077
IDISP_HOME=/opt/pve-idisp-guard
CTL=${IDISP_CTL:-$IDISP_HOME/bin/idisp-ctl}
DAEMON=${IDISP_DAEMON:-$IDISP_HOME/bin/idisp-daemon}
fail() { printf 'idisp: %s\n' "$*" >&2; return 1; }
require_root() { [[ $EUID == 0 ]] || fail 'root required'; }
valid_vmid() { [[ $1 =~ ^[1-9][0-9]{2,5}$ ]]; }
# The host owns one fixed PCI pair and one module selection per boot.
load_driver() {
    PROFILE=adlp-46a6-51c8 GPU_BDF=0000:00:02.0 HDA_BDF=0000:00:1f.3
    GPU_ID=8086:46a6 HDA_ID=8086:51c8
    HDA_GROUP=$'0000:00:1f.0\n0000:00:1f.3\n0000:00:1f.4\n0000:00:1f.5'
    AUX=(0000:00:1f.4 0000:00:1f.5)
    DEVICES=("$GPU_BDF" "$HDA_BDF" "${AUX[@]}")
    NATIVE=(i915 snd_hda_intel i801_smbus intel-spi)
    MODULE=pve_idisp_live DRIVER=pve-idisp-live
    RUNNING_KERNEL=$(uname -r)
    MODULE_FILE= MODULE_HASH= MODULE_ORIGIN=
    BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
    DRIVER_DIR=$IDISP_HOME/driver
    DRIVER_TMP=$DRIVER_DIR/tmp
    BOOT_STATE=$DRIVER_DIR/boot/$BOOT_ID
}
load_config() {
    load_driver
    CONFIG=$1
    [[ -f $CONFIG && ! -L $CONFIG && $(stat -c %u "$CONFIG") == 0 ]] || fail 'invalid configuration owner/type'
    local mode key value
    mode=$(stat -c %a "$CONFIG"); (( (8#$mode & 8#022) == 0 )) || fail 'configuration is writable by group/others'
    STORAGE=local HISTORY_KEEP=3 VMID=
    while IFS='=' read -r key value || [[ -n $key ]]; do
        [[ -z $key || $key == \#* ]] && continue
        [[ $value =~ ^[a-zA-Z0-9_./:-]+$ ]] || fail "invalid value for $key"
        case $key in
            VMID|HISTORY_KEEP|PROFILE|GPU_BDF|HDA_BDF|STORAGE) printf -v "$key" '%s' "$value" ;;
            # The daemon owns recovery policy.
            RESTART_LIMIT|RESTART_WINDOW|BACKOFF_INITIAL|BACKOFF_MAX|STABLE_SECONDS|CLOSE_TIMEOUT|START_TIMEOUT) ;;
            *) fail "unknown configuration key: $key" ;;
        esac
    done < "$CONFIG"
    valid_vmid "$VMID" || fail 'invalid VMID'
    [[ $HISTORY_KEEP =~ ^[1-9][0-9]?$ ]] || fail 'HISTORY_KEEP must be 1..99'
    VM_DIR=$IDISP_HOME/vm/$VMID
    STATE_DIR=$VM_DIR/runtime TMP_DIR=$VM_DIR/tmp SNAP_DIR=$VM_DIR/snapshots
    export TMPDIR=$TMP_DIR
    [[ $PROFILE == adlp-46a6-51c8 && $GPU_BDF == 0000:00:02.0 && $HDA_BDF == 0000:00:1f.3 ]] || fail 'unsupported hardware profile'
    QMP_SOCKET=$STATE_DIR/idisp-qmp
    PID_FILE=/run/qemu-server/$VMID.pid
    VM_CONFIG=/etc/pve/qemu-server/$VMID.conf
    if [[ ${2:-} != raw ]]; then kernel_resolve; fi
}
ensure_dirs() {
    local dir
    for dir in "$@"; do
        if [[ ! -e $dir ]]; then mkdir -m 700 -p -- "$dir"; fi
        trusted_tree "$dir" "$IDISP_HOME"
    done
}
init_driver_dirs() {
    ensure_dirs "$IDISP_HOME" "$DRIVER_DIR" "$DRIVER_TMP" "$DRIVER_DIR/boot" "$DRIVER_DIR/snapshots"
}
init_dirs() {
    init_driver_dirs
    ensure_dirs "$IDISP_HOME/vm" "$VM_DIR" "$STATE_DIR" "$TMP_DIR" "$SNAP_DIR" "$SNAP_DIR/attempt"
}
# Resolve the module only after taking this lock. A start that waited for
# maintenance must see the published selection or the incomplete marker.
driver_lock() {
    trusted_tree "$DRIVER_DIR" "$IDISP_HOME"
    exec {driverfd}<"$DRIVER_DIR"
    flock "$@" "$driverfd" || fail 'host driver busy'
}
root_file_ok() {
    [[ ! -L $1 ]] || fail "refusing symbolic link: $1"
    [[ -e $1 ]] || fail "missing file: $1"
    [[ -f $1 ]] || fail "not a regular file: $1"
    [[ $(stat -c %u "$1") == 0 ]] || fail "file is not owned by root: $1"
    local permissions; permissions=$(stat -c %a "$1")
    (( (8#$permissions & 8#022) == 0 )) || fail "file is writable by group/others: $1"
}
dkms_roots() {
    DKMS_ROOT=/var/lib/dkms/pve-idisp-guard
    DKMS_SOURCE_ROOT=/usr/src
    MODULES_ROOT=/lib/modules
}
trusted_tree() {
    local dir=$1 base=$2 mode
    while :; do
        [[ -d $dir && ! -L $dir && $(stat -c %u "$dir") == 0 ]] || fail "untrusted directory $dir"
        mode=$(stat -c %a "$dir")
        (( (8#$mode & 8#022) == 0 )) || fail "writable directory $dir"
        [[ $dir != "$base" ]] || break
        [[ $dir == "$base/"* ]] || fail 'unexpected directory outside trusted tree'
        dir=${dir%/*}
    done
}
# Hold a shared lock from before mktemp through rename or the EXIT trap.
# A hook or an administration job can outlive the service that launched it.
use_tmp_dir() {
    exec {tmpfd}<"${1:-$TMP_DIR}"
    flock -s "$tmpfd"
}

unsafe_tree_entry() {
    find "$1" -xdev \( ! -uid "$EUID" -o -perm /022 -o \
        ! \( -type d -o \( -type f -links 1 \) \) \) -print -quit
}

# cleanup_work supplies a trusted VM or host directory and the mount list.
remove_idle_temp() {
    local entry=$1 owner=$2 unsafe parent errors rc=0
    local -a paths
    [[ ! -L $entry && ( -f $entry || -d $entry ) ]] || return 0
    [[ ! -e /proc/$owner ]] || return 0
    # Exclude mount points on the path and inside it, including bind mounts
    # on the same device that --one-file-system cannot detect.
    [[ $entry == "$root/"* && $mounts != *$'\n'"$entry/"* ]] || return 0
    parent=$entry
    while [[ $parent != "$root" ]]; do
        [[ $mounts != *$'\n'"$parent"$'\n'* ]] || return 0
        parent=${parent%/*}
    done
    unsafe=$(unsafe_tree_entry "$entry")
    [[ -z $unsafe ]] || return 0
    # Protect readers outside the locking protocol, including open files
    # anywhere below a work directory and processes using it as their cwd.
    mapfile -d '' -t paths < <(find "$entry" -xdev -print0)
    wait "$!"
    errors=$(fuser -s "${paths[@]}" 2>&1) || rc=$?
    (( rc != 0 )) || return 0
    # fuser also reports some errors as status 1. Only accept a quiet miss.
    [[ $rc == 1 && -z $errors ]] || { fail "cannot check active users of $entry: $errors"; return 1; }
    if [[ -d $entry ]]; then
        rm -rf --one-file-system -- "$entry"
    else
        rm -f -- "$entry"
    fi
}

cleanup_temp_files() {
    local prefix=$1.tmp entry suffix
    for entry in "$prefix".*; do
        [[ -f $entry && ! -L $entry ]] || continue
        suffix=${entry#"$prefix"}
        if [[ $suffix =~ ^\.([1-9][0-9]*)\.[a-zA-Z0-9]{6}$ ]]; then
            remove_idle_temp "$entry" "${BASH_REMATCH[1]}"
        fi
    done
}

cleanup_work() (
    local root=$1 kinds=$2 tmpfd entry name dir mounts rc=0 LC_ALL=C
    trusted_tree "$root/tmp" "$IDISP_HOME"
    exec {tmpfd}<"$root/tmp"
    flock -n -E 75 "$tmpfd" || rc=$?
    if (( rc == 75 )); then echo "idisp: $root/tmp busy, skipping cleanup"; exit 0; fi
    (( rc == 0 )) || exit "$rc"
    if [[ $root == "$DRIVER_DIR" ]]; then
        # DKMS installation holds the tmp lock. Boot and module writers hold
        # the driver lock, including while publishing a new seed.
        local driverfd
        exec {driverfd}<"$DRIVER_DIR"
        flock -n -E 75 "$driverfd" || rc=$?
        if (( rc == 75 )); then echo 'idisp: host driver busy, skipping cleanup'; exit 0; fi
        (( rc == 0 )) || exit "$rc"
        trusted_tree "$DRIVER_DIR/boot" "$IDISP_HOME"
    else
        trusted_tree "$STATE_DIR" "$IDISP_HOME"
    fi
    mounts=$(awk '{print $5}' /proc/self/mountinfo)
    [[ -n $mounts ]] || fail 'cannot determine mount points'
    mounts=$'\n'$mounts$'\n'
    shopt -s nullglob
    for entry in "$root/tmp"/*; do
        [[ -d $entry && ! -L $entry ]] || continue
        name=${entry##*/}
        if [[ $name =~ ^($kinds)\.([1-9][0-9]*)\.[a-zA-Z0-9]{8}$ ]]; then
            remove_idle_temp "$entry" "${BASH_REMATCH[2]}"
        fi
    done
    if [[ $root == "$DRIVER_DIR" ]]; then
        for dir in "$DRIVER_DIR"/boot/*; do
            [[ -d $dir && ! -L $dir && ${dir##*/} =~ ^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$ ]] || continue
            trusted_tree "$dir" "$IDISP_HOME"
            cleanup_temp_files "$dir/seed.conf"
        done
        exit 0
    fi
    cleanup_temp_files "$STATE_DIR/recovery-state.json"
    cleanup_temp_files "$STATE_DIR/auto-attempt.json"
    trusted_tree "$SNAP_DIR/attempt" "$IDISP_HOME"
    for dir in "$SNAP_DIR"/attempt/*; do
        [[ -d $dir && ! -L $dir && ${dir##*/} =~ ^[0-9]{19}-id[a-zA-Z0-9]{6}$ ]] || continue
        trusted_tree "$dir" "$IDISP_HOME"
        cleanup_temp_files "$dir/trigger.json"
    done
)

cleanup_temporary() {
    cleanup_work "$VM_DIR" 'hook|baseline|re-enroll'
    if [[ -d $DRIVER_DIR ]]; then cleanup_work "$DRIVER_DIR" 'boot|dkms|driver'; fi
}

# VM policy controls VM history only. The host keeps three records per kind.
# Writers publish by rename. The daemon serializes recovery attempts.
prune_records() (
    local kind=$1 keep dir entry name count=0
    case $kind in
        boot|dkms) dir=$DRIVER_DIR/snapshots/$kind; keep=3 ;;
        attempt|baseline|hook-*) dir=$SNAP_DIR/$kind; keep=$HISTORY_KEEP ;;
        *) fail 'invalid history category' ;;
    esac
    [[ $kind =~ ^[a-z-]+$ ]] || fail 'invalid history category'
    trusted_tree "$dir" "$IDISP_HOME"
    if [[ $kind == boot ]]; then keep=$((keep-1)); fi
    exec 8<"$dir"; flock 8
    local LC_ALL=C
    local -a records=("$dir"/*)
    local i
    for ((i=${#records[@]}-1; i>=0; --i)); do
        entry=${records[i]} name=${entry##*/}
        [[ $name =~ ^[0-9]{19}-[[:alnum:]]{8}$ && -d $entry && ! -L $entry ]] || continue
        (( ++count <= keep )) && continue
        rm -rf --one-file-system -- "$entry"
    done
)
archive_record() {
    local kind=$1 work=$2 tmp snapshots dir target
    case $kind in
        boot|dkms) tmp=$DRIVER_TMP; snapshots=$DRIVER_DIR/snapshots ;;
        baseline|hook-*) tmp=$TMP_DIR; snapshots=$SNAP_DIR ;;
        *) fail 'invalid record type' ;;
    esac
    [[ $kind =~ ^[a-z-]+$ && ${work%/*} == "$tmp" && ${work##*/} =~ ^[a-z-]+\.[1-9][0-9]*\.[a-zA-Z0-9]{8}$ && -d $work && ! -L $work ]] || fail 'invalid temporary record'
    trusted_tree "$tmp" "$IDISP_HOME"
    trusted_tree "$snapshots" "$IDISP_HOME"
    dir=$snapshots/$kind
    mkdir -m 700 -p -- "$dir"
    trusted_tree "$dir" "$dir"
    target=$dir/$(date +%s%N)-${work##*.}
    mv -T -- "$work" "$target"
    prune_records "$kind"
}
# Keep the active seed, native policy and module outside the history tree.
begin_boot() (
    local old work
    trusted_tree "$DRIVER_DIR/boot" "$IDISP_HOME"
    for old in "$DRIVER_DIR"/boot/*; do
        [[ $old != "$BOOT_STATE" && -d $old && ! -L $old &&
           ${old##*/} =~ ^[0-9a-f]{8}-([0-9a-f]{4}-){3}[0-9a-f]{12}$ ]] || continue
        work=$(mktemp -d "$DRIVER_TMP/boot.$$.XXXXXXXX")
        printf '%s\n' "${old##*/}" > "$work/boot-id"
        mv -T -- "$old" "$work/data"
        rm -rf --one-file-system -- "$work/data/dkms"
        archive_record boot "$work"
    done
    mkdir -p -m 700 "$BOOT_STATE"
    trusted_tree "$BOOT_STATE" "$IDISP_HOME"
)
dkms_candidate() {
    local running=$1 arch link active version installed file name built
    arch=$(uname -m)
    [[ $arch == x86_64 ]] || fail 'DKMS selection requires x86_64'
    dkms_roots
    # The active link identifies the version installed for this ABI. A built
    # object alone or an unrelated module found by modinfo is insufficient.
    link=$DKMS_ROOT/kernel-$running-$arch
    [[ -L $link ]] || fail "no active pve-idisp-guard DKMS install for $running"
    active=$(readlink -e "$link") || fail 'broken DKMS active link'
    version=${active#"$DKMS_ROOT/"}; version=${version%%/*}
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ &&
       $active == "$DKMS_ROOT/$version/$running/$arch" ]] || fail 'unexpected DKMS version or target kernel'
    trusted_tree "$active/module" "$DKMS_ROOT"
    installed=$(LC_ALL=C dkms status -m pve-idisp-guard -v "$version" -k "$running" -a "$arch") ||
        fail "cannot read DKMS status for $running"
    [[ $installed == "pve-idisp-guard/$version, $running, $arch: installed" ]] ||
        fail "DKMS does not report a clean installation for $running"
    file=$(modinfo -k "$running" -n "$MODULE") || fail "no installed $MODULE for $running"
    # kmod may print either spelling on merged-/usr systems. Only accept
    # the alias if both module trees resolve to the same directory.
    if [[ $file == /usr/lib/modules/* && /usr/lib/modules -ef "$MODULES_ROOT" ]]; then
        file=$MODULES_ROOT/${file#/usr/lib/modules/}
    fi
    name=${file##*/}
    case $name in
        "$MODULE.ko"|"$MODULE.ko.xz"|"$MODULE.ko.gz"|"$MODULE.ko.zst") ;;
        *) fail 'unexpected DKMS module filename' ;;
    esac
    [[ $file == "$MODULES_ROOT/$running/updates/dkms/$name" ||
       $file == "$MODULES_ROOT/$running/kernel/drivers/vfio/$name" ]] || fail 'unexpected DKMS install location'
    trusted_tree "${file%/*}" "$MODULES_ROOT"
    built=$active/module/$name
    root_file_ok "$file"; root_file_ok "$built"
    MODULE_HASH=$(sha256sum "$built" | cut -d' ' -f1)
    MODULE_FILE=$file RUNNING_KERNEL=$running MODULE_ORIGIN=dkms-installed
    artifact_ok
    [[ $(modinfo -F name "$MODULE_FILE") == "$MODULE" ]] || fail 'DKMS module name differs'
    [[ $(modinfo -F version "$MODULE_FILE") == "$version" ]] || fail "DKMS module version differs from $version"
    local parameters required
    parameters=$(modinfo -p "$MODULE_FILE")
    for required in mode confirm pin_value freq_value faulted snapshot_render_path; do
        grep -q "^$required:" <<< "$parameters" || fail "DKMS module missing parameter $required"
    done
}
boot_module() {
    local dir=$1 running=$2 record=$1/selected.json hash
    trusted_tree "$dir" "$IDISP_HOME"
    root_file_ok "$record"
    hash=$(jq -er --arg kernel "$running" --arg profile "$PROFILE" --arg boot "$BOOT_ID" '
        select(.kernel==$kernel and .profile==$profile and .boot==$boot) |
        .sha256 | select(type=="string" and test("^[0-9a-f]{64}$"))' "$record") ||
        fail 'invalid per-boot DKMS selection'
    [[ $hash =~ ^[0-9a-f]{64}$ ]] || fail 'invalid DKMS boot digest'
    MODULE_FILE=$dir/$MODULE.ko MODULE_ORIGIN=dkms-boot
    root_file_ok "$MODULE_FILE"
    [[ $(sha256sum "$MODULE_FILE" | cut -d' ' -f1) == "$hash" ]] || fail 'dkms-boot module hash mismatch'
    RUNNING_KERNEL=$running MODULE_HASH=$hash
}
kernel_resolve() {
    [[ $RUNNING_KERNEL =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-pve$ ]] || fail 'unsupported kernel release format'
    if [[ -e $BOOT_STATE/dkms || -L $BOOT_STATE/dkms ]]; then
        boot_module "$BOOT_STATE/dkms" "$RUNNING_KERNEL"
    else
        dkms_candidate "$RUNNING_KERNEL"
    fi
}
# Prepare, pre-start and driver-update stage verified bytes under the host lock.
stage_dkms_module() {
    local work=$1 hash
    install -m 0600 "$MODULE_FILE" "$work/source"
    [[ $(sha256sum "$work/source" | cut -d' ' -f1) == "$MODULE_HASH" ]] || fail 'DKMS module changed during selection'
    case $MODULE_FILE in
        *.ko) mv "$work/source" "$work/$MODULE.ko" ;;
        *.ko.xz) xz -dc < "$work/source" > "$work/$MODULE.ko" ;;
        *.ko.gz) gzip -dc < "$work/source" > "$work/$MODULE.ko" ;;
        *.ko.zst) zstd -dc < "$work/source" > "$work/$MODULE.ko" ;;
        *) fail 'unsupported module compression' ;;
    esac
    rm -f -- "$work/source"
    hash=$(sha256sum "$work/$MODULE.ko" | cut -d' ' -f1)
    MODULE_FILE=$work/$MODULE.ko MODULE_HASH=$hash
    artifact_ok
    jq -n --arg kernel "$RUNNING_KERNEL" --arg profile "$PROFILE" --arg boot "$BOOT_ID" --arg hash "$hash" \
        '{kernel:$kernel,profile:$profile,boot:$boot,sha256:$hash}' > "$work/selected.json"
}
cache_dkms_module() (
    local work
    begin_boot
    work=$(mktemp -d "$DRIVER_TMP/dkms.$$.XXXXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    stage_dkms_module "$work"
    mv -T "$work" "$BOOT_STATE/dkms"
    trap - EXIT
    printf 'idisp: selected DKMS module for %s, boot-local SHA256 %s\n' "$RUNNING_KERNEL" "$MODULE_HASH"
)
owner() { local p=/sys/bus/pci/devices/$1/driver; if [[ -L $p ]]; then basename "$(readlink -f "$p")"; else printf 'none\n'; fi; }
stopped() { [[ $("$CTL" identity "$PID_FILE") == '0 0' ]] || fail 'VM process is still present'; }
kernel_ok() {
    if [[ ! $RUNNING_KERNEL =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-pve$ || $(uname -r) != "$RUNNING_KERNEL" ]]; then
        fail 'invalid or changed PVE kernel release'; return 1
    fi
    local taint; taint=$(cat /proc/sys/kernel/tainted) || return 1
    [[ $taint =~ ^[0-9]+$ ]] || return 1
    (( (taint & 128) == 0 )) || fail 'kernel Oops detected; device operations refused'
}
artifact_ok() {
    [[ $(sha256sum "$MODULE_FILE" | cut -d' ' -f1) == "$MODULE_HASH" ]] || fail 'module artifact changed'
    [[ $(modinfo -F vermagic "$MODULE_FILE") == "$RUNNING_KERNEL "* ]] || fail 'module vermagic differs'
    modinfo -p "$MODULE_FILE" | grep '^snapshot_sample:' >/dev/null || fail 'single-module snapshot interface required'
}
pci_id() {
    local path=/sys/bus/pci/devices/$1 vendor device
    read -r vendor < "$path/vendor" && read -r device < "$path/device" || return 1
    [[ $vendor =~ ^0x[0-9a-f]{4}$ && $device =~ ^0x[0-9a-f]{4}$ ]] || return 1
    printf '%s:%s\n' "${vendor#0x}" "${device#0x}"
}
hda_group() {
    find -L /sys/bus/pci/devices/"$HDA_BDF"/iommu_group/devices -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort
}
profile_ok() {
    [[ $(pci_id "$GPU_BDF") == "$GPU_ID" ]] || { fail 'GPU PCI ID differs'; return 1; }
    [[ $(pci_id "$HDA_BDF") == "$HDA_ID" ]] || { fail 'HDA PCI ID differs'; return 1; }
    local group
    group=$(hda_group) || return 1
    [[ $group == "$HDA_GROUP" ]] || fail 'unexpected HDA IOMMU group'
}
native_owners() {
    local i
    for i in "${!DEVICES[@]}"; do [[ $(owner "${DEVICES[i]}") == "${NATIVE[i]}" ]] || return 1; done
}
# Host preflight runs before enrollment, with no module, lock files or VM config.
hardware_check() (
    local pci=/sys/bus/pci/devices failures=0 native=1 gpu hda group i driver methods
    local response detail render connector name state active=0
    report() {
        printf '%-4s %s\n' "$1" "$2"
        if [[ $1 == FAIL ]]; then (( ++failures )); fi
    }
    expect() {
        if [[ $2 == "$3" ]]; then report PASS "$1 $2"
        else report FAIL "$1 ${2:-missing} (expected $3)"; fi
    }
    printf 'Profile %s\n' "$PROFILE"
    if kernel_ok; then report PASS "Kernel $RUNNING_KERNEL"
    else report FAIL "Kernel $RUNNING_KERNEL (requires a healthy PVE kernel)"; native=0; fi
    gpu=$(pci_id "$GPU_BDF" 2>/dev/null) || gpu=
    hda=$(pci_id "$HDA_BDF" 2>/dev/null) || hda=
    expect "GPU $GPU_BDF" "$gpu" "$GPU_ID"
    expect "HDA $HDA_BDF" "$hda" "$HDA_ID"
    group=$(hda_group 2>/dev/null) || group=
    expect 'HDA IOMMU group' "${group//$'\n'/ }" "${HDA_GROUP//$'\n'/ }"
    for i in "${!DEVICES[@]}"; do
        driver=$(owner "${DEVICES[i]}") || driver=unknown
        expect "Driver ${DEVICES[i]}" "$driver" "${NATIVE[i]}"
        [[ $driver == "${NATIVE[i]}" ]] || native=0
    done

    if methods=$(cat "$pci/$GPU_BDF/reset_method" 2>/dev/null) && [[ -n $methods ]]; then
        report PASS "GPU reset methods $methods"
    else
        report FAIL 'GPU needs an enabled PCI reset method'
    fi
    # Linux omits reset_method for controllers without function reset support.
    if [[ ! -d $pci/$HDA_BDF ]]; then
        report SKIP 'HDA reset methods (device missing)'
    elif [[ ! -e $pci/$HDA_BDF/reset_method && ! -e $pci/$HDA_BDF/reset ]]; then
        report PASS 'HDA has no PCI reset method'
    elif methods=$(cat "$pci/$HDA_BDF/reset_method" 2>/dev/null); then
        if [[ -n $methods ]]; then report FAIL "HDA reset methods $methods (expected none)"
        else report PASS 'HDA has no enabled PCI reset method'; fi
    else
        report FAIL 'Cannot determine HDA reset methods'
    fi

    if [[ $gpu != "$GPU_ID" || $hda != "$HDA_ID" || $native != 1 ]]; then
        report SKIP 'Codec and displays require a healthy kernel and matching devices on native drivers'
    else
        if response=$(codec) && detail=$(jq -er '.[0] | .device + " " + .vendor_response' <<< "$response"); then
            report PASS "Display codec D2 $detail"
        else
            report FAIL "Display codec D2 ${response:-unavailable} (expected 0x8086281c)"
        fi
        if render=$(snapshot_render 2>/dev/null); then report PASS "Render node $render"
        else report FAIL 'Native GPU render node missing'; fi
        for connector in "$pci/$GPU_BDF"/drm/card[0-9]*/card*-*; do
            [[ -d $connector ]] || continue
            name=${connector##*/}
            if ! state=$(cat "$connector/enabled" 2>/dev/null); then
                report FAIL "Cannot read $name/enabled"
            elif [[ $state == enabled ]]; then
                (( ++active ))
                if [[ $name =~ ^card[0-9]+-(HDMI-A|DP)-[0-9]+$ ]]; then report PASS "Enabled $name"
                else report FAIL "Enabled $name (expected independent HDMI or DP)"; fi
            elif [[ $state != disabled ]]; then
                report FAIL "Unknown $name/enabled state"
            fi
        done
        if (( !active )); then report FAIL 'Light an external display for the initial snapshot'; fi
    fi
    printf 'Host preflight failures: %d. Pipe routing, link features and guest resets still require verification.\n' "$failures"
    (( failures == 0 ))
)
# Keep the same active PCI rows for the API, the on-disk baseline and the
# pre-start hook. Never interpret devices inside snapshots as live devices.
pci_rows() {
    LC_ALL=C awk '
        /^\[/ { history = 1 }
        !history && /^[[:space:]]*hostpci/ {
            if ($0 !~ /^hostpci(0|[1-9][0-9]*):/) exit 1
            key = substr($0, 1, index($0, ":") - 1)
            sub(/^[^:]+:[[:space:]]*/, "")
            if (seen[key]++ || !length || /[[:space:]]/) exit 1
            print key, $0
        }
    ' "$1" | LC_ALL=C sort
}
api_pci_rows() {
    jq -er 'to_entries[] | select(.key | startswith("hostpci")) |
        if (.key | test("^hostpci(0|[1-9][0-9]*)$")) and
           (.value | type == "string" and test("^[^[:space:]]+$"))
        then .key + " " + .value else error("invalid PCI configuration") end' <<< "$1" | LC_ALL=C sort
}
# Ask PVE to validate the mapping against this node. Multiple alternatives
# cannot be pinned before PVE chooses a free device, so refuse them.
pci_mapping() {
    perl -MPVE::Mapping::PCI -e '
        my $id = shift;
        my $devices = PVE::Mapping::PCI::find_on_current_node($id);
        die "expected one local PCI mapping for $id\n" unless $devices && @$devices == 1;
        my $cfg = PVE::Mapping::PCI::config();
        PVE::Mapping::PCI::assert_valid($id, $devices->[0], $cfg->{ids}->{$id});
        print $devices->[0]->{path}, "\n";
    ' -- "$1"
}
pci_target() {
    local value=$1 item key target= mapping=
    local -a fields
    local -A seen=()
    [[ $value != ,* && $value != *, && $value != *,,* ]] || return 1
    IFS=, read -ra fields <<< "$value"
    for item in "${fields[@]}"; do
        if [[ $item != *=* ]]; then item=host=$item; fi
        key=${item%%=*}
        [[ $key =~ ^[a-z][a-z0-9_-]*$ && -n ${item#*=} ]] || return 1
        [[ ! ${seen[$key]+set} ]] || return 1
        seen[$key]=1
        case $key in
            host) target=${item#*=} ;;
            mapping) mapping=${item#*=} ;;
        esac
    done
    if [[ -n $mapping ]]; then
        [[ -z $target && $mapping =~ ^[a-zA-Z][a-zA-Z0-9_.-]*$ ]] || return 1
        target=$(pci_mapping "$mapping") || return 1
    fi
    [[ -n $target && $target != ';'* && $target != *';' && $target != *';;'* &&
       $target != *[[:space:]]* ]] || return 1
    printf '%s\n' "${target,,}"
}
pci_group_number() {
    local group
    group=$(readlink -e "/sys/bus/pci/devices/$1/iommu_group") || return 1
    [[ -d $group && ${group##*/} =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "${group##*/}"
}
# Persist the resolved addresses and PCI IDs, never boot-specific group numbers.
# The two protected rows come first, regardless of hostpci index or file order.
pci_inventory() (
    local rows=$1 mode=$2 key value target addr path bdf id group gpu_group hda_group gpu= hda=
    local -A seen=()
    local -a addresses paths extras=()
    gpu_group=$(pci_group_number "$GPU_BDF") && hda_group=$(pci_group_number "$HDA_BDF") ||
        { fail 'cannot resolve protected PCI groups'; exit 1; }
    while read -r key value; do
        target=$(pci_target "$value") || { fail "$key must specify an unambiguous PCI target"; exit 1; }
        IFS=';' read -ra addresses <<< "$target"
        for addr in "${addresses[@]}"; do
            [[ $addr =~ ^([0-9a-f]{4}:)?[0-9a-f]{2}:[01][0-9a-f](\.[0-7])?$ ]] ||
                { fail "$key must specify a valid PCI address"; exit 1; }
            [[ $addr == *:*:* ]] || addr=0000:$addr
            if [[ $addr == *.* ]]; then
                paths=("/sys/bus/pci/devices/$addr")
            else
                paths=(/sys/bus/pci/devices/"$addr".[0-7])
            fi
            (( ${#paths[@]} )) || { fail "no devices for $key $addr"; exit 1; }
            for path in "${paths[@]}"; do
                bdf=${path##*/}
                [[ $bdf =~ \.[0-7]$ ]] || { fail "no devices for $key $addr"; exit 1; }
                [[ ! ${seen[$bdf]+set} ]] || { fail "$key duplicates PCI device $bdf"; exit 1; }
                seen[$bdf]=1
                if [[ $bdf == "$GPU_BDF" || $bdf == "$HDA_BDF" ]]; then
                    [[ $target != *';'* && $addr == *.* && ,$value, != *,mdev=* ]] ||
                        { fail "$key must specify one protected PCI function"; exit 1; }
                    [[ $mode == activate || ,$value, == *,driver=keep,* ]] ||
                        { fail "$key must retain driver=keep"; exit 1; }
                fi
                id=$(pci_id "$bdf") && group=$(pci_group_number "$bdf") ||
                    { fail "cannot identify $key $bdf or its IOMMU group"; exit 1; }
                case $bdf in
                    "$GPU_BDF") [[ $id == "$GPU_ID" ]] || { fail 'GPU PCI ID differs'; exit 1; }
                        gpu="$key $bdf $id" ;;
                    "$HDA_BDF") [[ $id == "$HDA_ID" ]] || { fail 'HDA PCI ID differs'; exit 1; }
                        hda="$key $bdf $id" ;;
                    *)
                        if [[ $group == "$gpu_group" || $group == "$hda_group" ||
                              $'\n'$HDA_GROUP$'\n' == *$'\n'"$bdf"$'\n'* ]]; then
                            fail "$key $bdf conflicts with protected PCI devices (IOMMU group $group)"
                            exit 1
                        fi
                        extras+=("$key $bdf $id") ;;
                esac
                if [[ $mode == review ]]; then printf '%s %s %s IOMMU group %s\n' "$key" "$bdf" "$id" "$group" >&2; fi
            done
        done
    done <<< "$rows"
    [[ -n $gpu && -n $hda ]] || { fail "VM must specify both $GPU_BDF and $HDA_BDF"; exit 1; }
    printf '%s\n' "$gpu" "$hda" "${extras[@]}"
)
# Before the first inventory existed, activate required explicit full BDFs.
# Recover those roles from the old file without probing removed peripherals.
pci_baseline_roles() {
    local old=$1 inventory=$2
    if [[ -e $inventory || -L $inventory ]]; then
        [[ -s $inventory && ! -L $inventory ]] || return 1
        head -n 2 "$inventory"
    else
        pci_rows "$old" | awk -v gpu="$GPU_BDF" -v hda="$HDA_BDF" -v gid="$GPU_ID" -v hid="$HDA_ID" '
            { split($2, field, ",") }
            field[1] == gpu { g=$1; ng++ }
            field[1] == hda { h=$1; nh++ }
            END { if (ng!=1 || nh!=1) exit 1; print g, gpu, gid; print h, hda, hid }
        '
    fi
}
verify_pci_start() {
    local rows actual expected file=$STATE_DIR/expected-pci
    rows=$(pci_rows "$VM_CONFIG") || { fail 'cannot read active PCI configuration'; return 1; }
    actual=$(pci_inventory "$rows" start) || return 1
    if [[ -e $file || -L $file ]]; then
        [[ -s $file && ! -L $file ]] || { fail 'invalid PCI inventory'; return 1; }
        expected=$(cat "$file") || return 1
    else
        expected=$(pci_baseline_roles "$STATE_DIR/expected-vm.conf" "$file") || return 1
    fi
    [[ $actual == "$expected" ]] || fail "PCI identity changed or unrecorded; review with idisp-ctl re-enroll $VMID"
}
# Compare active PVE keys independent of order. Keep snapshot sections opaque.
vm_config_matches() {
    local old=$1 new=$2 policy=$3
    [[ -s $old && -s $new ]] || return 1
    LC_ALL=C awk -v policy="$policy" -v gpu="${4:-}" -v hda="${5:-}" '
        # Only these complete keys may also appear in a pending update.
        # PVE still validates resource limits and guest configuration.
        function flexible(k) {
            return (k ~ /^(name|description|tags|protection|agent|keyboard|tablet|localtime|startdate)$/ ||
                    k ~ /^(onboot|startup|autostart|migrate_speed|migrate_downtime|vmstatestorage)$/ ||
                    k ~ /^(cores|sockets|smp|vcpus|affinity|cpulimit|cpuunits)$/ ||
                    k ~ /^(memory|balloon|shares|allow-ksm)$/)
        }
        # Keep volume identity, I/O options, creation-qemu and guest UID.
        # Strip only PVE bookkeeping fields, rejecting duplicate properties.
        function stable_options(k, value,    fields,n,i,p,option,out,used) {
            n = split(value, fields, ",")
            for (i = 1; i <= n; i++) {
                p = fields[i]
                if (!length(p)) exit 1
                if (k == "meta" || i > 1) {
                    option = p
                    sub(/=.*/, "", option)
                    if (used[option]++) exit 1
                    if (k == "meta") {
                        if (p ~ /^(ctime|rtime)=[0-9]+$/) continue
                    } else if (p ~ /^(backup|replicate)=[01]$/ ||
                               p ~ /^size=[0-9]+(\.[0-9]+)?[KMGT]?$/) continue
                }
                out = out "," p
            }
            return out
        }
        # CPU and memory hotplug change topology. The remaining switches
        # only control whether PVE may hotplug an independently checked device.
        function hotplug_shape(value,    parts,n,i,enabled) {
            if (value == "0" || value == "1") return ""
            n = split(value, parts, ",")
            for (i = 1; i <= n; i++) {
                if (parts[i] !~ /^(network|disk|usb|cloudinit|cpu|memory)$/ || enabled[parts[i]]++) exit 1
            }
            return (enabled["cpu"] ? "cpu" : "") (enabled["memory"] ? "memory" : "")
        }
        # Device definitions can follow boot. Normalize only after both files
        # have been read, keeping the order of all unchanged devices.
        function boot_order(f,    list, devices, n, i, dev, result) {
            list = boot[f]
            if (list !~ /^boot:[[:space:]]*order=[a-zA-Z0-9]+(;[a-zA-Z0-9]+)*$/)
                return list
            sub(/^boot:[[:space:]]*order=/, "", list)
            n = split(list, devices, ";")
            for (i = 1; i <= n; i++) {
                dev = devices[i]
                if (cdrom[f,dev] && !seen[3-f,dev]) continue
                result = result ";" dev
            }
            return result
        }
        FNR == 1 { file++; history = pending = 0 }
        toupper($0) ~ /^\[PENDING\]/ {
            if ($0 != "[PENDING]" || policy != "runtime" || file != 2 || history || pending_seen++) exit 1
            pending = 1; next
        }
        /^\[/ { history = 1; pending = 0 }
        history { snapshots[file] = snapshots[file] $0 "\n"; next }
        # PVE serializes a pending description as one or more comment
        # lines, including a single "#" when clearing it.
        /^#/ {
            if (pending && !pending_description++) {
                if (changed["description"]++) exit 1
                pending_fields++
            }
            next
        }
        /^[[:space:]]*$/ { next }
        !/^[a-zA-Z0-9_-]+:/ { exit 1 }
        {
            key = substr($0, 1, index($0, ":") - 1)
            value = substr($0, index($0, ":") + 1)
            sub(/^[[:space:]]*/, "", value)
            if (pending) {
                if (!length(value) || changed[key]++) exit 1
                if (key == "delete") {
                    n = split(value, removed, ",")
                    for (i = 1; i <= n; i++)
                        if (!flexible(removed[i]) || changed[removed[i]]++) exit 1
                } else if (!flexible(key)) exit 1
                pending_fields++
                next
            }
            if (seen[file,key]++) exit 1
            if (key ~ /^(hostpci[0-9]+|args|hookscript|bios|machine)$/) {
                if ($0 ~ /:[[:space:]]*$/) exit 1
                if (key ~ /^hostpci/) {
                    pci_count[file]++
                    # Only an explicit review with verified roles can change peripherals.
                    if (policy == "review" && gpu && hda && key != gpu && key != hda) next
                }
            } else {
                if (policy == "review") next
                if (flexible(key) || key ~ /^unused[0-9]+$/) next
                if (key == "boot") { boot[file] = $0; next }
                if (key ~ /^(ide|sata|scsi)[0-9]+$/ && /,media=cdrom(,|$)/) {
                    cdrom[file,key] = 1
                    next
                }
                if (key == "hotplug" || key == "meta" || key ~ /^(ide|sata|scsi|virtio)[0-9]+$/) {
                    if (!length(value)) exit 1
                    normalized = (key == "hotplug" ? hotplug_shape(value) : stable_options(key, value))
                    if (!length(normalized)) next
                    $0 = key ":" normalized
                }
            }
            if (file == 1) expected[key] = $0
            else {
                if (!(key in expected) || expected[key] != $0) exit 1
                delete expected[key]
            }
        }
        END {
            if (pending_seen && !pending_fields) exit 1
            if (file != 2 || length(expected) || snapshots[1] != snapshots[2]) exit 1
            if (boot[1] != boot[2] && boot_order(1) != boot_order(2)) exit 1
            if (pci_count[1] < 2 || pci_count[2] < 2) exit 1
            if (gpu && hda && (!seen[1,gpu] || !seen[1,hda])) exit 1
            split("args hookscript", required)
            for (i in required) if (!seen[1,required[i]]) exit 1
        }
    ' "$old" "$new"
}

# Run in a subshell so the cleanup trap and lock are local to this operation.
re_enroll() (
    set -e
    local baseline=$STATE_DIR/expected-vm.conf inventory=$STATE_DIR/expected-pci work answer
    local rows roles devices gpu_key hda_key current driverfd had_inventory=0
    [[ -s $baseline && ! -L $baseline ]] || fail 'missing or invalid VM baseline'
    exec 9>"$STATE_DIR/re-enroll.lock"
    flock -n 9 || fail 'another re-enrollment is running'
    stopped
    work=$(mktemp -d "$TMP_DIR/re-enroll.$$.XXXXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    cp "$baseline" "$work/previous"
    cp "$VM_CONFIG" "$work/candidate"
    diff -u --label enrolled --label current "$work/previous" "$work/candidate" ||
        [[ $? == 1 ]] || fail 'cannot compare VM configurations'
    profile_ok
    if [[ -e $inventory || -L $inventory ]]; then
        root_file_ok "$inventory"
        cp "$inventory" "$work/old-pci"
        had_inventory=1
    fi
    roles=$(pci_baseline_roles "$work/previous" "$work/old-pci") || fail 'cannot identify enrolled PCI pair'
    rows=$(pci_rows "$work/candidate") || fail 'invalid PCI configuration'
    devices=$(pci_inventory "$rows" review)
    [[ $(head -n 2 <<< "$devices") == "$roles" ]] || fail 'protected GPU or HDA slot changed'
    read -r gpu_key _ <<< "$roles"
    read -r hda_key _ <<< "${roles#*$'\n'}"
    vm_config_matches "$work/previous" "$work/candidate" review "$gpu_key" "$hda_key" ||
        fail 'protected fields, snapshots, pending changes or invalid configuration; refusing update'
    printf '%s\n' "$devices" > "$work/pci"
    if (( !had_inventory )); then printf '%s\n' "$roles" > "$work/old-pci"; fi
    if diff -u --label enrolled-pci --label current-pci "$work/old-pci" "$work/pci"; then
        if cmp -s "$work/previous" "$work/candidate"; then echo 'VM baseline already current'; exit 0; fi
    else
        [[ $? == 1 ]] || fail 'cannot compare PCI inventories'
    fi
    read -r -p "Update VM $VMID baseline? Type yes: " answer
    [[ $answer == yes ]] || fail 'cancelled'
    driver_lock -n
    stopped
    profile_ok
    current=$(pci_inventory "$rows" confirm)
    [[ $current == "$devices" ]] || fail 'PCI devices changed during review'
    if (( had_inventory )); then
        cmp -s "$work/old-pci" "$inventory" || fail 'PCI inventory changed during review'
    else
        [[ ! -e $inventory && ! -L $inventory ]] || fail 'PCI inventory appeared during review'
    fi
    cmp -s "$work/previous" "$baseline" && cmp -s "$work/candidate" "$VM_CONFIG" ||
        fail 'configuration changed during review'
    local backup
    backup=$(mktemp -d "$TMP_DIR/baseline.$$.XXXXXXXX")
    cp "$work/previous" "$backup/expected-vm.conf"
    cp "$work/old-pci" "$backup/expected-pci"
    archive_record baseline "$backup"
    chmod 600 "$work/candidate"
    mv -T "$work/pci" "$inventory"
    mv -T "$work/candidate" "$baseline"
    printf 'VM %s baseline updated.\n' "$VMID"
)

pve_reboot_pending() { [[ -e /run/qemu-server/$VMID.reboot ]]; }
update_complete() {
    [[ ! -e $BOOT_STATE/update-incomplete && ! -L $BOOT_STATE/update-incomplete ]] ||
        fail 'driver update incomplete, keep passthrough VMs stopped and verify the loaded module before retrying'
}
guard() {
    local p=/sys/module/$MODULE/parameters
    update_complete
    kernel_ok; profile_ok; artifact_ok
    if [[ -d /sys/module/$MODULE || -e $BOOT_STATE/owner ]]; then
        [[ $(cat "$p/mode") == guard ]] || fail 'loaded module is not the enrolled guard interface'
        [[ $(cat "$p/faulted") == N ]] || fail 'private driver fault latch set or unreadable'
    fi
    if ! cmp -s "$VM_CONFIG" "$STATE_DIR/expected-vm.conf"; then
        vm_config_matches "$STATE_DIR/expected-vm.conf" "$VM_CONFIG" runtime ||
            fail "VM configuration changed; review with idisp-ctl re-enroll $CONFIG"
    fi
    # qm reboot creates this marker before asking the guest to shut down.
    # Keep observing the guest, but never race qmeventd for the next start.
    if [[ ${1:-} != watch ]] && pve_reboot_pending; then
        printf 'idisp: PVE owns an explicit reboot request\n' >&2
        return 75
    fi
}
pair_available() {
    [[ ! -e $BOOT_STATE/owner && ! -L $BOOT_STATE/owner ]] || fail 'PCI pair still assigned to a VM'
}
pair_owned() {
    root_file_ok "$BOOT_STATE/owner" || return 1
    [[ $(cat "$BOOT_STATE/owner") == "$VMID" ]] || fail "PCI pair not assigned to VM $VMID"
}
release_allowed() {
    # PVE can run post-stop while the last VFIO close is still in progress.
    # Wait only for a pending close, never retry a fault or unreadable state.
    local p=/sys/module/$MODULE/parameters device opens closes tries=40
    [[ $(cat "$p/mode") == guard ]] || return 1
    for device in gpu hda; do
        opens=$(cat "$p/${device}_opens") || return 1
        [[ $opens =~ ^[0-9]+$ ]] || return 1
        while :; do
            closes=$(cat "$p/${device}_closes") || return 1
            [[ $opens == "$closes" ]] && break
            [[ $closes =~ ^[0-9]+$ && $(cat "$p/faulted") == N ]] || return 1
            (( 10#$opens == 10#$closes + 1 && tries-- > 0 )) || return 1
            sleep 0.05 || return 1
            [[ $(cat "$p/${device}_opens") == "$opens" ]] || return 1
        done
        # Zero opens is valid for a pre-start rollback before QEMU took the pair.
        if [[ $device == gpu && $opens != 0 ]]; then
            [[ $(cat "$p/last_result") == 0 ]] || return 1
        fi
    done
    [[ $(cat "$p/faulted") == N ]]
}
live() {
    guard "${1:-}"
    pair_owned
    [[ $(owner "$GPU_BDF") == "$DRIVER" && $(owner "$HDA_BDF") == "$DRIVER" ]] || fail 'VM does not own the enrolled pair'
}
native_idle() {
    [[ $(owner "$GPU_BDF") == i915 ]] || fail 'native i915 required'
    local -a reports; mapfile -t reports < <(find -L /sys/kernel/debug/dri -name i915_engine_info -print | while read -r p; do readlink -f "$p"; done | sort -u)
    [[ ${#reports[@]} == 1 ]] || fail 'expected one native engine report'
    local text; text=$(timeout 8 cat "${reports[0]}")
    [[ $(printf '%s\n' "$text" | awk '/MMIO base:/ {$3=tolower($3); sub(/^0x0+/, "0x", $3); print $3}') == $'0x2000\n0x22000\n0x1c0000\n0x1d0000\n0x1c8000' ]] || fail 'engine register map differs'
    [[ $(printf '%s\n' "$text" | awk '/^Idle\?/ {print $2}') == $'yes\nyes\nyes\nyes\nyes' ]] || fail 'native GPU engines busy'
    printf '%s\n' "$text"
}
codec() { timeout 18 "$CTL" codec "$HDA_BDF"; }
codec_wait() {
    local response attempt
    for attempt in {1..12}; do
        if response=$(codec); then printf '%s\n' "$response"; return 0; fi
        printf 'idisp: native codec probe not ready, attempt %s\n' "$attempt" >&2
        sleep 1
    done
    printf '%s\n' "$response"
    return 1
}
kernel_log_tail() {
    dmesg | tail -c 262144 > "$1"
}
snapshot() {
    local dest=$1 d p
    [[ ${dest%/*} == "$SNAP_DIR/attempt" && ${dest##*/} =~ ^[0-9]{19}-[a-zA-Z0-9]{8}$ && ! -L $dest ]] || fail 'invalid evidence path'
    mkdir -m 700 -p "$dest"
    printf '%s\n' "$BOOT_ID" > "$dest/boot-id"
    kernel_log_tail "$dest/dmesg.txt"
    cp "$VM_CONFIG" "$dest/vm.conf"
    mkdir -m 700 -p "$dest/parameters"
    for p in /sys/module/"$MODULE"/parameters/*; do [[ ${p##*/} == exercise ]] || cat "$p" > "$dest/parameters/${p##*/}"; done
    for d in "${DEVICES[@]}"; do printf '%s %s\n' "$d" "$(owner "$d")"; done > "$dest/owners.txt"
}
health() {
    local dest=$1
    guard
    [[ $(cat "$dest/boot-id") == "$BOOT_ID" ]] || fail 'cannot verify host boot ID'
    stopped; native_owners || fail 'native owners not restored'
    native_idle > "$dest/native-engines.txt"
    codec > "$dest/native-codecs.json"
}
capture_native_policy() {
    local d name
    mkdir -m 700 -p "$BOOT_STATE/native"
    for d in "${DEVICES[@]}"; do
        mkdir -m 700 -p "$BOOT_STATE/native/$d"
        for name in driver_override reset_method power/control; do
            [[ -f /sys/bus/pci/devices/$d/$name ]] || continue
            cat "/sys/bus/pci/devices/$d/$name" > "$BOOT_STATE/native/$d/${name//\//-}"
        done
    done
}
snapshot_render() {
    local render
    if render=$(readlink -f /dev/dri/by-path/pci-"$GPU_BDF"-render) && [[ -c $render ]]; then
        printf '%s\n' "$render"
    else
        fail 'native render node missing'
    fi
}
prepare_boot() (
    if [[ -e $BOOT_STATE/seed.conf || -L $BOOT_STATE/seed.conf ]]; then
        root_file_ok "$BOOT_STATE/seed.conf"
        return
    fi
    kernel_ok; profile_ok; artifact_ok; stopped; native_owners || fail 'clean native state required for boot enrollment'
    [[ ! -d /sys/module/$MODULE ]] || fail "missing $BOOT_STATE/seed.conf with driver loaded, run idisp-ctl driver-update --force"
    local render
    render=$(snapshot_render)
    begin_boot
    capture_boot_state "$BOOT_STATE" "/sys/module/$MODULE" "$render"
)
# Both first enrollment and a forced host update sample the native devices.
# During an update all new state stays in the staging directory until verified.
capture_boot_state() (
    local BOOT_STATE=$1 sys=$2 render=$3 loaded=0 seed_tmp
    local p=$sys/parameters
    trap 'if (( loaded )) && [[ -d $sys ]]; then unload_snapshot "$sys"; fi' EXIT
    kernel_log_tail "$BOOT_STATE/earliest-dmesg.txt"
    codec > "$BOOT_STATE/codec-before.json"
    native_idle > "$BOOT_STATE/native-engines.txt"
    capture_native_policy
    [[ ! -e $sys ]] || fail 'private module already loaded; seed capture requires an unloaded instance'
    artifact_ok
    modprobe vfio
    insmod "$MODULE_FILE" confirm=0x51c846a6 mode=snapshot snapshot_sample=1 "snapshot_render_path=$render"
    loaded=1
    mkdir -m 700 -p "$BOOT_STATE/snapshot-parameters"
    local parameter
    for parameter in "$p"/snapshot_* "$p"/mode; do
        cat "$parameter" > "$BOOT_STATE/snapshot-parameters/${parameter##*/}"
    done
    if [[ $(cat "$p/mode") != snapshot || $(cat "$p/snapshot_last_result") != 0 || $(cat "$p/snapshot_samples") != 3 || $(cat "$p/snapshot_frames_advanced") != 2 ||
          $(cat "$p/snapshot_locks_acquired") != "$(cat "$p/snapshot_locks_released")" || $(cat "$p/snapshot_all_locks_released") != Y ||
          $(cat "$p/snapshot_codec_pm_put") != Y || $(cat "$p/snapshot_gpu_pm_put") != Y || $(cat "$p/snapshot_mode_config_released") != Y ]]; then
        fail 'native seed capture refused'
    fi
    local pin freq; pin=$(cat "$p/snapshot_seed_pin"); freq=$(cat "$p/snapshot_seed_freq")
    (( (pin & 0x80000000) && !(pin & ~0xb01ff1ff) && freq == 0x8010 )) || fail 'invalid native seed'
    seed_tmp=$(mktemp "$BOOT_STATE/seed.conf.tmp.$$.XXXXXX")
    printf 'PIN_VALUE=%s\nFREQ_VALUE=%s\n' "$pin" "$freq" > "$seed_tmp"
    loaded=0
    unload_snapshot "$sys"
    codec > "$BOOT_STATE/codec-after.json"
    mv -T "$seed_tmp" "$BOOT_STATE/seed.conf"
)
module_unreferenced() {
    local sys=$1 holders
    [[ $(cat "$sys/refcnt") == 0 ]] || fail 'private module still referenced'
    holders=$(find "$sys/holders" -mindepth 1 -maxdepth 1 -print -quit)
    [[ -z $holders ]] || fail 'private module has holders'
}
unload_snapshot() {
    # Snapshot mode never registers a PCI driver.
    [[ $(cat "$1/parameters/mode") == snapshot ]] || fail 'expected snapshot module'
    module_unreferenced "$1"
    rmmod "$MODULE"
}
module_unused() {
    local sys=${1:-/sys/module/$MODULE} pci=${2:-/sys/bus/pci/drivers/$DRIVER} bound
    module_unreferenced "$sys"
    bound=$(find "$pci" -mindepth 1 -maxdepth 1 -regextype posix-extended -regex '.*/[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]' -print -quit)
    [[ -z $bound ]] || fail 'private PCI devices still bound'
}
read_seed() {
    [[ -e $BOOT_STATE/seed.conf || -L $BOOT_STATE/seed.conf ]] ||
        fail "missing $BOOT_STATE/seed.conf, run idisp-ctl driver-update --force"
    root_file_ok "$BOOT_STATE/seed.conf"
    pin=$(sed -n 's/^PIN_VALUE=//p' "$BOOT_STATE/seed.conf"); freq=$(sed -n 's/^FREQ_VALUE=//p' "$BOOT_STATE/seed.conf")
    [[ $pin =~ ^[1-9][0-9]{0,9}$ && $freq == 32784 ]] || fail "invalid $BOOT_STATE/seed.conf, run idisp-ctl driver-update --force"
    (( (pin & 0x80000000) && !(pin & ~0xb01ff1ff) )) || fail "invalid seed pin in $BOOT_STATE/seed.conf, run idisp-ctl driver-update --force"
}
load_module() {
    artifact_ok
    local pin freq sys=${1:-/sys/module/$MODULE}
    read_seed
    modprobe vfio
    insmod "$MODULE_FILE" confirm=0x51c846a6 mode=guard "pin_value=$pin" "freq_value=$freq"
    [[ $(cat "$sys/parameters/mode") == guard ]] || fail 'private module is not in guard mode'
    [[ $(cat "$sys/parameters/faulted") == N ]] || fail 'new private module faulted'
}
bind_device() { [[ $(owner "$1") == none ]] || fail 'device is already bound'; printf '%s\n' "$1" > "/sys/bus/pci/drivers/$2/bind"; [[ $(owner "$1") == "$2" ]]; }
unbind_device() { local driver; driver=$(owner "$1"); [[ $driver == none ]] || printf '%s\n' "$1" > "/sys/bus/pci/drivers/$driver/unbind"; [[ $(owner "$1") == none ]]; }
# Called under the pre-start lock after guard and pair_available.
handoff() {
    if [[ $MODULE_ORIGIN == dkms-installed ]]; then
        stopped; native_owners || fail 'native owners required'
        cache_dkms_module
        kernel_resolve
    fi
    prepare_boot; stopped; native_owners || fail 'native owners required'
    native_idle > /dev/null; codec > /dev/null
    # A fault latch must survive a start attempt, even without an owner file.
    [[ -d /sys/module/$MODULE ]] || load_module
    local rc d
    if compgen -G '/dev/snd/*' > /dev/null; then rc=0; fuser /dev/snd/* >/dev/null 2>&1 || rc=$?; [[ $rc == 1 ]] || fail 'sound devices busy or fuser failed'; fi
    if compgen -G '/dev/mtd*' > /dev/null; then rc=0; fuser /dev/mtd* >/dev/null 2>&1 || rc=$?; [[ $rc == 1 ]] || fail 'MTD devices busy or fuser failed'; fi
    ! awk '{print $1}' /proc/mounts | grep -q mtd || fail 'MTD filesystem mounted'
    # Hold the claim across hooks. A failed start or a stale post-stop
    # from another guest must never unbind the active guest's devices.
    printf '%s\n' "$VMID" > "$BOOT_STATE/owner"
    for d in "$GPU_BDF" "$HDA_BDF"; do printf 'on\n' > "/sys/bus/pci/devices/$d/power/control"; done
    unbind_device "$HDA_BDF"; unbind_device "$GPU_BDF"
    for d in "${AUX[@]}"; do unbind_device "$d"; done
    "$CTL" pci-command "$GPU_BDF" clear-master
    for d in "$HDA_BDF" "$GPU_BDF"; do printf '%s\n' "$DRIVER" > "/sys/bus/pci/devices/$d/driver_override"; bind_device "$d" "$DRIVER"; done
}
restore_native() {
    kernel_ok || return 1
    stopped || return 1
    if [[ ! -e $BOOT_STATE/owner && ! -L $BOOT_STATE/owner ]]; then
        native_owners || fail 'missing PCI pair owner'
        return
    fi
    pair_owned || return 1
    # Covers post-stop, failed pre-start and manual restore. Keep the owner,
    # both driver overrides and both bindings intact on any refusal.
    if ! release_allowed; then
        fail "VM $VMID: guard faulted, still busy or unreadable. PCI pair retained, native rebind blocked. Check kernel log before recovery."
        return 1
    fi
    restore_devices
    native_owners || return 1
    rm -- "$BOOT_STATE/owner"
}
restore_devices() {
    [[ -f $BOOT_STATE/seed.conf ]] || fail 'current boot native policy missing'
    local d i override control
    for d in "$HDA_BDF" "$GPU_BDF"; do
        [[ $(owner "$d") == "$DRIVER" || $(owner "$d") == none || $(owner "$d") == i915 || $(owner "$d") == snd_hda_intel ]] || fail 'unexpected pair owner'
        [[ $(owner "$d") != "$DRIVER" ]] || unbind_device "$d"
        override=$(cat "$BOOT_STATE/native/$d/driver_override"); [[ $override != '(null)' ]] || override=
        printf '%s\n' "$override" > "/sys/bus/pci/devices/$d/driver_override"
        [[ $(owner "$d") != none ]] || "$CTL" pci-command "$d" memory
    done
    for i in "${!DEVICES[@]}"; do
        d=${DEVICES[i]}
        [[ $(owner "$d") == "${NATIVE[i]}" ]] || bind_device "$d" "${NATIVE[i]}"
        control=$(cat "$BOOT_STATE/native/$d/power-control")
        printf '%s\n' "$control" > "/sys/bus/pci/devices/$d/power/control"
        if [[ -f $BOOT_STATE/native/$d/reset_method ]]; then
            [[ $(cat "$BOOT_STATE/native/$d/reset_method") == "$(cat "/sys/bus/pci/devices/$d/reset_method")" ]] || fail 'reset method changed'
        fi
    done
    codec_wait
}
auto_gate() {
    [[ -f $STATE_DIR/auto-attempt.json ]] || return 0
    local pid start expected now
    pid=$(jq -er .launcher_pid "$STATE_DIR/auto-attempt.json"); start=$(jq -er .launcher_start "$STATE_DIR/auto-attempt.json")
    "$CTL" descendant "$pid" "$start" || return 0
    expected=$(jq -er .stop_token "$STATE_DIR/auto-attempt.json"); now=$("$CTL" stop-token "$VMID")
    if [[ $expected != "$now" || -e $STATE_DIR/INHIBIT ]]; then
        printf '%s\n' "$expected" > "$STATE_DIR/auto-cancelled"
        fail 'automatic start cancelled by operator stop'; return 75
    fi
    printf 'idisp: automatic start intent checked under PVE configuration lock\n'
}

driver_paths() {
    sys=/sys/module/$MODULE
    pci=/sys/bus/pci/drivers/$DRIVER
}
# All enrolled guests use this PCI pair. Check each controller without
# selecting a guest configuration, even if the module is currently unloaded.
controllers_idle() {
    local state id
    for state in "$IDISP_HOME"/vm/*/runtime; do
        [[ -d $state ]] || continue
        id=${state%/runtime}; id=${id##*/}
        valid_vmid "$id" || continue
        trusted_tree "$state" "$IDISP_HOME"
        [[ ! -e $state/auto-attempt.json && ! -e $state/INHIBIT ]] ||
            fail "VM $id: automatic start pending or recovery inhibited"
        if [[ -e $state/expected-vm.conf ]]; then
            [[ $("$CTL" identity "/run/qemu-server/$id.pid") == '0 0' && ! -e /run/qemu-server/$id.reboot ]] ||
                fail "VM $id is running or rebooting"
        fi
        [[ -e $state/recovery-state.json || -L $state/recovery-state.json ]] || continue
        root_file_ok "$state/recovery-state.json"
        jq -e --arg boot "$BOOT_ID" '.boot==$boot and .phase=="idle" and .locked==false' \
            "$state/recovery-state.json" >/dev/null || fail "VM $id: recovery must be idle and unlocked for this boot"
    done
}
driver_idle() {
    kernel_ok; profile_ok
    pair_available
    controllers_idle
    native_owners || fail 'all four devices must be back on native drivers'
    native_idle >/dev/null
    codec >/dev/null
}
driver_unloadable() {
    local p=$sys/parameters
    [[ $(cat "$p/mode") == guard && $(cat "$p/faulted") == N ]] || fail 'expected a healthy guard module'
    module_unused "$sys" "$pci"
}
driver_loaded_ok() {
    local p=$sys/parameters src version loaded pin freq
    read_seed
    version=$(modinfo -F version "$MODULE_FILE")
    loaded=$(cat "$sys/version")
    [[ -n $version && $loaded == "$version" ]] ||
        fail "loaded version $loaded differs from selected $version, run idisp-ctl driver-update --force"
    src=$(modinfo -F srcversion "$MODULE_FILE")
    [[ -n $src && $(cat "$sys/srcversion") == "$src" ]] ||
        fail 'loaded srcversion differs from the selected module, run idisp-ctl driver-update --force'
    [[ $(cat "$p/pin_value") == "$pin" && $(cat "$p/freq_value") == "$freq" ]] ||
        fail 'loaded module seed differs, run idisp-ctl driver-update --force'
}
driver_reload() {
    local BOOT_STATE=$1 p
    load_module "$sys"
    driver_unloadable
    driver_loaded_ok
    for p in gpu_opens hda_opens real_reset_passes unexpected_notifies; do
        [[ $(cat "$sys/parameters/$p") == 0 ]] || fail 'unexpected activity after private reload'
    done
}
driver_exchange() {
    mv -T --exchange --no-copy -- "$1" "$2"
}
# The old directory is removed after the atomic exchange. Reject nested
# mounts (including bind mounts), unsafe permissions and unexpected links.
driver_destination_ok() {
    local dir=$1 unsafe
    awk -v state="$BOOT_STATE" -v boot="$DRIVER_DIR/boot" -v tmp="$DRIVER_TMP" '
        $5 == tmp || $5 == boot || $5 == state || index($5, state "/") == 1 { mounted=1 }
        END { exit (NR == 0 || mounted) }' /proc/self/mountinfo ||
        fail "cannot safely replace mounted boot state: $dir"
    if [[ -d $dir ]]; then
        unsafe=$(unsafe_tree_entry "$dir")
        [[ -z $unsafe ]] || fail "untrusted boot state entry: $unsafe"
    fi
}
driver_update() (
    local force=$1 check=$2 sys pci stage target destination src version render old_hash=none
    local marker=$BOOT_STATE/update-incomplete pending=0 was_loaded=0 reload=0
    driver_paths
    driver_lock -n
    if [[ -e $BOOT_STATE || -L $BOOT_STATE ]]; then
        trusted_tree "$BOOT_STATE" "$IDISP_HOME"
    fi
    driver_idle
    if [[ -d $sys ]]; then
        driver_unloadable
        was_loaded=1
    fi
    if [[ -e $marker || -L $marker ]]; then
        root_file_ok "$marker"
        pending=1
        [[ $force == 1 || $(cat "$marker") != force* ]] || fail 'incomplete forced update, retry driver-update --force'
    fi
    if (( force )); then
        # Recapture the whole record without reading a stale cache or seed.
        render=$(snapshot_render)
        destination=$BOOT_STATE
    else
        kernel_resolve
        if [[ $MODULE_ORIGIN == dkms-installed ]]; then
            update_complete
            (( ! was_loaded )) || fail 'loaded driver has no verified boot selection, run idisp-ctl driver-update --force'
            printf 'Verified %s. No boot selection yet, driver will be selected on first use.\n' "$MODULE_FILE"
            exit 0
        fi
        destination=$BOOT_STATE/dkms
        old_hash=$MODULE_HASH
        artifact_ok
        if (( was_loaded )); then
            driver_loaded_ok
            reload=1
        elif (( pending )) && [[ -e $BOOT_STATE/seed.conf ]]; then
            # A failed load must be retried before allowing handoff.
            local pin freq
            read_seed
            reload=1
        fi
    fi
    dkms_candidate "$RUNNING_KERNEL"
    stage=$(mktemp -d "$DRIVER_TMP/driver.$$.XXXXXXXX")
    trap 'rm -rf --one-file-system -- "$stage"' EXIT
    trap 'exit 130' HUP INT TERM
    target=$stage
    if (( force )); then
        target=$stage/dkms
        mkdir "$target"
    fi
    stage_dkms_module "$target"
    boot_module "$target" "$RUNNING_KERNEL"
    artifact_ok
    src=$(modinfo -F srcversion "$MODULE_FILE")
    version=$(modinfo -F version "$MODULE_FILE")
    [[ -n $src && -n $version && $(modinfo -F name "$MODULE_FILE") == "$MODULE" ]] || fail 'target module identity missing'
    if (( force )); then
        echo 'idisp: force requested, will recapture native state and reload the guard'
    else
        printf 'Current boot SHA256: %s\n' "$old_hash"
    fi
    printf 'Target version: %s\nTarget SHA256: %s\nTarget srcversion: %s\n' "$version" "$MODULE_HASH" "$src"
    if (( ! force && ! pending )) && [[ $old_hash == "$MODULE_HASH" ]]; then
        echo 'idisp: boot selection already current, nothing changed'
        exit 0
    fi
    driver_destination_ok "$destination"
    # Exercise the exact filesystem operation before unloading anything.
    local probe
    probe=$(mktemp -d "$stage/.exchange-XXXXXXXX")
    mkdir "$probe/a" "$probe/b"
    if ! driver_exchange "$probe/a" "$probe/b"; then
        rmdir "$probe/a" "$probe/b" "$probe"
        fail 'atomic directory exchange unavailable'
    fi
    rmdir "$probe/a" "$probe/b" "$probe"
    if (( check )); then
        echo 'idisp: preflight passed, no module or selection changed'
        exit 0
    fi
    if (( force )); then begin_boot; fi
    driver_idle
    # Keep handoff blocked across the exchange, including a failed fresh
    # capture. A normal retry must never reuse stale policy after --force.
    if (( force )); then
        printf 'force %s\n' "$MODULE_HASH" > "$stage/update-incomplete"
        cp -- "$stage/update-incomplete" "$stage/marker"
    else
        printf '%s\n' "$MODULE_HASH" > "$stage/marker"
    fi
    mv -T -- "$stage/marker" "$marker"
    trap 'echo "idisp: update incomplete. Keep passthrough VMs stopped and inspect the module before retrying." >&2' ERR
    if (( was_loaded )); then
        driver_unloadable
        rmmod "$MODULE"
    else
        [[ ! -d $sys ]] || fail 'driver loaded during update'
    fi
    if (( force )); then
        driver_idle
        capture_boot_state "$stage" "$sys" "$render"
        driver_idle
        driver_reload "$stage"
    elif (( reload )); then
        driver_reload "$BOOT_STATE"
    fi
    driver_idle
    driver_exchange "$destination" "$stage"
    rm -- "$marker"
    trap - ERR
    printf 'idisp: host boot selection now uses %s (%s)\n' "$version" "$src"
)

# DKMS can leave a progress timer running after it exits. Only the caller
# should hold the temporary directory and source locks during the transaction.
dkms_transaction() (
    exec 7<&-
    if [[ -n ${tmpfd:-} ]]; then exec {tmpfd}<&-; fi
    dkms "$@"
)

dkms_step() {
    local log=$1 rc
    shift
    if dkms_transaction "$@" >> "$log" 2>&1; then return 0; else rc=$?; fi
    tail -n 20 "$log" >&2
    printf 'idisp: dkms %s failed (exit %d). See %s/dkms\n' "$1" "$rc" "$DRIVER_DIR/snapshots" >&2
    return "$rc"
}

# Source registrations are shared by every VM on the host. Hold this lock
# through the DKMS transaction, including cleanup after a successful remove.
dkms_source_lock() {
    command -v dkms >/dev/null || fail 'install the dkms package first'
    mkdir -p -m 0755 "$IDISP_HOME/src"
    trusted_tree "$IDISP_HOME/src" "$IDISP_HOME"
    exec 7<"$IDISP_HOME/src"; flock -n "$1" 7 || fail 'DKMS source registration busy'
}
dkms_source_check() {
    [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]] || fail 'invalid DKMS version'
    dkms_roots
    trusted_tree "$DKMS_SOURCE_ROOT" "$DKMS_SOURCE_ROOT"
}

dkms_remove() (
    local version=$1 destination link registration
    dkms_source_check "$version"
    destination=$IDISP_HOME/src/pve-idisp-guard-$version
    link=$DKMS_SOURCE_ROOT/pve-idisp-guard-$version
    registration=$DKMS_ROOT/$version

    # Never treat a checkout, a redirected link or an unrelated directory
    # as a source copy owned by dkms_install.
    if [[ -L $link || -e $link ]]; then
        [[ -L $link && $(readlink -- "$link") == "$destination" ]] ||
            fail "unexpected DKMS source link: $link"
    fi
    if [[ -e $destination || -L $destination ]]; then
        trusted_tree "$destination" "$IDISP_HOME"
        root_file_ok "$destination/VERSION"
        root_file_ok "$destination/dkms.conf"
        [[ ! -e $destination/.git && ! -L $destination/.git &&
           $(cat "$destination/VERSION") == "$version" ]] &&
            grep -Fxq 'PACKAGE_NAME="pve-idisp-guard"' "$destination/dkms.conf" &&
            grep -Fxq "PACKAGE_VERSION=\"$version\"" "$destination/dkms.conf" ||
            fail "unexpected DKMS source: $destination"
        if mountpoint -q -- "$destination"; then fail "mounted DKMS source: $destination"; fi
    fi

    # A failed dkms add can leave the managed source and link without a registration.
    if [[ -e $registration || -L $registration ]]; then
        dkms_transaction remove -m pve-idisp-guard -v "$version" --all || exit $?
        [[ ! -e $registration && ! -L $registration ]] || fail 'DKMS registration still exists'
    elif [[ ! -L $link && ! -d $destination ]]; then
        fail "no DKMS registration or managed source for $version"
    fi
    if [[ -L $link ]]; then unlink -- "$link"; fi
    if [[ -d $destination ]]; then rm -rf --one-file-system -- "$destination"; fi
    printf 'Removed pve-idisp-guard %s and its DKMS source. Boot cache retained.\n' "$version"
)

dkms_install() (
    local source_root version destination record path link source
    kernel_ok; profile_ok
    [[ -d $1 ]] || fail 'source root required'
    source_root=$(readlink -f -- "$1")
    version=$(cat "$source_root/VERSION")
    dkms_source_check "$version"
    destination=$IDISP_HOME/src/pve-idisp-guard-$version
    link=$DKMS_SOURCE_ROOT/pve-idisp-guard-$version
    [[ ! -e $link && ! -L $link && ! -e $destination && ! -L $destination &&
       ! -e $DKMS_ROOT/$version && ! -L $DKMS_ROOT/$version ]] ||
        fail "DKMS source already exists; inspect dkms-status before using dkms-remove $version"
    record=$(mktemp -d "$DRIVER_TMP/dkms.$$.XXXXXXXX")
    trap 'archive_record dkms "$record"' EXIT
    source=$record/source
    install -d -m 0755 "$source" "$source/src/driver" "$source/packaging"
    for path in "$source_root"/src/driver/*.c "$source_root"/src/driver/*.h "$source_root"/src/driver/Makefile; do
        [[ $path != *.mod.c ]] || continue
        [[ -f $path && ! -L $path ]] || fail 'invalid kernel source entry'
        install -m 0644 "$path" "$source/src/driver/"
    done
    sed "s/@VERSION@/$version/g" "$source_root/packaging/dkms.conf.in" > "$source/dkms.conf"
    chmod 0644 "$source/dkms.conf"
    install -m 0644 "$source_root/packaging/dkms.mk" "$source/packaging/"
    install -m 0644 "$source_root/VERSION" "$source_root/LICENSE" "$source_root/THIRD_PARTY.md" "$source/"
    mv -T "$source" "$destination"
    ln -sT "$destination" "$link"
    printf '%s\n' "$version" > "$record/version"
    dkms_step "$record/dkms.log" add -m pve-idisp-guard -v "$version"
    dkms_step "$record/dkms.log" build -m pve-idisp-guard -v "$version" -k "$RUNNING_KERNEL"
    dkms_step "$record/dkms.log" install -m pve-idisp-guard -v "$version" -k "$RUNNING_KERNEL"
    # Some image builds defer depmod. An installed module must be discoverable.
    if ! modinfo -k "$RUNNING_KERNEL" -n "$MODULE" >/dev/null 2>&1; then
        depmod -a "$RUNNING_KERNEL" >> "$record/dkms.log" 2>&1
    fi
    dkms_candidate "$RUNNING_KERNEL"
    [[ $(modinfo -F version "$MODULE_FILE") == "$version" ]] ||
        fail "installed module version does not match $version"
    dkms status -m pve-idisp-guard | tee "$record/status.txt"
    printf 'Verified DKMS installation. Logs: %s/dkms\n' "$DRIVER_DIR/snapshots"
)
api_config() { pvesh get "/nodes/$(basename "$(readlink -f /etc/pve/local)")/qemu/$VMID/config" --output-format json; }
keep_driver() {
    jq -er --arg key "$2" '
        .[$key] | strings | split(",") |
        map(select(startswith("driver=") | not)) + ["driver=keep"] | join(",")
    ' <<< "$1"
}
install_hook() {
    local hook_id=$1 hook hook_path
    hook_path=$(pvesm path "$hook_id")
    hook=$STATE_DIR/hook.sh
    [[ ! -e $hook_path && ! -L $hook_path || ( -L $hook_path && $(readlink "$hook_path") == "$hook" ) ]] || fail 'generated hook path already exists'
    printf '#!/bin/bash\nexec %q hook %q "$@"\n' "$CTL" "$CONFIG" > "$hook"
    chmod 0755 "$hook"
    [[ -L $hook_path ]] || ln -sT "$hook" "$hook_path"
}
load_admin_config() {
    # Only the public CLI accepts a VMID. Hooks and the daemon keep the path.
    if [[ $1 =~ ^[0-9]+$ ]]; then
        valid_vmid "$1" || fail "invalid VMID: $1 (expected 100..999999, no leading zeros)"
        local path=$IDISP_HOME/config/$1.conf
        [[ -e $path || -L $path ]] || fail "configuration not found: $path"
        load_config "$path" raw
        [[ $VMID == "$1" ]] || fail "VMID mismatch: $path contains VMID=$VMID, expected $1"
    else
        load_config "$1" raw
    fi
}
dkms_status() {
    local sys pci installed registrations
    driver_paths
    driver_lock -s
    registrations=$(dkms status -m pve-idisp-guard)
    if [[ -n $registrations ]]; then printf '%s\n' "$registrations"; fi
    printf 'Running kernel: %s\n' "$RUNNING_KERNEL"
    if installed=$(modinfo -k "$RUNNING_KERNEL" -n "$MODULE" 2>/dev/null); then
        printf 'Installed module: %s\nInstalled version: %s\n' "$installed" "$(modinfo -F version "$installed")"
    else
        installed=
        echo 'Installed module: none'
    fi
    if [[ -d $sys ]]; then
        printf 'Loaded version: %s\nLoaded srcversion: %s\n' "$(cat "$sys/version")" "$(cat "$sys/srcversion")"
    else
        echo 'Loaded module: none'
    fi
    if [[ -z $installed && -z $registrations && ! -e $BOOT_STATE/dkms && ! -L $BOOT_STATE/dkms ]]; then
        echo 'Selection source: none'
    else
        kernel_resolve
        printf 'Selection source: %s\nSelected version: %s\nSelected artifact: %s\nSelected hash: %s\n' \
            "$MODULE_ORIGIN" "$(modinfo -F version "$MODULE_FILE")" "$MODULE_FILE" "$MODULE_HASH"
    fi
    update_complete
}
driver_main() (
    local action=$1 arg=${2:-} driverfd tmpfd force=0 check=0
    case $action in
        dkms-install) [[ $# == 2 ]] || fail 'usage: idisp-ctl dkms-install SOURCE_ROOT' ;;
        dkms-status) [[ $# == 1 ]] || fail 'usage: idisp-ctl dkms-status' ;;
        dkms-remove) [[ $# == 2 ]] || fail 'usage: idisp-ctl dkms-remove VERSION' ;;
        driver-update)
            shift
            for arg in "$@"; do
                if [[ $arg == --force && $force == 0 ]]; then force=1
                elif [[ $arg == --check && $check == 0 ]]; then check=1
                else fail 'usage: idisp-ctl driver-update [--force] [--check]'
                fi
            done ;;
    esac
    load_driver
    init_driver_dirs
    export TMPDIR=$DRIVER_TMP
    case $action in
        dkms-install|dkms-remove) dkms_source_lock -x ;;
        dkms-status|driver-update) dkms_source_lock -s ;;
    esac
    case $action in
        dkms-install) use_tmp_dir "$DRIVER_TMP"; dkms_install "$arg" ;;
        dkms-status) dkms_status ;;
        dkms-remove) dkms_remove "$arg" ;;
        driver-update) driver_update "$force" "$check" ;;
    esac
)
admin_main() (
    require_root
    case ${1:-} in
        hardware-check)
            [[ $# == 1 ]] || { echo 'idisp: usage: idisp-ctl hardware-check' >&2; return 2; }
            load_driver
            hardware_check
            return ;;
        dkms-install|dkms-status|dkms-remove|driver-update) driver_main "$@"; return ;;
    esac
    [[ $# -ge 2 ]] || { echo 'usage: idisp-ctl ACTION CONFIG [ARG]' >&2; exit 2; }
    local action=$1 arg=${3:-} adminfd tmpfd driverfd
    load_admin_config "$2"
    if [[ $action == prepare ]]; then init_dirs; fi
    case $action in
        re-enroll|prepare|activate) use_tmp_dir ;;
    esac
    case $action in
        re-enroll|prepare|activate)
            exec {adminfd}<"$STATE_DIR"
            flock -n "$adminfd" || fail 'another administration operation is running' ;;
    esac
    case $action in
        prepare) driver_lock -n; update_complete; pair_available; kernel_resolve ;;
        activate) driver_lock -s; update_complete; pair_available; kernel_resolve ;;
        check|enable) driver_lock -s; kernel_resolve ;;
    esac
    unit=pve-idisp-recover@$VMID.service
    check_stopped_native() { kernel_ok; profile_ok; stopped; native_owners || fail 'native owners required'; }
    case $action in
        re-enroll)
            [[ $# == 2 ]] || fail 'usage: idisp-ctl re-enroll CONFIG'
            re_enroll
            ;;
        check)
            kernel_ok; profile_ok
            printf 'VM %s\nKernel %s\nGPU %s\nHDA %s\n' "$VMID" "$(uname -r)" "$(owner "$GPU_BDF")" "$(owner "$HDA_BDF")"
            ;;
        prepare)
            [[ $# == 2 ]] || fail 'usage: idisp-ctl prepare CONFIG'
            check_stopped_native
            [[ ! -e $STATE_DIR/expected-vm.conf ]] || fail 'VM already enrolled'
            if [[ $MODULE_ORIGIN == dkms-installed ]]; then cache_dkms_module; kernel_resolve; fi
            artifact_ok; prepare_boot
            printf 'Prepared state: %s. VM configuration unchanged.\n' "$STATE_DIR"
            ;;
        activate)
            check_stopped_native; artifact_ok; codec >/dev/null
            [[ $CONFIG == "$IDISP_HOME/config/$VMID.conf" ]] || fail 'configuration path and VMID must match'
            [[ -s $BOOT_STATE/seed.conf && $MODULE_ORIGIN == dkms-boot ]] || fail 'run prepare for this boot first'
            [[ ! -e $STATE_DIR/expected-vm.conf ]] || fail 'VM already enrolled'
            # PVE may already hold its configuration lock while waiting for a hook.
            exec {driverfd}<&-
            local before after gpu hda args digest channel hook_id rows devices gpu_key hda_key expected work actual
            before=$(api_config)
            jq -e 'has("lock") | not' <<< "$before" >/dev/null || fail 'PVE VM configuration lock present'
            rows=$(api_pci_rows "$before") || fail 'VM must specify valid PCI entries'
            devices=$(pci_inventory "$rows" activate)
            actual=$(pci_rows "$VM_CONFIG") || fail 'invalid active PCI configuration'
            [[ $actual == "$rows" ]] && awk 'toupper($0) ~ /^\[PENDING\]/ {exit 1}' "$VM_CONFIG" ||
                fail 'PCI configuration differs or VM changes are pending'
            read -r gpu_key _ <<< "$devices"
            read -r hda_key _ <<< "${devices#*$'\n'}"
            gpu=$(keep_driver "$before" "$gpu_key")
            hda=$(keep_driver "$before" "$hda_key")
            expected=$(jq -c --arg g "$gpu_key" --arg h "$hda_key" --arg gpu "$gpu" --arg hda "$hda" \
                '.[$g]=$gpu | .[$h]=$hda' <<< "$before")
            rows=$(api_pci_rows "$expected")
            [[ -z $(jq -r '.hookscript // ""' <<< "$before") || $arg == --replace-hook ]] || fail 'existing hook requires explicit replacement or integration'
            args=$(jq -r '.args // ""' <<< "$before")
            [[ $args != *-action* && $args != *-no-reboot* && $args != *idisp-qmp* ]] || fail 'conflicting QEMU action policy or event channel'
            channel="-qmp unix:$QMP_SOCKET,server=on,wait=off"
            args="${args:+$args }$channel -action reboot=shutdown"
            hook_id="$STORAGE:snippets/pve-idisp-guard-$VMID.sh"
            install_hook "$hook_id"
            digest=$(jq -er .digest <<< "$before")
            qm set "$VMID" --digest "$digest" "--$gpu_key" "$gpu" "--$hda_key" "$hda" --args "$args" --hookscript "$hook_id"
            after=$(api_config)
            jq -e --arg args "$args" --arg hook "$hook_id" \
                '.args==$args and .hookscript==$hook' <<< "$after" >/dev/null ||
                fail 'activation verification failed'
            driver_lock -s
            stopped; profile_ok
            work=$(mktemp -d "$TMP_DIR/baseline.$$.XXXXXXXX")
            trap 'rm -rf -- "$work"' EXIT
            cp "$VM_CONFIG" "$work/candidate"
            actual=$(api_pci_rows "$after")
            [[ $actual == "$rows" ]] || fail 'PCI activation verification failed'
            actual=$(pci_rows "$work/candidate")
            [[ $actual == "$rows" ]] || fail 'PCI configuration changed during activation'
            actual=$(pci_inventory "$rows" confirm)
            [[ $actual == "$devices" ]] || fail 'PCI devices changed during activation'
            vm_config_matches "$work/candidate" "$work/candidate" review "$gpu_key" "$hda_key" ||
                fail 'invalid or pending VM configuration at activation'
            printf '%s\n' "$devices" > "$work/pci"
            mv -T "$work/pci" "$STATE_DIR/expected-pci"
            mv -T "$work/candidate" "$STATE_DIR/expected-vm.conf"
            printf 'Activated VM %s hook and QEMU policy. VM remains stopped.\n' "$VMID"
            ;;
        enable)
            [[ $CONFIG == "$IDISP_HOME/config/$VMID.conf" ]] || fail 'configuration path and VMID must match'
            guard
            exec {driverfd}<&-
            systemctl daemon-reload
            systemctl enable --now "$unit"
            ;;
        disable)
            systemctl disable --now "$unit"
            "$CTL" action "$CONFIG" reset || true
            printf 'Controller disabled. Persistent QEMU arguments and PVE hook remain configured.\n'
            ;;
        unlock)
            systemctl stop "$unit"
            rm -f -- "$STATE_DIR/INHIBIT"
            options=(); [[ $arg != --reset-budget ]] || options+=(--reset-budget)
            "$DAEMON" --config "$CONFIG" --unlock "${options[@]}"
            systemctl start "$unit"
            ;;
        inhibit)
            touch "$STATE_DIR/INHIBIT"
            systemctl stop "$unit"
            "$CTL" action "$CONFIG" reset || true
            ;;
        status)
            systemctl show "$unit" -p ActiveState -p SubState -p Result
            [[ ! -f $STATE_DIR/recovery-state.json ]] || jq . "$STATE_DIR/recovery-state.json"
            ;;
        *) echo 'unknown action' >&2; exit 2 ;;
    esac

)
runtime_main() {
    require_root
    [[ ${1:-} == --config && $# -ge 3 ]] || { echo 'usage: idisp-ctl --config FILE ACTION [ARG]' >&2; exit 2; }
    local action=$3 arg=${4:-} driverfd
    load_config "$2" raw
    case $action in
        cleanup-temporary|expire-attempts) ;;
        restore) driver_lock; kernel_resolve ;;
        *) driver_lock -s; kernel_resolve ;;
    esac
    case $action in
        cleanup-temporary) cleanup_temporary ;;
        expire-attempts) prune_records attempt ;;
        guard) [[ ! -e $STATE_DIR/INHIBIT ]]; guard "$arg" ;;
        live) live "$arg" ;;
        ready) stopped; native_owners ;;
        snapshot) snapshot "$arg" ;;
        health) health "$arg" ;;
        restore) restore_native ;;
        unlock-check) guard; if [[ $("$CTL" identity "$PID_FILE") == '0 0' ]]; then native_owners; native_idle > /dev/null; codec > /dev/null; else live; fi ;;
        start)
            guard; stopped; pair_available; native_owners
            [[ $("$CTL" stop-token "$VMID") == "$arg" ]] || exit 75
            read -r launcher_pid launcher_start < <("$CTL" proc "$BASHPID")
            local tmpfd attempt_tmp
            use_tmp_dir
            attempt_tmp=$(mktemp "$STATE_DIR/auto-attempt.json.tmp.$$.XXXXXX")
            jq -n --arg token "$arg" --argjson pid "$launcher_pid" --argjson start "$launcher_start" '{launcher_pid:$pid,launcher_start:$start,stop_token:$token}' > "$attempt_tmp"
            mv -T "$attempt_tmp" "$STATE_DIR/auto-attempt.json"
            # qm start calls pre-start, which takes the exclusive host lock.
            exec {tmpfd}<&- {driverfd}<&-
            trap 'rm -f -- "$STATE_DIR/auto-attempt.json"' EXIT
            result=0; qm start "$VMID" || result=$?
            if (( result != 0 )) && [[ -f $STATE_DIR/auto-cancelled && $(cat "$STATE_DIR/auto-cancelled") == "$arg" ]]; then exit 75; fi
            exit "$result"
            ;;
        *) echo 'unknown runtime action' >&2; exit 2 ;;
    esac

}
hook_main() (
    require_root
    [[ $# == 3 ]] || exit 2
    load_config "$1" raw
    [[ $2 == "$VMID" ]] || exit 2
    [[ $3 =~ ^[a-z-]+$ ]] || fail 'invalid hook phase'
    case $3 in
        pre-start|post-start|post-stop) ;;
        post-pci-prepare|pre-stop) return 0 ;;
        *) printf 'idisp: advisory hook phase %s\n' "$3"; return 0 ;;
    esac
    local phase=$3 run logfd tmpfd driverfd
    driver_lock
    kernel_resolve
    use_tmp_dir
    run=$(mktemp -d "$TMP_DIR/hook.$$.XXXXXXXX")
    trap 'if (( $? != 0 )); then kernel_log_tail "$run/dmesg.txt" || true; fi
          archive_record "hook-$phase" "$run"' EXIT
    # Open before starting tee, as a short hook can rename the directory first.
    exec {logfd}>>"$run/hook.log"
    exec > >(tee -a "/dev/fd/$logfd") 2>&1
    exec {logfd}>&-
    case $3 in
        pre-start)
            auto_gate; guard; pair_available; verify_pci_start
            trap 'result=$?; trap - ERR; (restore_native) > "$run/restore-after-refusal.txt" 2>&1; exit "$result"' ERR
            handoff
            auto_gate
            trap - ERR
            ;;
        post-start) live ;;
        post-stop) restore_native > "$run/native-restore.txt" ;;
    esac

)
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    mode=${1:-}; [[ $# -gt 0 ]] || exit 2; shift
    case $mode in
        admin) admin_main "$@" ;;
        runtime) runtime_main "$@" ;;
        hook) hook_main "$@" ;;
        *) echo 'invalid control dispatch mode' >&2; exit 2 ;;
    esac
fi
