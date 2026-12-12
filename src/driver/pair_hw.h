/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PVE_PAIR_HW_H
#define PVE_PAIR_HW_H
#include <linux/types.h>
int pair_hw_prepare(bool closing);
void pair_hw_allow_active_a(bool value);
int pair_hw_restore_audio(u32 pin,u32 freq,bool gpu_locked,bool keep_live);
bool pair_hw_is_prepared(void);
#endif
