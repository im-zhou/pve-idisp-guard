// SPDX-License-Identifier: GPL-2.0-only
/* Exercise the same register sequence as the module, including timeouts. */
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

typedef uint32_t u32;
typedef uint64_t u64;
#define __iomem
#define BIT(n) (1U << (n))
static u32 readl(void *addr);
static void writel(u32 value, void *addr);
static u64 now;
static u64 ktime_get_ns(void) { return now; }
#define usleep_range(a, b) (now += (b) * 1000)
#define pr_err(...) do { if (0) fprintf(stderr, __VA_ARGS__); } while (0)
#include "../src/driver/pair_display.c"

static u32 mmio[0xc8000 / 4], stuck, change, ignore, hold_live, writes;
static bool late_mst, lose_vc;
static u32 hold_vrr, drop_once, arms[PAIR_PIPES];
static bool drift_after_frame;
static u32 fbc_frame[PAIR_PIPES];
static void *g = mmio;
static bool planes_off(void *base, unsigned int i) { return !check_planes(base, i); }
#define REG(r) mmio[(r) / 4]
static u32 readl(void *addr)
{
	unsigned int r = (u32 *)addr - mmio;
	assert(r < sizeof(mmio) / 4);
	for (unsigned int i = 0; i < PAIR_PIPES; i++) {
		if (r * 4 != FRAME(i))
			continue;
		assert(REG(PAIR_PW) & PIPE_POWER(i));
		if (change)
			REG(FUNC(i)) = change;
		if (!(stuck & BIT(i)) && now / 100000 >= (1U << i) * (REG(FRAME(i)) + 1)) {
			REG(FRAME(i))++;
			if (drift_after_frame && i == 1)
				REG(TP(0)) |= TP_MST;
			if (hold_live & BIT(i))
				continue;
			REG(CURSOR(i) + 0x2c) = REG(CURSOR(i) + 4);
			for (unsigned int n = 0; n < PLANES; n++)
				REG(PLANE(i,n) + 0x2c) = REG(PLANE(i,n) + 0x1c);
		}
	}
	return mmio[r];
}

static void writel(u32 v, void *addr)
{
	unsigned int r = ((u32 *)addr - mmio) * 4;
	assert(r < sizeof(mmio));
	writes++;
	if (r == drop_once) {
		drop_once = 0;
		return;
	}
	if (r == ignore)
		return;
	for (unsigned int i = 0; i < PAIR_PIPES; i++) {
		if (r == VRR_CTL(i)) {
			assert((REG(r) & ENABLE) && v == (REG(r) & ~ENABLE));
			assert(REG(TRANS_PUSH(i)) == ENABLE && (REG(VRR_STATUS(i)) & VRR_LIVE));
			if (!(hold_vrr & BIT(i)))
				REG(VRR_STATUS(i)) &= ~VRR_LIVE;
		}
		if (r == TRANS_PUSH(i))
			assert(!v && !(REG(VRR_STATUS(i)) & VRR_LIVE));
		if (r == CURSOR(i))
			arms[i]++;
		if (r == FBC)
			fbc_frame[i] = REG(FRAME(i));
		if ((r == FBC || r == CURSOR(i)) && (REG(FUNC(i)) & ENABLE))
			assert(!(REG(VRR_CTL(i)) & ENABLE) && !(REG(VRR_STATUS(i)) & VRR_LIVE));
		if (r == CURSOR(i) || r == PLANE(i,0))
			assert(!(REG(FBC) & ENABLE) && REG(FRAME(i)) > fbc_frame[i]);
		if (r == CONF(i)) {
			for (unsigned int j = 0; j < PAIR_PIPES; j++)
				if (REG(FUNC(j)) & ENABLE)
					assert(planes_off(g, j) && !(REG(AUD_PIN) & (5 * ELD(j))));
			assert(!(v & ENABLE));
			v &= ~BIT(30);
			if (late_mst)
				REG(TP(i) + 4) |= BIT(23);
		}
		if (r == FUNC(i)) {
			for (unsigned int j = 0; j < PAIR_PIPES; j++)
				assert(!(REG(CONF(j)) & RUNNING));
			assert(v == (REG(r) & 0x00ffffffU));
			if (lose_vc)
				v &= ~BIT(8);
		}
	}
	if (r >= 0x64000 && r <= 0x64600 && !(r & 255))
		v |= IDLE;
	REG(r) = v;
}

