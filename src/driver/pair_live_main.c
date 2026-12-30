// SPDX-License-Identifier: GPL-2.0-only
/* Fixed ADL-P pair with PRIVATE VFIO PCI core. No shared module replacement.
 * All real PCI function resets are guarded; no HDA/PCH/bus reset is allowed.
 */
#define pr_fmt(fmt) "pve_idisp_live: " fmt
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/mutex.h>
#include <linux/mm.h>
#include <linux/fs.h>
#include "vfio_pci_priv.h"
#include "pair_core_init.h"
#include "pair_hw.h"
#include "pair_mmio.h"
#include "pair_live_quiesce.h"
#include "pair_native_snapshot.h"
static char *mode="guard";
module_param(mode,charp,0400);
MODULE_PARM_DESC(mode,"guard: paired VFIO driver; snapshot: read-only native seed capture, no PCI registration");
static DEFINE_MUTEX(operation_lock);
static unsigned int confirm,pin_value,freq_value;
static unsigned int gpu_opens,gpu_closes,hda_opens,hda_closes,guard_begins[4],guard_ends[4];
static unsigned int real_reset_passes,denied_ops,prepare_notifies,done_notifies,unexpected_notifies,exercise_passes;
static int last_result=-999;
static int hda_close_power_before=-999,hda_close_power_after=-999,hda_close_wake_result=-999;
static unsigned short hda_close_pmcsr_before=0xffff,hda_close_pmcsr_after=0xffff;
static bool faulted,exercise_running;
/* Only report a completed pair after both devices were open together. */
static bool pair_opened;
static struct vfio_pci_core_device *gpu_device;
module_param(confirm,uint,0400);module_param(pin_value,uint,0400);module_param(freq_value,uint,0400);
module_param(gpu_opens,uint,0444);module_param(gpu_closes,uint,0444);
module_param(hda_opens,uint,0444);module_param(hda_closes,uint,0444);
module_param_array(guard_begins,uint,NULL,0444);module_param_array(guard_ends,uint,NULL,0444);
module_param(real_reset_passes,uint,0444);module_param(denied_ops,uint,0444);
module_param(prepare_notifies,uint,0444);module_param(done_notifies,uint,0444);
module_param(unexpected_notifies,uint,0444);module_param(exercise_passes,uint,0444);
module_param(last_result,int,0444);module_param(faulted,bool,0444);
module_param(hda_close_power_before,int,0444);module_param(hda_close_power_after,int,0444);
module_param(hda_close_wake_result,int,0444);
module_param(hda_close_pmcsr_before,ushort,0444);module_param(hda_close_pmcsr_after,ushort,0444);
struct live_device {struct vfio_pci_core_device core;bool audio,opened;};
static struct live_device *to_live(struct vfio_device *d)
{return container_of(d,struct live_device,core.vdev);}
static int prepare(void *context,enum vfio_pci_reset_reason reason)
{
	int ret=pair_live_prepare(reason==VFIO_PCI_RESET_CLOSE,freq_value);
	if(!ret){pair_hw_allow_active_a(pair_live_active_a_proven());ret=pair_hw_prepare(reason==VFIO_PCI_RESET_CLOSE);}
	if(ret){faulted=true;last_result=ret;pair_live_release_forcewake();pair_live_contain();}
	return ret;
}
static int finish(void *context,enum vfio_pci_reset_reason reason,int reset_result)
{
	struct vfio_pci_core_device *g=context;
	bool live=reason!=VFIO_PCI_RESET_CLOSE;
	bool master=pair_live_gpu_was_master();
	int ret=reset_result;
	if(!ret)ret=pair_hw_restore_audio(pin_value,freq_value,false,live);
	pair_live_release_forcewake();
	if(!ret && live && master)pci_set_master(g->pdev);
	if(ret){faulted=true;pair_live_contain();}
	last_result=ret;
	return ret;
}
static const char *reset_name(enum vfio_pci_reset_reason reason)
{
	switch (reason) {
	case VFIO_PCI_RESET_OPEN:   return "open";
	case VFIO_PCI_RESET_IOCTL:  return "ioctl";
	case VFIO_PCI_RESET_CONFIG: return "config";
	case VFIO_PCI_RESET_CLOSE:  return exercise_running ? "exercise" : "close";
	default:                    return "unknown";
	}
}
static int guard_begin(struct vfio_pci_core_device *g,enum vfio_pci_reset_reason reason)
{
	struct pair_mmio_actions a={prepare,finish,g};int ret;
	lockdep_assert_held(&operation_lock);
	if(faulted)return -EIO;
	guard_begins[reason]++;
	ret=pair_mmio_begin(g,reason,&a);
	if (ret) {
		faulted = true;
		last_result = ret;
		/* The private core already reports real CLOSE failures. */
		if (reason != VFIO_PCI_RESET_CLOSE || exercise_running)
			pr_err("GPU %s reset preparation failed rc=%d faulted=1\n",
			       reset_name(reason), ret);
	}
	return ret;
}
static int guard_end(struct vfio_pci_core_device *g,enum vfio_pci_reset_reason reason,int result)
{
	int ret=pair_mmio_end(g,reason,result);
	guard_ends[reason]++;
	if(!ret && !exercise_running)real_reset_passes++;
	if (ret) {
		faulted = true;
		if (reason != VFIO_PCI_RESET_CLOSE || exercise_running)
			pr_err("GPU %s reset/restore failed reset=%d rc=%d faulted=1\n",
			       reset_name(reason), result, ret);
	} else if (!exercise_running && !faulted) {
		/* A successful end includes the codec queries and final link state. */
		if (reason == VFIO_PCI_RESET_IOCTL) {
			pr_info("GPU ioctl reset OK\n");
			pr_info("codec rebuild OK, live=1\n");
		} else if (reason == VFIO_PCI_RESET_CLOSE) {
			pr_info("GPU close reset OK, quiet=1\n");
		}
	}
	pr_debug("guard end reason=%u actual_reset_result=%d final=%d dry=%d\n",reason,result,ret,exercise_running);
	return ret;
}
static const struct vfio_pci_reset_guard_ops reset_guard={guard_begin,guard_end};
static const struct vfio_pci_device_ops gpu_pci_ops={.reset_guard=&reset_guard};
static int init_dev(struct vfio_device *d)
{
	int ret=vfio_pci_core_init_dev(d);
	if(!ret){to_live(d)->audio=to_live(d)->core.pdev->device==0x51c8;to_live(d)->core.disable_idle_d3=true;}
	return ret;
}
static int open_dev(struct vfio_device *d)
{
	struct live_device *t=to_live(d);int ret;
	guard(mutex)(&operation_lock);
	if(faulted)return -EIO;
	if(t->audio && t->core.pdev->reset_methods[0])return -EPERM;
	ret=vfio_pci_core_enable(&t->core);
	if (ret) {
		if (!faulted)
			pr_err("%s open failed rc=%d\n", pci_name(t->core.pdev), ret);
		return ret;
	}
	if(!t->audio){
		ret=vfio_pci_igd_init(&t->core);
		if (ret && ret != -ENODEV) {
			pr_err("GPU IGD setup failed rc=%d\n", ret);
			vfio_pci_core_disable(&t->core);
			return ret;
		}
		gpu_opens++;
	}else hda_opens++;
	vfio_pci_core_finish_enable(&t->core);t->opened=true;
	pair_opened = gpu_opens != gpu_closes && hda_opens != hda_closes;
	pr_debug("native private core open %s reset_works=%d\n",pci_name(t->core.pdev),t->core.reset_works);
	if (!faulted) {
		if (t->audio)
			pr_info("HDA opened\n");
		else
			pr_info("GPU opened, reset OK\n");
	}
	return 0;
}
static void close_dev(struct vfio_device *d)
{
	struct live_device *t=to_live(d);int ret=0;
	guard(mutex)(&operation_lock);
	if(t->audio){
		/* Windows shutdown/reboot can leave HDA in D3 before QEMU closes
		 * its VFIO fd. Wake through the private core before D0-only MMIO.
		 * The core helper takes memory_lock internally, before our exclusion.
		 */
		hda_close_power_before=t->core.pdev->current_state;
		hda_close_pmcsr_before=0xffff;
		if(t->core.pdev->pm_cap)
			pci_read_config_word(t->core.pdev,t->core.pdev->pm_cap+PCI_PM_CTRL,&hda_close_pmcsr_before);
		ret=vfio_pci_core_prepare_close(&t->core);
		hda_close_wake_result=ret;
		hda_close_power_after=t->core.pdev->current_state;
		hda_close_pmcsr_after=0xffff;
		if(t->core.pdev->pm_cap)
			pci_read_config_word(t->core.pdev,t->core.pdev->pm_cap+PCI_PM_CTRL,&hda_close_pmcsr_after);
		down_write(&t->core.memory_lock);
		if(d->inode)unmap_mapping_range(d->inode->i_mapping,
			VFIO_PCI_INDEX_TO_OFFSET(VFIO_PCI_BAR0_REGION_INDEX),
			VFIO_PCI_INDEX_TO_OFFSET(VFIO_PCI_ROM_REGION_INDEX)-VFIO_PCI_INDEX_TO_OFFSET(VFIO_PCI_BAR0_REGION_INDEX),true);
		if(!ret)ret=pair_live_hda_stop();
		up_write(&t->core.memory_lock);
		pr_debug("HDA close wake=%d state=%d->%d PMCSR=%04x->%04x stop=%d\n",hda_close_wake_result,
			hda_close_power_before,hda_close_power_after,hda_close_pmcsr_before,hda_close_pmcsr_after,ret);
		if (ret) {
			faulted = true;
			last_result = ret;
			pair_live_contain();
			if (hda_close_wake_result)
				pr_err("HDA wake failed state=%d->%d rc=%d faulted=1\n",
				       hda_close_power_before, hda_close_power_after, ret);
		} else if (!faulted) {
			pr_info("HDA wake %s->%s, stop OK\n",
				pci_power_name(hda_close_power_before),
				pci_power_name(hda_close_power_after));
		}
	}
	vfio_pci_core_close_device(d);t->opened=false;
	if(t->audio)hda_closes++;else gpu_closes++;
	pr_debug("private core close %s hda_stop=%d needs_reset=%d faulted=%d\n",pci_name(t->core.pdev),ret,t->core.needs_reset,faulted);
	if (pair_opened && gpu_opens == gpu_closes && hda_opens == hda_closes) {
		pair_opened = false;
		if (faulted)
			pr_err("pair closed, faulted=1\n");
		else
			pr_info("pair closed, faulted=0\n");
	}
}
static long ioctl_dev(struct vfio_device *d,unsigned int cmd,unsigned long arg)
{
	guard(mutex)(&operation_lock);
	switch(cmd){
	case VFIO_DEVICE_PCI_HOT_RESET:case VFIO_DEVICE_IOEVENTFD:
		denied_ops++;return -EOPNOTSUPP;
	}
	if(faulted && cmd!=VFIO_DEVICE_GET_INFO && cmd!=VFIO_DEVICE_GET_REGION_INFO && cmd!=VFIO_DEVICE_GET_IRQ_INFO)return -EIO;
	return vfio_pci_core_ioctl(d,cmd,arg);
}
static int feature(struct vfio_device *d,u32 flags,void __user *arg,size_t size)
{denied_ops++;return -ENOTTY;}
static ssize_t read_dev(struct vfio_device *d,char __user *buf,size_t n,loff_t *p)
{guard(mutex)(&operation_lock);return faulted?-EIO:vfio_pci_core_read(d,buf,n,p);}
static ssize_t write_dev(struct vfio_device *d,const char __user *buf,size_t n,loff_t *p)
{guard(mutex)(&operation_lock);return faulted?-EIO:vfio_pci_core_write(d,buf,n,p);}
static int mmap_dev(struct vfio_device *d,struct vm_area_struct *vma)
{guard(mutex)(&operation_lock);return faulted?-EIO:vfio_pci_core_mmap(d,vma);}
static const struct vfio_device_ops ops={
	.name="pve-idisp-live",.init=init_dev,.release=vfio_pci_core_release_dev,
	.open_device=open_dev,.close_device=close_dev,.ioctl=ioctl_dev,.device_feature=feature,
	.get_region_info_caps=vfio_pci_ioctl_get_region_info,.read=read_dev,.write=write_dev,.mmap=mmap_dev,
	.request=vfio_pci_core_request,.match=vfio_pci_core_match,.match_token_uuid=vfio_pci_core_match_token_uuid,
	.bind_iommufd=vfio_iommufd_physical_bind,.unbind_iommufd=vfio_iommufd_physical_unbind,
	.attach_ioas=vfio_iommufd_physical_attach_ioas,.detach_ioas=vfio_iommufd_physical_detach_ioas,
	.pasid_attach_ioas=vfio_iommufd_physical_pasid_attach_ioas,.pasid_detach_ioas=vfio_iommufd_physical_pasid_detach_ioas,
};
static int probe(struct pci_dev *p,const struct pci_device_id *id)
{
	struct live_device *t;int ret;
	if(confirm!=0x51c846a6 || pci_domain_nr(p->bus) || p->bus->number ||
	   !pci_is_root_bus(p->bus) || p->slot || !pci_probe_reset_bus(p->bus))return -EPERM;
	if(!((p->devfn==PCI_DEVFN(2,0) && p->device==0x46a6) ||
	     (p->devfn==PCI_DEVFN(31,3) && p->device==0x51c8)))return -ENODEV;
	if(p->device==0x51c8 && p->reset_methods[0])return -EPERM;
	if(!(pin_value&BIT(31)) || (pin_value&~0xb01ff1ffU) || freq_value!=0x8010)return -EINVAL;
	t=vfio_alloc_device(live_device,core.vdev,&p->dev,&ops);
	if(IS_ERR(t))return PTR_ERR(t);
	pci_set_drvdata(p,&t->core);
	if(!t->audio)t->core.pci_ops=&gpu_pci_ops;
	ret=vfio_pci_core_register_device(&t->core);
	if(ret)goto put;
	ret=pair_mmio_publish(&t->core);
	if(ret){vfio_pci_core_unregister_device(&t->core);goto put;}
	if(!t->audio)gpu_device=&t->core;
	return 0;
put:vfio_put_device(&t->core.vdev);return ret;
}
static void remove_dev(struct pci_dev *p)
{
	struct vfio_pci_core_device *c=pci_get_drvdata(p);
	mutex_lock(&operation_lock);if(gpu_device==c)gpu_device=NULL;mutex_unlock(&operation_lock);
	pair_mmio_unpublish(c);vfio_pci_core_unregister_device(c);vfio_put_device(&c->vdev);
}
static void reset_prepare(struct pci_dev *p)
{
	prepare_notifies++;
	if (p->device != 0x46a6 || !pair_hw_is_prepared()) {
		unexpected_notifies++;
		faulted = true;
		pr_warn_ratelimited("unexpected reset notification on %s, faulted=1\n", pci_name(p));
	}
}
static void reset_done(struct pci_dev *p){done_notifies++;}
static const struct pci_error_handlers errors={.reset_prepare=reset_prepare,.reset_done=reset_done,.error_detected=vfio_pci_core_aer_err_detected};
static const struct pci_device_id ids[]={
	{PCI_DRIVER_OVERRIDE_DEVICE_VFIO(0x8086,0x46a6)},
	{PCI_DRIVER_OVERRIDE_DEVICE_VFIO(0x8086,0x51c8)},{}
};
static struct pci_driver driver={.name="pve-idisp-live",.id_table=ids,.probe=probe,.remove=remove_dev,
	.err_handler=&errors,.driver_managed_dma=true};
