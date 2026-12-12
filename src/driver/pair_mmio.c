// SPDX-License-Identifier: GPL-2.0-only
/* Compile-only infrastructure. No registration or reset happens on module load.
 * Own core memory_lock -> registry trylock -> sibling memory_lock trylock.
 * No blocking sibling device-set lock, no stale i915/ALSA object, no kallsyms.
 */
#include <linux/fs.h>
#include <linux/err.h>
#include <linux/mm.h>
#include <linux/mutex.h>
#include <linux/pci.h>
#include <linux/sched.h>
#include <linux/string.h>
#include "pair_mmio.h"

static DEFINE_MUTEX(registry_lock);
static struct vfio_pci_core_device *registered_gpu, *registered_hda;
static struct {
	struct vfio_pci_core_device *gpu, *hda;
	struct pair_mmio_actions actions;
	enum vfio_pci_reset_reason reason;
	struct task_struct *owner;
} transaction;

static bool exact(struct vfio_pci_core_device *dev, bool audio)
{
	struct pci_dev *p = dev ? dev->pdev : NULL;

	return p && p->vendor == 0x8086 &&
		p->device == (audio ? 0x51c8 : 0x46a6) &&
		pci_domain_nr(p->bus) == 0 && p->bus->number == 0 &&
		p->devfn == (audio ? PCI_DEVFN(31, 3) : PCI_DEVFN(2, 0));
}

int pair_mmio_publish(struct vfio_pci_core_device *dev)
{
	struct vfio_pci_core_device **slot;
	int ret = 0;

	if (!exact(dev, false) && !exact(dev, true))
		return -ENODEV;
	/* Exact vfio_main.c allocates the inode before ops->init, not on open. */
	if (IS_ERR_OR_NULL(dev->vdev.inode))
		return -EINVAL;
	slot = exact(dev, true) ? &registered_hda : &registered_gpu;
	mutex_lock(&registry_lock);
	if (*slot)
		ret = -EEXIST;
	else
		*slot = dev;
	mutex_unlock(&registry_lock);
	return ret;
}

void pair_mmio_unpublish(struct vfio_pci_core_device *dev)
{
	/* Holding registry_lock for the WHOLE transaction pins registry entries
	 * against this unregister boundary. The containing VFIO object remains
	 * owned by its driver until this function returns. No naked cached pointer
	 * is retained across native/custom driver handoff.
	 */
	mutex_lock(&registry_lock);
	if (registered_gpu == dev)
		registered_gpu = NULL;
	if (registered_hda == dev)
		registered_hda = NULL;
	mutex_unlock(&registry_lock);
}

int pair_mmio_begin(struct vfio_pci_core_device *gpu,
		    enum vfio_pci_reset_reason reason,
		    const struct pair_mmio_actions *actions)
{
	struct vfio_pci_core_device *hda;
	loff_t start = VFIO_PCI_INDEX_TO_OFFSET(VFIO_PCI_BAR0_REGION_INDEX);
	loff_t end = VFIO_PCI_INDEX_TO_OFFSET(VFIO_PCI_ROM_REGION_INDEX);
	int ret;

	lockdep_assert_held_write(&gpu->memory_lock);
	if (!actions || !actions->prepare || !actions->finish)
		return -EINVAL;
	if (!mutex_trylock(&registry_lock))
		return -EBUSY;
	hda = registered_hda;
	if (gpu != registered_gpu || !hda || !exact(gpu, false) ||
	    !exact(hda, true) || transaction.owner ||
	    !gpu->pdev->dev.driver ||
	    gpu->pdev->dev.driver != hda->pdev->dev.driver ||
	    IS_ERR_OR_NULL(gpu->vdev.inode) || IS_ERR_OR_NULL(hda->vdev.inode)) {
		ret = -ENODEV;
		goto unlock_registry;
	}
	if (!down_write_trylock(&hda->memory_lock)) {
		ret = -EBUSY;
		goto unlock_registry;
	}
	/* The candidate prohibits DMA-BUF export. BAR PTE invalidation alone does
	 * not invalidate DMA-BUF aliases, IOEVENTFD writers or active GPU DMA.
	 * Never silently extend the supported mapping policy.
	 */
	if (!list_empty(&gpu->dmabufs) || !list_empty(&hda->dmabufs) ||
	    gpu->ioeventfds_nr || hda->ioeventfds_nr ||
	    gpu->pm_runtime_engaged || hda->pm_runtime_engaged) {
		ret = -EOPNOTSUPP;
		goto unlock_hda;
	}
	unmap_mapping_range(hda->vdev.inode->i_mapping, start, end-start, true);
	transaction.gpu = gpu;
	transaction.hda = hda;
	transaction.actions = *actions;
	transaction.reason = reason;
	transaction.owner = current;
	ret = actions->prepare(actions->context, reason);
	if (!ret)
		return 0; /* Both locks deliberately span the native reset and finish. */
	memset(&transaction, 0, sizeof(transaction));
unlock_hda:
	up_write(&hda->memory_lock);
unlock_registry:
	mutex_unlock(&registry_lock);
	return ret;
}

int pair_mmio_end(struct vfio_pci_core_device *gpu,
		  enum vfio_pci_reset_reason reason, int reset_result)
{
	struct vfio_pci_core_device *hda = transaction.hda;
	int ret;

	lockdep_assert_held_write(&gpu->memory_lock);
	/* Only the matching successful begin may invoke end. A mismatch is a
	 * driver programming error; do not unlock another thread's semaphore.
	 */
	if (transaction.owner != current || transaction.gpu != gpu ||
	    transaction.reason != reason || !hda)
		return -EINVAL;
	lockdep_assert_held(&registry_lock);
	lockdep_assert_held_write(&hda->memory_lock);
	ret = transaction.actions.finish(transaction.actions.context, reason, reset_result);
	memset(&transaction, 0, sizeof(transaction));
	up_write(&hda->memory_lock);
	mutex_unlock(&registry_lock);
	return reset_result ?: ret;
}
