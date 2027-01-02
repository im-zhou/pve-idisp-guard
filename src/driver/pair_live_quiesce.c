// SPDX-License-Identifier: GPL-2.0-only
/* ADL-P only. CPU MMIO excluded by the private VFIO pair guard before entry.
 * GuC reset uses the exact native gen11 GuC domain, not full GT/display reset.
 * All five native-discovered engines must report STOP_RING + MODE_IDLE.
 * Keep A/DDI-A/SST video, blank other independent links on real close.
 */
#define pr_fmt(fmt) "pve_live_quiesce: " fmt
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/delay.h>
#include <linux/ktime.h>
#include "pair_live_quiesce.h"
#include "pair_rebuild.h"
#include "pair_display.h"
#include "pair_hw.h"
static unsigned int calls,phase,guc_before,guc_after,guc_domain_writes,engine_stops;
static unsigned int hda_stops,hda_active_stops,audio_frames,active_a_calls,last_corb,last_rirb,last_streams;
static unsigned int active_pipes;
static unsigned int pipe_a_before,pw_before,pw_after,audio_pin_before,audio_pin_after;
static int result=-999;
static unsigned int acquire_stage;
static int acquire_hda_power=-999;
static unsigned int close_parent_wakes;
static int close_parent_wake_result=-999;
module_param_named(live_close_parent_wakes,close_parent_wakes,uint,0444);
module_param_named(live_close_parent_wake_result,close_parent_wake_result,int,0444);
module_param_named(live_acquire_stage,acquire_stage,uint,0444);
module_param_named(live_acquire_hda_power,acquire_hda_power,int,0444);
static bool active_a,gpu_master;
static bool fw_owned[5];
/* Logical vcs1 on this ADL-P is physical VDBOX2, as native engine_info
 * reports; 0x1c4000 is reserved in the exact ADL-P forcewake map. */
