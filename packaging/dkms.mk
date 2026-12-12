# SPDX-License-Identifier: GPL-2.0-only
KERNEL_CC ?= gcc-14
.PHONY: all
all:
	@test -n "$(KERNEL_VERSION)" && test -d "$(KERNEL_SOURCE_DIR)"
	@printf '%s\n' "$(KERNEL_VERSION)" | grep -Eq '^7\.0\.[0-9]+-[0-9]+-pve$$' || { echo 'Unsupported DKMS build range' >&2; exit 1; }
	nice -n 19 ionice -c 3 $(MAKE) -C "$(KERNEL_SOURCE_DIR)" M="$(CURDIR)/src/driver" CC="$(KERNEL_CC)" W=1 -j1 modules
	@nm -u src/driver/pve_idisp_live.ko > dkms-undefined-symbols.txt
	@if grep -Eq ' U (_*vfio_pci_|vfio_config_|vfio_vga_)' dkms-undefined-symbols.txt; then echo 'Unexpected shared VFIO PCI imports' >&2; exit 1; fi
