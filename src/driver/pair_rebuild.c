// SPDX-License-Identifier: GPL-2.0-only
/* Fixed ADL-P audio reconstruction, after verified native teardown/quiesce.
 * GPU must use this restricted VFIO driver; HDA must be driverless, both D0 and DMA stopped. No PCI reset,
 * bus mastering, rings, IRQ, guest, saved driver pointers or automatic retry.
 * Query live codec IDs before any i915 rebind, then return to quiet reset hold.
 */
#define pr_fmt(fmt) "pve_vfio_pair_rebuild: " fmt
#include <linux/module.h>
#include <linux/pci.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/delay.h>
#include "pair_rebuild.h"

#define MAP_SIZE 0x74000
#define PW 0x45404
#define PIN 0x48414
#define FREQ 0x65900
#define FUSE 0x42000
#define WA 0x46430
#define WAKE 0x65f10
#define REQ(i) BIT((i)*2+1)
#define STATE(i) BIT((i)*2)
#define SPA BIT(16)
#define CPA BIT(23)
#define PIN_FIELDS 0xb01ff1ffU
#define CHILDREN (REQ(8)|STATE(8)|REQ(7)|STATE(7)|REQ(6)|STATE(6))

static unsigned int confirm, seed_pin, seed_freq;
static unsigned int phase, vendor0=~0U, vendor2=~0U;
static unsigned int pw_before, pin_before, freq_before, wa_before, fuse_before;
static unsigned int query_pw, query_pin, query_gctl, query_lctl0, query_lctl1;
static unsigned int wake_status, query_irs0, query_irs2, link_before_reset;
static unsigned int query_lsdiid0, query_lsdiid1, query_em1;
static int last_result=-ENODEV, cleanup_result=-999, query0_result=-999, query2_result=-999;
static bool queried_while_unbound, quiet_return, touched;
module_param_named(rebuild_confirm,confirm,uint,0444);
module_param_named(rebuild_seed_pin,seed_pin,uint,0444);
module_param_named(rebuild_seed_freq,seed_freq,uint,0444);
module_param_named(rebuild_phase,phase,uint,0444);
module_param_named(rebuild_vendor0,vendor0,uint,0444);
module_param_named(rebuild_vendor2,vendor2,uint,0444);
module_param_named(rebuild_pw_before,pw_before,uint,0444);
module_param_named(rebuild_pin_before,pin_before,uint,0444);
module_param_named(rebuild_freq_before,freq_before,uint,0444);
module_param_named(rebuild_wa_before,wa_before,uint,0444);
module_param_named(rebuild_fuse_before,fuse_before,uint,0444);
module_param_named(rebuild_query_pw,query_pw,uint,0444);
module_param_named(rebuild_query_pin,query_pin,uint,0444);
module_param_named(rebuild_query_gctl,query_gctl,uint,0444);
module_param_named(rebuild_query_lctl0,query_lctl0,uint,0444);
module_param_named(rebuild_query_lctl1,query_lctl1,uint,0444);
module_param_named(rebuild_wake_status,wake_status,uint,0444);
module_param_named(rebuild_query_irs0,query_irs0,uint,0444);
module_param_named(rebuild_query_irs2,query_irs2,uint,0444);
module_param_named(rebuild_link_before_reset,link_before_reset,uint,0444);
module_param_named(rebuild_query_lsdiid0,query_lsdiid0,uint,0444);
module_param_named(rebuild_query_lsdiid1,query_lsdiid1,uint,0444);
module_param_named(rebuild_query_em1,query_em1,uint,0444);
module_param_named(rebuild_last_result,last_result,int,0444);
module_param_named(rebuild_cleanup_result,cleanup_result,int,0444);
module_param_named(rebuild_query0_result,query0_result,int,0444);
module_param_named(rebuild_query2_result,query2_result,int,0444);
module_param_named(rebuild_queried_without_native_drivers,queried_while_unbound,bool,0444);
module_param_named(rebuild_quiet_return,quiet_return,bool,0444);
module_param_named(rebuild_touched,touched,bool,0444);


static bool caller_gpu_locked, leave_live, live_return, caller_active_a_quiet;
static unsigned int calls, passed, live_passes, quiet_passes;
module_param_named(rebuild_calls,calls,uint,0444);
module_param_named(rebuild_passed,passed,uint,0444);
module_param_named(rebuild_live_passes,live_passes,uint,0444);
module_param_named(rebuild_quiet_passes,quiet_passes,uint,0444);
module_param_named(rebuild_live_return,live_return,bool,0444);

