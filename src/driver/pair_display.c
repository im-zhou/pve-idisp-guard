// SPDX-License-Identifier: GPL-2.0-only
/* ADL-P display 13. Only the private VFIO close path may blank scanout.
 * Native sampling ends at preflight, before any writes.
 */
#ifdef __KERNEL__
#include <linux/io.h>
#include <linux/delay.h>
#include <linux/ktime.h>
#include <linux/string.h>
#include <linux/printk.h>
#endif
#include "pair_display.h"

#define CONF(i) (0x70008 + 0x1000 * (i))
#define FRAME(i) (0x70040 + 0x1000 * (i))
#define FUNC(i) (0x60400 + 0x1000 * (i))
#define ENABLE BIT(31)
#define RUNNING (ENABLE | BIT(30))
#define PORT_ID(f) (((f) >> 27) & 15)
#define MODE(f) (((f) >> 24) & 7)
#define MODE_HDMI 0
#define DP_SST 2
#define AUD_PIN 0x650c0
#define ELD(i) BIT(4 * (i))
#define for_active(i, d) for ((i) = 0; (i) < PAIR_PIPES; (i)++) if ((d)->active & BIT(i))

int pair_display_scan(void __iomem *g, struct pair_display *d)
{
	u32 pw = readl(g + PAIR_PW), ports = 0;
	unsigned int i;

	*d = (struct pair_display){};
	if (pw == ~0U || !(pw & BIT(0)))
		return -EHOSTDOWN;
	for (i = 0; i < PAIR_PIPES; i++) {
		u32 f, port, conf;

		if (!(pw & PIPE_POWER(i)))
			continue;
		conf = d->conf[i] = readl(g + CONF(i));
		if (!(conf & RUNNING))
			continue;
		if (conf == ~0U || (conf & RUNNING) != RUNNING)
			return -ESTALE;
		f = d->func[i] = readl(g + FUNC(i));
		port = PORT_ID(f); /* TGL encoding: A, B, reserved, TC1..TC4 */
		if (!(f & ENABLE) || !port || port == 3 || port > 7 ||
		    (ports & BIT(port)) || (MODE(f) != MODE_HDMI && MODE(f) != DP_SST)) {
			pr_err("pve_idisp_live: unsupported route pipe=%c conf=%08x func=%08x port=%u mode=%u duplicate=%d\n",
			       'A' + i, conf, f, port, MODE(f), !!(ports & BIT(port)));
			return -EOPNOTSUPP;
		}
		ports |= BIT(port);
		d->active |= BIT(i);
	}
	return readl(g + PAIR_PW) == pw ? 0 : -ESTALE;
}

int pair_display_unchanged(void __iomem *g, const struct pair_display *d)
{
	struct pair_display now;
	int ret = pair_display_scan(g, &now);

	if (ret)
		return ret;
	return memcmp(d, &now, sizeof(now)) ? -ESTALE : 0;
}

/* One bounded wait for all outputs, including mixed refresh rates. */
int pair_display_frame(void __iomem *g, const struct pair_display *d)
{
	u32 pending = d->active, start[PAIR_PIPES];
	u64 deadline = ktime_get_ns() + 100000000ULL;
	unsigned int i;

	for_active(i, d)
		start[i] = readl(g + FRAME(i));
	do {
		u32 pw = readl(g + PAIR_PW);

		for_active(i, d) {
			u32 delta;

			if (pw == ~0U || !(pw & PIPE_POWER(i)) ||
			    readl(g + CONF(i)) != d->conf[i])
				return -ESTALE;
			delta = readl(g + FRAME(i)) - start[i];
			if (delta > 1024)
				return -ESTALE;
			if (delta)
				pending &= ~BIT(i);
		}
		if (!pending)
			return pair_display_unchanged(g, d);
		usleep_range(50, 100);
	} while (ktime_get_ns() < deadline);
	return -ETIMEDOUT;
}

static bool ddi_a_sst(u32 f)
{
	return (f & ENABLE) && PORT_ID(f) == 1 && MODE(f) == DP_SST;
}

enum pair_display_plan pair_display_plan(const struct pair_display *d)
{
	if (!d->active)
		return PAIR_RESET_DARK;
	if (d->active == BIT(0) && ddi_a_sst(d->func[0]))
		return PAIR_RESET_RETAIN_A;
	return PAIR_RESET_BLANK;
}

/* Before and after FLR, only a proven, audio-muted A/DDI-A/SST route
 * may still be running. Never read a pipe whose power well is off.
 */