static int exercise_value;
static int exercise_set(const char *s,const struct kernel_param *kp)
{
	struct vfio_pci_core_device *g;int value,ret;
	ret=kstrtoint(s,0,&value);if(ret)return ret;if(value!=0x51c8)return -EPERM;
	guard(mutex)(&operation_lock);g=gpu_device;
	if(!g || g->vdev.open_count || faulted)return -EBUSY;
	down_write(&g->memory_lock);
	if(g->vdev.inode)unmap_mapping_range(g->vdev.inode->i_mapping,0,0,true);
	exercise_running=true;
	ret=guard_begin(g,VFIO_PCI_RESET_CLOSE);
	if(!ret)ret=guard_end(g,VFIO_PCI_RESET_CLOSE,0); /* NO PCI reset here. */
	exercise_running=false;
	up_write(&g->memory_lock);
	if(!ret)exercise_passes++;
	exercise_value=ret;return ret;
}
static const struct kernel_param_ops exercise_ops={.set=exercise_set,.get=param_get_int};
module_param_cb(exercise,&exercise_ops,&exercise_value,0600);
static int __init init(void)
{
	int ret;
	if(confirm!=0x51c846a6)return -EPERM;
	if(!strcmp(mode,"snapshot"))return pair_native_snapshot_init(confirm);
	if(strcmp(mode,"guard"))return -EINVAL;
	ret=vfio_pci_core_init();if(ret)return ret;
	vfio_pci_core_set_params(false,false,true);
	ret=pci_register_driver(&driver);if(ret)vfio_pci_core_cleanup();
	return ret;
}
static void __exit cleanup(void){if(!strcmp(mode,"guard")){pci_unregister_driver(&driver);vfio_pci_core_cleanup();}}
module_init(init);module_exit(cleanup);
MODULE_LICENSE("GPL");
MODULE_VERSION(IDISP_VERSION);
MODULE_DESCRIPTION("Fixed ADL-P pair, private namespaced VFIO core, guarded real function resets");
