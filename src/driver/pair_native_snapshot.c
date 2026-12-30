// SPDX-License-Identifier: GPL-2.0-only
/* Native i915 READ-ONLY snapshot. No register writes, resets, binding changes,
 * GT forcewake guesses or access to private i915 object layouts.
 * Uses a render fd to obtain a referenced public DRM device, native codec PM,
 * bounded modeset trylocks, and power checks around every MMIO read.
 */
#define pr_fmt(fmt) "pve_idisp_live snapshot: " fmt
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/pm_runtime.h>
#include <linux/fs.h>
#include <linux/io.h>
#include <linux/delay.h>
#include <linux/ktime.h>
#include <drm/drm_file.h>
#include <drm/drm_device.h>
#include <drm/drm_drv.h>
#include <drm/drm_atomic.h>
#include <drm/drm_plane.h>
#include <drm/drm_crtc.h>
#include <drm/drm_modeset_lock.h>
#include <sound/hdaudio.h>
#include "pair_adlp_regs.h"
#include "pair_native_snapshot.h"
#define SNAPSHOTS 3
#define MAX_LOCKS 96
#define MAP_SIZE 0x79000
struct spec {u32 offset;int gate;};
#define SPEC(n, o, g) {o,g},
static const struct spec specs[]={PAIR_ADLP_REGS(SPEC)};
#undef SPEC
static unsigned int confirm,seed_pin,seed_freq;
module_param_named(snapshot_seed_pin,seed_pin,uint,0444);module_param_named(snapshot_seed_freq,seed_freq,uint,0444);
static bool sample;
static char *render_path;
static int last_result=-999;
static unsigned int values[SNAPSHOTS*AR_COUNT],present[SNAPSHOTS*AR_COUNT];
static unsigned int samples,frames_advanced,locks_acquired,locks_released;
static unsigned int power_before,power_after,failed_offset,codec_mask;
static unsigned long audio_power_during;
static unsigned int snapshot_us;
static bool render_opened,render_close_requested,codec_resumed,codec_pm_put,gpu_resumed,gpu_pm_put;
static bool drm_entered,mode_config_locked,mode_config_released,all_locks_released;
module_param_named(snapshot_sample,sample,bool,0400);module_param_named(snapshot_render_path,render_path,charp,0400);
module_param_named(snapshot_last_result,last_result,int,0444);
module_param_array_named(snapshot_values,values,uint,NULL,0444);module_param_array_named(snapshot_present,present,uint,NULL,0444);
module_param_named(snapshot_samples,samples,uint,0444);module_param_named(snapshot_frames_advanced,frames_advanced,uint,0444);
module_param_named(snapshot_locks_acquired,locks_acquired,uint,0444);module_param_named(snapshot_locks_released,locks_released,uint,0444);
module_param_named(snapshot_power_before,power_before,uint,0444);module_param_named(snapshot_power_after,power_after,uint,0444);
module_param_named(snapshot_failed_offset,failed_offset,uint,0444);module_param_named(snapshot_codec_mask,codec_mask,uint,0444);
module_param_named(snapshot_audio_power_during,audio_power_during,ulong,0444);module_param_named(snapshot_snapshot_us,snapshot_us,uint,0444);
module_param_named(snapshot_render_opened,render_opened,bool,0444);module_param_named(snapshot_render_close_requested,render_close_requested,bool,0444);
module_param_named(snapshot_codec_resumed,codec_resumed,bool,0444);module_param_named(snapshot_codec_pm_put,codec_pm_put,bool,0444);
module_param_named(snapshot_gpu_resumed,gpu_resumed,bool,0444);module_param_named(snapshot_gpu_pm_put,gpu_pm_put,bool,0444);
module_param_named(snapshot_drm_entered,drm_entered,bool,0444);module_param_named(snapshot_mode_config_locked,mode_config_locked,bool,0444);
module_param_named(snapshot_mode_config_released,mode_config_released,bool,0444);module_param_named(snapshot_all_locks_released,all_locks_released,bool,0444);
static bool native(struct pci_dev *g,struct pci_dev *h)
{
	return g->dev.driver && h->dev.driver &&
		!strcmp(g->dev.driver->name,"i915") &&
		!strcmp(h->dev.driver->name,"snd_hda_intel");
}
static int take(struct drm_modeset_lock *lock,
		struct drm_modeset_lock **held,unsigned int *count)
{
	if(*count==MAX_LOCKS)return -E2BIG;
	if(!ww_mutex_trylock(&lock->mutex,NULL))return -EBUSY;
	held[(*count)++]=lock;locks_acquired++;
	return 0;
}
static int read_reg(void __iomem *map,unsigned int i,u32 *value)
{
	u32 pw,needed;
	if(i>=AR_COUNT)return -EINVAL;
	failed_offset=specs[i].offset;
	if(specs[i].gate>=0){
		pw=readl(map+specs[AR_PW].offset);
		needed=PAIR_BIT(0)|PAIR_BIT(2)|PAIR_BIT(specs[i].gate*2);
		if(pw==~0U || (pw&needed)!=needed)return -EHOSTDOWN;
	}
	*value=readl(map+specs[i].offset);
	if(*value==~0U && i!=AR_FRAME)return -EIO;
	return 0;
}
static int capture(void __iomem *map,unsigned int n)
{
	u32 pw,after;
	unsigned int i;
	int ret=read_reg(map,AR_PW,&pw);
	if(ret)return ret;
	if((pw&(PAIR_BIT(0)|PAIR_BIT(2)|PAIR_BIT(10)))!=
	   (PAIR_BIT(0)|PAIR_BIT(2)|PAIR_BIT(10)))return -EHOSTDOWN;
	for(i=0;i<AR_COUNT;i++){
		if(specs[i].gate>=0 && !(pw&PAIR_BIT(specs[i].gate*2)))continue;
		ret=read_reg(map,i,&values[n*AR_COUNT+i]);
		if(ret)return ret;
		present[n*AR_COUNT+i]=1;
	}
	ret=read_reg(map,AR_PW,&after);
	if(ret)return ret;
	if(pw!=after)return -EAGAIN;
	samples++;
	return 0;
}
static int wait_frame(void __iomem *map,u32 previous)
{
	u64 start=ktime_get_ns();
	u32 conf,value;
	int ret;
	while(ktime_get_ns()-start<100000000ULL){
		ret=read_reg(map,AR_CONF_A,&conf);
		if(ret)return ret;
		if((conf&PAIR_CONF_ACTIVE)!=PAIR_CONF_ACTIVE)return -ESTALE;
		ret=read_reg(map,AR_FRAME,&value);
		if(ret)return ret;
		if(value!=previous){
			if((u32)(value-previous)>1024)return -ESTALE;
			frames_advanced++;return 0;
		}
		usleep_range(50,100);
	}
	return -ETIMEDOUT;
}
static int run(void)
{
	struct pci_dev *g=NULL,*h=NULL;
	struct device *codecdev=NULL;
	struct hdac_device *codec;
	struct drm_file *df;
	struct file *file=NULL;
	struct drm_device *drm=NULL;
	struct drm_crtc *crtc;
	struct drm_plane *plane;
	struct drm_private_obj *obj;
	struct drm_modeset_lock *held[MAX_LOCKS];
	void __iomem *map=NULL;
	unsigned int held_count=0,n;
	bool gl=false,hl=false,cp=false,gp=false,entered=false,config=false;
	int ret=-ENODEV,idx=0;
	u64 started;
	if(confirm!=0x51c846a6 || !render_path ||
	   strncmp(render_path,"/dev/dri/renderD",16))return -EPERM;
	g=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(2,0));
	h=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(31,3));
	if(!g || !h || g->vendor!=0x8086 || g->device!=0x46a6 ||
	   h->vendor!=0x8086 || h->device!=0x51c8 || !native(g,h))goto out;
	/* A render client cannot become display master. No GPU ioctl is issued. */
	file=filp_open(render_path,O_RDONLY|O_CLOEXEC,0);
	if(IS_ERR(file)){ret=PTR_ERR(file);file=NULL;goto out;}
	render_opened=true;
	if(imajor(file_inode(file))!=226){ret=-ENODEV;goto out;}
	df=file->private_data;
	if(!df || !df->minor || !drm_is_render_client(df) ||
	   !(drm=df->minor->dev) || drm->dev!=&g->dev ||
	   !drm->driver || strcmp(drm->driver->name,"i915")){ret=-ENODEV;goto out;}
	if(!drm_dev_enter(drm,&idx)){ret=-ENODEV;goto out;}entered=true;drm_entered=true;
	if(!pci_dev_trylock(g)){ret=-EBUSY;goto out;}gl=true;
	if(!pci_dev_trylock(h)){ret=-EBUSY;goto out;}hl=true;
	if(!native(g,h)){ret=-ENODEV;goto out;}
	codecdev=bus_find_device_by_name(&snd_hda_bus_type,NULL,"hdaudioC0D2");
	if(!codecdev)goto out;
	codec=dev_to_hdac_dev(codecdev);
	if(codec->addr!=2 || codec->vendor_id!=0x8086281c || !codec->bus ||
	   codec->bus->dev!=&h->dev){ret=-ENODEV;goto out;}
	/* Native PM owns all power programming. Our only MMIO operation is readl. */
	ret=pm_runtime_resume_and_get(&g->dev);if(ret<0)goto out;gp=true;gpu_resumed=true;
	ret=pm_runtime_resume_and_get(codecdev);if(ret<0)goto out;cp=true;codec_resumed=true;
	codec_mask=READ_ONCE(codec->bus->codec_mask);
	audio_power_during=READ_ONCE(codec->bus->display_power_status);
	if(!mutex_trylock(&drm->mode_config.mutex)){ret=-EBUSY;goto out;}
	config=true;mode_config_locked=true;
	/* All acquisitions are nonblocking, with no ww acquire context and no
	 * panic-only DRM trylock flag. Track each raw successful ww trylock and
	 * release it directly; do not touch DRM's atomic-transaction lock lists.
	 */
	ret=take(&drm->mode_config.connection_mutex,held,&held_count);if(ret)goto out;
	drm_for_each_crtc(crtc,drm){ret=take(&crtc->mutex,held,&held_count);if(ret)goto out;}
	drm_for_each_plane(plane,drm){ret=take(&plane->mutex,held,&held_count);if(ret)goto out;}
	drm_for_each_privobj(obj,drm){ret=take(&obj->lock,held,&held_count);if(ret)goto out;}
	if(!sample){ret=0;goto out;}
	if(pci_resource_len(g,0)<MAP_SIZE){ret=-EINVAL;goto out;}
	map=pci_iomap_range(g,0,0,MAP_SIZE);if(!map){ret=-ENOMEM;goto out;}
	started=ktime_get_ns();
	ret=read_reg(map,AR_PW,&power_before);if(ret)goto out;
	seed_pin=readl(map+0x48414);seed_freq=readl(map+0x65900);
	for(n=0;n<SNAPSHOTS;n++){
		if(n){ret=wait_frame(map,values[(n-1)*AR_COUNT+AR_FRAME]);if(ret)goto out;}
		ret=capture(map,n);if(ret)goto out;
	}
	ret=read_reg(map,AR_PW,&power_after);
	snapshot_us=(unsigned int)((ktime_get_ns()-started)/1000);
