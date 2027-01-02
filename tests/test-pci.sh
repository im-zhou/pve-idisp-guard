#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
base=$(mktemp -d "$PWD/build/pci.XXXXXXXX")
trap 'rm -rf -- "$base"' EXIT
source <(sed 's|/sys/bus/pci/devices|$base/pci|g' runtime/idisp-functions.sh)
IDISP_HOME=$base/home
VMID=200 HISTORY_KEEP=3
load_driver
STATE_DIR=$IDISP_HOME/runtime TMP_DIR=$IDISP_HOME/tmp SNAP_DIR=$IDISP_HOME/snapshots
VM_CONFIG=$base/current
old=$STATE_DIR/expected-vm.conf
inventory=$STATE_DIR/expected-pci
mkdir -p "$STATE_DIR" "$TMP_DIR" "$SNAP_DIR" "$DRIVER_DIR"
stat() { if [[ $1 == -c && $2 == %u ]]; then echo 0; else command stat "$@"; fi; }
stopped() { :; }
device() {
    local dev=$base/pci/$1
    mkdir -p "$dev" "$base/groups/$3/devices"
    echo 0x8086 > "$dev/vendor"
    echo "0x$2" > "$dev/device"
    ln -sfn "$base/groups/$3" "$dev/iommu_group"
}
device "$GPU_BDF" 46a6 1
device "$HDA_BDF" 51c8 2
touch "$base/groups/2/devices"/0000:00:1f.{0,3,4,5}
device 0000:00:1f.4 51a3 2
device 0000:03:00.0 2725 3
device 0000:04:00.0 1234 4
device 0000:04:00.1 1235 4
device 0000:05:00.0 2222 1
device 0000:06:00.0 3333 2
device 0000:07:00.0 4444 7
unlink "$base/pci/0000:07:00.0/iommu_group"
cat > "$old" <<'CONF'
hostpci12: 0000:00:02.0,pcie=1,driver=keep
hostpci5: 0000:00:1f.3,driver=keep
args: -action reboot=shutdown
hookscript: local:snippets/guard.sh
CONF
# Exercise the Perl bridge against a fixture instead of a live cluster.
mkdir -p "$base/PVE/Mapping"
export PERL5LIB=$base
cat > "$base/PVE/Mapping/PCI.pm" <<'PERL'
package PVE::Mapping::PCI;
sub config { return {ids => {wifi => {}, conflict => {}}}; }
sub find_on_current_node {
    return [{path => '03:00.0'}, {path => '04:00.0'}] if $_[0] eq 'ambiguous';
    return [] if $_[0] eq 'missing';
    return [{path => $_[0] eq 'conflict' ? '04:00.0;05:00.0' : '0000:03:00.0'}];
}
sub assert_valid { die 'invalid mapping' unless $_[2]; }
1;
PERL
deny() {
    local rc
    set +e
    (set -e; "$@") <<<yes > "$base/error" 2>&1
    rc=$?
    set -e
    if (( rc == 0 )); then cat "$base/error"; echo "unexpected success: $*" >&2; exit 1; fi
}
cp "$old" "$VM_CONFIG"
verify_pci_start
for spec in '00:02.0' '00:1f.4' '05:00.0' '06:00.0' '07:00.0' '08:00.0' '04:00;04:00.1' \
            '03:00.0;00:1F.3' 'mapping=conflict' 'mapping=missing' 'mapping=wifi,host=03:00.0' \
            'mapping=ambiguous' 'mapping=invalid' \
            '03:00.0,host=05:00.0' '03:00.0;' '04:00.8' '03:00.0,pcie=1,pcie=0'; do
    { cat "$old"; echo "hostpci0: $spec"; } > "$VM_CONFIG"
    deny re_enroll
    [[ ! -e $inventory ]]
done
for change in 's/hostpci12/hostpci3/' 's/pcie=1/pcie=0/' 's/driver=keep/driver=default/' \
              's/00:1f.3/03:00.0/' 's/args: /args: -cpu host /'; do
    sed "$change" "$old" > "$VM_CONFIG"
    deny re_enroll
done
# Add a peripheral at index 0 to a baseline created before PCI inventories.
{ cat "$old"; echo 'hostpci0: 03:00.0,pcie=1'; } > "$VM_CONFIG"
deny verify_pci_start
deny vm_config_matches "$old" "$VM_CONFIG" runtime
re_enroll <<<yes
cmp "$old" "$VM_CONFIG"
grep -Fxq 'hostpci0 0000:03:00.0 8086:2725' "$inventory"
verify_pci_start
# Same file, new IOMMU conflict or different ID. Group renumbering alone is OK.
device 0000:03:00.0 2725 1
deny verify_pci_start
device 0000:03:00.0 2725 9
verify_pci_start
device 0000:03:00.0 2222 9
deny verify_pci_start
re_enroll <<<yes
verify_pci_start
sed 's/03:00.0,pcie=1/host=04:00,pcie=1/' "$old" > "$VM_CONFIG"
echo 'hostpci9: mapping=wifi' >> "$VM_CONFIG"
re_enroll <<<yes
verify_pci_start
[[ $(grep -c '^hostpci0 ' "$inventory") == 2 ]]
device 0000:04:00.1 1235 2
deny verify_pci_start
# Removing a missing or conflicting peripheral must remain possible.
sed '/^hostpci0:/d; /^hostpci9:/d' "$old" > "$VM_CONFIG"
re_enroll <<<yes
verify_pci_start
# PCI changes between the review and confirmation must not be published.
cp "$inventory" "$base/previous"
echo 'hostpci3: 03:00.0' >> "$VM_CONFIG"
driver_lock() { device 0000:03:00.0 9999 9; }
deny re_enroll
grep -q 'changed during review' "$base/error"
cmp "$inventory" "$base/previous"
[[ $(wc -l < "$old") == 4 ]]
echo 'PCI role discovery, review and pre-start conflict checks passed'
