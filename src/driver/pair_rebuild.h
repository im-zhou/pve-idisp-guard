/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PVE_PAIR_REBUILD_H
#define PVE_PAIR_REBUILD_H
#include <linux/types.h>
#include <linux/io.h>
int pair_wake_audio_for_close(void __iomem *g,u32 freq);
int pair_codec_rebuild(u32 pin,u32 freq,bool gpu_locked,bool keep_live,bool active_a_quiet);
#endif
