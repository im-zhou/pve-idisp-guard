obj-m += pve_idisp_live.o
pve_idisp_live-y := pair_live_main.o pair_native_snapshot.o pair_mmio.o pair_live_quiesce.o pair_hw.o pair_rebuild.o vfio_pci_core.o vfio_pci_config.o vfio_pci_intrs.o vfio_pci_rdwr.o vfio_pci_dmabuf.o vfio_pci_igd.o
ccflags-y += -include $(src)/pair_namespace.h
CFLAGS_pair_live_main.o += -DIDISP_VERSION=\"$(file <$(src)/../../VERSION)\"

# Detect the DMA-BUF notification rename in the target headers, including
# vendor backports. Neither path may skip invalidation during revocation.
ifneq ($(shell grep -E '^void[[:space:]]+dma_buf_invalidate_mappings\b' "$(srctree)/include/linux/dma-buf.h"),)
CFLAGS_vfio_pci_dmabuf.o += -DPAIR_HAS_DMA_BUF_INVALIDATE_MAPPINGS
endif