static const u32 fw_req[]={0xa188,0xa278,0xa540,0xa548,0xa560};
static const u32 fw_ack[]={0x130044,0xd84,0xd50,0xd58,0xd70};
static const u32 engines[]={0x2000,0x22000,0x1c0000,0x1d0000,0x1c8000};
static unsigned int engine_before[5],engine_after[5],failed_engine=~0U;
module_param_array_named(live_engine_before,engine_before,uint,NULL,0444);
module_param_array_named(live_engine_after,engine_after,uint,NULL,0444);
module_param_named(live_failed_engine,failed_engine,uint,0444);
#define P(n) module_param_named(live_##n,n,uint,0444)
P(calls);P(phase);P(guc_before);P(guc_after);P(guc_domain_writes);P(engine_stops);
P(hda_stops);P(hda_active_stops);P(audio_frames);P(active_a_calls);P(last_corb);P(last_rirb);P(last_streams);
P(active_pipes);P(pipe_a_before);P(pw_before);P(pw_after);P(audio_pin_before);P(audio_pin_after);
module_param_named(live_prepare_result,result,int,0444);
struct target {struct pci_dev *g,*h;void __iomem *gm,*hm;bool gl,hl;};
static bool owner(struct pci_dev *p,u16 id)
{
	return p && p->vendor==0x8086 && p->device==id && p->dev.driver &&
		!strcmp(p->dev.driver->name,"pve-idisp-live") && p->current_state==PCI_D0;
}
static void release(struct target *t)
{
	if(t->gm)pci_iounmap(t->g,t->gm);
	if(t->hm)pci_iounmap(t->h,t->hm);
	if(t->hl)pci_dev_unlock(t->h);
	if(t->gl)pci_dev_unlock(t->g);
	if(t->h)pci_dev_put(t->h);
	if(t->g)pci_dev_put(t->g);
}
static int acquire(struct target *t,bool gpu)
{
	u16 c;
	acquire_stage=0;
	t->h=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(31,3));
	if(gpu){t->g=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(2,0));
		acquire_stage=1;if(!owner(t->g,0x46a6))return -EBUSY;
		acquire_stage=2;if(!pci_dev_trylock(t->g))return -EBUSY;
		t->gl=true;
	}
	acquire_hda_power=t->h?t->h->current_state:PCI_UNKNOWN;
	acquire_stage=3;if(!owner(t->h,0x51c8))return -EBUSY;
	acquire_stage=4;if(!pci_dev_trylock(t->h))return -EBUSY;
	t->hl=true;
	acquire_stage=5;
	if(gpu){
		if(pci_read_config_word(t->g,PCI_COMMAND,&c))return -EIO;
		gpu_master=!!(c&PCI_COMMAND_MASTER);
		pci_write_config_word(t->g,PCI_COMMAND,c|PCI_COMMAND_MEMORY);
		t->gm=pci_iomap_range(t->g,0,0,0x200000);
		if(!t->gm)return -ENOMEM;
	}
	if(pci_read_config_word(t->h,PCI_COMMAND,&c))return -EIO;
	pci_write_config_word(t->h,PCI_COMMAND,c|PCI_COMMAND_MEMORY);
	t->hm=pci_iomap_range(t->h,0,0,0x4000);
	if(!t->hm)return -ENOMEM;
	acquire_stage=0;return 0;
}
static int stop_hda(struct target *t)
{
	void __iomem *h=t->hm;
	u32 gctl=readl(h+8),v,a,b;
	u8 ctrl;unsigned int n,i;
	int ret=0;
	hda_stops++;
	if(gctl==~0U)return -EIO;
	if(!(gctl&1)){pci_clear_master(t->h);return 0;}
	n = pair_hda_streams(h);
	if(!n || n>30)return -EINVAL;
	last_corb=readb(h+0x4c);last_rirb=readb(h+0x5c);last_streams=0;
	writel(0,h+0x20);readl(h+0x20);
	for(i=0;i<n;i++){
		ctrl=readb(h+0x80+i*0x20);
		if(ctrl&2)last_streams|=BIT(i);
		writeb(ctrl&~0x1e,h+0x80+i*0x20);
		ret=readb_poll_timeout(h+0x80+i*0x20,ctrl,!(ctrl&2),10,100000);
		if(ret)goto out;
		if(last_streams&BIT(i)){
			usleep_range(1000,1500);a=readl(h+0x84+i*0x20);
			usleep_range(1000,1500);b=readl(h+0x84+i*0x20);
			if(a!=b){ret=-EBUSY;goto out;}
		}
		writeb(0x1c,h+0x83+i*0x20);
	}
	writeb(0,h+0x5c);writeb(0,h+0x4c);
	ret=readb_poll_timeout(h+0x5c,ctrl,!(ctrl&2),10,100000);if(ret)goto out;
	ret=readb_poll_timeout(h+0x4c,ctrl,!(ctrl&2),10,100000);if(ret)goto out;
	writel(gctl&~BIT(8),h+8);
	writel(readl(h+0x70)&~1U,h+0x70);
	if(((last_corb|last_rirb)&2)||last_streams)hda_active_stops++;
out:
	pci_clear_master(t->h);pci_read_config_dword(t->h,PCI_COMMAND,&v);
	if(!ret && (v&PCI_COMMAND_MASTER))ret=-EIO;
	return ret;
}
int pair_live_hda_stop(void)
{
	struct target t={};int ret=acquire(&t,false);
	if(!ret)ret=stop_hda(&t);
	if (ret)
		pr_err("HDA stop refused result=%d acquire_stage=%u power=%d\n",
		       ret, acquire_stage, acquire_hda_power);
	release(&t);return ret;
}
static int stop_firmware_and_engines(void __iomem *g)
{
	u32 value,old;unsigned int i,j;int ret;
	phase=2;
	for(i=0;i<5;i++){
		old=readl(g+fw_req[i]);if(old==~0U)return -EIO;
		fw_owned[i]=!(old&BIT(1));
		writel(0x00020002,g+fw_req[i]);
		ret=readl_poll_timeout(g+fw_ack[i],value,value&BIT(1),10,20000);if(ret)return ret;
	}
	guc_before=readl(g+0xc000);
	if(guc_before==~0U)return -EIO;
	if(!(guc_before&1)){
		/* Native ADL-P GuC reset domain only; same two requests + settle. */
		for(i=0;i<2;i++){
			writel(BIT(3),g+0x941c);guc_domain_writes++;
			ret=readl_poll_timeout(g+0x941c,value,!(value&BIT(3)),10,2000);if(ret)return ret;
		}
		udelay(50);
	}
	guc_after=readl(g+0xc000);
	if(!(guc_after&1))return -EBUSY;
	phase=3;
	for(i=0;i<5;i++){
		engine_before[i]=readl(g+engines[i]+0x9c);
		writel(0x01000100,g+engines[i]+0x9c);
		ret=readl_poll_timeout(g+engines[i]+0x9c,value,
			(value&(BIT(8)|BIT(9)))==(BIT(8)|BIT(9)),10,100000);
		engine_after[i]=value;
		if(ret){failed_engine=i;return ret;}
		engine_stops++;
	}
	phase=4;
	/* No GT/DSB producer may submit another display update after this. */
	for(i=0;i<PAIR_PIPES;i++){
		u32 pw=readl(g+PAIR_PW);
		if(!(pw&PIPE_POWER(i)))continue;
		for(j=0;j<3;j++){
			u32 reg=0x70b08+i*0x1000+j*0x100;
			ret=readl_poll_timeout(g+reg,value,!(value&1),10,100000);if(ret)return ret;
			writel(0,g+reg);
			if(readl(g+reg)&(BIT(31)|1))return -EIO;
		}
	}
	phase=5;
	/* Exact native DMC disable-event sequence. PW1 is required beforehand;
	 * DMC event blocks are in the display core, not per-pipe scanout wells.
	 */
	writel(readl(g+0x45504)&~(BIT(30)|BIT(3)|3U),g+0x45504);readl(g+0x45504);
	for(i=0;i<4;i++){
		writel(readl(g+0x4654c+i*4)|BIT(12),g+0x4654c+i*4);
		writel(readl(g+0x45250+i*4)&~1U,g+0x45250+i*4);
	}
	for(i=0;i<5;i++){
		u32 base=i?0x5f000+(i-1)*0x400:0x8f000;
		for(j=0;j<8;j++){
			u32 ctl=base+0x34+j*4,htp=base+4+j*4;
			value=readl(g+ctl);if(value==~0U)return -EIO;
			writel(0x00030100,g+ctl);writel(0,g+htp);
			if((readl(g+ctl)&0x0003ff00)!=0x00030100 || readl(g+htp))return -EIO;
		}
	}
	/* Allow a bounded settle after source event masks are disabled. */
	usleep_range(1000,1500);
	return 0;
}
int pair_live_prepare(bool closing,bool real_reset,u32 native_freq)
{
	struct pair_display display;
	struct target t = {};
	u32 pw, value;
	int ret, plan;
	bool parent_wake_failed = false;
	calls++;active_a=false;phase=1;
	ret=acquire(&t,true);if(ret)goto out;
	pw_before=pw=readl(t.gm+PAIR_PW);
	if(pw==~0U){ret=-EIO;goto out;}
	if((pw&5)!=5 && closing){
		ret=pair_wake_audio_for_close(t.gm,native_freq);
		close_parent_wake_result=ret;
		if (ret) {
			parent_wake_failed = true;
			goto out;
		}
		close_parent_wakes++;
		pw=readl(t.gm+PAIR_PW);
	}
	if(pw==~0U || !(pw&1)){ret=-EIO;goto out;}
	if(!closing && (readl(t.hm+8)&1)){
		/* A live GPU-only reset cannot silently discard a running HDA
         * guest controller. Supported boundaries are device opening and full
         * VM teardown; live HDA DMA resumption needs whole-VM coordination.
		 */
		if((readb(t.hm+0x4c)|readb(t.hm+0x5c))&2){ret=-EBUSY;goto out;}
	}
	ret = pair_display_scan(t.gm, &display);
	active_pipes=display.active;pipe_a_before=display.conf[0];
	/* On close an unsupported route must not bypass GT and HDA stops. */
	if (ret && (!closing || ret != -EOPNOTSUPP))
		goto out;
	plan = ret ?: (int)pair_display_plan(&display);
	/* Never blank on an in-guest GPU-only reset or a dry exercise. */
	if(plan==PAIR_RESET_BLANK && (!closing || !real_reset)){
		pr_err("active display needs VM teardown, pipes=%#x\n", display.active);
		ret=-EBUSY;goto out;
	}
	ret=stop_firmware_and_engines(t.gm);if(ret)goto out;
	pci_clear_master(t.g); /* After the real hardware stop acknowledgments. */
	ret=stop_hda(&t);if(ret)goto out;
	phase=6;
	if(plan<0){ret=plan;goto out;}
	ret=pair_display_unchanged(t.gm,&display);if(ret)goto out;
	if(plan==PAIR_RESET_BLANK){
		/* Containment may still need plane writes on an unsupported
		 * link. Verify both bus master clears before starting them.
		 */
		if (pci_read_config_dword(t.g, PCI_COMMAND, &value) ||
		    (value & PCI_COMMAND_MASTER) ||
		    pci_read_config_dword(t.h, PCI_COMMAND, &value) ||
		    (value & PCI_COMMAND_MASTER)) {
			ret = -EIO;
			goto out;
		}
		ret=pair_display_blank(t.gm,&display);
		if(ret){
			pr_err("display shutdown failed pipes=%#x func=%08x/%08x/%08x/%08x rc=%d\n",
			       display.active,display.func[0],display.func[1],display.func[2],display.func[3],ret);
			goto out;
		}
		pr_info("display shutdown verified pipes=%#x\n",display.active);
	}else if(plan==PAIR_RESET_RETAIN_A){
		u32 c=readl(t.gm+0x65000);
		writel((c&~0x2ff0fff0U)|0x30000000U,t.gm+0x65000);readl(t.gm+0x65000);
		audio_pin_before=readl(t.gm+0x650c0);
		writel(audio_pin_before&~1U,t.gm+0x650c0);readl(t.gm+0x650c0);
		ret=pair_display_frame(t.gm,&display);if(ret)goto out;
		ret=pair_display_frame(t.gm,&display);if(ret)goto out;
		audio_frames+=2;
		writel(readl(t.gm+0x650c0)&~4U,t.gm+0x650c0);
		audio_pin_after=readl(t.gm+0x650c0);
		if(audio_pin_after&5){ret=-EIO;goto out;}
		active_a=true;active_a_calls++;
	}
	phase=7;
	value=readl(t.gm+0xc000);
	if(value==~0U || !(value&1)){ret=-EIO;goto out;}
	pw_after=readl(t.gm+PAIR_PW);
	if(pw_after==~0U || ((pw_after^pw_before)&PIPE_POWER(0))){ret=-ESTALE;goto out;}
	if(pci_read_config_dword(t.g,PCI_COMMAND,&value) || (value&PCI_COMMAND_MASTER) ||
	   pci_read_config_dword(t.h,PCI_COMMAND,&value) || (value&PCI_COMMAND_MASTER)){ret=-EIO;goto out;}
	ret=0;
out:
	result=ret;release(&t);
	if (ret) {
		if (phase == 3)
			pr_err("engine stop failed closing=%d phase=%u engine=%u rc=%d\n",
			       closing, phase, failed_engine, ret);
		else if (parent_wake_failed)
			pr_err("close parent wake failed phase=%u rc=%d\n", phase, ret);
		else
			pr_err("quiesce failed closing=%d phase=%u acquire_stage=%u rc=%d\n",
			       closing, phase, acquire_stage, ret);
	}
	pr_debug("prepare=%u closing=%d result=%d phase=%u pipeA=%08x guc=%08x/%08x engines=%u frames=%u\n",calls,closing,ret,phase,pipe_a_before,guc_before,guc_after,engine_stops,audio_frames);
	return ret;
}
bool pair_live_active_a_proven(void){return !result && active_a;}
bool pair_live_gpu_was_master(void){return gpu_master;}
void pair_live_release_forcewake(void)
{
	struct pci_dev *g=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(2,0));
	void __iomem *m;unsigned int i;u16 command;
	if(!owner(g,0x46a6))goto out;
	pci_read_config_word(g,PCI_COMMAND,&command);
	pci_write_config_word(g,PCI_COMMAND,command|PCI_COMMAND_MEMORY);
	m=pci_iomap_range(g,0,0,0x200000);
	if(m){for(i=0;i<5;i++)if(fw_owned[i]){writel(0x00020000,m+fw_req[i]);readl(m+fw_req[i]);fw_owned[i]=false;}pci_iounmap(g,m);}
	pci_write_config_word(g,PCI_COMMAND,command);
out:
	if(g)pci_dev_put(g);
}
void pair_live_contain(void)
{
	struct pci_dev *p;u16 c;unsigned int i;
	for(i=0;i<2;i++){
		p=pci_get_domain_bus_and_slot(0,0,i?PCI_DEVFN(31,3):PCI_DEVFN(2,0));
		if(p && p->dev.driver && !strcmp(p->dev.driver->name,"pve-idisp-live")){
			u16 mask=PCI_COMMAND_MASTER|PCI_COMMAND_MEMORY;

			u16 before;

			if(pci_read_config_word(p,PCI_COMMAND,&before) ||
			   pci_write_config_word(p,PCI_COMMAND,before&~mask) ||
			   pci_read_config_word(p,PCI_COMMAND,&c) || (c&mask))
				pci_err(p,"cannot verify containment, keep device isolated\n");
			else
				pci_info(p,"fault containment PCI_COMMAND=%04x->%04x, DMA idle unverified\n",
					 before,c);
		}
		if(p)pci_dev_put(p);
	}
}
