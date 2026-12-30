#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
source runtime/idisp-functions.sh
STATE_DIR=$(mktemp -d)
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
        STATE_DIR=$1 VM_CONFIG=$1/current VMID=9001
        mode=$2; stopped() { case $mode in running) return 1 ;; race) echo "#changed" >> "$VM_CONFIG" ;; esac; }
        re_enroll' _ "$STATE_DIR" "$1"
}
if run_review running <<<yes >/dev/null 2>&1; then exit 1; fi
if run_review idle <<<no >/dev/null 2>&1; then exit 1; fi
if run_review race <<<yes >/dev/null 2>&1; then exit 1; fi
cmp "$old" "$STATE_DIR/original"
run_review idle <<<yes >/dev/null
cmp "$old" "$VM_CONFIG"
cmp "$old".bak.* "$STATE_DIR/original"
echo 'VM configuration checks passed'