bool pair_display_quiet(void __iomem *g, u32 pw, bool retained_a)
{
	unsigned int i;

	for (i = 0; i < PAIR_PIPES; i++) {
		u32 conf;

		if (!(pw & PIPE_POWER(i)))
			continue;
		conf = readl(g + CONF(i));
		if (!(conf & RUNNING))
			continue;
		if (i || !retained_a || conf == ~0U || (conf & RUNNING) != RUNNING ||
		    !ddi_a_sst(readl(g + FUNC(i))) || (readl(g + AUD_PIN) & 5))
			return false;
	}
	return true;
}

/* ADL-P has five universal planes and one cursor per pipe. The DDI buffer
 * index follows the port, TRANS_CLK_SEL follows the PHY (TC1 = PHY F).
 */
#define PLANES 5
#define PLANE(i, n) (0x70180 + 0x1000 * (i) + 0x100 * (n))
#define CURSOR(i) (0x70080 + 0x1000 * (i))
#define SCALER(i, n) (0x68180 + 0x800 * (i) + 0x100 * (n))
#define CLK(i) (0x46140 + 4 * (i))
#define BUF(f) (0x64000 + 0x100 * (PORT_ID(f) - 1))
#define IDLE BIT(7)
#define TP(i) (0x60540 + 0x1000 * (i))
#define VC_PAYLOAD BIT(8) /* TRANS_DDI_FUNC_CTL */
#define TP_FEC BIT(30)
#define TP_MST BIT(27)
#define TP_FORCE_ACT BIT(25)
#define TP_FEC_LIVE BIT(28)
#define TP_ACT_SENT BIT(24)
#define TP_MST_LIVE BIT(23)
#define TP_STREAMS (7U << 16)
#define FBC 0x43208
#define AUD_CFG(i) (0x65000 + 0x100 * (i))
#define HDCP_SIGNALLING BIT(9)
#define VRR_CTL(i) (FUNC(i) + 0x20)
#define VRR_STATUS(i) (FUNC(i) + 0x2c)
#define VRR_LIVE BIT(27)
#define TRANS_PUSH(i) (FUNC(i) + 0x670)
#define VRR_FIXED_BITS (BIT(30) | BIT(29)) /* IGN_MAX_SHIFT, FLIP_LINE_EN */

struct blank_state {
	u32 hdcp, vrr, ctl[PAIR_PIPES];
};

/* Legacy DP-SST can leave VC_PAYLOAD set. Qualify the transport separately
 * from the DDI mode. Never perform an MST or 128b/132b ACT handshake here.
 */
static bool normal_sst(u32 tp, u32 status)
{
	return (tp & (ENABLE | TP_FEC | TP_MST | TP_FORCE_ACT | 0x700)) ==
	       (ENABLE | 0x300) &&
	       !(status & (TP_FEC_LIVE | TP_ACT_SENT | TP_MST_LIVE | TP_STREAMS));
}

static int check_link(void __iomem *g, unsigned int i, u32 f, struct blank_state *s)
{
	u32 port = PORT_ID(f), phy = port >= 4 ? port + 2 : port;
	u32 clk = readl(g + CLK(i)), buf = readl(g + BUF(f));
	u32 sync = readl(g + FUNC(i) + 4), vrr = readl(g + VRR_CTL(i));
	u32 status_vrr = readl(g + VRR_STATUS(i));
	u32 psr = 0, tp = 0, status = 0, dss = 0x78000 + 0x200 * i;
	u32 join = readl(g + dss), dsc = readl(g + dss + 4);

	if (i < 2)
		psr = readl(g + FUNC(i) + 0x400) | readl(g + FUNC(i) + 0x500);
	if (MODE(f) == DP_SST) {
		tp = readl(g + TP(i));
		status = readl(g + TP(i) + 4);
	}
	if (f & HDCP_SIGNALLING)
		s->hdcp |= BIT(i);
	/* Only the display 13 DP-SST timing generator configuration. Reject
	 * pending pushes, unknown control bits and in-flight mode changes.
	 */
	if (vrr & ENABLE) {
		if (MODE(f) != DP_SST || (vrr & 0xffff0000U) != (ENABLE | VRR_FIXED_BITS) ||
		    !(vrr & 0xffff) || status_vrr == ~0U || !(status_vrr & VRR_LIVE) ||
		    readl(g + TRANS_PUSH(i)) != ENABLE)
			return -EOPNOTSUPP;
		s->vrr |= BIT(i);
		s->ctl[i] = vrr;
	} else if (status_vrr & VRR_LIVE) {
		return -ESTALE;
	}
	/* Windows can leave VC_PAYLOAD set in HDMI mode (0x88030500).
	 * Only DP-SST has a DP transport. Preserve bit 8 on both paths.
	 */
	if ((sync & BIT(4)) || (psr & ENABLE) ||
	    (join & 0xe0300000U) || (dsc & 0x80008000U) ||
	    (MODE(f) == DP_SST && !normal_sst(tp, status))) {
		pr_err("pve_idisp_live: unsupported pipe=%c func=%08x sync=%08x vrr=%08x psr=%08x join=%08x dsc=%08x tp=%08x status=%08x\n",
		       'A' + i, f, sync, vrr, psr, join, dsc, tp, status);
		return -EOPNOTSUPP;
	}
	if ((clk >> 28) != phy || (buf & (ENABLE | IDLE)) != ENABLE) {
		pr_err("pve_idisp_live: unstable pipe=%c func=%08x clk=%08x buf=%08x\n",
		       'A' + i, f, clk, buf);
		return -ESTALE;
	}
	return 0;
}