static void reset(void)
{
	memset(mmio, 0, sizeof(mmio));
	memset(fbc_frame, 0, sizeof(fbc_frame));
	memset(arms, 0, sizeof(arms));
	hold_vrr = drop_once = 0;
	drift_after_frame = false;
	REG(PAIR_PW) = 0xf;
	REG(0x41000) = REG(FBC) = ENABLE;
	writes = ignore = hold_live = 0;
	late_mst = lose_vc = false;
	now = stuck = change = 0;
}

static void add(unsigned int i, u32 port, u32 mode)
{
	REG(PAIR_PW) |= PIPE_POWER(i);
	REG(CONF(i)) = RUNNING;
	REG(FUNC(i)) = ENABLE | port << 27 | mode << 24 | 0x30006;
	if (port && port <= 7)
		REG(BUF(REG(FUNC(i)))) = ENABLE;
	REG(CLK(i)) = (port + (port >= 4 ? 2 : 0)) << 28;
	REG(TP(i)) = mode == DP_SST ? ENABLE | 0x300 : 0;
	REG(AUD_PIN) |= ELD(i) * 5;
	REG(CURSOR(i)) = 7;
	REG(CURSOR(i) + 4) = 0x1000;
	for (unsigned int n = 0; n < PLANES; n++) {
		REG(PLANE(i,n)) = ENABLE;
		REG(PLANE(i,n) + 0x1c) = (n + 2) * 4096;
		REG(PLANE(i,n) + 0x2c) = REG(PLANE(i,n) + 0x1c);
	}
}

/* Captured Windows TC1 close. Unobserved registers use the fixture defaults. */
static void tc1(void)
{
	reset();
	add(0, 4, DP_SST);
	REG(FUNC(0)) = 0xa2030106;
	REG(FUNC(0) + 0x400) = 0x00104811;
	REG(TP(0)) = 0x80040300;
	REG(TP(0) + 4) = 0x00700000;
}

static void test_sst_payload(void)
{
	struct pair_display d;
	const u32 bad_tp[] = { BIT(27), BIT(25), BIT(30), BIT(8), ENABLE };
	const u32 bad_status[] = { BIT(28), BIT(24), BIT(23), BIT(16) };

	tc1();
	assert(!pair_display_scan(g, &d) && d.active == 1);
	assert(!pair_display_preflight(g, &d) && !writes);
	assert(!pair_display_blank(g, &d));
	assert(REG(FUNC(0)) == 0x00030106 && !REG(CONF(0)));
	assert(REG(BUF(d.func[0])) == IDLE && !(REG(TP(0)) & ENABLE) && !REG(CLK(0)));

	tc1();
	for (unsigned int i = 0; i < sizeof(bad_tp) / sizeof(*bad_tp); i++) {
		REG(TP(0)) ^= bad_tp[i];
		assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
		REG(TP(0)) ^= bad_tp[i];
	}
	for (unsigned int i = 0; i < sizeof(bad_status) / sizeof(*bad_status); i++) {
		REG(TP(0) + 4) |= bad_status[i];
		assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
		REG(TP(0) + 4) &= ~bad_status[i];
	}
	late_mst = true;
	assert(pair_display_blank(g, &d) == -ESTALE && REG(FUNC(0)) == d.func[0]);
	tc1();
	lose_vc = true;
	assert(pair_display_blank(g, &d) == -EIO && REG(BUF(d.func[0])) == ENABLE);

	tc1();
	add(2, 2, 0);
	REG(FUNC(0)) |= BIT(9);
	assert(!pair_display_scan(g, &d));
	assert(pair_display_preflight(g, &d) == -EOPNOTSUPP && !writes);
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && planes_off(g, 0) && planes_off(g, 2));
	assert(REG(FUNC(0)) == d.func[0] && REG(FUNC(2)) == d.func[2]);
	tc1();
	add(2, 2, 0);
	assert(!pair_display_scan(g, &d) && !pair_display_blank(g, &d));

	for (unsigned int mode = 3; mode <= 4; mode++) {
		reset(); add(0, 4, mode);
		REG(FUNC(0)) |= BIT(8);
		assert(pair_display_scan(g, &d) == -EOPNOTSUPP && !writes);
	}
	puts("display: TC1 SST payload replay, transport guards and readback passed");
}

/* VM108 close: pipe A TC3 SST and pipe B DDI A HDMI. Unrecorded
 * registers use fixture defaults. HDMI must not touch the DP transport.
 */
static void dual_hdmi(u32 a, u32 b)
{
	reset();
	add(0, 6, DP_SST);
	add(1, 1, MODE_HDMI);
	REG(FUNC(0)) = a;
	REG(FUNC(1)) = b;
	REG(FUNC(1) + 0x400) = 0x00104811;
	REG(TP(1)) = ~0U;
}

