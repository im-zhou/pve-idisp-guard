#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
STATE_DIR=$(mktemp -d "$PWD/build/vm-config.XXXXXXXX")
trap 'rm -rf -- "$STATE_DIR"' EXIT
VMID=9001
VM_CONFIG=$STATE_DIR/current
old=$STATE_DIR/expected-vm.conf
cat > "$old" <<'CONF'
args: -action reboot=shutdown
hostpci0: 0000:00:02.0,driver=keep
hostpci1: 0000:00:1f.3,driver=keep
hookscript: local:snippets/guard.sh
machine: q35
bios: ovmf
cores: 2
CONF
reject() {
    if vm_config_matches "$old" "$VM_CONFIG" "$1"; then
        echo "unexpected match ($1)" >&2
        exit 1
    fi
}
tac "$old" | sed 's/cores: 2/cores: 4/' > "$VM_CONFIG"
printf 'ide2: none,media=cdrom\nagent: 1\n#note\nname: test\nmemory: 4096\n' >> "$VM_CONFIG"
vm_config_matches "$old" "$VM_CONFIG" runtime
cp "$VM_CONFIG" "$old"
sed -i 's/none,/local:iso\/guest.iso,/' "$VM_CONFIG"
vm_config_matches "$old" "$VM_CONFIG" runtime
sed -i '/^ide2:/d' "$VM_CONFIG"
vm_config_matches "$old" "$VM_CONFIG" runtime
# Host startup settings can change independently, even with a CD-ROM removal.
(
    old=$STATE_DIR/before-schedule
    VM_CONFIG=$STATE_DIR/after-schedule
    cp "$STATE_DIR/expected-vm.conf" "$old"
    printf '%s\n' 'boot: order=scsi0;ide2' 'startup: order=2' >> "$old"
    { cat "$old"; echo 'onboot: 1'; } > "$VM_CONFIG"
    vm_config_matches "$old" "$VM_CONFIG" runtime
    sed -i 's/^startup:.*/startup: order=2,up=20/; /^ide2:/d; s/;ide2$//' "$VM_CONFIG"
    vm_config_matches "$old" "$VM_CONFIG" runtime
    vm_config_matches "$VM_CONFIG" "$old" runtime
    sed -i 's/order=scsi0/order=net0;scsi0/' "$VM_CONFIG"
    reject runtime
    sed -i 's/order=net0;scsi0/order=scsi0/; s/^hostpci0:.*/hostpci0: 0000:04:00.0/' "$VM_CONFIG"
    reject runtime
    { cat "$old"; echo 'startup: order=4'; } > "$VM_CONFIG"
    reject runtime
)
# VM 102: PVE also removed ide2 from boot when detaching the ISO drive.
(
    old=$STATE_DIR/with-cd
    VM_CONFIG=$STATE_DIR/without-cd
    sed '/^ide2:/d' "$STATE_DIR/expected-vm.conf" > "$VM_CONFIG"
    cp "$VM_CONFIG" "$old"
    printf '%s\n' 'boot: order=scsi0;ide2' \
        'ide2: local:iso/virtio-win-0.1.302.iso,media=cdrom,size=856810K' >> "$old"
    echo 'boot: order=scsi0' >> "$VM_CONFIG"
    vm_config_matches "$old" "$VM_CONFIG" runtime
    vm_config_matches "$VM_CONFIG" "$old" runtime
    sed -i 's/scsi0;ide2/scsi0;ide2;net0/' "$old"
    reject runtime
    sed -i 's/order=scsi0/order=net0;scsi0/' "$VM_CONFIG"
    reject runtime
    sed -i 's/order=net0;scsi0/order=scsi0;net0/' "$VM_CONFIG"
    vm_config_matches "$old" "$VM_CONFIG" runtime
    grep '^ide2:' "$old" >> "$VM_CONFIG"
    reject runtime
    sed -i 's/^boot:.*/boot: cdn/' "$VM_CONFIG"
    reject runtime
)
(
    old=$STATE_DIR/before-options
    VM_CONFIG=$STATE_DIR/after-options
    cp "$STATE_DIR/expected-vm.conf" "$old"
    cat >> "$old" <<'CONF'
boot: order=scsi0
meta: creation-qemu=11.0,ctime=100,rtime=200,uid=guest-a
scsi0: pool:vm-disk-0,iothread=1,size=32G
net0: virtio,bridge=vmbr0
usb0: host=1-1
hotplug: usb
CONF
    sed 's/ctime=100,rtime=200/ctime=101,rtime=201/; s/iothread=1,size=32G/backup=0,iothread=1,replicate=0,size=64G/; s/hotplug: usb/hotplug: disk,network,usb/' "$old" > "$VM_CONFIG"
    cat >> "$VM_CONFIG" <<'CONF'
tags: laboratory;test
protection: 1
autostart: 0
migrate_speed: 32
migrate_downtime: 0.1
vmstatestorage: local
unused2: pool:detached
cpulimit: 2
cpuunits: 512
affinity: 0-3
sockets: 1
vcpus: 2
balloon: 1024
shares: 1000
allow-ksm: 0
keyboard: en-us
tablet: 1
localtime: 1
startdate: now
CONF
    vm_config_matches "$old" "$VM_CONFIG" runtime
    vm_config_matches "$VM_CONFIG" "$old" runtime
    cp "$VM_CONFIG" "$STATE_DIR/safe"
    for change in 's/vm-disk-0/vm-disk-1/' 's/iothread=1/iothread=0/' 's/size=64G/size=64G,size=1G/' \
                  's/backup=0/backup=0,snapshot=1/' 's/uid=guest-a/uid=guest-b/' 's/creation-qemu=11/creation-qemu=10/' \
                  's/hotplug: disk/hotplug: memory,disk/' 's/bridge=vmbr0/bridge=vmbr1/' 's/host=1-1/host=1-2/'; do
        sed "$change" "$STATE_DIR/safe" > "$VM_CONFIG"
        reject runtime
    done
    for line in 'reboot: 0' 'freeze: 1' 'watchdog: i6300esb' 'vga: none' 'lock: backup' \
                'template: 1' 'startup_extra: x' 'cpulimit: 3' 'unused2: duplicate' 'unknown: value'; do
        { cat "$STATE_DIR/safe"; echo "$line"; } > "$VM_CONFIG"
        reject runtime
    done
    # PVE writes the pending section before snapshots. Keep the latter opaque.
    for note in '#' $'#description\n#second line'; do
        { cat "$STATE_DIR/safe"; printf '\n[PENDING]\n%s\n' "$note"; } > "$VM_CONFIG"
        vm_config_matches "$old" "$VM_CONFIG" runtime
        reject review
        echo 'delete: description' >> "$VM_CONFIG"
        reject runtime
    done
    for pending in 'hostpci2: 00:03.0' 'delete: !tablet' 'delete: unknown' 'delete: tags,tags' \
                   'hotplug: memory' 'lock: migrate' 'name:' $'cores: 1\n[PENDING]\ncores: 4'; do
        { cat "$STATE_DIR/safe"; printf '\n[PENDING]\n%s\n' "$pending"; } > "$VM_CONFIG"
        reject runtime
    done
    printf '\n[base]\ncores: 1\n' >> "$old"
    { cat "$STATE_DIR/safe"; printf '\n[PENDING]\ncores: 4\ndelete: tags,tablet\n\n[base]\ncores: 1\n'; } > "$VM_CONFIG"
    vm_config_matches "$old" "$VM_CONFIG" runtime
    reject review
    cp "$VM_CONFIG" "$STATE_DIR/queued"
    for change in 's/^cores: 1$/cores: 3/' 's/tags,tablet/tags,hostpci0/' 's/tags,tablet/tags,!tablet/' \
                  's/tags,tablet/tags,cores/' 's/^cores: 4$/args: -no-reboot/' 's/^cores: 4$/boot: order=net0/'; do
        sed "$change" "$STATE_DIR/queued" > "$VM_CONFIG"
        reject runtime
    done
)
for key in args hostpci0 hostpci1 hookscript machine bios; do
    sed "/^$key:/s/$/x/" "$old" > "$VM_CONFIG"
    reject runtime
    reject review
