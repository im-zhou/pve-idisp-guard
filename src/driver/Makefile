obj-m += pve_idisp_live.o
pve_idisp_live-y := pair_live_main.o pair_display.o pair_native_snapshot.o pair_mmio.o pair_live_quiesce.o pair_hw.o pair_rebuild.o vfio_pci_core.o vfio_pci_config.o vfio_pci_intrs.o vfio_pci_rdwr.o vfio_pci_igd.o
ccflags-y += -include $(src)/pair_namespace.h
CFLAGS_pair_live_main.o += -DIDISP_VERSION=\"$(file <$(src)/../../VERSION)\"
