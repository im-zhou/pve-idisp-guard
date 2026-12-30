// SPDX-License-Identifier: GPL-2.0-only
/* ADL-P only: quiesce AFTER native HDA and i915 teardown, before any FLR.
 * No driver/bus pointers retained. No PCI/GPU/PCH/bus reset is called.
 * Power-well indices/dependencies match exact PVE Ubuntu baseline i915.
 * Drops PW_D/C/B before PW_2; leaves PW_1 and PW_A requests untouched.
 */
#define pr_fmt(fmt) "pve_vfio_pair_hw: " fmt
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include "pair_hw.h"
#include "pair_rebuild.h"
#define PW2 0x45404
#define PIN 0x48414
#define FREQ 0x65900
#define REQ(idx) BIT((idx)*2+1)
#define STATE(idx) BIT((idx)*2)
#define REQ_MASK (REQ(8)|REQ(7)|REQ(6)|REQ(1))
#define STATE_MASK (STATE(8)|STATE(7)|STATE(6)|STATE(1))
#define MAP_SIZE 0x74000
static unsigned int phase,pw_original,pin_original,gctl_original;
static unsigned int lctl_before_crst=~0U,lctl_reset_readback=~0U;
static int rollback_result;
static int prepare_result=-999;
static unsigned int close_reset_holds;
module_param_named(hw_prepare_phase,phase,uint,0444);
module_param_named(hw_prepare_result,prepare_result,int,0444);
module_param_named(hw_close_reset_holds,close_reset_holds,uint,0444);
static bool prepared,active_a_audio_quiet;
void pair_hw_allow_active_a(bool value){active_a_audio_quiet=value;}
static const unsigned int down_order[]={8,7,6,1};
static bool live(struct pci_dev *g,struct pci_dev *h)
{
    u32 id;
    return !pci_read_config_dword(g,0,&id) && id==0x46a68086 &&
           !pci_read_config_dword(h,0,&id) && id==0x51c88086;
}
static bool in_d0(struct pci_dev *dev)
{
    u16 pm;
    int cap=pci_find_capability(dev,PCI_CAP_ID_PM);
    return cap>=0x40 && !pci_read_config_word(dev,cap+PCI_PM_CTRL,&pm) &&
           !(pm&PCI_PM_CTRL_STATE_MASK);
}
static bool caps_ok(void __iomem *h)
{
    unsigned int offset=readw(h+0x14),i;
    u32 v;
    if(offset!=0xc00)return false;
    for(i=0;i<64;i++){
        if(!offset)return true;
        if((offset&3) || offset>0x4000-4)return false;
        v=readl(h+offset);
        if(v==~0U)return false;
        offset=v&0xffff;
    }
    return false;
}
static int restore(void __iomem *g,void __iomem *h)
{
    unsigned int i,idx;
    u32 value;
    int rc;
    /* Restore request parents before children, never enable absent requests. */
    for(i=ARRAY_SIZE(down_order);i>0;i--){
        idx=down_order[i-1];
        value=(readl(g+PW2)&~REQ(idx))|(pw_original&REQ(idx));
        writel(value,g+PW2);readl(g+PW2);
        rc=readl_poll_timeout(g+PW2,value,
            !!(value&STATE(idx))==!!(pw_original&STATE(idx)),50,20000);
        if(rc)return rc;
    }
    writel(pin_original,g+PIN);readl(g+PIN);
    writel((readl(h+8)&~1U)|(gctl_original&1),h+8);
    return readl_poll_timeout(h+8,value,
        !!(value&1)==!!(gctl_original&1),50,20000);
}
int pair_hw_prepare(bool closing)
{
    struct pci_dev *gpu=NULL,*hda=NULL;
    void __iomem *g=NULL,*h=NULL;
    bool gl=false,hl=false,saved=false,cg_saved=false,reset_hold=false;
    u16 gc=0,hc=0,gcap;
    u32 value,lctl,pw,cg=0,pipe,external;
    u32 log_freq,log_pin,log_pw,log_gctl;
    unsigned int i,idx,streams;
    int ret=-ENODEV;
    bool prior_prepared=prepared;
    prepared=false;phase=0;
    gpu=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(2,0));
    hda=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(31,3));
    if(!gpu || !hda || gpu->vendor!=0x8086 || gpu->device!=0x46a6 ||
       hda->vendor!=0x8086 || hda->device!=0x51c8)goto out;
    phase=1;
    if(!pci_dev_trylock(gpu)){ret=-EBUSY;goto out;}gl=true;
    if(!pci_dev_trylock(hda)){ret=-EBUSY;goto out;}hl=true;
    if(!gpu->dev.driver || strcmp(gpu->dev.driver->name,"pve-idisp-live") ||
       (!hda->dev.driver || strcmp(hda->dev.driver->name,"pve-idisp-live")) || !live(gpu,hda) ||
       !in_d0(gpu) || !in_d0(hda)){ret=-EBUSY;goto out;}
    if(pci_resource_len(gpu,0)<MAP_SIZE || pci_resource_len(hda,0)<0x4000){ret=-EINVAL;goto out;}
    if(pci_read_config_word(gpu,PCI_COMMAND,&gc) || pci_read_config_word(hda,PCI_COMMAND,&hc))goto out;
    pci_write_config_word(gpu,PCI_COMMAND,(gc&~PCI_COMMAND_MASTER)|PCI_COMMAND_MEMORY);
    pci_write_config_word(hda,PCI_COMMAND,(hc&~PCI_COMMAND_MASTER)|PCI_COMMAND_MEMORY);saved=true;
    g=pci_iomap_range(gpu,0,0,MAP_SIZE);h=pci_iomap_range(hda,0,0,0x4000);
    if(!g || !h){ret=-ENOMEM;goto out;}
    phase=2;
    pw_original=readl(g+PW2);pin_original=readl(g+PIN);gctl_original=readl(h+8);
    lctl=readl(h+0xc84);
    /* Keep the existing MMIO readbacks independent of dynamic debug. */
    log_freq=readl(g+FREQ);
    pr_debug("before GCTL=%08x LCTL1=%08x PW2=%08x PIN=%08x FREQ=%08x\n",
        gctl_original,lctl,pw_original,pin_original,log_freq);
    /* Subsequent VFIO resets keep HDA in the already verified reset hold.
     * Register reads below are defaults where CRST=0, not live link state.
     * No guest MMIO/DMA is permitted by this test driver.
     */
    if(prior_prepared && gctl_original==0 && lctl==0x00010004 &&
       !(pw_original&(REQ_MASK|STATE_MASK)) && !(pin_original&BIT(31)) &&
       (pin_original&~0xb01ff1ffU)==0 && readl(g+FREQ)==0x8010 && caps_ok(h)){
        prepared=true;ret=0;
        pr_debug("reuse verified reset hold: no new power/link transition\n");
        goto out;
    }
    reset_hold=closing && gctl_original==0 && lctl==0x00010004;
    if(!(gctl_original&1) && !reset_hold){ret=-EBUSY;goto out;}
    if(!caps_ok(h) || gctl_original==~0U || pw_original==~0U ||
       readl(g+0x65020)!=0x8086281c || readl(g+FREQ)!=0x8010 ||
       (pin_original&~0xb01ff1ffU) || !(pw_original&STATE(0)) ||
       (!reset_hold && lctl!=0x00000004 && lctl!=0x00810004)){ret=-EIO;goto out;}
    if((readb(h+0x4c)&2) || (readb(h+0x5c)&2)){ret=-EBUSY;goto out;}
    gcap=readw(h);
    streams=((gcap>>12)&0xf)+((gcap>>8)&0xf)+((gcap>>3)&0x1f);
    if(!streams || streams>30){ret=-EINVAL;goto out;}
    for(i=0;i<streams;i++)if(readl(h+0x80+i*0x20)&2){ret=-EBUSY;goto out;}
    /* An external requester must not hold the wells we would disable. */
    external=readl(g+0x45400)|readl(g+0x45408)|readl(g+0x4540c);
    if(external&REQ_MASK){ret=-EBUSY;goto out;}
    phase=3;
    for(i=0;i<4;i++){
        idx=i+5;
        if(!(pw_original&STATE(idx)))continue;
        pipe=readl(g+0x70008+i*0x1000);
        pr_debug("pipe%u CONF=%08x\n",i,pipe);
        if((pipe&BIT(31)) && !(i==0 && active_a_audio_quiet)){ret=-EBUSY;goto out;}
    }
    if(!(readl(g+0x41000)&BIT(31))){ret=-EBUSY;goto out;}
    if(pci_read_config_dword(hda,0x48,&cg)){ret=-EIO;goto out;}
    pci_write_config_dword(hda,0x48,cg&~BIT(6));cg_saved=true;
    phase=4;
    for(i=0;i<ARRAY_SIZE(down_order);i++){
        idx=down_order[i];
        if(idx==1 && (readl(g+PW2)&(STATE(6)|STATE(7)|STATE(8)))){
            ret=-EBUSY;goto repair;
        }
        writel(readl(g+PW2)&~REQ(idx),g+PW2);readl(g+PW2);
        ret=readl_poll_timeout(g+PW2,value,!(value&STATE(idx)),50,20000);
        pr_debug("power well idx=%u disabled ret=%d PW2=%08x\n",idx,ret,value);
        if(ret)goto repair;
    }
    phase=5;
    /* No codec driver exists now, so no native cleanup verbs can race this. */
    if(!reset_hold && (lctl&BIT(16))){
        writel(lctl&~BIT(16),h+0xc84);
        ret=readl_poll_timeout(h+0xc84,value,!(value&BIT(23)),50,20000);
        if(ret)goto repair;
    }
    writel(pin_original&~BIT(31),g+PIN);readl(g+PIN);
    if(reset_hold){
        /* Windows can assert CRST before its reboot request. Non-GCTL HDA
         * registers then expose reset defaults; do not treat default SPA as
         * an active link or attempt ignored writes. GT/HDA stop, D0, vendor,
         * frequency, streams, external requests and pipes were checked above.
         * Reduce the powered parent branch to the same verified reset hold
         * used by the normal path; leave the controller in reset throughout.
         */
        if(readl(h+8)!=0 || readl(h+0xc84)!=0x00010004 ||
           (readl(g+PW2)&(REQ_MASK|STATE_MASK)) ||
           (readl(g+PIN)&BIT(31)) || readl(g+FREQ)!=0x8010){ret=-EIO;goto repair;}
        lctl_reset_readback=readl(h+0xc84);
        phase=7;prepared=true;ret=0;close_reset_holds++;
        log_freq=readl(g+FREQ);log_pin=readl(g+PIN);log_pw=readl(g+PW2);
        pr_debug("close retained existing CRST=0 hold: PW2=%08x PIN=%08x FREQ=%08x\n",
                 log_pw,log_pin,log_freq);
        goto out;
    }
    /* Intel 710279 section 5.2.6: after CRST=0, non-GCTL HDA reads are
     * reset defaults and writes are ignored. Verify ACTUAL SPA/CPA now.
     */
    lctl_before_crst=readl(h+0xc84);
    log_pin=readl(g+PIN);log_pw=readl(g+PW2);log_gctl=readl(h+8);
    pr_debug("actual before CRST GCTL=%08x LCTL1=%08x PW2=%08x PIN=%08x\n",
        log_gctl,lctl_before_crst,log_pw,log_pin);
    if(lctl_before_crst!=4 || (readl(g+PW2)&(REQ_MASK|STATE_MASK)) ||
       (readl(g+PIN)&BIT(31))){ret=-EIO;goto repair;}
    phase=6;
    writel(readl(h+8)&~1U,h+8);
    ret=readl_poll_timeout(h+8,value,!(value&1),50,20000);
    if(ret)goto repair;
    usleep_range(500,1000);
    lctl_reset_readback=readl(h+0xc84);
    pw=readl(g+PW2);
    log_pin=readl(g+PIN);log_gctl=readl(h+8);
    pr_debug("prepared GCTL=%08x LCTL1_RESET_DEFAULT=%08x PW2=%08x PIN=%08x\n",
        log_gctl,lctl_reset_readback,pw,log_pin);
    if((pw&(REQ_MASK|STATE_MASK)) || lctl_reset_readback!=0x00010004 ||
       (readl(g+PIN)&BIT(31)) || (readl(h+8)&1)){ret=-EIO;goto repair;}
    phase=7;prepared=true;ret=0;goto out;