static bool live(struct pci_dev *g, struct pci_dev *h)
{
    u32 id;
    return !pci_read_config_dword(g,0,&id) && id==0x46a68086 &&
           !pci_read_config_dword(h,0,&id) && id==0x51c88086;
}
static bool d0(struct pci_dev *p)
{
    u16 pm;
    int cap=pci_find_capability(p,PCI_CAP_ID_PM);
    return cap>=0x40 && !pci_read_config_word(p,cap+PCI_PM_CTRL,&pm) &&
           !(pm&PCI_PM_CTRL_STATE_MASK);
}
static bool caps_ok(void __iomem *h)
{
    unsigned int offset=readw(h+0x14),i;
    u32 value;
    if(offset!=0xc00) return false;
    for(i=0;i<64;i++) {
        if(!offset) return true;
        if((offset&3) || offset>0x4000-4) return false;
        value=readl(h+offset);
        if(value==~0U) return false;
        offset=value&0xffff;
    }
    return false;
}
static int enable_well(void __iomem *g, unsigned int index)
{
    u32 value,log_pw;
    int ret;
    /* Exact i915: index0=PG1, index1=PG2; PW_A is not an audio parent. */
    if(index==0) {
        ret=readl_poll_timeout(g+FUSE,value,value!=~0U && (value&BIT(27)),10,20000);
        if(ret) return ret;
        /* Wa_16013190616:adlp, same operation as native PW1 enable. */
        writel(readl(g+WA)|BIT(15),g+WA);readl(g+WA);
    }
    writel(readl(g+PW)|REQ(index),g+PW);readl(g+PW);
    ret=readl_poll_timeout(g+PW,value,value!=~0U && (value&STATE(index)),10,20000);
    if(ret) return ret;
    ret=readl_poll_timeout(g+FUSE,value,value!=~0U && (value&BIT(26-index)),10,20000);
    /* Keep diagnostic MMIO reads out of conditional logging macros. */
    log_pw=readl(g+PW);
    pr_debug("enable idx=%u ret=%d PW=%08x FUSE=%08x\n",index,ret,log_pw,value);
    return ret;
}
/* A guest D3 transition may leave both display/audio parent wells off.
 * Used only after guest teardown and D0 wake, with pair MMIO excluded.
 * Reuse the native PG0/PG1 fuse waits and ADL-P PW1 workaround above.
 */
int pair_wake_audio_for_close(void __iomem *g,u32 freq)
{
    u32 before=readl(g+PW),old_freq,log_freq,log_pw;
    int ret;
    if(freq!=0x8010 || before==~0U)return -EINVAL;
    ret=enable_well(g,0);if(ret)return ret;
    ret=enable_well(g,1);if(ret)return ret;
    old_freq=readl(g+FREQ);if(old_freq==~0U)return -EIO;
    /* Native audio get_power restores the cached frequency after power-on. */
    writel(freq,g+FREQ);readl(g+FREQ);
    log_freq=readl(g+FREQ);log_pw=readl(g+PW);
    pr_debug("close wake PW=%08x->%08x FREQ=%08x->%08x\n",before,log_pw,old_freq,log_freq);
    return readl(g+FREQ)==freq?0:-EIO;
}

static int link_up(void __iomem *h, unsigned int offset)
{
    u32 value=readl(h+offset);
    /* Keep the already established project-specific SCF fields. */
    if(value==~0U || (offset==0xc84 && (value&7)!=4)) return -EIO;
    writel(value|SPA,h+offset);
    return readl_poll_timeout(h+offset,value,(value&(SPA|CPA))==(SPA|CPA),50,20000);
}
static int immediate(void __iomem *h, unsigned int addr, u32 *response, u32 *irs)
{
    u16 value;
    int ret;
    ret=readw_poll_timeout(h+0x68,value,!(value&1),1,2000);
    if(ret) { *irs=value;return ret; }
    writew(2,h+0x68); /* W1C immediate-response-valid. */
    writel((addr<<28)|0x000f0000,h+0x60);
    writew(1,h+0x68); /* Start this single GET_PARAMETER(VENDOR_ID). */
    ret=readw_poll_timeout(h+0x68,value,(value&3)==2,1,2000);
    *irs=value;
    if(ret) return ret;
    *response=readl(h+0x64);
    writew(2,h+0x68);
    return (*response==~0U || !*response) ? -EIO : 0;
}