static void test_hdmi_payload(void)
{
	struct pair_display d;

	for (unsigned int n = 0; n < 8; n++) {
		u32 a = 0xb2030006 | ((n & 1) << 8);
		u32 b = 0x88030000 | ((n & 2) << 7) | ((n & 4) << 8);

		dual_hdmi(a, b);
		assert(!pair_display_scan(g, &d) && d.active == 3);
		assert(!pair_display_preflight(g, &d) && !writes);
		assert(!pair_display_blank(g, &d));
		assert(pair_display_quiet(g, REG(PAIR_PW), false));
		assert(REG(FUNC(0)) == (a & 0xffffff) && REG(FUNC(1)) == (b & 0xffffff));
		assert(REG(TP(1)) == ~0U && !(REG(TP(0)) & ENABLE));
		assert(REG(BUF(b)) == IDLE && !REG(CLK(1)));
	}
	dual_hdmi(0xb2030006, 0x88030500);
	assert(!pair_display_scan(g, &d));
	lose_vc = true;
	assert(pair_display_blank(g, &d) == -EIO && REG(BUF(d.func[1])) == ENABLE);

	dual_hdmi(0xb2030106, 0x88030500 | BIT(9));
	assert(!pair_display_scan(g, &d));
	assert(pair_display_preflight(g, &d) == -EOPNOTSUPP && !writes);
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && planes_off(g, 0) && planes_off(g, 1));
	assert(REG(FUNC(1)) == d.func[1] && REG(TP(1)) == ~0U);
	dual_hdmi(0xb2030106, 0x88030500);
	REG(TP(0)) |= TP_MST;
	assert(!pair_display_scan(g, &d));
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
	puts("display: TC3 + HDMI payload, transport guards and readback passed");
}

static void set_vrr(unsigned int i)
{
	REG(VRR_CTL(i)) = ENABLE | VRR_FIXED_BITS | 32;
	REG(VRR_STATUS(i)) = VRR_LIVE | BIT(26);
	REG(TRANS_PUSH(i)) = ENABLE;
}

static void test_vrr(void)
{
	struct pair_display d;

	for (unsigned int mask = 1; mask < 4; mask++) {
		reset();
		add(0, 1, DP_SST);
		add(1, 4, DP_SST);
		for (unsigned int i = 0; i < 2; i++)
			if (mask & BIT(i))
				set_vrr(i);
		assert(!pair_display_scan(g, &d) && !pair_display_preflight(g, &d) && !writes);
		assert(!pair_display_blank(g, &d) && pair_display_quiet(g, REG(PAIR_PW), false));
		for (unsigned int i = 0; i < 2; i++) {
			assert(!REG(TRANS_PUSH(i)));
			if (mask & BIT(i))
				assert(REG(VRR_CTL(i)) == (VRR_FIXED_BITS | 32));
		}
	}
	for (unsigned int n = 0; n < 13; n++) {
		int err = -EOPNOTSUPP;

		dual_hdmi(0xb2030106, 0x88030500);
		set_vrr(0);
		switch (n) {
		case 0: REG(VRR_CTL(0)) |= BIT(27); break;
		case 1: REG(VRR_STATUS(0)) = 0; break;
		case 2: REG(TRANS_PUSH(0)) |= BIT(30); break;
		case 3: set_vrr(1); break;
		case 4: REG(FUNC(1)) |= HDCP_SIGNALLING; break;
		case 5: REG(VRR_CTL(0)) &= ~ENABLE; err = -ESTALE; break;
		case 6: REG(VRR_STATUS(0)) = ~0U; break;
		case 7: drift_after_frame = true; break;
		case 8: stuck = BIT(1); err = -ETIMEDOUT; break;
		case 9: ignore = VRR_CTL(0); err = -EIO; break;
		case 10: hold_vrr = 1; err = -ETIMEDOUT; break;
		case 11: ignore = TRANS_PUSH(0); err = -EIO; break;
		case 12: err = 0; break;
		}
		assert(!pair_display_scan(g, &d) && pair_display_blank(g, &d) == err);
		if (n < 9)
			assert(!writes);
		if (err)
			assert(REG(FBC) == ENABLE && !arms[0] && !arms[1] && REG(TRANS_PUSH(0)));
		else
			assert(!REG(CONF(0)) && !REG(CONF(1)));
	}
	puts("display: DP-SST VRR shutdown, unstable modes, timeout and readback passed");
}

