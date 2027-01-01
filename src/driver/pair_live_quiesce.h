/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PAIR_LIVE_QUIESCE_H
#define PAIR_LIVE_QUIESCE_H
#include <linux/types.h>
int pair_live_prepare(bool closing,bool real_reset,u32 native_freq);
int pair_live_hda_stop(void);
void pair_live_release_forcewake(void);
void pair_live_contain(void);
bool pair_live_active_a_proven(void);
bool pair_live_gpu_was_master(void);
#endif