static int quiet(void __iomem *g, void __iomem *h)
{
    u32 value, requests,log_pin,log_pw,log_lctl,log_gctl;
    int ret;
    /* Same verified power-down order as postunbind v1.4. No display pipe
     * is active, child PW_B/C/D remain off, and both devices are driverless. */
    /* WAKE lives in the audio power domain; never RMW it after power-off. */
    if(readl(g+PW)&STATE(1)) {
        value=readl(g+WAKE);
        if(value!=~0U) {writel(value&~BIT(15),g+WAKE);readl(g+WAKE);}
    }
    writel(readl(g+PW)&~REQ(1),g+PW);readl(g+PW);
    ret=readl_poll_timeout(g+PW,value,!(value&STATE(1)),50,20000);
    if(ret) return ret;
    if(readl(h+8)&1) {
        writel(readl(h+0xc84)&~SPA,h+0xc84);
        ret=readl_poll_timeout(h+0xc84,value,!(value&CPA),50,20000);
        if(ret) return ret;
        link_before_reset=value;
    }
    writel(readl(g+PIN)&~BIT(31),g+PIN);readl(g+PIN);
    writel(readl(h+8)&~1U,h+8);
    ret=readl_poll_timeout(h+8,value,!(value&1),50,20000);
    if(ret) return ret;
    usleep_range(500,1000);
    /* Release only a PW1 request added by this helper. External requests
     * may keep its state enabled; never clear another requester's fields. */
    if(!(pw_before&REQ(0))) {
        writel(readl(g+PW)&~REQ(0),g+PW);readl(g+PW);
        requests=readl(g+0x45400)|readl(g+PW)|readl(g+0x45408)|readl(g+0x4540c);
        if(!(requests&(REQ(0)|REQ(1)|REQ(5)|REQ(6)|REQ(7)|REQ(8)))) {
            ret=readl_poll_timeout(g+PW,value,!(value&STATE(0)),50,20000);
            if(ret) return ret;
        }
    }
    writel((readl(g+WA)&~BIT(15))|(wa_before&BIT(15)),g+WA);readl(g+WA);
    quiet_return=!(readl(h+8)&1) && !(readl(g+PIN)&BIT(31)) &&
                 !(readl(g+PW)&(REQ(1)|STATE(1)));
    log_pin=readl(g+PIN);log_pw=readl(g+PW);log_lctl=readl(h+0xc84);log_gctl=readl(h+8);
    pr_debug("quiet ret=%d GCTL=%08x RESET_DEFAULT_LCTL=%08x PW=%08x PIN=%08x\n",
            quiet_return?0:-EIO,log_gctl,log_lctl,log_pw,log_pin);
    return quiet_return?0:-EIO;
}