static void test_plane_containment(void)
{
	struct pair_display d;

	for (unsigned int n = 0; n < 13; n++) {
		int err = -EOPNOTSUPP;

		dual_hdmi(0xb2030106, 0x88030500 | (n < 8 ? HDCP_SIGNALLING : 0));
		switch (n) {
		case 0: REG(TP(0)) |= TP_MST; break;
		case 1: REG(0x78204) = ENABLE; break;
		case 2: REG(FUNC(0) + 4) = BIT(4); break;
		case 3: drift_after_frame = true; break;
		case 4: stuck = BIT(1); err = -ETIMEDOUT; break;
		case 5: ignore = FBC; err = -EIO; break;
		case 6: hold_live = BIT(1); break;
		case 7: break;
		case 8: ignore = AUD_PIN; err = -EIO; break;
		case 9: ignore = PLANE(1, 0); err = -EBUSY; break;
		case 10: drop_once = PLANE(1, 0); err = 0; break;
		case 11: REG(AUD_CFG(1)) = ~0U; err = -EIO; break;
		case 12: hold_live = BIT(1); REG(PLANE(1, 3) + 0x2c) = ~0U; err = -EIO; break;
		}
		assert(!pair_display_scan(g, &d) && pair_display_blank(g, &d) == err);
		if (n < 5)
			assert(!writes);
		if (n < 6 || n == 11)
			assert(!arms[0] && !arms[1]);
		else {
			assert(arms[0] == 1 && arms[1] == ((n == 6 || n == 9 || n == 10) ? 2U : 1U));
			assert(planes_off(g, 0) && planes_off(g, 1) == (n != 6 && n != 9 && n != 12));
		}
		if (n < 8)
			assert(REG(AUD_PIN) == 0x55 && !REG(AUD_CFG(0)) && !REG(AUD_CFG(1)));
		if (err) {
			assert(REG(TP(0)) & ENABLE);
			for (unsigned int i = 0; i < 2; i++) {
				assert(REG(CONF(i)) == RUNNING && REG(FUNC(i)) == d.func[i]);
				assert(REG(BUF(d.func[i])) == ENABLE && REG(CLK(i)));
			}
		}
	}
	puts("display: plane-only containment, refusal and bounded per-pipe retry passed");
}

static void test_reset_gate(void)
{
	reset();
	assert(pair_display_quiet(g, REG(PAIR_PW), false));
	add(0, 1, DP_SST);
	assert(!pair_display_quiet(g, REG(PAIR_PW), true));
	REG(AUD_PIN) = 0;
	assert(!pair_display_quiet(g, REG(PAIR_PW), false));
	assert(pair_display_quiet(g, REG(PAIR_PW), true));
	REG(CONF(0)) = ENABLE;
	assert(!pair_display_quiet(g, REG(PAIR_PW), true));
	REG(CONF(0)) = ~0U;
	assert(!pair_display_quiet(g, REG(PAIR_PW), true));
	REG(CONF(0)) = RUNNING;
	REG(FUNC(0)) = 0xa2030106;
	assert(!pair_display_quiet(g, REG(PAIR_PW), true));
	REG(FUNC(0)) = 0x8a030106;
	add(1, 4, DP_SST);
	assert(!pair_display_quiet(g, REG(PAIR_PW), true) && !writes);
}

