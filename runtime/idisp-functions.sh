#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -Eeuo pipefail
umask 077
CTL=${IDISP_CTL:-/usr/sbin/idisp-ctl}
DAEMON=${IDISP_DAEMON:-/usr/libexec/pve-idisp-guard/idisp-daemon}
UTIL=$CTL
fail() { printf 'idisp: %s\n' "$*" >&2; return 1; }
require_root() { [[ $EUID == 0 ]] || fail 'root required'; }
load_config() {
    CONFIG=$1
    [[ -f $CONFIG && ! -L $CONFIG && $(stat -c %u "$CONFIG") == 0 ]] || fail 'invalid configuration owner/type'
    local mode key value
    mode=$(stat -c %a "$CONFIG"); (( (8#$mode & 8#022) == 0 )) || fail 'configuration is writable by group/others'
    RESTART_LIMIT=3 RESTART_WINDOW=600 BACKOFF_INITIAL=5 BACKOFF_MAX=120 STABLE_SECONDS=300 CLOSE_TIMEOUT=120 START_TIMEOUT=180
    GATEWAY= STORAGE=local RUNTIME="$CTL" PROFILE=adlp-46a6-51c8 EXPECTED_KERNEL= MODULE_SHA256=
    while IFS='=' read -r key value || [[ -n $key ]]; do
        [[ -z $key || $key == \#* ]] && continue
        [[ $value =~ ^[a-zA-Z0-9_./:-]+$ ]] || fail "invalid value for $key"
        case $key in
            VMID|STATE_DIR|LOG_DIR|RUNTIME|QMP_SOCKET|PID_FILE|PROFILE|EXPECTED_KERNEL|GPU_BDF|HDA_BDF|MODULE_SHA256|STORAGE|GATEWAY|RESTART_LIMIT|RESTART_WINDOW|BACKOFF_INITIAL|BACKOFF_MAX|STABLE_SECONDS|CLOSE_TIMEOUT|START_TIMEOUT) printf -v "$key" '%s' "$value" ;;
            *) fail "unknown configuration key: $key" ;;
        esac
    done < "$CONFIG"
    [[ ${VMID:-} =~ ^[1-9][0-9]{2,5}$ ]] || fail 'invalid VMID'
    : "${STATE_DIR:?}" "${LOG_DIR:?}" "${EXPECTED_KERNEL:?}" "${MODULE_SHA256:?}"
    for value in "$STATE_DIR" "$LOG_DIR" "$RUNTIME"; do
        [[ $value == /* && $value != *..* ]] || fail 'paths must be absolute and contain no parent traversal'
    done
    GPU_BDF=${GPU_BDF:-0000:00:02.0} HDA_BDF=${HDA_BDF:-0000:00:1f.3}
    [[ $PROFILE == adlp-46a6-51c8 && $GPU_BDF == 0000:00:02.0 && $HDA_BDF == 0000:00:1f.3 ]] || fail 'unsupported hardware profile'
    if [[ $EXPECTED_KERNEL == auto || $MODULE_SHA256 == auto ]]; then
        [[ $EXPECTED_KERNEL == auto && $MODULE_SHA256 == auto ]] || fail 'kernel and hash must both use auto'
    else
        [[ $MODULE_SHA256 =~ ^[0-9a-f]{64}$ ]] || fail 'invalid module hash'
    fi
    QMP_SOCKET=${QMP_SOCKET:-/run/qemu-server/$VMID.idisp-qmp}
    PID_FILE=${PID_FILE:-/run/qemu-server/$VMID.pid}
    [[ $QMP_SOCKET == /run/qemu-server/"$VMID".idisp-qmp && $PID_FILE == /run/qemu-server/"$VMID".pid ]] || fail 'dedicated VM paths required'
    VM_CONFIG=/etc/pve/qemu-server/$VMID.conf
    BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
    BOOT_STATE=$STATE_DIR/boot/$BOOT_ID
    AUX=(0000:00:1f.4 0000:00:1f.5)
    DEVICES=("$GPU_BDF" "$HDA_BDF" "${AUX[@]}")
    NATIVE=(i915 snd_hda_intel i801_smbus intel-spi)
    MODULE=pve_idisp_live DRIVER=pve-idisp-live MODULE_ORIGIN=pinned
    MODULE_FILE=$STATE_DIR/modules/$MODULE.ko
    if [[ $EXPECTED_KERNEL == auto && ${2:-} != raw ]]; then kernel_resolve; fi
}
root_file_ok() {
    [[ -f $1 && ! -L $1 && $(stat -c %u "$1") == 0 ]] || fail 'untrusted file owner or type'
    local permissions; permissions=$(stat -c %a "$1")
    (( (8#$permissions & 8#022) == 0 )) || fail 'trusted file is writable by group/others'
}
dkms_roots() {
    DKMS_ROOT=/var/lib/dkms/pve-idisp-guard
    MODULES_ROOT=/lib/modules
}
trusted_tree() {
    local dir=$1 base=$2 mode
    while :; do
        [[ -d $dir && ! -L $dir && $(stat -c %u "$dir") == 0 ]] || fail "untrusted directory $dir"
        mode=$(stat -c %a "$dir")
        (( (8#$mode & 8#022) == 0 )) || fail "writable directory $dir"
        [[ $dir != "$base" ]] || break
        [[ $dir == "$base/"* ]] || fail 'unexpected module directory'
        dir=${dir%/*}
    done
}
dkms_candidate() {
    local running=$1 arch link active version installed file name built
    arch=$(uname -m)
    [[ $arch == x86_64 ]] || fail 'DKMS selection requires x86_64'
    dkms_roots
    # The active link identifies the version installed for this ABI. A built
    # object alone or an unrelated module found by modinfo is insufficient.
    link=$DKMS_ROOT/kernel-$running-$arch
    [[ -L $link ]] || fail "no approved module or active pve-idisp-guard DKMS install for $running"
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
    MODULE_SHA256=$(sha256sum "$built" | cut -d' ' -f1)
    MODULE_FILE=$file EXPECTED_KERNEL=$running MODULE_ORIGIN=dkms-installed
    artifact_ok
    [[ $(modinfo -F name "$MODULE_FILE") == "$MODULE" ]] || fail 'DKMS module name differs'
    local parameters required
    parameters=$(modinfo -p "$MODULE_FILE")
    for required in mode confirm pin_value freq_value faulted snapshot_render_path; do
        grep -q "^$required:" <<< "$parameters" || fail "DKMS module missing parameter $required"
    done
}
boot_module() {
    local dir=$1 running=$2 record=$1/selected.json hash
    trusted_tree "$dir" "$STATE_DIR"
    root_file_ok "$record"
    hash=$(jq -er --arg kernel "$running" --arg profile "$PROFILE" --arg boot "$BOOT_ID" '
        select(.kernel==$kernel and .profile==$profile and .boot==$boot) |
        .sha256 | select(type=="string" and test("^[0-9a-f]{64}$"))' "$record") ||
        fail 'invalid per-boot DKMS selection'
    [[ $hash =~ ^[0-9a-f]{64}$ ]] || fail 'invalid DKMS boot digest'
    MODULE_FILE=$dir/$MODULE.ko MODULE_ORIGIN=dkms-boot
    root_file_ok "$MODULE_FILE"
    [[ $(sha256sum "$MODULE_FILE" | cut -d' ' -f1) == "$hash" ]] || fail 'dkms-boot module hash mismatch'
    EXPECTED_KERNEL=$running MODULE_SHA256=$hash
}
kernel_resolve() {
    local running record directory hash
    running=$(uname -r)
    [[ $running =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-pve$ ]] || fail 'unsupported kernel release format'
    directory=$STATE_DIR/kernels/$running
    record=$directory/approved.json
    if [[ -e $directory || -L $directory ]]; then
        # A damaged enrollment must never silently downgrade to auto-discovery.
        trusted_tree "$directory/modules" "$STATE_DIR"
        root_file_ok "$record"
        jq -e --arg kernel "$running" --arg profile "$PROFILE" '
            .schema==1 and .kernel==$kernel and .profile==$profile and
            .approval=="operator" and .module=="pve_idisp_live.ko" and
            (.sha256|type=="string" and test("^[0-9a-f]{64}$"))' "$record" >/dev/null || fail 'kernel approval record invalid'
        hash=$(jq -er .sha256 "$record")
        MODULE_FILE=$directory/modules/$hash.ko MODULE_ORIGIN=approved
    elif [[ -e $BOOT_STATE/dkms || -L $BOOT_STATE/dkms ]]; then
        # Keep using the exact bytes captured at pre-start for this boot.
        # A package update must not change the live controller or post-stop.
        boot_module "$BOOT_STATE/dkms" "$running"
        return
    else
        dkms_candidate "$running"
        return
    fi
    [[ $hash =~ ^[0-9a-f]{64}$ ]] || fail 'invalid module digest'
    root_file_ok "$MODULE_FILE"
    [[ $(sha256sum "$MODULE_FILE" | cut -d' ' -f1) == "$hash" ]] || fail "$MODULE_ORIGIN module hash mismatch"
    EXPECTED_KERNEL=$running MODULE_SHA256=$hash
}
# Both pre-start and driver-update stage verified bytes under the VM lock.
stage_dkms_module() {
    local work=$1 hash
    install -m 0600 "$MODULE_FILE" "$work/source"
    [[ $(sha256sum "$work/source" | cut -d' ' -f1) == "$MODULE_SHA256" ]] || fail 'DKMS module changed during selection'
    case $MODULE_FILE in
        *.ko) mv "$work/source" "$work/$MODULE.ko" ;;
        *.ko.xz) xz -dc < "$work/source" > "$work/$MODULE.ko" ;;
        *.ko.gz) gzip -dc < "$work/source" > "$work/$MODULE.ko" ;;
        *.ko.zst) zstd -dc < "$work/source" > "$work/$MODULE.ko" ;;
        *) fail 'unsupported module compression' ;;
    esac
    rm -f -- "$work/source"
    hash=$(sha256sum "$work/$MODULE.ko" | cut -d' ' -f1)
    MODULE_FILE=$work/$MODULE.ko MODULE_SHA256=$hash
    artifact_ok
    jq -n --arg kernel "$EXPECTED_KERNEL" --arg profile "$PROFILE" --arg boot "$BOOT_ID" --arg hash "$hash" \
        '{kernel:$kernel,profile:$profile,boot:$boot,sha256:$hash}' > "$work/selected.json"
}
cache_dkms_module() (
    local work
    mkdir -m 700 -p "$BOOT_STATE"
    trusted_tree "$BOOT_STATE" "$STATE_DIR"
    work=$(mktemp -d "$BOOT_STATE/.dkms.XXXXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    stage_dkms_module "$work"
    mv -T "$work" "$BOOT_STATE/dkms"
    trap - EXIT
    printf 'idisp: selected DKMS module for %s, boot-local SHA256 %s\n' "$EXPECTED_KERNEL" "$MODULE_SHA256"
)
kernel_record() {
    local input=$1 origin=$2 directory temporary backup
    directory=$STATE_DIR/kernels/$EXPECTED_KERNEL
    [[ ! -e $directory || ${3:-} == replace ]] || fail 'kernel record already exists; explicit approval required to replace it'
    mkdir -m 700 -p "$STATE_DIR/kernels"
    temporary=$(mktemp -d "$STATE_DIR/kernels/.new.XXXXXXXX")
    mkdir -m 700 "$temporary/modules"
    install -m 0600 "$input" "$temporary/modules/$MODULE_SHA256.ko"
    [[ $(sha256sum "$temporary/modules/$MODULE_SHA256.ko" | cut -d' ' -f1) == "$MODULE_SHA256" ]] || fail 'module changed during enrollment'
    jq -n --arg kernel "$EXPECTED_KERNEL" --arg profile "$PROFILE" --arg hash "$MODULE_SHA256" --arg origin "$origin" \
        '{schema:1,kernel:$kernel,profile:$profile,module:"pve_idisp_live.ko",sha256:$hash,approval:"operator",origin:$origin}' > "$temporary/approved.json"
    sync -f "$temporary/modules/$MODULE_SHA256.ko"; sync -f "$temporary/approved.json"
    if [[ -e $directory ]]; then
        backup=$STATE_DIR/install/kernel-approval-$(date +%s%N)
        mkdir -m 700 -p "$backup"
        cp -a "$directory/approved.json" "$backup/approved-before.json"
        mkdir -m 700 -p "$directory/modules"
        if [[ -e $directory/modules/$MODULE_SHA256.ko ]]; then
            cmp "$directory/modules/$MODULE_SHA256.ko" "$temporary/modules/$MODULE_SHA256.ko" || fail 'existing kernel object differs from its hash'
        else
            mv -T "$temporary/modules/$MODULE_SHA256.ko" "$directory/modules/$MODULE_SHA256.ko"
        fi
        sync -f "$directory/modules"
        mv -T "$temporary/approved.json" "$directory/approved.json"
        sync -f "$directory"
    else
        mv -T "$temporary" "$directory"
    fi
    sync -f "$STATE_DIR/kernels"
}
kernel_enable_auto() {
    local record temporary
    record=$STATE_DIR/install/kernel-auto-$(date +%s%N)
    mkdir -m 700 -p "$record"
    cp -a "$CONFIG" "$record/config-before"
    temporary=$(mktemp "${CONFIG}.XXXXXXXX")
    awk '/^EXPECTED_KERNEL=/{print "EXPECTED_KERNEL=auto";next} /^MODULE_SHA256=/{print "MODULE_SHA256=auto";next} {print}' "$CONFIG" > "$temporary"
    chmod 0600 "$temporary"
    sync -f "$temporary"; mv -T "$temporary" "$CONFIG"
    sync -f "$(dirname -- "$CONFIG")"
    cp "$CONFIG" "$record/config-after"
}
owner() { local p=/sys/bus/pci/devices/$1/driver; if [[ -L $p ]]; then basename "$(readlink -f "$p")"; else printf 'none\n'; fi; }
stopped() { [[ $("$UTIL" identity "$PID_FILE") == '0 0' ]] || fail 'VM process is still present'; }
kernel_ok() {
    [[ $(uname -r) == "$EXPECTED_KERNEL" ]] || fail 'kernel differs from enrolled profile'
    local taint; taint=$(cat /proc/sys/kernel/tainted)
    (( (taint & 128) == 0 )) || fail 'kernel Oops detected; device operations refused'
}
artifact_ok() {
    [[ $(sha256sum "$MODULE_FILE" | cut -d' ' -f1) == "$MODULE_SHA256" ]] || fail 'module artifact changed'
    [[ $(modinfo -F vermagic "$MODULE_FILE") == "$EXPECTED_KERNEL "* ]] || fail 'module vermagic differs'
    modinfo -p "$MODULE_FILE" | grep '^snapshot_sample:' >/dev/null || fail 'single-module snapshot interface required'
}
profile_ok() {
    [[ $(cat /sys/bus/pci/devices/"$GPU_BDF"/vendor) == 0x8086 && $(cat /sys/bus/pci/devices/"$GPU_BDF"/device) == 0x46a6 ]] || fail 'GPU PCI ID differs'
    [[ $(cat /sys/bus/pci/devices/"$HDA_BDF"/vendor) == 0x8086 && $(cat /sys/bus/pci/devices/"$HDA_BDF"/device) == 0x51c8 ]] || fail 'HDA PCI ID differs'
    local group
    group=$(find -L /sys/bus/pci/devices/"$HDA_BDF"/iommu_group/devices -mindepth 1 -maxdepth 1 -printf '%f\n' | sort)
    [[ $group == $'0000:00:1f.0\n0000:00:1f.3\n0000:00:1f.4\n0000:00:1f.5' ]] || fail 'unexpected HDA IOMMU group'
}
native_owners() {
    local i
    for i in "${!DEVICES[@]}"; do [[ $(owner "${DEVICES[i]}") == "${NATIVE[i]}" ]] || return 1; done
}
# Compare active PVE keys independent of order. Keep snapshot sections opaque.
vm_config_matches() {
    local old=$1 new=$2 policy=$3
    [[ -s $old && -s $new ]] || return 1
    LC_ALL=C awk -v policy="$policy" '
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
            split("hostpci0 hostpci1 args hookscript", required)
            for (i in required) if (!seen[1,required[i]]) exit 1
        }
    ' "$old" "$new"
}

# Run in a subshell so the cleanup trap and lock are local to this operation.
re_enroll() (
    set -e
    local baseline=$STATE_DIR/expected-vm.conf work answer
    [[ -s $baseline && ! -L $baseline ]] || fail 'missing or invalid VM baseline'
    exec 9>"$STATE_DIR/re-enroll.lock"
    flock -n 9 || fail 'another re-enrollment is running'
    stopped
    work=$(mktemp -d "$STATE_DIR/re-enroll.XXXXXXXX")
    trap 'rm -rf -- "$work"' EXIT
    cp "$baseline" "$work/previous"
    cp "$VM_CONFIG" "$work/candidate"
    if diff -u --label enrolled --label current "$work/previous" "$work/candidate"; then
        echo 'VM baseline already current'
        exit 0
    else
        [[ $? == 1 ]] || fail 'cannot compare VM configurations'
    fi
    vm_config_matches "$work/previous" "$work/candidate" review ||
        fail 'protected fields, snapshots, pending changes or invalid configuration; refusing update'
    read -r -p "Update VM $VMID baseline? Type yes: " answer
    [[ $answer == yes ]] || fail 'cancelled'
    stopped
    cmp -s "$work/previous" "$baseline" && cmp -s "$work/candidate" "$VM_CONFIG" ||
        fail 'configuration changed during review'
    local backup
    backup=$(mktemp "$baseline.bak.XXXXXXXX")
    cp "$work/previous" "$backup"
    chmod 600 "$work/candidate"
    mv -T "$work/candidate" "$baseline"
    printf 'VM %s baseline updated. Backup: %s\n' "$VMID" "$backup"
)

pve_reboot_pending() { [[ -e /run/qemu-server/$VMID.reboot ]]; }
guard() {
    kernel_ok; profile_ok; artifact_ok
    if [[ -d /sys/module/$MODULE ]]; then
        [[ $(cat /sys/module/"$MODULE"/parameters/mode) == guard ]] || fail 'loaded module is not the enrolled guard interface'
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
live() {
    guard "${1:-}"
    [[ $(owner "$GPU_BDF") == "$DRIVER" && $(owner "$HDA_BDF") == "$DRIVER" ]] || fail 'VM does not own the enrolled pair'
    [[ $(cat /sys/module/"$MODULE"/parameters/faulted) == N ]] || fail 'private driver fault latch set'
    [[ $(cat /sys/module/"$MODULE"/parameters/mode) == guard ]] || fail 'private module is not in guard mode'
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
codec() { timeout 18 "$UTIL" codec "$HDA_BDF" 0x14f11f87 0x8086281c; }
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
scope_capture() {
    local dest=$1 conf id
    mkdir -m 700 -p "$dest/vms"
    printf '%s\n' "$BOOT_ID" > "$dest/boot-id"
    for conf in /etc/pve/qemu-server/*.conf; do
        id=${conf##*/}; id=${id%.conf}; [[ $id == "$VMID" ]] && continue
        cp -- "$conf" "$dest/vms/$id.conf"
        "$UTIL" identity "/run/qemu-server/$id.pid" > "$dest/vms/$id.identity"
    done
    ip -j address | jq -S --arg id "$VMID" '[.[] | select(.ifname | test("^(tap|fwbr|fwpr|fwln)"+$id+"[ip][0-9]+$") | not)]' > "$dest/address.json"
    ip -j route | jq -S . > "$dest/route.json"
    cp /etc/network/interfaces "$dest/interfaces"
}
scope_check() {
    local before=$1 after id conf
    [[ $(cat "$before/boot-id") == "$BOOT_ID" ]] || fail 'boot changed during operation'
    for conf in "$before"/vms/*.conf; do
        [[ -e $conf ]] || continue
        id=${conf##*/}; id=${id%.conf}
        cmp -s "$conf" "/etc/pve/qemu-server/$id.conf" || fail "other VM configuration changed: $id"
        [[ $("$UTIL" identity "/run/qemu-server/$id.pid") == "$(cat "$before/vms/$id.identity")" ]] || fail "other VM identity changed: $id"
    done
    after=$(mktemp -d "$STATE_DIR/scope.XXXXXXXX")
    scope_capture "$after"
    cmp -s <(find "$before/vms" -name '*.conf' -printf '%f\n' | sort) <(find "$after/vms" -name '*.conf' -printf '%f\n' | sort) || fail 'other VM set changed during operation'
    cmp -s "$before/address.json" "$after/address.json" && cmp -s "$before/route.json" "$after/route.json" && cmp -s "$before/interfaces" "$after/interfaces" || fail 'host network changed during operation'
    # Keep the comparison snapshot as evidence; no recursive cleanup is used.
}
snapshot() {
    local dest=$1 d p
    [[ $dest == "$LOG_DIR/"* && $dest != *..* ]] || fail 'invalid evidence path'
    mkdir -m 700 -p "$dest"
    dmesg > "$dest/dmesg.txt"
    journalctl -k -b --no-pager > "$dest/kernel-journal.txt"
    cp "$VM_CONFIG" "$dest/vm.conf"
    mkdir -m 700 -p "$dest/parameters"
    for p in /sys/module/"$MODULE"/parameters/*; do [[ ${p##*/} == exercise ]] || cat "$p" > "$dest/parameters/${p##*/}"; done
    for d in "${DEVICES[@]}"; do printf '%s %s\n' "$d" "$(owner "$d")"; done > "$dest/owners.txt"
    scope_capture "$dest/scope-before"
    printf '%s\n' "$dest" > "$STATE_DIR/active-attempt.tmp"
    mv -T "$STATE_DIR/active-attempt.tmp" "$STATE_DIR/active-attempt"
}
health() {
    local dest=$1
    guard; stopped; native_owners || fail 'native owners not restored'
    native_idle > "$dest/native-engines.txt"
    codec > "$dest/native-codecs.json"
    [[ -z $GATEWAY ]] || ping -n -c 1 -W 1 "$GATEWAY" > "$dest/gateway.txt"
    scope_check "$dest/scope-before"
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
prepare_boot() (
    local loaded=0
    trap 'if [[ $loaded == 1 && -d /sys/module/$MODULE ]]; then rmmod "$MODULE" || true; fi' EXIT
    [[ -f $BOOT_STATE/seed.conf ]] && return
    kernel_ok; profile_ok; artifact_ok; stopped; native_owners || fail 'clean native state required for boot enrollment'
    mkdir -m 700 -p "$BOOT_STATE"
    dmesg > "$BOOT_STATE/earliest-dmesg.txt"
    codec > "$BOOT_STATE/codec-before.json"
    native_idle > "$BOOT_STATE/native-engines.txt"
    capture_native_policy
    [[ ! -e /sys/module/$MODULE ]] || fail 'private module already loaded; seed capture requires an unloaded instance'
    local render p=/sys/module/$MODULE/parameters
    render=$(readlink -f /dev/dri/by-path/pci-"$GPU_BDF"-render)
    [[ -c $render ]] || fail 'native render node missing'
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
        rmmod "$MODULE"; loaded=0; fail 'native seed capture refused'; return
    fi
    local pin freq; pin=$(cat "$p/snapshot_seed_pin"); freq=$(cat "$p/snapshot_seed_freq")
    (( (pin & 0x80000000) && !(pin & ~0xb01ff1ff) && freq == 0x8010 )) || { rmmod "$MODULE"; loaded=0; fail 'invalid native seed'; return; }
    printf 'PIN_VALUE=%s\nFREQ_VALUE=%s\n' "$pin" "$freq" > "$BOOT_STATE/seed.conf.tmp"
    rmmod "$MODULE"; loaded=0
    codec > "$BOOT_STATE/codec-after.json"
    mv -T "$BOOT_STATE/seed.conf.tmp" "$BOOT_STATE/seed.conf"
    : "$loaded"
)
module_unused() {
    local sys=${1:-/sys/module/$MODULE} pci=${2:-/sys/bus/pci/drivers/$DRIVER} holders bound
    [[ $(cat "$sys/refcnt") == 0 ]] || fail 'private module still referenced'
    holders=$(find "$sys/holders" -mindepth 1 -maxdepth 1 -print -quit)
    [[ -z $holders ]] || fail 'private module has holders'
    bound=$(find "$pci" -mindepth 1 -maxdepth 1 -regextype posix-extended -regex '.*/[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]' -print -quit)
    [[ -z $bound ]] || fail 'private PCI devices still bound'
}
read_seed() {
    pin=$(sed -n 's/^PIN_VALUE=//p' "$BOOT_STATE/seed.conf"); freq=$(sed -n 's/^FREQ_VALUE=//p' "$BOOT_STATE/seed.conf")
    [[ $pin =~ ^[1-9][0-9]{0,9}$ && $freq == 32784 ]] || fail 'invalid seed'
    (( (pin & 0x80000000) && !(pin & ~0xb01ff1ff) )) || fail 'invalid seed pin'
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
handoff() {
    guard
    if [[ $MODULE_ORIGIN == dkms-installed ]]; then
        stopped; native_owners || fail 'native owners required'
        cache_dkms_module
        kernel_resolve
    fi
    prepare_boot; stopped; native_owners || fail 'native owners required'
    native_idle > /dev/null; codec > /dev/null
    if [[ -d /sys/module/$MODULE ]]; then
        if [[ $(cat /sys/module/"$MODULE"/parameters/faulted) == Y ]]; then
            module_unused; native_idle > /dev/null; codec > /dev/null; kernel_ok; stopped
            rmmod "$MODULE"; load_module
            module_unused; codec > /dev/null
            for p in gpu_opens hda_opens real_reset_passes unexpected_notifies; do [[ $(cat /sys/module/"$MODULE"/parameters/"$p") == 0 ]] || fail 'unexpected activity after private reload'; done
        fi
    else load_module; fi
    local rc d
    if compgen -G '/dev/snd/*' > /dev/null; then rc=0; fuser /dev/snd/* >/dev/null 2>&1 || rc=$?; [[ $rc == 1 ]] || fail 'sound devices busy or fuser failed'; fi
    if compgen -G '/dev/mtd*' > /dev/null; then rc=0; fuser /dev/mtd* >/dev/null 2>&1 || rc=$?; [[ $rc == 1 ]] || fail 'MTD devices busy or fuser failed'; fi
    ! awk '{print $1}' /proc/mounts | grep -q mtd || fail 'MTD filesystem mounted'
    for d in "$GPU_BDF" "$HDA_BDF"; do printf 'on\n' > "/sys/bus/pci/devices/$d/power/control"; done
    unbind_device "$HDA_BDF"; unbind_device "$GPU_BDF"
    for d in "${AUX[@]}"; do unbind_device "$d"; done
    "$UTIL" pci-command "$GPU_BDF" clear-master
    for d in "$HDA_BDF" "$GPU_BDF"; do printf '%s\n' "$DRIVER" > "/sys/bus/pci/devices/$d/driver_override"; bind_device "$d" "$DRIVER"; done
}
restore_native() {
    kernel_ok; stopped
    [[ -f $BOOT_STATE/seed.conf ]] || fail 'current boot native policy missing'
    local d i override control
    for d in "$HDA_BDF" "$GPU_BDF"; do
        [[ $(owner "$d") == "$DRIVER" || $(owner "$d") == none || $(owner "$d") == i915 || $(owner "$d") == snd_hda_intel ]] || fail 'unexpected pair owner'
        [[ $(owner "$d") != "$DRIVER" ]] || unbind_device "$d"
        override=$(cat "$BOOT_STATE/native/$d/driver_override"); [[ $override != '(null)' ]] || override=
        printf '%s\n' "$override" > "/sys/bus/pci/devices/$d/driver_override"
        [[ $(owner "$d") != none ]] || "$UTIL" pci-command "$d" memory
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
    "$UTIL" descendant "$pid" "$start" || return 0
    expected=$(jq -er .stop_token "$STATE_DIR/auto-attempt.json"); now=$("$UTIL" stop-token "$VMID")
    if [[ $expected != "$now" || -e $STATE_DIR/INHIBIT ]]; then
        printf '%s\n' "$expected" > "$STATE_DIR/auto-cancelled"
        fail 'automatic start cancelled by operator stop'; return 75
    fi
    printf 'idisp: automatic start intent checked under PVE configuration lock\n'
}

driver_paths() {
    sys=/sys/module/$MODULE
    pci=/sys/bus/pci/drivers/$DRIVER
    vm_lock=/run/lock/qemu-server/lock-$VMID.conf
}
driver_idle() {
    stopped
    native_owners || fail 'all four devices must be back on native drivers'
    [[ ! -e $STATE_DIR/auto-attempt.json && ! -e $STATE_DIR/INHIBIT ]] || fail 'automatic start pending or recovery inhibited'
    root_file_ok "$STATE_DIR/recovery-state.json"
    jq -e --arg boot "$BOOT_ID" '.boot==$boot and .phase=="idle" and .locked==false' \
        "$STATE_DIR/recovery-state.json" >/dev/null || fail 'recovery must be idle and unlocked for this boot'
    native_idle >/dev/null
    codec >/dev/null
}
driver_loaded_ok() {
    local p=$sys/parameters src
    src=$(modinfo -F srcversion "$MODULE_FILE")
    [[ -n $src && $(cat "$sys/srcversion") == "$src" ]] || fail 'loaded srcversion differs from the selected module'
    [[ $(cat "$p/mode") == guard && $(cat "$p/faulted") == N ]] || fail 'expected a healthy guard module'
    [[ $(cat "$p/pin_value") == "$pin" && $(cat "$p/freq_value") == "$freq" ]] || fail 'loaded module seed differs'
    module_unused "$sys" "$pci"
}
driver_exchange() {
    mv -T --exchange --no-copy -- "$1" "$2"
}
# Keep the old selection in place until the new guard has passed every check.
# The directory inode also tells the EXIT handler if a signal raced the rename.
driver_restore() {
    kernel_ok; stopped; native_owners || fail 'native owners required for recovery'
    if [[ $(stat -c %i "$stage") == "$old_inode" ]]; then
        driver_exchange "$stage" "$BOOT_STATE/dkms"
    fi
    kernel_resolve
    [[ $MODULE_ORIGIN == dkms-boot && $MODULE_SHA256 == "$old_hash" ]] || fail 'previous selection changed'
    if (( removed )) && [[ -d $sys ]]; then
        module_unused "$sys" "$pci"
        rmmod "$MODULE"
    fi
    if (( was_loaded )); then
        if [[ ! -d $sys ]]; then load_module "$sys"; fi
        driver_loaded_ok
    fi
}
driver_finish() {
    local result=$1
    trap - EXIT
    trap '' HUP INT TERM
    if (( armed )); then
        set +e
        ( set -e; driver_restore )
        if (( $? != 0 )); then
            printf 'idisp: recovery incomplete. Keep VM %s stopped and inspect %s and %s\n' "$VMID" "$BOOT_STATE/dkms" "$stage" >&2
            exit 1
        fi
        echo 'idisp: previous boot selection and module state restored' >&2
        result=1
    fi
    if (( temporary )); then rm -rf -- "$stage"; fi
    exit "$result"
}
driver_update() (
    local option=$1 sys pci vm_lock vmfd running old_hash old_inode stage= name expected pin freq p src
    local temporary=0 armed=0 was_loaded=0 removed=0
    [[ $EXPECTED_KERNEL == auto ]] || fail 'driver-update cannot replace a pinned module'
    driver_paths
    # PVE holds this same flock through pre-start. Never invoke qm under it.
    root_file_ok "$vm_lock"
    exec {vmfd}<"$vm_lock"
    flock -n "$vmfd" || fail 'PVE VM configuration is busy'
    kernel_resolve
    [[ $MODULE_ORIGIN == dkms-boot ]] || fail "driver-update requires dkms-boot, found $MODULE_ORIGIN"
    running=$EXPECTED_KERNEL old_hash=$MODULE_SHA256
    old_inode=$(stat -c %i "$BOOT_STATE/dkms")
    guard
    driver_idle
    root_file_ok "$BOOT_STATE/seed.conf"
    read_seed
    if [[ -d $sys ]]; then
        driver_loaded_ok
        was_loaded=1
    fi
    trap 'driver_finish "$?"' EXIT
    trap 'exit 130' HUP INT TERM
    if [[ $option == --rollback ]]; then
        [[ -e $BOOT_STATE/dkms/previous ]] || fail 'no previous module recorded for this boot'
        root_file_ok "$BOOT_STATE/dkms/previous"
        read -r name expected < "$BOOT_STATE/dkms/previous"
        [[ $name =~ ^driver-[a-zA-Z0-9]{8}$ && $expected =~ ^[0-9a-f]{64}$ ]] || fail 'invalid previous selection'
        stage=$BOOT_STATE/$name
        boot_module "$stage" "$running"
        [[ $MODULE_SHA256 == "$expected" ]] || fail 'previous module digest changed'
    else
        dkms_candidate "$running"
        stage=$(mktemp -d "$BOOT_STATE/driver-XXXXXXXX")
        temporary=1
        stage_dkms_module "$stage"
        printf '%s %s\n' "${stage##*/}" "$old_hash" > "$stage/previous"
        boot_module "$stage" "$running"
    fi
    artifact_ok
    src=$(modinfo -F srcversion "$MODULE_FILE")
    [[ -n $src && $(modinfo -F name "$MODULE_FILE") == "$MODULE" ]] || fail 'target module identity missing'
    printf 'Current boot SHA256: %s\nTarget SHA256: %s\nTarget srcversion: %s\n' "$old_hash" "$MODULE_SHA256" "$src"
    if [[ $old_hash == "$MODULE_SHA256" ]]; then
        echo 'idisp: boot selection already current, nothing changed'
        exit 0
    fi
    # Exercise the exact filesystem operation before unloading anything.
    local probe
    probe=$(mktemp -d "$BOOT_STATE/.exchange-XXXXXXXX")
    mkdir "$probe/a" "$probe/b"
    if ! driver_exchange "$probe/a" "$probe/b"; then
        rmdir "$probe/a" "$probe/b" "$probe"
        fail 'atomic directory exchange unavailable'
    fi
    rmdir "$probe/a" "$probe/b" "$probe"
    if [[ $option == --check ]]; then
        echo 'idisp: preflight passed, no module or selection changed'
        exit 0
    fi
    guard
    driver_idle
    armed=1
    if (( was_loaded )); then
        module_unused "$sys" "$pci"
        rmmod "$MODULE"
    fi
    removed=1
    load_module "$sys"
    driver_loaded_ok
    for p in gpu_opens hda_opens real_reset_passes unexpected_notifies; do
        [[ $(cat "$sys/parameters/$p") == 0 ]] || fail 'unexpected activity after private reload'
    done
    driver_idle
    driver_exchange "$BOOT_STATE/dkms" "$stage"
    armed=0 temporary=0
    printf 'idisp: dkms-boot now uses %s. VM %s remains stopped.\n' "$src" "$VMID"
)

dkms_step() {
    local log=$1 rc
    shift
    if dkms "$@" >> "$log" 2>&1; then return 0; else rc=$?; fi
    tail -n 20 "$log" >&2
    printf 'idisp: dkms %s failed (exit %d). See %s\n' "$1" "$rc" "$log" >&2
    return "$rc"
}

admin_main() {
    require_root
    [[ $# -ge 2 ]] || { echo 'usage: idisp-ctl ACTION CONFIG [ARG]' >&2; exit 2; }
    action=$1; arg=${3:-}
    case $action in
        driver-update|kernel-status|kernel-approve|dkms-install|dkms-remove|dkms-status|status) load_config "$2" raw ;;
        *) load_config "$2" ;;
    esac
    case $action in
        driver-update|kernel-approve|kernel-auto|dkms-install|dkms-remove|re-enroll)
            local adminfd
            exec {adminfd}<"$STATE_DIR"
            flock -n "$adminfd" || fail 'another administration operation is running'
            ;;
    esac
    unit=pve-idisp-recover@$VMID.service
    api_config() { pvesh get "/nodes/$(basename "$(readlink -f /etc/pve/local)")/qemu/$VMID/config" --output-format json; }
    init_dirs() { install -d -m 0700 "$STATE_DIR" "$STATE_DIR/modules" "$STATE_DIR/install" "$STATE_DIR/boot" "$LOG_DIR"; }
    check_stopped_native() { kernel_ok; profile_ok; stopped; native_owners || fail 'native owners required'; }
    case $action in
        driver-update)
            [[ $# == 2 || ( $# == 3 && ( $arg == --check || $arg == --rollback ) ) ]] ||
                fail 'usage: idisp-ctl driver-update CONFIG [--check | --rollback]'
            driver_update "$arg"
            ;;
        re-enroll)
            [[ $# == 2 ]] || fail 'usage: idisp-ctl re-enroll CONFIG'
            re_enroll
            ;;
        kernel-auto)
            kernel_ok; profile_ok; artifact_ok
            if [[ $MODULE_ORIGIN != pinned ]]; then
                printf 'Automatic selection already enabled (%s). Approval records unchanged.\n' "$MODULE_ORIGIN"
                return 0
            fi
            if [[ ! -e $STATE_DIR/kernels/$EXPECTED_KERNEL ]]; then kernel_record "$MODULE_FILE" imported-enrolled-artifact; fi
            local enrolled_hash=$MODULE_SHA256
            kernel_resolve
            [[ $MODULE_SHA256 == "$enrolled_hash" ]] || fail 'existing approval selects a different module'
            kernel_enable_auto
            printf 'Automatic kernel selection enabled; active module unchanged.\n'
            ;;
        kernel-status)
            printf 'Running kernel: %s\nConfigured kernel: %s\n' "$(uname -r)" "$EXPECTED_KERNEL"
            local manifest
            for manifest in "$STATE_DIR"/kernels/*/approved.json; do
                [[ ! -e $manifest ]] || jq -c '{kernel,profile,sha256,approval,origin}' "$manifest"
            done
            if [[ $EXPECTED_KERNEL == auto ]]; then kernel_resolve; fi
            printf 'Selection source: %s\n' "$MODULE_ORIGIN"
            printf 'Selected kernel: %s\nSelected module: %s\nSelected hash: %s\n' "$EXPECTED_KERNEL" "$MODULE_FILE" "$MODULE_SHA256"
            ;;
        kernel-approve)
            # Explicit operator approval after the target kernel's hardware
            # validation. This command checks the stopped native boundary but
            # does not claim to automate guest/FLR lifecycle validation.
            root_file_ok "$arg"
            stopped; native_owners || fail 'stopped native device ownership required'
            [[ ! -d /sys/module/$MODULE ]] || fail 'private module must be unloaded before approving a new artifact'
            EXPECTED_KERNEL=$(uname -r)
            [[ $EXPECTED_KERNEL =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-pve$ ]] || fail 'invalid kernel release'
            MODULE_FILE=$arg MODULE_SHA256=$(sha256sum "$arg" | cut -d' ' -f1)
            kernel_ok; profile_ok; artifact_ok
            native_idle >/dev/null; codec >/dev/null
            kernel_record "$MODULE_FILE" operator-validated-artifact replace
            kernel_resolve; kernel_enable_auto
            printf 'Kernel approval recorded; module will be selected on protected start. VM remains stopped.\n'
            ;;
        dkms-install)
            command -v dkms >/dev/null || fail 'install the dkms package first'
            # Registration must also work when it is needed to bootstrap
            # auto mode on a new ABI with no installed module yet.
            if [[ $EXPECTED_KERNEL == auto ]]; then
                EXPECTED_KERNEL=$(uname -r)
                if [[ -e $STATE_DIR/kernels/$EXPECTED_KERNEL || -L $STATE_DIR/kernels/$EXPECTED_KERNEL ||
                      -e $BOOT_STATE/dkms || -L $BOOT_STATE/dkms ]]; then
                    kernel_resolve
                else
                    MODULE_FILE=
                fi
            fi
            kernel_ok; profile_ok
            [[ -d $arg ]] || fail 'source root required'
            local source_root version destination record path
            source_root=$(readlink -f -- "$arg")
            [[ $source_root =~ ^/[a-zA-Z0-9_./-]+$ && $source_root != *..* ]] || fail 'source path must be absolute without spaces or traversal'
            version=$(cat "$source_root/VERSION")
            [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]] || fail 'invalid source version'
            grep -Fx "PACKAGE_VERSION=\"$version\"" "$source_root/packaging/dkms.conf" >/dev/null || fail 'DKMS/source versions differ'
            destination=/usr/src/pve-idisp-guard-$version
            [[ ! -e $destination ]] || fail 'DKMS source already exists; inspect registration rather than overwriting it'
            record=$STATE_DIR/install/dkms-$version-$(date +%s%N)
            mkdir -m 700 -p "$record"
            cp "$CONFIG" "$record/config-before"
            if [[ -n $MODULE_FILE ]]; then sha256sum "$MODULE_FILE" > "$record/enrolled-module-before.sha256"; fi
            dkms status > "$record/status-before.txt"
            install -d -m 0755 "$destination" "$destination/src/driver" "$destination/packaging"
            for path in "$source_root"/src/driver/*.c "$source_root"/src/driver/*.h "$source_root"/src/driver/Makefile; do
                [[ $path != *.mod.c ]] || continue
                [[ -f $path && ! -L $path ]] || fail 'invalid kernel source entry'
                install -m 0644 "$path" "$destination/src/driver/"
            done
            install -m 0644 "$source_root/packaging/dkms.conf" "$destination/dkms.conf"
            install -m 0644 "$source_root/packaging/dkms.mk" "$destination/packaging/"
            install -m 0644 "$source_root/VERSION" "$source_root/LICENSE" "$source_root/THIRD_PARTY.md" "$destination/"
            dkms_step "$record/dkms.log" add -m pve-idisp-guard -v "$version" || return $?
            dkms_step "$record/dkms.log" build -m pve-idisp-guard -v "$version" -k "$EXPECTED_KERNEL" || return $?
            dkms_step "$record/dkms.log" install -m pve-idisp-guard -v "$version" -k "$EXPECTED_KERNEL" || return $?
            cmp "$CONFIG" "$record/config-before"
            if [[ -n $MODULE_FILE ]]; then sha256sum -c "$record/enrolled-module-before.sha256" >> "$record/dkms.log"; fi
            dkms status -m pve-idisp-guard | tee "$record/status-after.txt"
            printf 'DKMS registered. Enrolled module and configuration unchanged; log: %s\n' "$record"
            ;;
        dkms-status)
            command -v dkms >/dev/null || fail 'dkms is not installed'
            dkms status -m pve-idisp-guard
            if [[ $EXPECTED_KERNEL == auto ]]; then kernel_resolve; fi
            printf 'Selection source: %s\nSelected kernel: %s\nSelected artifact: %s\nSelected hash: %s\n' "$MODULE_ORIGIN" "$EXPECTED_KERNEL" "$MODULE_FILE" "$MODULE_SHA256"
            printf 'DKMS module for selected kernel: '
            modinfo -k "$EXPECTED_KERNEL" -n "$MODULE" || true
            ;;
        dkms-remove)
            command -v dkms >/dev/null || fail 'dkms is not installed'
            [[ $arg =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[a-zA-Z0-9.]+)?$ ]] || fail 'DKMS version required'
            dkms remove -m pve-idisp-guard -v "$arg" --all
            printf 'DKMS version removed; source, enrolled private artifact and recovery logs retained.\n'
            ;;
        check)
            kernel_ok; profile_ok
            printf 'VM %s\nKernel %s\nGPU %s\nHDA %s\n' "$VMID" "$(uname -r)" "$(owner "$GPU_BDF")" "$(owner "$HDA_BDF")"
            ;;
        prepare)
            [[ -d $arg ]] || fail 'artifact directory required'
            check_stopped_native
            init_dirs
            [[ ! -e $STATE_DIR/install/original.json ]] || fail 'installation already prepared'
            dmesg > "$STATE_DIR/install/earliest-dmesg.txt"
            cp "$arg/pve_idisp_live.ko" "$STATE_DIR/modules/"
            artifact_ok
            api_config > "$STATE_DIR/install/original.json"
            cp "$VM_CONFIG" "$STATE_DIR/install/original.conf"
            prepare_boot
            printf 'Prepared state: %s. VM configuration unchanged.\n' "$STATE_DIR"
            ;;
        activate)
            check_stopped_native; artifact_ok; codec > "$STATE_DIR/install/activate-codecs.json"
            [[ -f $BOOT_STATE/seed.conf ]] || prepare_boot
            api_config > "$STATE_DIR/install/before-activate.json"
            [[ $(jq -r 'has("lock")' "$STATE_DIR/install/before-activate.json") == false ]] || fail 'PVE VM configuration lock present'
            [[ $(jq -er .hostpci0 "$STATE_DIR/install/before-activate.json") == "$GPU_BDF"* && $(jq -er .hostpci1 "$STATE_DIR/install/before-activate.json") == "$HDA_BDF"* ]] || fail 'hostpci0/hostpci1 differ from enrolled pair'
            old_hook=$(jq -r '.hookscript // ""' "$STATE_DIR/install/before-activate.json")
            [[ -z $old_hook || $arg == --replace-hook ]] || fail 'existing hook requires explicit replacement or integration'
            args=$(jq -r '.args // ""' "$STATE_DIR/install/before-activate.json")
            [[ $args != *-action* && $args != *-no-reboot* ]] || fail 'conflicting QEMU action policy'
            channel="-qmp unix:$QMP_SOCKET,server=on,wait=off"
            if [[ $args != *"$channel"* ]]; then
                [[ $args != *idisp-qmp* ]] || fail 'conflicting event channel'
                args="${args:+$args }$channel"
            fi
            args="$args -action reboot=shutdown"
            hook_id="$STORAGE:snippets/pve-idisp-guard-$VMID.sh"
            hook_path=$(pvesm path "$hook_id")
            [[ ! -e $hook_path ]] || fail 'generated hook path already exists'
            printf '#!/bin/bash\nexec %q hook %q "$@"\n' "$CTL" "$CONFIG" > "$STATE_DIR/install/new-hook.sh"
            install -m 0755 "$STATE_DIR/install/new-hook.sh" "$hook_path"
            gpu=$(jq -er '.hostpci0 | split(",") | map(select(startswith("driver=")|not)) | .+["driver=keep"] | join(",")' "$STATE_DIR/install/before-activate.json")
            hda=$(jq -er '.hostpci1 | split(",") | map(select(startswith("driver=")|not)) | .+["driver=keep"] | join(",")' "$STATE_DIR/install/before-activate.json")
            jq -n --arg gpu "$gpu" --arg hda "$hda" --arg args "$args" --arg hook "$hook_id" '{hostpci0:$gpu,hostpci1:$hda,args:$args,hookscript:$hook}' > "$STATE_DIR/install/owned.json"
            digest=$(jq -er .digest "$STATE_DIR/install/before-activate.json")
            qm set "$VMID" --digest "$digest" --hostpci0 "$gpu" --hostpci1 "$hda" --args "$args" --hookscript "$hook_id"
            api_config > "$STATE_DIR/install/after-activate.json"
            for key in hostpci0 hostpci1 args hookscript; do [[ $(jq -er --arg k "$key" '.[$k]' "$STATE_DIR/install/after-activate.json") == "$(jq -er --arg k "$key" '.[$k]' "$STATE_DIR/install/owned.json")" ]] || fail 'activation verification failed'; done
            cp "$VM_CONFIG" "$STATE_DIR/expected-vm.conf"
            printf 'Activated VM %s hook and QEMU policy. VM remains stopped.\n' "$VMID"
            ;;
        enable)
            guard
            systemctl daemon-reload
            systemctl enable --now "$unit"
            ;;
        disable)
            systemctl disable --now "$unit"
            "$UTIL" action "$CONFIG" reset || true
            printf 'Controller disabled. Remove launch arguments with rollback after the VM is stopped.\n'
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
            "$UTIL" action "$CONFIG" reset || true
            ;;
        status)
            systemctl show "$unit" -p ActiveState -p SubState -p Result
            [[ ! -f $STATE_DIR/recovery-state.json ]] || jq . "$STATE_DIR/recovery-state.json"
            ;;
        rollback)
            systemctl disable --now "$unit" || true
            "$UTIL" action "$CONFIG" reset || true
            check_stopped_native
            api_config > "$STATE_DIR/install/before-rollback.json"
            for key in hostpci0 hostpci1 args hookscript; do
                [[ $(jq -r --arg k "$key" '.[$k] // ""' "$STATE_DIR/install/before-rollback.json") == "$(jq -r --arg k "$key" '.[$k] // ""' "$STATE_DIR/install/owned.json")" ]] || fail "owned field changed: $key"
            done
            changes=(); deletes=()
            for key in hostpci0 hostpci1 args hookscript; do
                if jq -e --arg k "$key" 'has($k)' "$STATE_DIR/install/before-activate.json" >/dev/null; then changes+=("--$key" "$(jq -r --arg k "$key" '.[$k]' "$STATE_DIR/install/before-activate.json")"); else deletes+=("$key"); fi
            done
            [[ ${#deletes[@]} == 0 ]] || changes+=(--delete "$(IFS=,; echo "${deletes[*]}")")
            qm set "$VMID" --digest "$(jq -er .digest "$STATE_DIR/install/before-rollback.json")" "${changes[@]}"
            cp "$VM_CONFIG" "$STATE_DIR/install/rolled-back.conf"
            printf 'Owned VM fields restored. Logs, backups and unused binaries retained.\n'
            ;;
        *) echo 'unknown action' >&2; exit 2 ;;
    esac

}
runtime_main() {
    require_root
    [[ ${1:-} == --config && $# -ge 3 ]] || { echo 'usage: idisp-ctl --config FILE ACTION [ARG]' >&2; exit 2; }
    load_config "$2"; action=$3; arg=${4:-}
    case $action in
        guard) [[ ! -e $STATE_DIR/INHIBIT ]]; guard "$arg" ;;
        live) live "$arg" ;;
        ready) stopped; native_owners ;;
        snapshot) snapshot "$arg" ;;
        scope-check) scope_check "$arg" ;;
        health) health "$arg" ;;
        restore) restore_native ;;
        unlock-check) guard; if [[ $("$UTIL" identity "$PID_FILE") == '0 0' ]]; then native_owners; native_idle > /dev/null; codec > /dev/null; else live; fi ;;
        start)
            guard; stopped; native_owners
            [[ $("$UTIL" stop-token "$VMID") == "$arg" ]] || exit 75
            read -r launcher_pid launcher_start < <("$UTIL" proc "$BASHPID")
            jq -n --arg token "$arg" --argjson pid "$launcher_pid" --argjson start "$launcher_start" '{launcher_pid:$pid,launcher_start:$start,stop_token:$token}' > "$STATE_DIR/auto-attempt.json.tmp"
            mv -T "$STATE_DIR/auto-attempt.json.tmp" "$STATE_DIR/auto-attempt.json"
            trap 'rm -f -- "$STATE_DIR/auto-attempt.json"' EXIT
            result=0; qm start "$VMID" || result=$?
            if (( result != 0 )) && [[ -f $STATE_DIR/auto-cancelled && $(cat "$STATE_DIR/auto-cancelled") == "$arg" ]]; then exit 75; fi
            exit "$result"
            ;;
        *) echo 'unknown runtime action' >&2; exit 2 ;;
    esac

}
hook_main() {
    require_root
    [[ $# == 3 ]] || exit 2
    load_config "$1"
    [[ $2 == "$VMID" ]] || exit 2
    run=$LOG_DIR/hook-$3-$(date +%s%N)
    mkdir -m 700 -p "$run"
    dmesg > "$run/dmesg-before.txt"
    exec > >(tee -a "$run/hook.log") 2>&1
    case $3 in
        pre-start)
            auto_gate; guard
            trap 'result=$?; trap - ERR; "$CTL" --config "$CONFIG" restore > "$run/restore-after-refusal.txt" 2>&1 || true; exit "$result"' ERR
            handoff
            auto_gate
            trap - ERR
            ;;
        post-start) live ;;
        post-pci-prepare) : ;;
        pre-stop) date --iso-8601=ns > "$STATE_DIR/manual-stop-observed" ;;
        post-stop) restore_native > "$run/native-restore.txt" ;;
        *) printf 'idisp: advisory hook phase %s\n' "$3" ;;
    esac
    dmesg > "$run/dmesg-after.txt"

}
# Sourcing exposes functions for isolated tests and the optional scope monitor.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    mode=${1:-}; [[ $# -gt 0 ]] || exit 2; shift
    case $mode in
        admin) admin_main "$@" ;;
        runtime) runtime_main "$@" ;;
        hook) hook_main "$@" ;;
        *) echo 'invalid control dispatch mode' >&2; exit 2 ;;
    esac
fi