repair:
    rollback_result=restore(g,h);
    pr_err("prepare failed phase=%u rc=%d rollback=%d\n", phase, ret, rollback_result);
    goto release;
out:
    if (ret)
        pr_err("prepare failed phase=%u closing=%d rc=%d\n", phase, closing, ret);
release:
    if(cg_saved)pci_write_config_dword(hda,0x48,cg);
    if(g)pci_iounmap(gpu,g);
    if(h)pci_iounmap(hda,h);
    if(saved && live(gpu,hda)){
        pci_write_config_word(gpu,PCI_COMMAND,gc&~PCI_COMMAND_MASTER);
        pci_write_config_word(hda,PCI_COMMAND,hc&~PCI_COMMAND_MASTER);
    }
    if(hl)pci_dev_unlock(hda);
    if(gl)pci_dev_unlock(gpu);
    if(hda)pci_dev_put(hda);
    if(gpu)pci_dev_put(gpu);
    prepare_result=ret;
    return ret;
}

bool pair_hw_is_prepared(void){return prepared;}

int pair_hw_restore_audio(u32 pin,u32 freq,bool gpu_locked,bool keep_live)
{
    struct pci_dev *gpu=NULL,*hda=NULL;
    void __iomem *g=NULL,*h=NULL;
    bool gl=false,hl=false,saved=false,hsaved=false;
    u16 command=0,hcommand=0;
    u32 value,log_freq,log_pw;
    int ret=-ENODEV;
    if(!prepared)return -EIO;
    gpu=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(2,0));
    hda=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(31,3));
    if(!gpu || !hda)goto out;
    if(!gpu_locked){if(!pci_dev_trylock(gpu)){ret=-EBUSY;goto out;}gl=true;}
    if(!pci_dev_trylock(hda)){ret=-EBUSY;goto out;}hl=true;
    if(!live(gpu,hda) || !hda->dev.driver || strcmp(hda->dev.driver->name,"pve-idisp-live") || !in_d0(gpu) || !in_d0(hda))goto out;
    if(pci_read_config_word(gpu,PCI_COMMAND,&command) ||
       pci_read_config_word(hda,PCI_COMMAND,&hcommand) ||
       (command&PCI_COMMAND_MASTER) || (hcommand&PCI_COMMAND_MASTER)){ret=-EBUSY;goto out;}
    pci_write_config_word(gpu,PCI_COMMAND,command|PCI_COMMAND_MEMORY);saved=true;
    pci_write_config_word(hda,PCI_COMMAND,hcommand|PCI_COMMAND_MEMORY);hsaved=true;
    g=pci_iomap_range(gpu,0,0,MAP_SIZE);
    h=pci_iomap_range(hda,0,0,0x4000);
    if(!g || !h){ret=-ENOMEM;goto out;}
    if(readl(h+8)!=0 || readl(h+0xc84)!=0x00010004 || !caps_ok(h)){ret=-EIO;goto out;}
    value=readl(g+PW2);
    if(value==~0U || (value&(REQ_MASK|STATE_MASK))){ret=-EBUSY;goto out;}
    writel(freq,g+FREQ);readl(g+FREQ);
    writel((readl(g+PIN)&~0xb01ff1ffU)|(pin&0x301ff1ffU),g+PIN);
    value=readl(g+PIN);
    ret=(readl(g+FREQ)==freq && (value&0xb01ff1ffU)==(pin&0x301ff1ffU))?0:-EIO;
    log_pw=readl(g+PW2);log_freq=readl(g+FREQ);
    pr_debug("post-real-reset restore ret=%d PIN=%08x FREQ=%08x PW2=%08x\n",
        ret,value,log_freq,log_pw);
out:
    if (ret)
        pr_err("post-reset audio restore failed rc=%d\n", ret);
    if(g)pci_iounmap(gpu,g);
    if(h)pci_iounmap(hda,h);
    if(saved && live(gpu,hda))pci_write_config_word(gpu,PCI_COMMAND,command);
    if(hsaved && live(gpu,hda))pci_write_config_word(hda,PCI_COMMAND,hcommand);
    if(hl)pci_dev_unlock(hda);
    if(gl)pci_dev_unlock(gpu);
    if(hda)pci_dev_put(hda);
    if(gpu)pci_dev_put(gpu);
    if(!ret)ret=pair_codec_rebuild(pin,freq,gpu_locked,keep_live,active_a_audio_quiet);
    if(ret)prepared=false;
    return ret;
}