static int execute(void)
{
    struct pci_dev *gpu=NULL,*hda=NULL;
    void __iomem *g=NULL,*h=NULL;
    u16 gc=0,hc=0,gcap;
    u32 value,cg=0,external,pipe;
    u32 log_pin,log_pw,log_lctl,log_gctl,log_lctl0;
    unsigned int streams,i,failed_phase=0;
    bool gl=false,hl=false,saved=false,cg_saved=false;
    int ret=-ENODEV;
    if(confirm!=0x51c846a6 || seed_freq!=0x8010 || !(seed_pin&BIT(31)) ||
       (seed_pin&~PIN_FIELDS)) {
        pr_err("invalid codec rebuild seed or confirmation rc=%d\n", -EINVAL);
        return -EINVAL;
    }
    gpu=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(2,0));
    hda=pci_get_domain_bus_and_slot(0,0,PCI_DEVFN(31,3));
    if(!gpu || !hda || gpu->vendor!=0x8086 || gpu->device!=0x46a6 ||
       hda->vendor!=0x8086 || hda->device!=0x51c8) goto out;
    phase=1;
    if(!caller_gpu_locked) { if(!pci_dev_trylock(gpu)) { ret=-EBUSY;goto out; } gl=true; }
    if(!pci_dev_trylock(hda)) { ret=-EBUSY;goto out; } hl=true;
    if(!gpu->dev.driver || strcmp(gpu->dev.driver->name,"pve-idisp-live") ||
       (!hda->dev.driver || strcmp(hda->dev.driver->name,"pve-idisp-live")) || !live(gpu,hda) || !d0(gpu) || !d0(hda)) {
        ret=-EBUSY;goto out;
    }
    if(pci_resource_len(gpu,0)<MAP_SIZE || pci_resource_len(hda,0)<0x4000) {ret=-EINVAL;goto out;}
    if(pci_read_config_word(gpu,PCI_COMMAND,&gc) || pci_read_config_word(hda,PCI_COMMAND,&hc)) goto out;
    if((gc|hc)&PCI_COMMAND_MASTER) {ret=-EBUSY;goto out;}
    pci_write_config_word(gpu,PCI_COMMAND,gc|PCI_COMMAND_MEMORY);
    pci_write_config_word(hda,PCI_COMMAND,hc|PCI_COMMAND_MEMORY);saved=true;
    g=pci_iomap_range(gpu,0,0,MAP_SIZE);h=pci_iomap_range(hda,0,0,0x4000);
    if(!g || !h) {ret=-ENOMEM;goto out;}
    phase=2;
    pw_before=readl(g+PW);pin_before=readl(g+PIN);freq_before=readl(g+FREQ);
    wa_before=readl(g+WA);fuse_before=readl(g+FUSE);
    log_lctl=readl(h+0xc84);log_gctl=readl(h+8);
    pr_debug("prepared input: PW=%08x PIN=%08x FREQ=%08x WA=%08x FUSE=%08x GCTL=%08x LCTL1_RESET_DEFAULT=%08x\n",
            pw_before,pin_before,freq_before,wa_before,fuse_before,log_gctl,log_lctl);
    if(!caps_ok(h) || readl(h+8)!=0 || readl(h+0xc84)!=0x00010004 ||
       (pw_before&(REQ(1)|STATE(1)|CHILDREN)) || (pin_before&BIT(31)) ||
       pw_before==~0U || pin_before==~0U || freq_before==~0U ||
       wa_before==~0U || fuse_before==~0U) {ret=-EIO;goto out;}
    external=readl(g+0x45400)|readl(g+0x45408)|readl(g+0x4540c);
    if(external&(REQ(1)|REQ(6)|REQ(7)|REQ(8))) {ret=-EBUSY;goto out;}
    if((readb(h+0x4c)&2) || (readb(h+0x5c)&2)) {ret=-EBUSY;goto out;}
    gcap=readw(h);streams=((gcap>>12)&15)+((gcap>>8)&15)+((gcap>>3)&31);
    if(!streams || streams>30) {ret=-EINVAL;goto out;}
    for(i=0;i<streams;i++) if(readl(h+0x80+i*0x20)&2) {ret=-EBUSY;goto out;}
    for(i=0;i<4;i++) {
        if(!(pw_before&STATE(i+5))) continue;
        pipe=readl(g+0x70008+i*0x1000);
        if(pipe&BIT(31)) {
            /* The paired prepare proved audio off across two live frames.
             * Retain only the independent PW_A/DDI_A SST video branch.
             * Revalidate its routing and audio-off state after the FLR;
             * an active B/C/D pipe or changed route remains unsupported.
             */
            if(i!=0 || !caller_active_a_quiet ||
               (pipe&0xc0000000U)!=0xc0000000U ||
               (readl(g+0x60400)&0xff000000U)!=0x8a000000U ||
               (readl(g+0x650c0)&5U)) {ret=-EBUSY;goto out;}
        }
    }
    if(pci_read_config_dword(hda,0x48,&cg)) {ret=-EIO;goto out;}
    pci_write_config_dword(hda,0x48,cg&~BIT(6));cg_saved=true;
    touched=true;phase=3;
    ret=enable_well(g,0);if(ret) goto cleanup;
    ret=enable_well(g,1);if(ret) goto cleanup;
    phase=4;
    writel(seed_freq,g+FREQ);readl(g+FREQ);
    writel((readl(g+PIN)&~PIN_FIELDS)|(seed_pin&~BIT(31)),g+PIN);readl(g+PIN);
    if(readl(g+FREQ)!=seed_freq) {ret=-EIO;goto cleanup;}
    writel(readl(h+8)|1U,h+8);
    ret=readl_poll_timeout(h+8,value,value&1,50,100000);if(ret) goto cleanup;
    usleep_range(1000,1500);
    /* Registers below are live again. Never reason from reset defaults. */
    writel(0,h+0x20); /* No IRQ handler exists while driverless. */
    if(!caps_ok(h) || (readb(h+0x4c)&2) || (readb(h+0x5c)&2)) {ret=-EIO;goto cleanup;}
    phase=5;
    ret=link_up(h,0xc44);if(ret) goto cleanup;
    ret=link_up(h,0xc84);if(ret) goto cleanup;
    writew(4,h+0x0e); /* Track a fresh display-codec wake event. */
    writel((readl(g+PIN)&~PIN_FIELDS)|seed_pin,g+PIN);readl(g+PIN);
    /* Native i915 codec_wake_override: 0 -> delay -> 1 after CRST exit. */
    writel(readl(g+WAKE)&~BIT(15),g+WAKE);readl(g+WAKE);
    usleep_range(1000,1500);
    writel(readl(g+WAKE)|BIT(15),g+WAKE);readl(g+WAKE);
    ret=readw_poll_timeout(h+0x0e,gcap,gcap&4,100,50000);
    wake_status=gcap;
    query_lsdiid0=readl(h+0xc4c);query_lsdiid1=readl(h+0xc8c);query_em1=readl(h+0x1000);
    log_lctl=readl(h+0xc84);log_lctl0=readl(h+0xc44);
    pr_debug("wake ret=%d STATESTS=%04x LCTL0=%08x LCTL1=%08x LSDIID0=%08x LSDIID1=%08x EM1=%08x\n",
            ret,gcap,log_lctl0,log_lctl,query_lsdiid0,query_lsdiid1,query_em1);
    if(ret) goto cleanup;
    phase=6;
    query_pw=readl(g+PW);query_pin=readl(g+PIN);query_gctl=readl(h+8);
    query_lctl0=readl(h+0xc44);query_lctl1=readl(h+0xc84);
    queried_while_unbound=gpu->dev.driver && !strcmp(gpu->dev.driver->name,"pve-idisp-live") && hda->dev.driver && !strcmp(hda->dev.driver->name,"pve-idisp-live");
    query0_result=immediate(h,0,&vendor0,&query_irs0);
    if(!query0_result && vendor0==0x14f11f87)
        query2_result=immediate(h,2,&vendor2,&query_irs2);
    else query2_result=-EIO;
    pr_debug("VFIO-OWNED LIVE QUERY vendor0=%08x rc0=%d IRS0=%04x vendor2=%08x rc2=%d IRS2=%04x\n",
            vendor0,query0_result,query_irs0,vendor2,query2_result,query_irs2);
    ret=query0_result?:query2_result;
    if(!ret && (!queried_while_unbound || vendor0!=0x14f11f87 || vendor2!=0x8086281c)) ret=-ENODEV;
