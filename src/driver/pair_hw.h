/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PVE_PAIR_HW_H
#define PVE_PAIR_HW_H
#include <linux/io.h>
#include <linux/pci.h>

static inline bool pair_ids_match(struct pci_dev *gpu, struct pci_dev *hda)
{
    u32 id;

    return !pci_read_config_dword(gpu, 0, &id) && id == 0x46a68086 &&
           !pci_read_config_dword(hda, 0, &id) && id == 0x51c88086;
}

static inline bool pair_in_d0(struct pci_dev *dev)
{
    u16 pm;
    int cap = pci_find_capability(dev, PCI_CAP_ID_PM);

    return cap >= 0x40 && !pci_read_config_word(dev, cap + PCI_PM_CTRL, &pm) &&
           !(pm & PCI_PM_CTRL_STATE_MASK);
}

static inline bool pair_owned(struct pci_dev *gpu, struct pci_dev *hda)
{
    return gpu->dev.driver && gpu->dev.driver == hda->dev.driver &&
           !strcmp(gpu->dev.driver->name, "pve-idisp-live");
}

static inline unsigned int pair_hda_streams(void __iomem *h)
{
    u16 cap = readw(h);

    return ((cap >> 12) & 15) + ((cap >> 8) & 15) + ((cap >> 3) & 31);
}

static inline bool pair_hda_caps_ok(void __iomem *h)
{
    unsigned int offset = readw(h + 0x14), i;
    u32 value;

    if (offset != 0xc00)
        return false;
    for (i = 0; i < 64; i++) {
        if (!offset)
            return true;
        if ((offset & 3) || offset > 0x4000 - 4)
            return false;
        value = readl(h + offset);
        if (value == ~0U)
            return false;
        offset = value & 0xffff;
    }
    return false;
}

/* Zero-initialize on the stack and always unmap, including on failure. */
struct pair_access {
    struct pci_dev *gpu, *hda;
    void __iomem *g, *h;
    u16 gc, hc;
    bool locked, saved;
};

int pair_map(struct pair_access *a, bool after_reset);
void pair_unmap(struct pair_access *a);
int pair_hda_idle(void __iomem *h);
int pair_hw_prepare(bool closing, bool active_a_quiet);
int pair_hw_restore_audio(u32 pin, u32 freq, bool keep_live);
bool pair_hw_is_prepared(void);
#endif
