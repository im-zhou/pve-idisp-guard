/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef PAIR_DISPLAY_H
#define PAIR_DISPLAY_H

#define PAIR_PIPES 4
#define PAIR_PW 0x45404
#define PIPE_POWER(i) BIT(10 + 2 * (i))

struct pair_display {
	u32 active, conf[PAIR_PIPES], func[PAIR_PIPES];
};

int pair_display_scan(void __iomem *g, struct pair_display *d);
int pair_display_frame(void __iomem *g, const struct pair_display *d);
int pair_display_unchanged(void __iomem *g, const struct pair_display *d);
enum pair_display_plan { PAIR_RESET_DARK, PAIR_RESET_RETAIN_A, PAIR_RESET_BLANK };
enum pair_display_plan pair_display_plan(const struct pair_display *d);
bool pair_display_quiet(void __iomem *g, u32 pw, bool retained_a);
int pair_display_preflight(void __iomem *g, const struct pair_display *d);
int pair_display_blank(void __iomem *g, const struct pair_display *d);
#endif
