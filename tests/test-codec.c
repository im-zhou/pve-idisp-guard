// SPDX-License-Identifier: GPL-2.0-only
#include <assert.h>
#include <stdio.h>

struct device { struct device *parent; const char *name; };
struct hdac_bus { struct device *dev; };
struct hdac_device {
	struct device dev;
	struct hdac_bus *bus;
	unsigned int addr, vendor_id;
};
#define dev_to_hdac_dev(d) ((struct hdac_device *)(d))
#include "../src/driver/pair_codec.h"

int main(void)
{
	struct device hda = {0}, other = {0};
	struct hdac_bus bus = {&hda}, wrong = {&other};
	struct hdac_device codec = {{&hda, "hdaudioC12D2"}, &bus, 2, 0x8086281c};
	struct hdac_device first = {{&other, "hdaudioC0D2"}, &wrong, 2, 0x8086281c};

	assert(!pair_match_display_codec(&first.dev, &hda));
	assert(pair_match_display_codec(&codec.dev, &hda));
	assert(pair_match_display_codec(&first.dev, &other));
	codec.bus = &wrong;
	assert(!pair_match_display_codec(&codec.dev, &hda));
	codec.bus = NULL;
	assert(!pair_match_display_codec(&codec.dev, &hda));
	codec.bus = &bus;
	codec.addr = 0;
	assert(!pair_match_display_codec(&codec.dev, &hda));
	codec.addr = 2;
	codec.vendor_id++;
	assert(!pair_match_display_codec(&codec.dev, &hda));
	puts("Display codec controller, address and vendor checks passed");
	return 0;
}
