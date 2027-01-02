/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PAIR_CODEC_H
#define PAIR_CODEC_H
#ifdef __KERNEL__
#include <sound/hdaudio.h>
#endif

/* ALSA card numbers depend on probe order. Match only the codec on the
 * locked PCI controller, even when another card also has a codec at D2.
 */
static inline int pair_match_display_codec(struct device *dev, const void *controller)
{
	struct hdac_device *codec;

	if (dev->parent != controller)
		return 0;
	codec = dev_to_hdac_dev(dev);
	return codec->bus && codec->bus->dev == controller &&
	       codec->addr == 2 && codec->vendor_id == 0x8086281c;
}
#endif