out:
	if(map)pci_iounmap(g,map);
	while(held_count){ww_mutex_unlock(&held[--held_count]->mutex);locks_released++;}
	all_locks_released=locks_released==locks_acquired;
	if(config){mutex_unlock(&drm->mode_config.mutex);mode_config_released=true;}
	if(cp){pm_runtime_mark_last_busy(codecdev);pm_runtime_put_autosuspend(codecdev);codec_pm_put=true;}
	if(gp){pm_runtime_mark_last_busy(&g->dev);pm_runtime_put_autosuspend(&g->dev);gpu_pm_put=true;}
	if(codecdev)put_device(codecdev);
	if(hl)pci_dev_unlock(h);
	if(gl)pci_dev_unlock(g);
	if(entered)drm_dev_exit(idx);
	if(file){filp_close(file,NULL);render_close_requested=true;}
	if(h)pci_dev_put(h);
	if(g)pci_dev_put(g);
	return ret;
}
int pair_native_snapshot_init(unsigned int confirmation)
{
	confirm=confirmation;
	last_result=run();
	if (last_result)
		pr_err("capture failed rc=%d render=%d drm=%d modeset=%d samples=%u last_offset=%#x\n",
		       last_result, render_opened, drm_entered, mode_config_locked, samples, failed_offset);
	pr_debug("result=%d sample=%d samples=%u frames=%u locks=%u/%u PMput=%d/%d; NO MMIO writes or resets\n",
		last_result,sample,samples,frames_advanced,locks_acquired,locks_released,codec_pm_put,gpu_pm_put);
	return 0; /* Retain diagnostic parameters even after a refusal. */
}