static int inspect_links(void __iomem *g, const struct pair_display *d, struct blank_state *s)
{
	unsigned int i;
	u32 pw = readl(g + PAIR_PW), vga = readl(g + 0x41000);
	int ret;

	*s = (struct blank_state){};
	if (pw == ~0U || (pw & 5) != 5)
		return -EHOSTDOWN;
	if (vga == ~0U || !(vga & ENABLE) || readl(g + AUD_PIN) == ~0U ||
	    readl(g + FBC) == ~0U)
		return -EBUSY;
	/* Do not touch embedded panels with a powered or transitioning PPS. */
	for (i = 0; i < 2; i++) {
		u32 pps = readl(g + 0xc7200 + 0x100 * i);

		if (pps & 0xb0000000U) {
			pr_err("pve_idisp_live: panel sequencing pps=%u status=%08x\n", i, pps);
			return -EOPNOTSUPP;
		}
	}
	ret = pair_display_unchanged(g, d);
	if (ret)
		return ret;
	for_active(i, d) {
		ret = check_link(g, i, d->func[i], s);
		if (ret)
			return ret;
	}
	return s->hdcp && s->vrr ? -EOPNOTSUPP : 0;
}

int pair_display_preflight(void __iomem *g, const struct pair_display *d)
{
	struct blank_state s;
	int ret = inspect_links(g, d, &s);

	if (ret)
		return ret;
	return s.hdcp ? -EOPNOTSUPP : 0;
}

static int verify_links(void __iomem *g, const struct pair_display *d,
			const struct blank_state *expected)
{
	struct blank_state s;
	int ret = inspect_links(g, d, &s);

	if (ret)
		return ret;
	return memcmp(&s, expected, sizeof(s)) ? -ESTALE : 0;
}

/* ADL-P close only. Follow i915 intel_vrr_tg_disable. No new mode is
 * being installed. Require fixed scanout to advance before touching FBC.
 */
static int stop_vrr(void __iomem *g, const struct pair_display *d, struct blank_state *s)
{
	unsigned int i;
	int ret;

	for_active(i, d) {
		u32 ctl = s->ctl[i] & ~ENABLE;
		u64 deadline;

		if (!(s->vrr & BIT(i)))
			continue;
		ret = verify_links(g, d, s);
		if (ret)
			return ret;
		writel(ctl, g + VRR_CTL(i));
		deadline = ktime_get_ns() + 1000000000ULL;
		for (;;) {
			u32 status;

			ret = pair_display_unchanged(g, d);
			if (ret)
				return ret;
			if (readl(g + VRR_CTL(i)) != ctl)
				return -EIO;
			status = readl(g + VRR_STATUS(i));
			if (status == ~0U)
				return -EIO;
			if (!(status & VRR_LIVE))
				break;
			if (ktime_get_ns() >= deadline)
				return -ETIMEDOUT;
			usleep_range(500, 1000);
		}
		if (readl(g + TRANS_PUSH(i)) != ENABLE)
			return -ESTALE;
		writel(0, g + TRANS_PUSH(i));
		if (readl(g + TRANS_PUSH(i)))
			return -EIO;
		s->vrr &= ~BIT(i);
		s->ctl[i] = 0;
	}
	return pair_display_frame(g, d);
}

