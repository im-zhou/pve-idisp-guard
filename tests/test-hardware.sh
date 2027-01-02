#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
base=$(mktemp -d "$PWD/build/hardware.XXXXXXXX")
trap 'rm -rf -- "$base"' EXIT
# Redirect sysfs in this fixture only. No installed driver or VM configuration.
source <(sed 's|/sys/bus/pci/devices|$base/pci|g; s|/proc/sys/kernel/tainted|$base/taint|g' runtime/idisp-functions.sh)
IDISP_HOME=$base/unused
require_root() { :; }
uname() { echo 7.0.14-37-pve; }
snapshot_render() { echo /dev/dri/renderD129; }
codec() {
    echo query >> "$base/probes"
    echo '[{"device":"/dev/snd/hwC12D2","vendor_response":"0x8086281c"}]'
}
echo 0 > "$base/taint"
load_driver
gpu=$base/pci/$GPU_BDF
hda=$base/pci/$HDA_BDF
group=$hda/iommu_group/devices
drm=$gpu/drm/card3
mkdir -p "$group"/0000:00:1f.{0,3,4,5} "$drm"/card3-{DP-1,HDMI-A-1,eDP-1}
for i in "${!DEVICES[@]}"; do
    path=$base/pci/${DEVICES[i]}
    mkdir -p "$path" "$base/drivers/${NATIVE[i]}"
    ln -s "$base/drivers/${NATIVE[i]}" "$path/driver"
done
echo 0x8086 > "$gpu/vendor"; echo 0x46a6 > "$gpu/device"
echo 0x8086 > "$hda/vendor"; echo 0x51c8 > "$hda/device"
echo flr > "$gpu/reset_method"
echo enabled > "$drm/card3-DP-1/enabled"
echo enabled > "$drm/card3-HDMI-A-1/enabled"
echo disabled > "$drm/card3-eDP-1/enabled"
profile_ok
admin_main hardware-check > "$base/result"
grep -Fq 'PASS Display codec D2 /dev/snd/hwC12D2 0x8086281c' "$base/result"
grep -Fq 'PASS Enabled card3-DP-1' "$base/result"
grep -Fq 'PASS Enabled card3-HDMI-A-1' "$base/result"
[[ ! -e $IDISP_HOME && $(cat "$base/probes") == query ]]

reject() {
    local rc=0
    admin_main hardware-check > "$base/result" 2>&1 || rc=$?
    [[ $rc == 1 ]]
    grep -Fq "FAIL $1" "$base/result"
}
echo enabled > "$drm/card3-eDP-1/enabled"
reject 'Enabled card3-eDP-1'
for path in "$drm"/*/enabled; do echo disabled > "$path"; done
reject 'Light an external display'
echo enabled > "$drm/card3-DP-1/enabled"
mkdir "$group/0000:00:1f.6"
reject 'HDA IOMMU group'
rmdir "$group/0000:00:1f.6"
echo pm > "$hda/reset_method"
reject 'HDA reset methods pm'
: > "$hda/reset_method"
admin_main hardware-check > "$base/result"
: > "$gpu/reset_method"
reject 'GPU needs an enabled PCI reset method'
echo flr > "$gpu/reset_method"
(
    codec() { echo '[]'; return 1; }
    reject 'Display codec D2'
)
: > "$base/probes"
echo 128 > "$base/taint"
reject 'Kernel'
echo 0 > "$base/taint"
echo 0xa7a0 > "$gpu/device"
reject "GPU $GPU_BDF 8086:a7a0"
if profile_ok 2>/dev/null; then exit 1; fi
echo 0x46a6 > "$gpu/device"
echo 0x54c8 > "$hda/device"
reject "HDA $HDA_BDF 8086:54c8"
if profile_ok 2>/dev/null; then exit 1; fi
echo 0x51c8 > "$hda/device"
mkdir "$base/drivers/vfio-pci"
ln -sfn "$base/drivers/vfio-pci" "$hda/driver"
reject "Driver $HDA_BDF vfio-pci"
grep -Fq 'SKIP Codec' "$base/result"
[[ ! -s $base/probes && ! -e $IDISP_HOME ]]
echo 'Native hardware preflight checks passed'
