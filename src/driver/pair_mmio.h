/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PVE_PAIR_MMIO_H
#define PVE_PAIR_MMIO_H
#include "pair_core.h"

/* prepare must contain/undo partial changes itself on failure. finish receives
 * the REAL PCI reset result. Callbacks run with both memory locks write-held.
 */
struct pair_mmio_actions {
	int (*prepare)(void *context, enum vfio_pci_reset_reason reason);
	int (*finish)(void *context, enum vfio_pci_reset_reason reason, int result);
	void *context;
};
int pair_mmio_publish(struct vfio_pci_core_device *dev);
/* Must precede core unregister and vfio_put_device; waits for an active guard. */
void pair_mmio_unpublish(struct vfio_pci_core_device *dev);
int pair_mmio_begin(struct vfio_pci_core_device *gpu,
		    enum vfio_pci_reset_reason reason,
		    const struct pair_mmio_actions *actions);
int pair_mmio_end(struct vfio_pci_core_device *gpu,
		  enum vfio_pci_reset_reason reason, int reset_result);
#endif