int main(void)
{
	struct pair_display d;

	test_reset_gate();
	test_sst_payload();
	test_hdmi_payload();
	test_vrr();
	test_plane_containment();
	reset();
	assert(!pair_display_scan(g, &d));
	assert(pair_display_plan(&d) == PAIR_RESET_DARK);
	add(0, 1, DP_SST);
	assert(!pair_display_scan(g, &d) && d.func[0] == 0x8a030006);
	assert(pair_display_plan(&d) == PAIR_RESET_RETAIN_A);
	assert(pair_display_blank(g, &d) == -EINVAL && !writes);
	REG(FUNC(0)) |= BIT(8);
	assert(!pair_display_scan(g, &d) && pair_display_plan(&d) == PAIR_RESET_RETAIN_A);
	assert(pair_display_blank(g, &d) == -EINVAL && !writes);
	assert(!pair_display_frame(g, &d) && !pair_display_frame(g, &d));
	add(1, 4, DP_SST);
	assert(pair_display_unchanged(g, &d) == -ESTALE);
	assert(!pair_display_scan(g, &d));
	assert(pair_display_plan(&d) == PAIR_RESET_BLANK);
	assert(!pair_display_blank(g, &d));

	/* Independent outputs, including B/C/D without A, at different rates. */
	for (unsigned int mask = 1; mask < 16; mask++) {
		reset();
		for (unsigned int i = 0; i < 4; i++)
			if (mask & BIT(i))
				add(i, i == 1 ? 1 : 4 + i, i % 2 ? 0 : DP_SST);
		assert(!pair_display_scan(g, &d) && d.active == mask);
		assert(!pair_display_frame(g, &d) && !pair_display_frame(g, &d));
		assert(pair_display_plan(&d) == PAIR_RESET_BLANK);
		assert(!pair_display_preflight(g, &d) && !writes);
		assert(!pair_display_blank(g, &d));
		assert(pair_display_quiet(g, REG(PAIR_PW), false));
		assert(!REG(AUD_PIN) && !REG(FBC));
		unsigned int i;
		for_active(i, &d) {
			assert(!REG(CONF(i)) && !(REG(FUNC(i)) & ENABLE));
			assert(!REG(CLK(i)) && REG(BUF(d.func[i])) == IDLE);
			assert(!(REG(TP(i)) & ENABLE));
			assert(REG(AUD_CFG(i)) == (i % 2 ? BIT(28) : BIT(28) | BIT(29)));
		}
	}
	reset(); add(0, 1, 0);
	assert(!pair_display_scan(g, &d));
	assert(!pair_display_blank(g, &d));
	reset(); add(0, 4, DP_SST);
	assert(!pair_display_scan(g, &d) && d.func[0] == 0xa2030006);
	assert(pair_display_plan(&d) == PAIR_RESET_BLANK);
	assert(REG(CLK(0)) == 0x60000000 && REG(0x64300) == ENABLE);
	change = 0x8a030006;
	assert(pair_display_blank(g, &d) == -ESTALE && !writes);
	reset(); add(0, 4, DP_SST); add(3, 1, 0); stuck = BIT(3);
	assert(!pair_display_scan(g, &d));
	assert(pair_display_blank(g, &d) == -ETIMEDOUT && !writes);
	stuck = 0;
	REG(FUNC(3) + 0x20) = ENABLE;
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
	REG(FUNC(3) + 0x20) = 0;
	REG(TP(0)) |= BIT(30);
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
	REG(TP(0)) &= ~BIT(30);
	REG(TP(0) + 4) = BIT(28);
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
	REG(TP(0) + 4) = 0;
	REG(0xc7200) = ENABLE;
	assert(pair_display_blank(g, &d) == -EOPNOTSUPP && !writes);
	REG(0xc7200) = 0;
	REG(CLK(0)) = 0x40000000;
	assert(pair_display_blank(g, &d) == -ESTALE && !writes);
	REG(CLK(0)) = 0x60000000;
	hold_live = BIT(3);
	assert(pair_display_blank(g, &d) == -EBUSY && REG(CONF(0)) == RUNNING);
	reset(); add(0, 4, DP_SST); REG(FBC) = 0;
	assert(!pair_display_scan(g, &d) && !pair_display_blank(g, &d));

	u32 failures[] = {FBC, AUD_PIN, CURSOR(0), PLANE(0,4), CONF(0), FUNC(0),
			  0x64300, TP(0), CLK(0)};
	for (unsigned int j = 0; j < sizeof(failures) / sizeof(*failures); j++) {
		reset(); add(0, 4, DP_SST); add(2, 2, 0);
		assert(!pair_display_scan(g, &d));
		ignore = failures[j];
		assert(pair_display_blank(g, &d) < 0 && REG(CLK(2)));
	}
	reset(); add(0, 4, DP_SST); add(2, 4, DP_SST);
	assert(pair_display_scan(g, &d) == -EOPNOTSUPP);
	reset(); add(2, 3, DP_SST);
	assert(pair_display_scan(g, &d) == -EOPNOTSUPP);
	reset(); add(1, 0, DP_SST);
	assert(pair_display_scan(g, &d) == -EOPNOTSUPP);
	reset(); add(1, 8, DP_SST);
	assert(pair_display_scan(g, &d) == -EOPNOTSUPP);
	reset(); add(1, 4, DP_SST); REG(FUNC(1)) &= ~ENABLE;
	assert(pair_display_scan(g, &d) == -EOPNOTSUPP);
	reset(); add(3, 2, 3);
	assert(pair_display_scan(g, &d) == -EOPNOTSUPP);
	reset(); add(2, 5, DP_SST); REG(CONF(2)) = ENABLE;
	assert(pair_display_scan(g, &d) == -ESTALE);
	reset(); REG(PAIR_PW) = ~0U;
	assert(pair_display_scan(g, &d) == -EHOSTDOWN);
	puts("display: retained A, TC1, all 15 pipe masks, preflight and shutdown faults passed");
	return 0;
}
