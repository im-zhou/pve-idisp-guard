/* SPDX-License-Identifier: GPL-2.0-only */
/* ADL-P (display 13) ONLY. Values cross-checked against exact native source.
 * gate = XELPD_PW_CTL_IDX_PW_A/B/C/D, -1 = always-on register access.
 * DSB IDs are zero-based DSB1/2/3. ADL-P exposes primary + four sprite planes.
 */
#ifndef PAIR_ADLP_REGS_H
#define PAIR_ADLP_REGS_H
#define PAIR_BIT(n) (1U << (n))
#define PAIR_ADLP_REGS(X) \
 X(PW,          0x45404, -1) \
 X(CONF_A,      0x70008, 5) \
 X(CONF_B,      0x71008, 6) \
 X(CONF_C,      0x72008, 7) \
 X(CONF_D,      0x73008, 8) \
 X(FUNC_A,      0x60400, 5) \
 X(FUNC_B,      0x61400, 6) \
 X(FUNC_C,      0x62400, 7) \
 X(FUNC_D,      0x63400, 8) \
 X(FUNC2_A,     0x60404, 5) \
 X(TP_A,        0x60540, 5) \
 X(BUF_A,       0x64000, 5) \
 X(CLOCK_A,     0x46140, -1) \
 X(AUDIO_CFG,   0x65000, 5) \
 X(PIN_ELD,     0x650c0, 5) \
 X(DSS1_A,      0x78000, 5) \
 X(DSS2_A,      0x78004, 5) \
 X(VRR_CTL,     0x60420, 5) \
 X(VRR_STATUS,  0x6042c, 5) \
 X(PSR1,        0x60800, 5) \
 X(PSR2,        0x60900, 5) \
 X(HDCP_CONF,   0x66400, 5) \
 X(HDCP_STATUS, 0x6641c, 5) \
 X(HDCP2_CTL,   0x664b0, 5) \
 X(HDCP2_STATUS,0x664b4, 5) \
 X(HDCP2_AUTH,  0x66498, 5) \
 X(HDCP2_STREAM,0x664c0, 5) \
 X(DSB1,        0x70b08, 5) \
 X(DSB2,        0x70c08, 5) \
 X(DSB3,        0x70d08, 5) \
 X(SCALER1,     0x68180, 5) \
 X(SCALER2,     0x68280, 5) \
 X(DIP,         0x60200, 5) \
 X(CURSOR,      0x70080, 5) \
 X(PLANE1_CTL,  0x70180, 5) \
 X(PLANE2_CTL,  0x70280, 5) \
 X(PLANE3_CTL,  0x70380, 5) \
 X(PLANE4_CTL,  0x70480, 5) \
 X(PLANE5_CTL,  0x70580, 5) \
 X(CUS1,        0x701c8, 5) \
 X(CUS2,        0x702c8, 5) \
 X(CUS3,        0x703c8, 5) \
 X(SEL1,        0x70890, 5) \
 X(SEL2,        0x708b0, 5) \
 X(SEL3,        0x708d0, 5) \
 X(SEL4,        0x708f0, 5) \
 X(SEL5,        0x70920, 5) \
 X(CHICKEN_A,   0x420c0, 5) \
 X(PLANE1_SURF, 0x7019c, 5) \
 X(PLANE1_LIVE, 0x701ac, 5) \
 X(FRAME,       0x70040, 5)
#define PAIR_AR_ENUM(name, offset, gate) AR_##name,
enum pair_adlp_reg { PAIR_ADLP_REGS(PAIR_AR_ENUM) AR_COUNT };
#undef PAIR_AR_ENUM
#define PAIR_CONF_ACTIVE (PAIR_BIT(31)|PAIR_BIT(30))
#define PAIR_PORT_MASK (0xfU << 27)
#define PAIR_MODE_MASK (7U << 24)
#define PAIR_DP_SST (2U << 24)
#define PAIR_PORT_A (1U << 27)
#define PAIR_DIP_ENABLES (PAIR_BIT(28)|PAIR_BIT(24)|PAIR_BIT(23)|PAIR_BIT(20)|PAIR_BIT(16)|PAIR_BIT(12)|PAIR_BIT(8)|PAIR_BIT(4)|PAIR_BIT(0))
#endif