static int wait_bits(void __iomem *g, u32 reg, u32 mask, u32 expected)
{
	u64 deadline = ktime_get_ns() + 100000000ULL;
	u32 v;

	do {
		v = readl(g + reg);
		if (v == ~0U)
			return -EIO;
		if ((v & mask) == expected)
			return 0;
		usleep_range(50, 100);
	} while (ktime_get_ns() < deadline);
	pr_err("pve_idisp_live: display timeout reg=%x value=%08x mask=%08x expected=%08x\n",
	       reg, v, mask, expected);
	return -ETIMEDOUT;
}

/* Arm the whole pipe before waiting for vblank. CTL alone does not commit
 * a plane disable. SURF and CURBASE must be written last, even for a
 * pending flip that has not yet become visible.
 */
static void disable_planes(void __iomem *g, unsigned int i)
{
	unsigned int n;

	writel(0, g + CURSOR(i));
	writel(0, g + CURSOR(i) + 8);
	writel(0, g + CURSOR(i) + 4);
	for (n = 0; n < PLANES; n++) {
		if (n < 3)
			writel(0, g + PLANE(i, n) + 0x48); /* HDR chroma upsampler */
		writel(0, g + PLANE(i, n));
		writel(0, g + PLANE(i, n) + 0x1c);
	}
}

static int check_planes(void __iomem *g, unsigned int i)
{
	u32 ctl = readl(g + CURSOR(i)), base = readl(g + CURSOR(i) + 4);
	u32 live = readl(g + CURSOR(i) + 0x2c);
	bool busy;
	unsigned int n;

	if (ctl == ~0U || base == ~0U || live == ~0U)
		return -EIO;
	busy = (ctl & 0x27) || base || (live & 0xfffff000U);
	for (n = 0; n < PLANES; n++) {
		ctl = readl(g + PLANE(i, n));
		base = readl(g + PLANE(i, n) + 0x1c);
		live = readl(g + PLANE(i, n) + 0x2c);
		if (ctl == ~0U || base == ~0U || live == ~0U)
			return -EIO;
		if ((ctl & ENABLE) || base || (live & 0xfffff000U))
			busy = true;
	}
	return busy ? -EBUSY : 0;
}

/* A plane update can miss a latch. Retry the unconfirmed pipes once,
 * only after fresh frames, route checks and an FBC readback. A verified
 * plane mask says nothing about outstanding DMA or the other engines.
 */
static int stop_planes(void __iomem *g, const struct pair_display *d,
		       const struct blank_state *s, u32 *off)
{
	unsigned int attempt, i;
	int ret;

	for (attempt = 0; attempt < 2; attempt++) {
		ret = verify_links(g, d, s);
		if (ret)
			return ret;
		if (readl(g + FBC) & ENABLE)
			return -EIO;
		for_active(i, d)
			if (!(*off & BIT(i)))
				disable_planes(g, i);
		*off = 0;
		/* Allow a complete frame after latch, including the two
		 * vblanks required by the ELD disable sequence.
		 */
		for (i = 0; i < 2; i++) {
			ret = pair_display_frame(g, d);
			if (ret)
				return ret;
		}
		ret = verify_links(g, d, s);
		if (ret)
			return ret;
		if (readl(g + FBC) & ENABLE)
			return -EIO;
		for_active(i, d) {
			ret = check_planes(g, i);
			if (ret && ret != -EBUSY)
				return ret;
			if (!ret)
				*off |= BIT(i);
		}
		if (*off == d->active)
			return 0;
	}
	return -EBUSY;
}

static int disable_link(void __iomem *g, unsigned int i, u32 f)
{
	u32 buf = BUF(f), dip = FUNC(i) - 0x200, v;
	unsigned int n;
	int ret;

	/* i915 intel_ddi_post_disable_hdmi_or_sst, then the source-side
	 * buffer, DP transport and clock. Leave shared PLLs and PHYs alone.
	 */
	if (readl(g + FUNC(i)) != f || (readl(g + CONF(i)) & RUNNING))
		return -ESTALE;
	if (MODE(f) == DP_SST && !normal_sst(readl(g + TP(i)), readl(g + TP(i) + 4)))
		return -ESTALE;
	writel(0, g + FUNC(i) + 4);
	/* Match i915 HDMI/SST disable: clear enable, port and mode only. */
	writel(f & 0x00ffffffU, g + FUNC(i));
	if ((readl(g + FUNC(i)) & (0xff000000U | VC_PAYLOAD)) != (f & VC_PAYLOAD))
		return -EIO;
	for (n = 0; n < 2; n++) {
		writel(0, g + SCALER(i, n));
		writel(0, g + SCALER(i, n) - 0x10);
		writel(0, g + SCALER(i, n) - 0xc);
	}
	v = readl(g + dip);
	if (v == ~0U)
		return -EIO;
	writel(v & ~0x11111111U, g + dip);
	v = readl(g + buf);
	if ((v & (ENABLE | IDLE)) != ENABLE)
		return -ESTALE;
	writel(v & ~ENABLE, g + buf);
	if (MODE(f) == DP_SST) {
		v = readl(g + TP(i));
		if (!normal_sst(v, readl(g + TP(i) + 4)))
			return -ESTALE;
		writel(v & ~ENABLE, g + TP(i));
		if (readl(g + TP(i)) & ENABLE)
			return -EIO;
	}
	ret = wait_bits(g, buf, ENABLE | IDLE, IDLE);
	if (ret)
		return ret;
	writel(0, g + CLK(i));
	return readl(g + CLK(i)) ? -EIO : 0;
}