done
for line in 'hostpci2: 0000:01:00.0' 'args: duplicate' '[PENDING]' '[snapshot]' 'invalid'; do
    { cat "$old"; echo "$line"; } > "$VM_CONFIG"
    reject runtime
    reject review
done
sed 's/none,media=cdrom/local:disk-1,media=disk/' "$old" > "$VM_CONFIG"
reject runtime
vm_config_matches "$old" "$VM_CONFIG" review
cp "$old" "$STATE_DIR/original"
# Use independent shells so conditional calls cannot suppress Bash errexit.
run_review() {
    bash -ec 'source runtime/idisp-functions.sh
        load_driver
        profile_ok() { :; }; driver_lock() { :; }
        pci_group_number() { if [[ $1 == "$GPU_BDF" ]]; then echo 1; else echo 2; fi; }
        pci_id() { if [[ $1 == "$GPU_BDF" ]]; then echo "$GPU_ID"; else echo "$HDA_ID"; fi; }
        STATE_DIR=$1 VM_CONFIG=$1/current VMID=9001
        IDISP_HOME=$STATE_DIR TMP_DIR=$STATE_DIR/tmp SNAP_DIR=$STATE_DIR/snapshots HISTORY_KEEP=3
        mkdir -p -m 700 "$TMP_DIR" "$SNAP_DIR"
        stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
        mode=$2; stopped() { case $mode in running) return 1 ;; race) echo "#changed" >> "$VM_CONFIG" ;; esac; }
        re_enroll' _ "$STATE_DIR" "$1"
}
if run_review running <<<yes >/dev/null 2>&1; then exit 1; fi
if run_review idle <<<no >/dev/null 2>&1; then exit 1; fi
if run_review race <<<yes >/dev/null 2>&1; then exit 1; fi
cmp "$old" "$STATE_DIR/original"
run_review idle <<<yes >/dev/null
cmp "$old" "$VM_CONFIG"
cmp "$STATE_DIR"/snapshots/baseline/*/expected-vm.conf "$STATE_DIR/original"
echo 'VM configuration checks passed'
