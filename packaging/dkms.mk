# SPDX-License-Identifier: GPL-2.0-only
KERNEL_CC ?= gcc-14
SYMBOLS_FILE ?= dkms-undefined-symbols.txt
module_file := src/driver/pve_idisp_live.ko
.PHONY: all
all:
	@test -n "$(KERNEL_VERSION)" && test -n "$(KERNEL_SOURCE_DIR)" && \
		test -f "$(KERNEL_SOURCE_DIR)/Makefile" || { echo "Missing kernel release or headers for $(KERNEL_VERSION)" >&2; exit 1; }
	@echo "Building pve_idisp_live for $(KERNEL_VERSION) with $(KERNEL_CC)"
	nice -n 19 ionice -c 3 $(MAKE) -C "$(KERNEL_SOURCE_DIR)" M="$(CURDIR)/src/driver" CC="$(KERNEL_CC)" W=1 -j1 modules
	@magic=$$(modinfo -F vermagic "$(module_file)") && test "$${magic%% *}" = "$(KERNEL_VERSION)" || \
		{ echo "Module vermagic does not match $(KERNEL_VERSION)" >&2; exit 1; }
	@version=$$(cat VERSION) && test -n "$$version" && \
		test "$$(modinfo -F version "$(module_file)")" = "$$version" || \
		{ echo "Module version does not match VERSION" >&2; exit 1; }
	@nm -u "$(module_file)" > "$(SYMBOLS_FILE)"
	@awk '$$1 == "U" && $$2 ~ /^(_*vfio_pci_|vfio_config_|vfio_vga_)/ { print "Unexpected shared VFIO PCI import", $$2; exit 1 }' "$(SYMBOLS_FILE)" >&2
	@awk '$$1 == "U" && $$2 ~ /^(pci_reset_(bus|slot)|dma_buf_export|pcim_p2pdma_init|pci_enable_sriov)$$/ { print "Unexpected driver import", $$2; exit 1 }' "$(SYMBOLS_FILE)" >&2