int pair_display_blank(void __iomem *g, const struct pair_display *d)
{
	struct pair_display after;
	struct blank_state s;
	u32 eld = 0, cfg, fbc, off = 0;
	unsigned int i;
	int ret, refused = 0;

	if (pair_display_plan(d) != PAIR_RESET_BLANK)
		return -EINVAL;
	ret = inspect_links(g, d, &s);
	if (ret)
		return ret;
	ret = pair_display_frame(g, d);
	if (ret)
		return ret;
	if (s.vrr) {
		ret = stop_vrr(g, d, &s);
		if (ret)
			return ret;
	}
	ret = verify_links(g, d, &s);
	if (ret)
		return ret;

	fbc = readl(g + FBC);
	if (fbc == ~0U)
		return -EIO;
	if (fbc & ENABLE) {
		writel(fbc & ~ENABLE, g + FBC);
		if (readl(g + FBC) & ENABLE)
			return -EIO;
		/* Display WA #1198: one vblank between FBC disable and
		 * the first plane update, including cursor changes.
		 */
		ret = pair_display_frame(g, d);
		if (ret)
			return ret;
		ret = verify_links(g, d, &s);
		if (ret)
			return ret;
	}
	/* HDCP signalling is never disabled here. If every other check
	 * passed, stop only scanout, leaving audio, pipes and links alone.
	 * No containment result may authorize a reset or native rebind.
	 */
	if (s.hdcp) {
		refused = -EOPNOTSUPP;
		goto planes;
	}
	for_active(i, d) {
		eld |= ELD(i);
		cfg = readl(g + AUD_CFG(i));
		if (cfg == ~0U)
			return -EIO;
		cfg = (cfg & ~0x2ff0fff0U) | BIT(28);
		if (MODE(d->func[i]) == DP_SST)
			cfg |= BIT(29);
		writel(cfg, g + AUD_CFG(i));
	}
	cfg = readl(g + AUD_PIN);
	if (cfg == ~0U)
		return -EIO;
	writel(cfg & ~eld, g + AUD_PIN);
	cfg = readl(g + AUD_PIN);
	if (cfg == ~0U)
		return -EIO;
	if (cfg & eld)
		refused = -EIO;
planes:
	ret = stop_planes(g, d, &s, &off);
	if (refused || ret) {
		pr_err("pve_idisp_live: pipes=%#x hdcp=%#x planes_off=%#x refused=%d plane_rc=%d DMA idle unverified\n",
		       d->active, s.hdcp, off, refused, ret);
		return refused ? refused : ret;
	}
	cfg = readl(g + AUD_PIN);
	if (cfg & eld)
		return -EIO;
	writel(cfg & ~(eld << 2), g + AUD_PIN);
	if (readl(g + AUD_PIN) & (eld | (eld << 2)))
		return -EIO;
	ret = verify_links(g, d, &s);
	if (ret)
		return ret;
	for_active(i, d) {
		ret = check_planes(g, i);
		if (ret) {
			pr_err("pve_idisp_live: scanout still active pipe=%c\n", 'A' + i);
			return ret;
		}
	}
	for_active(i, d)
		writel(d->conf[i] & ~ENABLE, g + CONF(i));
	for_active(i, d) {
		ret = wait_bits(g, CONF(i), RUNNING, 0);
		if (ret)
			return ret;
	}
	for_active(i, d) {
		ret = disable_link(g, i, d->func[i]);
		if (ret)
			return ret;
	}
	ret = pair_display_scan(g, &after);
	if (ret)
		return ret;
	return after.active ? -ESTALE : 0;
}