cleanup:
    if(ret)failed_phase=phase;
    if(!ret && leave_live) {
        phase=8;cleanup_result=0;live_return=true;
        log_pin=readl(g+PIN);log_pw=readl(g+PW);log_lctl=readl(h+0xc84);log_gctl=readl(h+8);
        pr_debug("leave LIVE after reset: GCTL=%08x LCTL1=%08x PW=%08x PIN=%08x\n",
                log_gctl,log_lctl,log_pw,log_pin);
    } else {
        phase=7;
        cleanup_result=quiet(g,h);
        if(!ret) ret=cleanup_result;
    }
out:
    if (failed_phase == 6)
        pr_err("codec query failed phase=6 rc=%d vendor0=%08x rc0=%d vendor2=%08x rc2=%d cleanup=%d\n",
               ret, vendor0, query0_result, vendor2, query2_result, cleanup_result);
    else if (ret && touched)
        pr_err("codec rebuild failed phase=%u rc=%d cleanup=%d\n",
               failed_phase ?: phase, ret, cleanup_result);
    else if (ret)
        pr_err("codec rebuild refused phase=%u rc=%d\n", phase, ret);
    if(cg_saved) pci_write_config_dword(hda,0x48,cg);
    if(g) pci_iounmap(gpu,g);
    if(h) pci_iounmap(hda,h);
    if(saved && live(gpu,hda)) {
        pci_write_config_word(gpu,PCI_COMMAND,gc&~PCI_COMMAND_MASTER);
        pci_write_config_word(hda,PCI_COMMAND,hc&~PCI_COMMAND_MASTER);
    }
    if(hl) pci_dev_unlock(hda);
    if(gl) pci_dev_unlock(gpu);
    if(hda) pci_dev_put(hda);
    if(gpu) pci_dev_put(gpu);
    return ret;
}

int pair_codec_rebuild(u32 pin, u32 freq, bool gpu_locked, bool keep_live, bool active_a_quiet)
{
    int ret;
    /* The enclosing VFIO operation mutex serializes these snapshots. */
    calls++;confirm=0x51c846a6;seed_pin=pin;seed_freq=freq;
    caller_gpu_locked=gpu_locked;leave_live=keep_live;caller_active_a_quiet=active_a_quiet;
    vendor0=vendor2=~0U;query0_result=query2_result=-999;
    queried_while_unbound=false;quiet_return=false;live_return=false;
    cleanup_result=-999;touched=false;phase=0;
    ret=execute();last_result=ret;
    if(!ret) {passed++;if(live_return)live_passes++;if(quiet_return)quiet_passes++;}
    pr_debug("rebuild call=%u result=%d passed=%u live=%u quiet=%u no-native=%d\n",
            calls,ret,passed,live_passes,quiet_passes,queried_while_unbound);
    return ret;
}
