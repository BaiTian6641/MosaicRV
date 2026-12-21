/* SPDX-License-Identifier: Apache-2.0 */
/* ============================================================================
 * sw/millicode/x87_transcendentals.c -- W4 Chimera-Omni v3.1 Phase 5A
 * Native RV64 Full 64-bit Mantissa / 15-bit Exponent (FP80 / extFloat80)
 * x87 Transcendental & Partial Remainder Millicode Library.
 *
 * Implements all 10 entry points:
 *   0: milli_fsin      (FSIN)
 *   1: milli_fcos      (FCOS)
 *   2: milli_fsincos   (FSINCOS)
 *   3: milli_fptan     (FPTAN)
 *   4: milli_fpatan    (FPATAN  = atan2(y, x))
 *   5: milli_f2xm1     (F2XM1   = 2^x - 1)
 *   6: milli_fyl2x     (FYL2X   = y * log2(x))
 *   7: milli_fyl2xp1   (FYL2XP1 = y * log2(x + 1))
 *   8: milli_fprem     (FPREM   = trunc remainder + C0/C1/C2/C3)
 *   9: milli_fprem1    (FPREM1  = IEEE-754 RNE remainder + C0/C1/C2/C3)
 *
 * Arithmetic engine:
 *   - 128-bit fixed-point (Q2.126 / Q1.127) accelerated by W4 PIPE_MUL_4S=1
 *     dual MDU (mul/mulhu), Zbb (clz), and W4 FP80_EN=1 PIPE_FMA_DEEP=1
 *     hardware FPU (fdiv.d seed for 102-bit 1-step Newton-residual division).
 *   - Unified 256-bit (128/pi) exact range reduction across all |x| < 2^63.
 *   - Zero external libc / libgcc dependencies, <= 1.0 ULP (target <= 0.55 ULP)
 *     at full 64-bit mantissa FP80 precision.
 * ============================================================================
 */

#include <stdint.h>
#include "millicode_abi.h"
#include "x87_tables.h"

typedef unsigned __int128 u128;
typedef __int128          i128;

#define FP80_EXP_BIAS      16383
#define FP80_EXP_MAX       0x7FFFU
#define FP80_JBIT          (1ULL << 63)
#define FP80_QNAN_BIT      (1ULL << 62)
#define FP80_CANON_NAN_M   0xC000000000000000ULL
#define FP80_CANON_NAN_SE  0xFFFFU
#define FP80_ONE_M         0x8000000000000000ULL
#define FP80_ONE_SE        0x3FFFU
#define Q126_ONE           ((u128)1 << 126)

/* Compact .rodata constant pool: 1 single ld vs 6-insn RV64 64-bit li! */
static const struct {
    u128_pair_t pi2_q127;
    u128_pair_t pi_q126;
    u128_pair_t pi2_q126;
    u128_pair_t pi4_q126;
    u128_pair_t pi34_q126;
    u128_pair_t ln2_q126;
    u128_pair_t ln2_q128;
    u128_pair_t two_over_ln2_q126;
    u128_pair_t inv_ln2_q126;
    uint64_t inv3, inv5, inv6, inv7, inv9, inv11;
    uint64_t inv24, inv120, inv720, inv5040, inv40320, inv362880;
} kC = {
    { kPi2_Q127_HI,      kPi2_Q127_LO },
    { kPi_Q126_HI,       kPi_Q126_LO },
    { kPi2_Q126_HI,      kPi2_Q126_LO },
    { kPi4_Q126_HI,      kPi4_Q126_LO },
    { kPi34_Q126_HI,     kPi34_Q126_LO },
    { kLn2_Q126_HI,      kLn2_Q126_LO },
    { kLn2_Q128_HI,      kLn2_Q128_LO },
    { k2OverLn2_Q126_HI, k2OverLn2_Q126_LO },
    { kInvLn2_Q126_HI,   kInvLn2_Q126_LO },
    kInv3_Q64, kInv5_Q64, kInv6_Q64, kInv7_Q64, kInv9_Q64, kInv11_Q64,
    kInv24_Q64, kInv120_Q64, kInv720_Q64, kInv5040_Q64, kInv40320_Q64, kInv362880_Q64
};

enum {
    CLS_ZERO   = 0,
    CLS_NORM   = 1,
    CLS_INF    = 2,
    CLS_QNAN   = 3,
    CLS_SNAN   = 4,
    CLS_UNSUPP = 5
};

typedef struct {
    uint64_t mant;
    int32_t  exp;
    uint8_t  sign;
    uint8_t  cls;
} fp80_unp_t;

typedef struct {
    uint64_t mant;
    uint64_t se;
} fp80_raw_t;

static inline u128 pair_to_u128(u128_pair_t p) {
    return ((u128)p.hi << 64) | (u128)p.lo;
}

static inline u128 make_u128(uint64_t hi, uint64_t lo) {
    return ((u128)hi << 64) | (u128)lo;
}

static inline uint64_t mulhi_u64(uint64_t a, uint64_t b) {
    return (uint64_t)(((u128)a * b) >> 64);
}

static __attribute__((noinline)) u128 shl128(u128 x, uint32_t s) {
    uint64_t hi = (uint64_t)(x >> 64);
    uint64_t lo = (uint64_t)x;
    if (s == 0U) return x;
    if (s >= 128U) return 0;
    if (s >= 64U) return (u128)(lo << (s - 64U)) << 64;
    return ((u128)((hi << s) | (lo >> (64U - s))) << 64) | (u128)(lo << s);
}

static __attribute__((noinline)) u128 shr128(u128 x, uint32_t s) {
    uint64_t hi = (uint64_t)(x >> 64);
    uint64_t lo = (uint64_t)x;
    if (s == 0U) return x;
    if (s >= 128U) return 0;
    if (s >= 64U) return (u128)(hi >> (s - 64U));
    return ((u128)(hi >> s) << 64) | (u128)((lo >> s) | (hi << (64U - s)));
}

static inline int clz128(u128 x) {
    uint64_t hi = (uint64_t)(x >> 64);
    if (hi != 0ULL) return __builtin_clzll(hi);
    uint64_t lo = (uint64_t)x;
    if (lo != 0ULL) return 64 + __builtin_clzll(lo);
    return 128;
}

static __attribute__((noinline)) fp80_unp_t fp80_unpack(uint64_t mant, uint64_t se_in) {
    fp80_unp_t u;
    uint32_t se = (uint32_t)(se_in & 0xFFFFU);
    uint32_t e  = se & 0x7FFFU;
    u.sign = (uint8_t)(se >> 15);
    u.mant = mant;
    u.exp  = 0;

    if (e == 0U) {
        if (mant == 0ULL) {
            u.cls = CLS_ZERO;
        } else {
            int lz = __builtin_clzll(mant);
            u.mant = mant << lz;
            u.exp  = -16382 - lz;
            u.cls  = CLS_NORM;
        }
    } else if (e == FP80_EXP_MAX) {
        if ((mant & FP80_JBIT) == 0ULL) {
            u.cls = CLS_UNSUPP;
        } else if ((mant & ~FP80_JBIT) == 0ULL) {
            u.cls = CLS_INF;
        } else if ((mant & FP80_QNAN_BIT) != 0ULL) {
            u.cls = CLS_QNAN;
        } else {
            u.cls = CLS_SNAN;
        }
    } else {
        if ((mant & FP80_JBIT) == 0ULL) {
            u.cls = CLS_UNSUPP;
        } else {
            u.exp = (int32_t)e - FP80_EXP_BIAS;
            u.cls = CLS_NORM;
        }
    }
    return u;
}

static inline fp80_raw_t fp80_canon_nan(uint64_t *st) {
    *st |= MILLI_FF_NV;
    fp80_raw_t r = { FP80_CANON_NAN_M, FP80_CANON_NAN_SE };
    return r;
}

static inline fp80_raw_t fp80_propagate_nan(fp80_unp_t u, uint64_t *st) {
    if (u.cls == CLS_UNSUPP) {
        return fp80_canon_nan(st);
    }
    if (u.cls == CLS_SNAN) {
        *st |= MILLI_FF_NV;
    }
    fp80_raw_t r = { u.mant | FP80_QNAN_BIT, ((uint64_t)u.sign << 15) | FP80_EXP_MAX };
    return r;
}

static __attribute__((noinline)) int fp80_check_nan2(fp80_unp_t u0, fp80_unp_t u1,
                                                     fp80_raw_t *out_r, uint64_t *st) {
    if (u0.cls < CLS_QNAN && u1.cls < CLS_QNAN) {
        return 0;
    }
    if (u0.cls == CLS_SNAN || u1.cls == CLS_SNAN ||
        u0.cls == CLS_UNSUPP || u1.cls == CLS_UNSUPP) {
        *st |= MILLI_FF_NV;
    }
    if (u0.cls == CLS_UNSUPP || u1.cls == CLS_UNSUPP) {
        *out_r = fp80_canon_nan(st);
    } else if (u0.cls >= CLS_QNAN) {
        *out_r = fp80_propagate_nan(u0, st);
    } else {
        *out_r = fp80_propagate_nan(u1, st);
    }
    return 1;
}

static inline fp80_raw_t fp80_zero(uint8_t sign) {
    fp80_raw_t r = { 0ULL, (uint64_t)sign << 15 };
    return r;
}

static inline fp80_raw_t fp80_inf(uint8_t sign) {
    fp80_raw_t r = { FP80_JBIT, ((uint64_t)sign << 15) | FP80_EXP_MAX };
    return r;
}

static inline fp80_raw_t fp80_one(uint8_t sign) {
    fp80_raw_t r = { FP80_ONE_M, ((uint64_t)sign << 15) | FP80_ONE_SE };
    return r;
}

/* P1-3: Canonicalize x87 pseudo-denormals (biased exp == 0, J-bit == 1) to min normal */
static inline fp80_raw_t fp80_canon_input(uint64_t mant, uint64_t se) {
    uint64_t rse = se & 0xFFFFU;
    if (((rse & 0x7FFFU) == 0U) && ((mant & FP80_JBIT) != 0ULL)) {
        rse |= 1U;
    }
    fp80_raw_t r = { mant, rse };
    return r;
}

static __attribute__((noinline)) void store_res1(millicode_fp80_res_t *out_p,
                                                 fp80_raw_t r, uint64_t st) {
    if (out_p) {
        out_p->mant0  = r.mant;
        out_p->se0    = r.se;
        out_p->mant1  = 0ULL;
        out_p->se1    = 0ULL;
        out_p->status = st;
    }
}

static __attribute__((noinline)) void store_res2(millicode_fp80_res_t *out_p,
                                                 fp80_raw_t r0, fp80_raw_t r1, uint64_t st) {
    if (out_p) {
        out_p->mant0  = r0.mant;
        out_p->se0    = r0.se;
        out_p->mant1  = r1.mant;
        out_p->se1    = r1.se;
        out_p->status = st;
    }
}

/* Round-to-nearest-even pack of normalized Q1.127 significand (bit 127 == 1) */
static __attribute__((noinline)) fp80_raw_t fp80_pack_norm128(uint8_t sign, int32_t exp,
                                                              u128 sig, uint64_t *st) {
    if (sig == 0) {
        return fp80_zero(sign);
    }
    uint64_t hi = (uint64_t)(sig >> 64);
    uint64_t lo = (uint64_t)sig;

    if (exp > 16383) {
        *st |= MILLI_FF_OF | MILLI_FF_NX | MILLI_CC_C1;
        return fp80_inf(sign);
    }

    if (exp < -16382) {
        int32_t sh = -16382 - exp;
        if (sh >= 65) {
            *st |= MILLI_FF_UF | MILLI_FF_NX;
            return fp80_zero(sign);
        }
        uint64_t sticky = (lo != 0ULL) ? 1ULL : 0ULL;
        uint64_t round_bit;
        uint64_t mant;
        if (sh == 64) {
            mant = 0ULL;
            round_bit = (hi >> 63) & 1ULL;
            sticky |= ((hi & ~FP80_JBIT) != 0ULL) ? 1ULL : 0ULL;
        } else {
            mant = hi >> sh;
            round_bit = (hi >> (sh - 1)) & 1ULL;
            if (sh > 1) {
                uint64_t mask = (1ULL << (sh - 1)) - 1ULL;
                sticky |= ((hi & mask) != 0ULL) ? 1ULL : 0ULL;
            }
        }
        uint64_t inexact = round_bit | sticky;
        if (round_bit && (sticky || (mant & 1ULL))) {
            mant++;
            *st |= MILLI_CC_C1;
        }
        if (inexact) {
            *st |= MILLI_FF_UF | MILLI_FF_NX;
        }
        if ((mant & FP80_JBIT) != 0ULL) {
            fp80_raw_t r = { mant, ((uint64_t)sign << 15) | 1ULL };
            return r;
        }
        fp80_raw_t r = { mant, (uint64_t)sign << 15 };
        return r;
    }

    uint64_t round_bit = (lo >> 63) & 1ULL;
    uint64_t sticky    = ((lo & ~FP80_JBIT) != 0ULL) ? 1ULL : 0ULL;
    if (lo != 0ULL) {
        *st |= MILLI_FF_NX;
    }
    if (round_bit && (sticky || (hi & 1ULL))) {
        hi++;
        *st |= MILLI_CC_C1;
        if (hi == 0ULL) {
            hi = FP80_JBIT;
            exp++;
            if (exp > 16383) {
                *st |= MILLI_FF_OF | MILLI_FF_NX;
                return fp80_inf(sign);
            }
        }
    }
    fp80_raw_t r = { hi, ((uint64_t)sign << 15) | (uint64_t)(exp + FP80_EXP_BIAS) };
    return r;
}

static __attribute__((noinline)) fp80_raw_t fp80_pack_q126(uint8_t sign, u128 val_q126, uint64_t *st) {
    if (val_q126 == 0) {
        return fp80_zero(sign);
    }
    int lz = clz128(val_q126);
    return fp80_pack_norm128(sign, 1 - lz, shl128(val_q126, (uint32_t)lz), st);
}

/* ============================================================================
 * 128-bit Fixed-Point Arithmetic Primitives (Zero libgcc calls!)
 * ============================================================================
 */
static __attribute__((noinline)) u128 mul128_top(u128 a, u128 b, uint64_t *mid_out) {
    uint64_t a1 = (uint64_t)(a >> 64);
    uint64_t a0 = (uint64_t)a;
    uint64_t b1 = (uint64_t)(b >> 64);
    uint64_t b0 = (uint64_t)b;

    u128 p2 = (u128)a1 * b1;
    u128 m1 = (u128)a1 * b0;
    u128 m2 = (u128)a0 * b1;
    u128 p0 = (u128)a0 * b0;

    u128 mid = (u128)(uint64_t)m1 + (u128)(uint64_t)m2 + (p0 >> 64);
    *mid_out = (uint64_t)mid;
    return p2 + (m1 >> 64) + (m2 >> 64) + (mid >> 64);
}

static __attribute__((noinline)) u128 mul_q126(u128 a, u128 b) {
    uint64_t mid;
    u128 top = mul128_top(a, b, &mid);
    return (top << 2) | (u128)(mid >> 62);
}

static inline u128 mul_q126_u64(u128 a, uint64_t b) {
    uint64_t a1 = (uint64_t)(a >> 64);
    uint64_t a0 = (uint64_t)a;
    return ((u128)a1 * b) + (((u128)a0 * b) >> 64);
}

/* Fast 128x128 Q2.126 multiply where |b| < 2^-6 (skips a0*b0, >118-bit accuracy) */
static inline u128 mul_q126_small(u128 a, u128 b_small) {
    u128 bs = b_small << 6;
    uint64_t a1 = (uint64_t)(a >> 64);
    uint64_t a0 = (uint64_t)a;
    uint64_t b1 = (uint64_t)(bs >> 64);
    uint64_t b0 = (uint64_t)bs;
    u128 p2 = (u128)a1 * b1;
    u128 m1 = (u128)a1 * b0;
    u128 m2 = (u128)a0 * b1;
    u128 mid = (u128)(uint64_t)m1 + (u128)(uint64_t)m2;
    u128 top = p2 + (m1 >> 64) + (m2 >> 64) + (mid >> 64);
    /* top is a*b*2^(126+126+6-128) = a*b*2^130 -> shift right by 4 for Q2.126 */
    return top >> 4;
}

static __attribute__((noinline)) u128 mul_norm128(u128 a, u128 b, int32_t *exp_adj) {
    uint64_t mid;
    u128 top = mul128_top(a, b, &mid);
    if ((top >> 127) != 0) {
        *exp_adj = 1;
        return top;
    }
    *exp_adj = 0;
    return (top << 1) | (u128)(mid >> 63);
}

static inline double bits_to_f64(uint64_t b) {
    union { uint64_t u; double d; } v;
    v.u = b;
    return v.d;
}

static inline uint64_t f64_to_bits(double d) {
    union { uint64_t u; double d; } v;
    v.d = d;
    return v.u;
}

/* Fast 102-bit normalized divider using W4 hardware fdiv.d seed + 1 residual step */
static __attribute__((noinline)) u128 div_norm128(u128 n, u128 d, int32_t *exp_adj) {
    u128 n_s;
    if (n >= d) {
        *exp_adj = 0;
        n_s = n >> 1;
    } else {
        *exp_adj = -1;
        n_s = n;
    }

    uint64_t d_hi = (uint64_t)(d >> 64);
    uint64_t d_lo = (uint64_t)d;
    uint64_t d_f64_bits = (0x3FFULL << 52) | ((d_hi >> 11) & 0x000FFFFFFFFFFFFFULL);
    double   inv_d = 1.0 / bits_to_f64(d_f64_bits);
    uint64_t rb = f64_to_bits(inv_d);
    uint64_t r0 = ((rb >> 52) == 0x3FFULL)
                  ? 0xFFFFFFFFFFFFFFFFULL
                  : (FP80_JBIT | ((rb & 0x000FFFFFFFFFFFFFULL) << 11));

    u128 q0_wide = ((u128)(uint64_t)(n_s >> 64) * r0) >> 63;
    uint64_t q0 = (q0_wide >= ((u128)1 << 64)) ? 0xFFFFFFFFFFFFFFFFULL : (uint64_t)q0_wide;

    u128 pd_hi = (u128)q0 * d_hi;
    u128 pd_lo = (u128)q0 * d_lo;
    u128 p1_w  = (u128)(uint64_t)pd_hi + (pd_lo >> 64);
    uint64_t p2 = (uint64_t)(pd_hi >> 64) + (uint64_t)(p1_w >> 64);
    uint64_t p1 = (uint64_t)p1_w;
    uint64_t p0 = (uint64_t)pd_lo;

    uint64_t n1 = (uint64_t)(n_s >> 64);
    uint64_t n0 = (uint64_t)n_s;

    int rem_neg = 0;
    u128 rem_hi128;
    if ((n1 > p2) || (n1 == p2 && n0 > p1) || (n1 == p2 && n0 == p1 && p0 == 0ULL)) {
        uint64_t b0 = (p0 != 0ULL) ? 1ULL : 0ULL;
        u128 sub_lo = (u128)n0 - (u128)p1 - b0;
        uint64_t b1 = (sub_lo >> 127) ? 1ULL : 0ULL;
        rem_hi128 = make_u128(n1 - p2 - b1, (uint64_t)sub_lo);
    } else {
        rem_neg = 1;
        u128 sub_lo = (u128)p1 - (u128)n0;
        uint64_t b1 = (sub_lo >> 127) ? 1ULL : 0ULL;
        rem_hi128 = make_u128(p2 - n1 - b1, (uint64_t)sub_lo);
    }

    uint64_t rh1 = (uint64_t)(rem_hi128 >> 64);
    uint64_t rh0 = (uint64_t)rem_hi128;
    u128 dq = (((u128)rh1 * r0) << 1) + (((u128)rh0 * r0) >> 63);

    u128 q = ((u128)q0 << 64);
    if (rem_neg) {
        q -= dq;
    } else {
        u128 qn = q + dq;
        if (qn < q) {
            (*exp_adj)++;
            return (u128)1 << 127;
        }
        q = qn;
    }
    if ((q >> 127) == 0) {
        q = (u128)1 << 127;
    }
    return q;
}

/* ============================================================================
 * Pillar 1A: FSIN, FCOS, FSINCOS, FPTAN
 * ============================================================================
 */
typedef struct {
    u128    sin_sig;
    int32_t sin_exp;
    uint8_t sin_sign;
    u128    cos_sig;
    int32_t cos_exp;
    uint8_t cos_sign;
} sincos_norm_t;

static __attribute__((noinline)) void trig_reduce(fp80_unp_t u, uint32_t *n_mod256,
                                                  u128 *r_norm, int32_t *r_exp,
                                                  uint8_t *r_sign) {
    if (u.exp <= -8 || (u.exp == -7 && u.mant < kC.pi2_q127.hi)) {
        *n_mod256 = 0U;
        *r_norm   = (u128)u.mant << 64;
        *r_exp    = u.exp;
        *r_sign   = 0;
        return;
    }

    uint64_t m = u.mant;
    int32_t bp = 313 - u.exp;
    uint32_t n_raw;
    uint64_t fw2, fw1, fw0;

    /* Fast hot-range reduction (|x| < 2^16): 2 multiplies unless within 2^-20 of k*pi/128 */
    if (u.exp <= 15) {
        u128 t2 = (u128)m * kInvPi128_256[2];
        u128 t3 = (u128)m * kInvPi128_256[3] + (t2 >> 64);
        uint64_t p2 = (uint64_t)t2;
        uint64_t p3 = (uint64_t)t3;
        uint64_t p4 = (uint64_t)(t3 >> 64);
        uint32_t sh = (uint32_t)(bp - 256);
        if (sh == 64U) {
            n_raw = 0U; fw2 = p4; fw1 = p3; fw0 = p2;
        } else {
            uint32_t lsh = 64U - sh;
            n_raw = (uint32_t)(p4 >> sh);
            fw2 = (p4 << lsh) | (p3 >> sh);
            fw1 = (p3 << lsh) | (p2 >> sh);
            fw0 = 0ULL;
        }
        if (((fw2 >> 44) == 0ULL) || (((~fw2) >> 44) == 0ULL)) {
            goto full_reduce;
        }
    } else {
    full_reduce:;
        u128 t0 = (u128)m * kInvPi128_256[0];
        u128 t1 = (u128)m * kInvPi128_256[1] + (t0 >> 64);
        u128 t2 = (u128)m * kInvPi128_256[2] + (t1 >> 64);
        u128 t3 = (u128)m * kInvPi128_256[3] + (t2 >> 64);

        uint64_t p0 = (uint64_t)t0;
        uint64_t p1 = (uint64_t)t1;
        uint64_t p2 = (uint64_t)t2;
        uint64_t p3 = (uint64_t)t3;
        uint64_t p4 = (uint64_t)(t3 >> 64);

        if (bp >= 256) {
            uint32_t sh = (uint32_t)(bp - 256);
            if (sh == 64U) {
                n_raw = 0U;
                fw2 = p4; fw1 = p3; fw0 = p2;
            } else if (sh == 0U) {
                n_raw = (uint32_t)p4;
                fw2 = p3; fw1 = p2; fw0 = p1;
            } else {
                uint32_t lsh = 64U - sh;
                n_raw = (uint32_t)(p4 >> sh);
                fw2 = (p4 << lsh) | (p3 >> sh);
                fw1 = (p3 << lsh) | (p2 >> sh);
                fw0 = (p2 << lsh) | (p1 >> sh);
            }
        } else {
            uint32_t sh  = (uint32_t)(bp - 192);
            uint32_t lsh = 64U - sh;
            n_raw = (uint32_t)((p4 << lsh) | (p3 >> sh));
            fw2 = (p3 << lsh) | (p2 >> sh);
            fw1 = (p2 << lsh) | (p1 >> sh);
            fw0 = (p1 << lsh) | (p0 >> sh);
        }
    }

    uint8_t fneg = (uint8_t)(fw2 >> 63);
    if (fneg) {
        n_raw++;
        uint64_t c0 = (~fw0) + 1ULL;
        uint64_t cy = (c0 == 0ULL) ? 1ULL : 0ULL;
        uint64_t c1 = (~fw1) + cy;
        cy = (cy && c1 == 0ULL) ? 1ULL : 0ULL;
        uint64_t c2 = (~fw2) + cy;
        fw0 = c0; fw1 = c1; fw2 = c2;
    }

    *n_mod256 = n_raw & 0xFFU;
    *r_sign   = fneg;

    u128 f_norm;
    int32_t f_exp;
    if (fw2 != 0ULL) {
        int lz = __builtin_clzll(fw2);
        f_norm = (lz == 0) ? make_u128(fw2, fw1)
                           : make_u128((fw2 << lz) | (fw1 >> (64 - lz)),
                                       (fw1 << lz) | (fw0 >> (64 - lz)));
        f_exp = -1 - lz;
    } else if (fw1 != 0ULL) {
        int lz = __builtin_clzll(fw1);
        f_norm = (lz == 0) ? make_u128(fw1, fw0)
                           : make_u128((fw1 << lz) | (fw0 >> (64 - lz)), fw0 << lz);
        f_exp = -65 - lz;
    } else if (fw0 != 0ULL) {
        int lz = __builtin_clzll(fw0);
        f_norm = make_u128(fw0 << lz, 0ULL);
        f_exp = -129 - lz;
    } else {
        *r_norm = 0;
        *r_exp  = 0;
        return;
    }

    int32_t eadj;
    *r_norm = mul_norm128(f_norm, pair_to_u128(kC.pi2_q127), &eadj);
    *r_exp  = f_exp - 6 + eadj;
}

static __attribute__((noinline)) sincos_norm_t sincos_core(fp80_unp_t u, int need_mask) {
    sincos_norm_t out;
    uint32_t n256;
    u128 r_norm;
    int32_t r_exp;
    uint8_t r_sign;
    trig_reduce(u, &n256, &r_norm, &r_exp, &r_sign);

    uint32_t q = (n256 >> 6) & 3U;
    uint32_t k = n256 & 63U;

    u128    sb_sig = 0, cb_sig = 0;
    int32_t sb_exp = 0, cb_exp = 0;
    uint8_t sb_neg = 0;

    if (k == 0U) {
        sb_neg = r_sign;
        if (r_norm == 0 || r_exp <= -34) {
            sb_sig = r_norm;
            sb_exp = r_exp;
            cb_sig = (u128)1 << 127;
            cb_exp = 0;
        } else {
            uint64_t r_hi   = (uint64_t)(r_norm >> 64);
            u128     r2_128 = (u128)r_hi * r_hi;
            uint64_t r2_top = (uint64_t)(r2_128 >> 64);
            int32_t  sh2    = -2 * r_exp - 2;
            uint64_t r2_q64 = (sh2 >= 64) ? 0ULL : (r2_top >> (uint32_t)sh2);

            uint64_t ps = kC.inv5040 - mulhi_u64(r2_q64, kC.inv362880);
            ps = kC.inv120 - mulhi_u64(r2_q64, ps);
            ps = kC.inv6   - mulhi_u64(r2_q64, ps);

            u128 r3_128 = (u128)r_hi * r2_top;
            u128 s_corr = shr128(mul_q126_u64(r3_128, ps), (uint32_t)(-2 * r_exp - 2));
            u128 s_val  = r_norm - s_corr;
            if ((s_val >> 127) == 0) {
                sb_sig = s_val << 1;
                sb_exp = r_exp - 1;
            } else {
                sb_sig = s_val;
                sb_exp = r_exp;
            }

            u128 r2_q126 = shr128(r2_128, (uint32_t)(-2 * r_exp));
            uint64_t pc  = kC.inv24 - mulhi_u64(r2_q64, kC.inv720 - mulhi_u64(r2_q64, kC.inv40320));
            u128 r4_128  = (u128)r2_top * r2_top;
            u128 c_q126  = Q126_ONE - (r2_q126 >> 1) +
                           shr128(mul_q126_u64(r4_128, pc), (uint32_t)(-4 * r_exp - 2));
            int lz = clz128(c_q126);
            cb_sig = shl128(c_q126, (uint32_t)lz);
            cb_exp = 1 - lz;
        }
    } else {
        int want_sb = (q & 1U) ? (need_mask & 2) : (need_mask & 1);
        int want_cb = (q & 1U) ? (need_mask & 1) : (need_mask & 2);
        u128 sk = pair_to_u128(kSinTab128[k]);
        u128 ck = pair_to_u128(kSinTab128[64U - k]);

        u128 r_q126 = (r_norm == 0 || r_exp < -126) ? 0 : shr128(r_norm, (uint32_t)(1 - r_exp));
        u128 sin_r, cosm1_abs;
        if (r_norm == 0 || r_exp <= -64) {
            sin_r = r_q126;
            cosm1_abs = 0;
        } else {
            uint64_t r_hi   = (uint64_t)(r_norm >> 64);
            u128     r2_128 = (u128)r_hi * r_hi;
            uint64_t r2_top = (uint64_t)(r2_128 >> 64);
            int32_t  sh2    = -2 * r_exp - 2;
            uint64_t r2_q64 = (sh2 >= 64) ? 0ULL : (r2_top >> (uint32_t)sh2);

            uint64_t ps = kC.inv6 - mulhi_u64(r2_q64, kC.inv120 - mulhi_u64(r2_q64, kC.inv5040));
            u128 r3_128 = (u128)r_hi * r2_top;
            sin_r = r_q126 - shr128(mul_q126_u64(r3_128, ps), (uint32_t)(-3 * r_exp - 1));

            u128 r2_q126 = shr128(r2_128, (uint32_t)(-2 * r_exp));
            uint64_t pc  = kC.inv24 - mulhi_u64(r2_q64, kC.inv720 - mulhi_u64(r2_q64, kC.inv40320));
            u128 r4_128  = (u128)r2_top * r2_top;
            cosm1_abs = (r2_q126 >> 1) - shr128(mul_q126_u64(r4_128, pc), (uint32_t)(-4 * r_exp - 2));
        }

        uint64_t cm_q77 = (uint64_t)(cosm1_abs >> 49);
        if (want_sb) {
            u128 ck_sr  = mul_q126_small(ck, sin_r);
            u128 sk_cm  = ((u128)(uint64_t)(sk >> 62) * cm_q77) >> 15;
            u128 s_q126 = r_sign ? (sk - ck_sr - sk_cm) : (sk + ck_sr - sk_cm);
            int lzs = clz128(s_q126);
            sb_sig = shl128(s_q126, (uint32_t)lzs);
            sb_exp = 1 - lzs;
        }
        if (want_cb) {
            u128 sk_sr  = mul_q126_small(sk, sin_r);
            u128 ck_cm  = ((u128)(uint64_t)(ck >> 62) * cm_q77) >> 15;
            u128 c_q126 = r_sign ? (ck + sk_sr - ck_cm) : (ck - sk_sr - ck_cm);
            int lzc = clz128(c_q126);
            cb_sig = shl128(c_q126, (uint32_t)lzc);
            cb_exp = 1 - lzc;
        }
    }

    /* Quadrant mapping */
    if ((q & 1U) == 0U) {
        uint8_t flip = (uint8_t)(q >> 1);
        out.sin_sig = sb_sig; out.sin_exp = sb_exp; out.sin_sign = sb_neg ^ flip ^ u.sign;
        out.cos_sig = cb_sig; out.cos_exp = cb_exp; out.cos_sign = flip;
    } else {
        uint8_t flip = (uint8_t)(q >> 1);
        out.sin_sig = cb_sig; out.sin_exp = cb_exp; out.sin_sign = flip ^ u.sign;
        out.cos_sig = sb_sig; out.cos_exp = sb_exp; out.cos_sign = sb_neg ^ flip ^ 1;
    }
    return out;
}

/* Shared trig dispatcher: mode 0=FSIN, 1=FCOS, 2=FSINCOS, 3=FPTAN */
static __attribute__((noinline)) void trig_dispatch(uint64_t mant, uint64_t se,
                                                    int mode, millicode_fp80_res_t *out_p) {
    uint64_t st = 0ULL;
    fp80_unp_t u = fp80_unpack(mant, se);
    fp80_raw_t r0, r1 = fp80_one(0);

    if (u.cls >= CLS_QNAN) {
        r0 = fp80_propagate_nan(u, &st);
        r1 = r0;
    } else if (u.cls == CLS_INF) {
        r0 = fp80_canon_nan(&st);
        r1 = r0;
    } else if (u.cls == CLS_ZERO) {
        r0 = (mode == 1) ? fp80_one(0) : fp80_zero(u.sign);
    } else if (u.exp >= 63) {
        st = MILLI_CC_C2;
        r0.mant = mant; r0.se = se & 0xFFFFU;
        r1 = fp80_zero(0);
    } else if (u.exp < -34) {
        st = MILLI_FF_NX;
        if (mode == 1) {
            r0 = fp80_one(0);
        } else {
            if (((se & 0x7FFFU) == 0U) && ((mant & FP80_JBIT) == 0ULL)) {
                st |= MILLI_FF_UF;
            }
            r0 = fp80_canon_input(mant, se);
        }
    } else {
        sincos_norm_t sc = sincos_core(u, (mode == 0) ? 1 : ((mode == 1) ? 2 : 3));
        if (mode == 0) {
            r0 = fp80_pack_norm128(sc.sin_sign, sc.sin_exp, sc.sin_sig, &st);
        } else if (mode == 1) {
            r0 = fp80_pack_norm128(sc.cos_sign, sc.cos_exp, sc.cos_sig, &st);
        } else if (mode == 2) {
            r0 = fp80_pack_norm128(sc.sin_sign, sc.sin_exp, sc.sin_sig, &st);
            r1 = fp80_pack_norm128(sc.cos_sign, sc.cos_exp, sc.cos_sig, &st);
        } else {
            if (sc.cos_sig == 0) {
                r0 = fp80_inf(sc.sin_sign ^ sc.cos_sign);
                st |= MILLI_FF_DZ;
            } else {
                int32_t eadj;
                u128 q = div_norm128(sc.sin_sig, sc.cos_sig, &eadj);
                r0 = fp80_pack_norm128(sc.sin_sign ^ sc.cos_sign,
                                       sc.sin_exp - sc.cos_exp + eadj, q, &st);
            }
        }
    }

    if (mode >= 2) {
        store_res2(out_p, r0, r1, st);
    } else {
        store_res1(out_p, r0, st);
    }
}

void milli_fsin(uint64_t mant, uint64_t se, millicode_fp80_res_t *out_p) {
    trig_dispatch(mant, se, 0, out_p);
}

void milli_fcos(uint64_t mant, uint64_t se, millicode_fp80_res_t *out_p) {
    trig_dispatch(mant, se, 1, out_p);
}

void milli_fsincos(uint64_t mant, uint64_t se, millicode_fp80_res_t *out_p) {
    trig_dispatch(mant, se, 2, out_p);
}

void milli_fptan(uint64_t mant, uint64_t se, millicode_fp80_res_t *out_p) {
    trig_dispatch(mant, se, 3, out_p);
}

/* ============================================================================
 * Pillar 1B: FPATAN = atan2(y, x)
 * ============================================================================
 */
static __attribute__((noinline)) u128 atan_small_poly_norm(u128 u_norm, int32_t u_exp,
                                                           int32_t *out_exp) {
    if (u_exp <= -34) {
        *out_exp = u_exp;
        return u_norm;
    }
    uint64_t u_hi   = (uint64_t)(u_norm >> 64);
    u128     u2_128 = (u128)u_hi * u_hi;
    uint64_t u2_top = (uint64_t)(u2_128 >> 64);
    int32_t  sh2    = -2 * u_exp - 2;
    uint64_t u2_q64 = (sh2 >= 64) ? 0ULL : (u2_top >> (uint32_t)sh2);

    uint64_t p = kC.inv9 - mulhi_u64(u2_q64, kC.inv11);
    p = kC.inv7 - mulhi_u64(u2_q64, p);
    p = kC.inv5 - mulhi_u64(u2_q64, p);
    p = kC.inv3 - mulhi_u64(u2_q64, p);

    u128 u3_128 = (u128)u_hi * u2_top;
    u128 corr   = shr128(mul_q126_u64(u3_128, p), (uint32_t)(-2 * u_exp - 2));
    u128 res    = u_norm - corr;
    if ((res >> 127) == 0) {
        *out_exp = u_exp - 1;
        return res << 1;
    }
    *out_exp = u_exp;
    return res;
}

void milli_fpatan(uint64_t y_m, uint64_t y_se,
                  uint64_t x_m, uint64_t x_se,
                  millicode_fp80_res_t *out_p) {
    uint64_t st = 0ULL;
    fp80_unp_t uy = fp80_unpack(y_m, y_se);
    fp80_unp_t ux = fp80_unpack(x_m, x_se);
    fp80_raw_t r;

    if (fp80_check_nan2(uy, ux, &r, &st)) {
        store_res1(out_p, r, st);
        return;
    }

    u128 pi_q   = pair_to_u128(kC.pi_q126);
    u128 pi2_q  = pair_to_u128(kC.pi2_q126);

    if (uy.cls == CLS_ZERO || ux.cls == CLS_INF) {
        if (uy.cls == CLS_INF && ux.cls == CLS_INF) {
            r = fp80_pack_q126(uy.sign,
                               pair_to_u128(ux.sign ? kC.pi34_q126 : kC.pi4_q126), &st);
        } else {
            r = ux.sign ? fp80_pack_q126(uy.sign, pi_q, &st) : fp80_zero(uy.sign);
        }
        store_res1(out_p, r, st);
        return;
    }
    if (ux.cls == CLS_ZERO || uy.cls == CLS_INF) {
        r = fp80_pack_q126(uy.sign, pi2_q, &st);
        store_res1(out_p, r, st);
        return;
    }

    fp80_unp_t a, b;
    int swapped = (uy.exp > ux.exp || (uy.exp == ux.exp && uy.mant > ux.mant));
    if (swapped) { a = ux; b = uy; } else { a = uy; b = ux; }
    int32_t ediff = a.exp - b.exp;

    if (ediff < -66) {
        if (!swapped && !ux.sign) {
            int32_t eadj;
            u128 q = div_norm128((u128)a.mant << 64, (u128)b.mant << 64, &eadj);
            r = fp80_pack_norm128(uy.sign, ediff + eadj, q, &st);
        } else {
            st |= MILLI_FF_NX;
            r = fp80_pack_q126(uy.sign, swapped ? pi2_q : pi_q, &st);
        }
        store_res1(out_p, r, st);
        return;
    }

    uint32_t idx = 0U;
    if (ediff >= -6) {
        uint64_t a_f64 = ((uint64_t)(0x3FF + ediff) << 52) | ((a.mant >> 11) & 0x000FFFFFFFFFFFFFULL);
        uint64_t b_f64 = (0x3FFULL << 52) | ((b.mant >> 11) & 0x000FFFFFFFFFFFFFULL);
        idx = (uint32_t)(bits_to_f64(a_f64) / bits_to_f64(b_f64) * 32.0 + 0.5);
        if (idx > 32U) idx = 32U;
    }

    if (idx == 0U) {
        int32_t eadj;
        u128 u_norm = div_norm128((u128)a.mant << 64, (u128)b.mant << 64, &eadj);
        int32_t at_exp;
        u128 at_norm = atan_small_poly_norm(u_norm, ediff + eadj, &at_exp);
        if (!swapped && !ux.sign) {
            r = fp80_pack_norm128(uy.sign, at_exp, at_norm, &st);
        } else {
            u128 at_q126 = (at_exp < -126) ? 0 : shr128(at_norm, (uint32_t)(1 - at_exp));
            if (at_q126 == 0) st |= MILLI_FF_NX;
            u128 base = swapped ? pi2_q : pi_q;
            u128 ang  = (swapped && ux.sign) ? (base + at_q126) : (base - at_q126);
            r = fp80_pack_q126(uy.sign, ang, &st);
        }
        store_res1(out_p, r, st);
        return;
    }

    u128 A6 = shl128((u128)a.mant, 58U - (uint32_t)(-ediff));
    u128 B6 = (u128)b.mant << 58U;
    u128 lhs = A6 << 5;
    u128 rhs = B6 * (u128)idx;
    u128 den = (B6 << 5) + A6 * (u128)idx;
    int u_neg = (lhs < rhs);
    u128 num = u_neg ? (rhs - lhs) : (lhs - rhs);

    u128 ang_q126 = pair_to_u128(kAtanTab32[idx]);
    if (num != 0) {
        int lzn = clz128(num);
        int lzd = clz128(den);
        int32_t eadj, at_exp;
        u128 u_norm = div_norm128(shl128(num, (uint32_t)lzn), shl128(den, (uint32_t)lzd), &eadj);
        u128 at_norm = atan_small_poly_norm(u_norm, (lzd - lzn) + eadj, &at_exp);
        u128 at_q126 = (at_exp < -126) ? 0 : shr128(at_norm, (uint32_t)(1 - at_exp));
        ang_q126 = u_neg ? (ang_q126 - at_q126) : (ang_q126 + at_q126);
    }

    if (swapped) ang_q126 = pi2_q - ang_q126;
    if (ux.sign) ang_q126 = pi_q - ang_q126;
    r = fp80_pack_q126(uy.sign, ang_q126, &st);
    store_res1(out_p, r, st);
}

/* ============================================================================
 * Pillar 1C: F2XM1 = 2^x - 1
 * ============================================================================
 */
/* Single shared expm1(r * ln2) in signed Q2.126 for |r| <= 2^-7 (fast 64x64 poly) */
static inline i128 exp2m1_small_q126(u128 r_abs, uint8_t r_neg) {
    u128 z_abs     = mul_q126_small(pair_to_u128(kC.ln2_q126), r_abs);
    uint64_t z_q71 = (uint64_t)(z_abs >> 55);
    u128 z2_q142   = (u128)z_q71 * z_q71;
    uint64_t z2_q64 = (uint64_t)(z2_q142 >> 78);
    uint64_t z2_q78 = (uint64_t)(z2_q142 >> 64);

    uint64_t pe = kC.inv24 + mulhi_u64(z2_q64, kC.inv720 + mulhi_u64(z2_q64, kC.inv40320));
    uint64_t po = kC.inv6  + mulhi_u64(z2_q64, kC.inv120 + mulhi_u64(z2_q64, kC.inv5040));

    u128 z3_q149 = (u128)z2_q78 * z_q71;
    u128 z4_q156 = (u128)z2_q78 * z2_q78;
    u128 even_t  = (z2_q142 >> 17) + (mul_q126_u64(z4_q156, pe) >> 30);
    u128 odd_t   = z_abs + (mul_q126_u64(z3_q149, po) >> 23);
    return r_neg ? ((i128)even_t - (i128)odd_t) : ((i128)even_t + (i128)odd_t);
}

void milli_f2xm1(uint64_t mant, uint64_t se, millicode_fp80_res_t *out_p) {
    uint64_t st = 0ULL;
    fp80_unp_t u = fp80_unpack(mant, se);
    fp80_raw_t r;

    if (u.cls >= CLS_QNAN) {
        r = fp80_propagate_nan(u, &st);
        store_res1(out_p, r, st);
        return;
    }
    if (u.cls == CLS_ZERO) {
        r = fp80_zero(u.sign);
        store_res1(out_p, r, st);
        return;
    }
    if (u.cls == CLS_INF) {
        r = u.sign ? fp80_one(1) : fp80_inf(0);
        store_res1(out_p, r, st);
        return;
    }
    if (u.exp == 0 && u.mant == FP80_JBIT) {
        if (u.sign) {
            r.mant = FP80_JBIT;
            r.se   = (1ULL << 15) | (FP80_EXP_BIAS - 1U);
        } else {
            r = fp80_one(0);
        }
        store_res1(out_p, r, st);
        return;
    }

    /* Cancellation-free tiny |x| < 2^-7 (handles down to 2^-16445 subnormals!) */
    if (u.exp < -7) {
        int32_t eadj;
        u128 z_norm = mul_norm128((u128)u.mant << 64, pair_to_u128(kC.ln2_q128), &eadj);
        int32_t z_exp = u.exp - 1 + eadj;
        if (u.exp < -65) {
            r = fp80_pack_norm128(u.sign, z_exp, z_norm, &st);
            store_res1(out_p, r, st);
            return;
        }
        uint64_t z_hi   = (uint64_t)(z_norm >> 64);
        u128     z2_128 = (u128)z_hi * z_hi;
        uint64_t z2_top = (uint64_t)(z2_128 >> 64);
        int32_t  sh2    = -2 * z_exp - 2;
        uint64_t z2_q64 = (sh2 >= 64) ? 0ULL : (z2_top >> (uint32_t)sh2);
        uint64_t pe = FP80_JBIT + mulhi_u64(z2_q64, kC.inv24 + mulhi_u64(z2_q64, kC.inv720 + mulhi_u64(z2_q64, kC.inv40320)));
        uint64_t po = kC.inv6   + mulhi_u64(z2_q64, kC.inv120 + mulhi_u64(z2_q64, kC.inv5040 + mulhi_u64(z2_q64, kC.inv362880)));

        u128 even_t = shr128(mul_q126_u64(z2_128, pe), (uint32_t)(-z_exp - 1));
        u128 z3_128 = (u128)z_hi * z2_top;
        u128 odd_t  = shr128(mul_q126_u64(z3_128, po), (uint32_t)(-2 * z_exp - 2));

        u128 res_sig;
        int32_t res_exp = z_exp;
        if (!u.sign) {
            u128 delta = even_t + odd_t;
            res_sig = z_norm + delta;
            if (res_sig < z_norm) {
                res_sig = ((u128)1 << 127) | (res_sig >> 1);
                res_exp++;
            }
        } else {
            res_sig = z_norm - even_t + odd_t;
            if ((res_sig >> 127) == 0) {
                res_sig <<= 1;
                res_exp--;
            }
        }
        r = fp80_pack_norm128(u.sign, res_exp, res_sig, &st);
        store_res1(out_p, r, st);
        return;
    }

    if (u.exp >= 14) {
        if (u.sign) {
            st |= MILLI_FF_NX;
            r = fp80_one(1);
        } else {
            st |= MILLI_FF_OF | MILLI_FF_NX | MILLI_CC_C1;
            r = fp80_inf(0);
        }
        store_res1(out_p, r, st);
        return;
    }

    /* Unified reduction x = k/64 + r, |r| <= 1/128, for both |x| < 1 and 1 < |x| < 16384 */
    int32_t k;
    u128 r_abs;
    uint8_t r_neg;
    if (u.exp <= -1) {
        u128 ax_q126 = shr128((u128)u.mant << 64, (uint32_t)(1 - u.exp));
        i128 sx_q126 = u.sign ? -(i128)ax_q126 : (i128)ax_q126;
        uint32_t ak = (uint32_t)((ax_q126 + ((u128)1 << 119)) >> 120);
        k = u.sign ? -(int32_t)ak : (int32_t)ak;
        i128 rq = sx_q126 - ((i128)k << 120);
        r_neg = (rq < 0) ? 1 : 0;
        r_abs = r_neg ? (u128)(-rq) : (u128)rq;
    } else {
        uint32_t ak = (uint32_t)(((u.mant >> (uint32_t)(56 - u.exp)) + 1ULL) >> 1);
        k = u.sign ? -(int32_t)ak : (int32_t)ak;
        u128 x_sc = (u128)u.mant << 63;
        u128 k_sc = shl128((u128)ak, (uint32_t)(120 - u.exp));
        int x_ge = (x_sc >= k_sc);
        u128 diff = x_ge ? (x_sc - k_sc) : (k_sc - x_sc);
        r_abs = shl128(diff, (uint32_t)u.exp);
        r_neg = x_ge ? u.sign : (u.sign ^ 1);
    }

    i128 expm1_z = exp2m1_small_q126(r_abs, r_neg);
    uint8_t em_neg = (expm1_z < 0) ? 1 : 0;
    u128 em_abs = em_neg ? (u128)(-expm1_z) : (u128)expm1_z;

    if (u.exp <= -1) {
        /* Hot path |x| < 1.0 */
        u128 T = (k == 64) ? ((u128)2 << 126)
               : (k >= 0)  ? pair_to_u128(kExp2Tab64[k])
                           : (pair_to_u128(kExp2Tab64[k + 64]) >> 1);
        u128 T_em = mul_q126_small(T, em_abs);
        i128 res_q = ((i128)T - (i128)Q126_ONE) + (em_neg ? -(i128)T_em : (i128)T_em);
        uint8_t rs = (res_q < 0) ? 1 : 0;
        r = fp80_pack_q126(rs, rs ? (u128)(-res_q) : (u128)res_q, &st);
    } else {
        /* Extended |x| > 1.0 */
        int32_t ipart = (k >= 0) ? (k >> 6) : -(((-k) + 63) >> 6);
        uint32_t j = (uint32_t)(k - (ipart << 6));
        u128 T = pair_to_u128(kExp2Tab64[j]);
        u128 p = mul_q126(T, em_neg ? (Q126_ONE - em_abs) : (Q126_ONE + em_abs));
        int lz = clz128(p);
        u128 p_norm = shl128(p, (uint32_t)lz);
        int32_t p_exp = ipart + (1 - lz);
        if (p_exp > 120) {
            st |= MILLI_FF_NX;
            r = fp80_pack_norm128(0, p_exp, p_norm, &st);
        } else if (p_exp < -120) {
            st |= MILLI_FF_NX;
            r = fp80_one(1);
        } else if (p_exp >= 0) {
            u128 diff = p_norm - shr128((u128)1 << 127, (uint32_t)p_exp);
            int lzd = clz128(diff);
            r = fp80_pack_norm128(0, p_exp - lzd, shl128(diff, (uint32_t)lzd), &st);
        } else {
            u128 diff = ((u128)1 << 127) - shr128(p_norm, (uint32_t)(-p_exp));
            int lzd = clz128(diff);
            r = fp80_pack_norm128(1, -lzd, shl128(diff, (uint32_t)lzd), &st);
        }
    }
    store_res1(out_p, r, st);
}

/* ============================================================================
 * Pillar 1D: FYL2X = y * log2(x) & FYL2XP1 = y * log2(x + 1)
 * ============================================================================
 */
static __attribute__((noinline)) u128 log2_from_u_norm(u128 u_norm, int32_t u_exp,
                                                       int32_t *out_exp) {
    u128 sum_norm = u_norm;
    int32_t sum_exp = u_exp;

    if (u_exp >= -33) {
        uint64_t u_hi   = (uint64_t)(u_norm >> 64);
        u128     u2_128 = (u128)u_hi * u_hi;
        uint64_t u2_top = (uint64_t)(u2_128 >> 64);
        int32_t  sh2    = -2 * u_exp - 2;
        uint64_t u2_q64 = (sh2 >= 64) ? 0ULL : (u2_top >> (uint32_t)sh2);

        uint64_t p = kC.inv7 + mulhi_u64(u2_q64, kC.inv9);
        p = kC.inv5 + mulhi_u64(u2_q64, p);
        p = kC.inv3 + mulhi_u64(u2_q64, p);

        u128 u3_128 = (u128)u_hi * u2_top;
        u128 corr   = shr128(mul_q126_u64(u3_128, p), (uint32_t)(-2 * u_exp - 2));
        sum_norm = u_norm + corr;
        if (sum_norm < u_norm) {
            sum_norm = ((u128)1 << 127) | (sum_norm >> 1);
            sum_exp++;
        }
    }

    int32_t eadj;
    u128 res = mul_norm128(sum_norm, pair_to_u128(kC.two_over_ln2_q126), &eadj);
    *out_exp = sum_exp + 1 + eadj;
    return res;
}

static __attribute__((noinline)) u128 log2_core_128(u128 z_norm, int32_t z_exp,
                                                    int32_t *out_exp, uint8_t *out_sign) {
    uint64_t z_hi = (uint64_t)(z_norm >> 64);
    uint32_t j = (uint32_t)(((z_hi - FP80_JBIT) + (1ULL << 56)) >> 57);
    int32_t e = z_exp;

    u128 num_q, den_q;
    uint8_t u_neg;
    if (j == 64U) {
        e++;
        j = 0U;
        num_q = Q126_ONE - (z_norm >> 2);
        den_q = Q126_ONE + (z_norm >> 2);
        u_neg = 1;
    } else {
        u128 c_q    = Q126_ONE + ((u128)j << 120);
        u128 z_q126 = z_norm >> 1;
        den_q = z_q126 + c_q;
        u_neg = (z_q126 < c_q) ? 1 : 0;
        num_q = u_neg ? (c_q - z_q126) : (z_q126 - c_q);
    }

    u128 dlog_norm = 0;
    int32_t dlog_exp = 0;
    if (num_q != 0) {
        int lzn = clz128(num_q);
        int lzd = clz128(den_q);
        int32_t eadj;
        u128 u_norm = div_norm128(shl128(num_q, (uint32_t)lzn), shl128(den_q, (uint32_t)lzd), &eadj);
        dlog_norm = log2_from_u_norm(u_norm, (lzd - lzn) + eadj, &dlog_exp);
    }

    if (e == 0 && j == 0U) {
        *out_sign = u_neg;
        *out_exp  = dlog_exp;
        return dlog_norm;
    }

    i128 total = ((i128)e << 112) + (i128)(pair_to_u128(kLog2Tab64[j]) >> 14);
    if (dlog_norm != 0 && dlog_exp >= -112) {
        int32_t sh = 15 - dlog_exp;
        u128 d_q112 = (sh >= 0) ? shr128(dlog_norm, (uint32_t)sh) : shl128(dlog_norm, (uint32_t)(-sh));
        total = u_neg ? (total - (i128)d_q112) : (total + (i128)d_q112);
    }
    if (total == 0) {
        *out_sign = 0;
        *out_exp  = 0;
        return 0;
    }
    *out_sign = (total < 0) ? 1 : 0;
    u128 atot = (total < 0) ? (u128)(-total) : (u128)total;
    int lz = clz128(atot);
    *out_exp = 15 - lz;
    return shl128(atot, (uint32_t)lz);
}

void milli_fyl2x(uint64_t y_m, uint64_t y_se,
                 uint64_t x_m, uint64_t x_se,
                 millicode_fp80_res_t *out_p) {
    uint64_t st = 0ULL;
    fp80_unp_t uy = fp80_unpack(y_m, y_se);
    fp80_unp_t ux = fp80_unpack(x_m, x_se);
    fp80_raw_t r;

    if (fp80_check_nan2(ux, uy, &r, &st)) {
        store_res1(out_p, r, st);
        return;
    }
    if (ux.cls == CLS_ZERO) {
        if (uy.cls == CLS_ZERO) { r = fp80_canon_nan(&st); }
        else { if (uy.cls != CLS_INF) st |= MILLI_FF_DZ; r = fp80_inf(uy.sign ^ 1); }
        store_res1(out_p, r, st);
        return;
    }
    if (ux.sign) {
        r = fp80_canon_nan(&st);
        store_res1(out_p, r, st);
        return;
    }
    if (ux.cls == CLS_INF) {
        r = (uy.cls == CLS_ZERO) ? fp80_canon_nan(&st) : fp80_inf(uy.sign);
        store_res1(out_p, r, st);
        return;
    }
    if (ux.exp == 0 && ux.mant == FP80_JBIT) {
        r = (uy.cls == CLS_INF) ? fp80_canon_nan(&st) : fp80_zero(uy.sign);
        store_res1(out_p, r, st);
        return;
    }
    uint8_t log_neg = (ux.exp < 0) ? 1 : 0;
    if (uy.cls == CLS_ZERO || uy.cls == CLS_INF) {
        r = (uy.cls == CLS_ZERO) ? fp80_zero(uy.sign ^ log_neg) : fp80_inf(uy.sign ^ log_neg);
        store_res1(out_p, r, st);
        return;
    }

    int32_t log_exp, eadj;
    uint8_t log_sign;
    u128 log_norm = log2_core_128((u128)ux.mant << 64, ux.exp, &log_exp, &log_sign);
    u128 prod = mul_norm128(log_norm, (u128)uy.mant << 64, &eadj);
    r = fp80_pack_norm128(uy.sign ^ log_sign, log_exp + uy.exp + eadj, prod, &st);
    store_res1(out_p, r, st);
}

void milli_fyl2xp1(uint64_t y_m, uint64_t y_se,
                   uint64_t x_m, uint64_t x_se,
                   millicode_fp80_res_t *out_p) {
    uint64_t st = 0ULL;
    fp80_unp_t uy = fp80_unpack(y_m, y_se);
    fp80_unp_t ux = fp80_unpack(x_m, x_se);
    fp80_raw_t r;

    if (fp80_check_nan2(ux, uy, &r, &st)) {
        store_res1(out_p, r, st);
        return;
    }
    if (ux.cls == CLS_ZERO) {
        r = (uy.cls == CLS_INF) ? fp80_canon_nan(&st) : fp80_zero(uy.sign ^ ux.sign);
        store_res1(out_p, r, st);
        return;
    }
    if (ux.sign && (ux.cls == CLS_INF || ux.exp > 0 || (ux.exp == 0 && ux.mant > FP80_JBIT))) {
        r = fp80_canon_nan(&st);
        store_res1(out_p, r, st);
        return;
    }
    if (ux.sign && ux.exp == 0 && ux.mant == FP80_JBIT) {
        if (uy.cls == CLS_ZERO) { r = fp80_canon_nan(&st); }
        else { if (uy.cls != CLS_INF) st |= MILLI_FF_DZ; r = fp80_inf(uy.sign ^ 1); }
        store_res1(out_p, r, st);
        return;
    }
    if (ux.cls == CLS_INF) {
        r = (uy.cls == CLS_ZERO) ? fp80_canon_nan(&st) : fp80_inf(uy.sign);
        store_res1(out_p, r, st);
        return;
    }
    if (uy.cls == CLS_ZERO || uy.cls == CLS_INF) {
        r = (uy.cls == CLS_ZERO) ? fp80_zero(uy.sign ^ ux.sign) : fp80_inf(uy.sign ^ ux.sign);
        store_res1(out_p, r, st);
        return;
    }

    int32_t log_exp, eadj;
    uint8_t log_sign;
    u128 log_norm;

    if (ux.exp < -7) {
        log_sign = ux.sign;
        if (ux.exp < -66) {
            u128 inv_ln2_norm = pair_to_u128(kC.inv_ln2_q126) << 1;
            log_norm = mul_norm128((u128)ux.mant << 64, inv_ln2_norm, &eadj);
            log_exp  = ux.exp + eadj;
        } else {
            u128 two_q125 = (u128)1 << 126;
            u128 ax_q125  = shr128((u128)ux.mant << 64, (uint32_t)(2 - ux.exp));
            u128 den_q125 = ux.sign ? (two_q125 - ax_q125) : (two_q125 + ax_q125);
            int lzd = clz128(den_q125);
            u128 u_norm = div_norm128((u128)ux.mant << 64, shl128(den_q125, (uint32_t)lzd), &eadj);
            log_norm = log2_from_u_norm(u_norm, ux.exp - (2 - lzd) + eadj, &log_exp);
        }
    } else if (ux.exp >= 65) {
        log_norm = log2_core_128((u128)ux.mant << 64, ux.exp, &log_exp, &log_sign);
    } else {
        int32_t top_exp = (ux.exp >= 0) ? (ux.exp + 1) : 1;
        u128 one_s = shr128((u128)1 << 127, (uint32_t)top_exp);
        u128 x_s   = shr128((u128)ux.mant << 64, (uint32_t)(top_exp - ux.exp));
        u128 z_s   = ux.sign ? (one_s - x_s) : (one_s + x_s);
        int lzz = clz128(z_s);
        log_norm = log2_core_128(shl128(z_s, (uint32_t)lzz), top_exp - lzz, &log_exp, &log_sign);
    }

    u128 prod = mul_norm128(log_norm, (u128)uy.mant << 64, &eadj);
    r = fp80_pack_norm128(uy.sign ^ log_sign, log_exp + uy.exp + eadj, prod, &st);
    store_res1(out_p, r, st);
}

/* ============================================================================
 * Pillar 1E: FPREM & FPREM1
 * ============================================================================
 */
/* Hardware fdiv.d-accelerated exact 128-by-64 division (ZERO 65-cycle integer divu!) */
static __attribute__((noinline)) uint64_t div128_by_norm64(uint64_t hi, uint64_t lo,
                                                           uint64_t d, uint64_t *rem_out) {
    uint64_t d_f64 = (0x3FFULL << 52) | ((d >> 11) & 0x000FFFFFFFFFFFFFULL);
    double   inv_d = 1.0 / bits_to_f64(d_f64);
    uint64_t rb    = f64_to_bits(inv_d);
    uint64_t r0    = ((rb >> 52) == 0x3FFULL)
                     ? 0xFFFFFFFFFFFFFFFFULL
                     : (FP80_JBIT | ((rb & 0x000FFFFFFFFFFFFFULL) << 11));

    uint64_t q1 = (uint64_t)(((u128)hi * r0) >> 95);
    if (q1 > 0xFFFFFFFFULL) q1 = 0xFFFFFFFFULL;
    u128 num1 = ((u128)hi << 32) | (u128)(lo >> 32);
    u128 prod1 = (u128)q1 * d;
    while (prod1 > num1) { q1--; prod1 -= d; }
    u128 rem1 = num1 - prod1;
    while (rem1 >= d)    { q1++; rem1  -= d; }

    uint64_t r1 = (uint64_t)rem1;
    uint64_t q0 = (uint64_t)(((u128)r1 * r0) >> 95);
    if (q0 > 0xFFFFFFFFULL) q0 = 0xFFFFFFFFULL;
    u128 num0 = ((u128)r1 << 32) | (u128)(lo & 0xFFFFFFFFULL);
    u128 prod0 = (u128)q0 * d;
    while (prod0 > num0) { q0--; prod0 -= d; }
    u128 rem0 = num0 - prod0;
    while (rem0 >= d)    { q0++; rem0  -= d; }

    *rem_out = (uint64_t)rem0;
    return (q1 << 32) | q0;
}

static __attribute__((noinline)) void fprem_common(uint64_t a_m, uint64_t a_se,
                                                   uint64_t b_m, uint64_t b_se,
                                                   int ieee_rne, millicode_fp80_res_t *out_p) {
    uint64_t st = 0ULL;
    fp80_unp_t ua = fp80_unpack(a_m, a_se);
    fp80_unp_t ub = fp80_unpack(b_m, b_se);
    fp80_raw_t r;

    if (fp80_check_nan2(ua, ub, &r, &st)) {
        store_res1(out_p, r, st);
        return;
    }
    if (ua.cls == CLS_INF || ub.cls == CLS_ZERO) {
        r = fp80_canon_nan(&st);
        store_res1(out_p, r, st);
        return;
    }
    if (ua.cls == CLS_ZERO) {
        store_res1(out_p, fp80_zero(ua.sign), st);
        return;
    }
    if (ub.cls == CLS_INF) {
        r = fp80_canon_input(a_m, a_se);
        store_res1(out_p, r, st);
        return;
    }

    int32_t D = ua.exp - ub.exp;
    if (D >= 64) {
        uint64_t rem;
        (void)div128_by_norm64(ua.mant >> 4, ua.mant << 60, ub.mant, &rem);
        st = MILLI_CC_C2;
        if (rem == 0ULL) {
            r = fp80_zero(ua.sign);
        } else {
            int lz = __builtin_clzll(rem);
            uint64_t dummy = 0ULL;
            r = fp80_pack_norm128(ua.sign, (ua.exp - 60) - lz, (u128)(rem << lz) << 64, &dummy);
        }
        store_res1(out_p, r, st);
        return;
    }

    uint64_t q = 0ULL, rem = 0ULL;
    uint8_t  rsign = ua.sign;
    int32_t  rexp  = ub.exp;

    if (D < 0) {
        if (ieee_rne && D == -1 && ua.mant > ub.mant) {
            q     = 1ULL;
            rem   = (uint64_t)(((u128)ub.mant << 1) - (u128)ua.mant);
            rsign = ua.sign ^ 1;
            rexp  = ub.exp - 1;
        } else {
            r = fp80_canon_input(a_m, a_se);
            store_res1(out_p, r, 0ULL);
            return;
        }
    } else {
        uint64_t hi = (D == 0) ? 0ULL : (ua.mant >> (uint32_t)(64 - D));
        uint64_t lo = (D == 0) ? ua.mant : (ua.mant << (uint32_t)D);
        q = div128_by_norm64(hi, lo, ub.mant, &rem);
        if (ieee_rne) {
            u128 rem2 = (u128)rem << 1;
            if (rem2 > (u128)ub.mant || (rem2 == (u128)ub.mant && (q & 1ULL))) {
                q++;
                rem   = ub.mant - rem;
                rsign = ua.sign ^ 1;
            }
        }
    }

    if (q & 1ULL) st |= MILLI_CC_C1;
    if (q & 2ULL) st |= MILLI_CC_C3;
    if (q & 4ULL) st |= MILLI_CC_C0;

    if (rem == 0ULL) {
        r = fp80_zero(ua.sign);
    } else {
        int lz = __builtin_clzll(rem);
        uint64_t dummy = 0ULL;
        r = fp80_pack_norm128(rsign, rexp - lz, (u128)(rem << lz) << 64, &dummy);
    }
    store_res1(out_p, r, st);
}

void milli_fprem(uint64_t a_m, uint64_t a_se,
                 uint64_t b_m, uint64_t b_se,
                 millicode_fp80_res_t *out_p) {
    fprem_common(a_m, a_se, b_m, b_se, 0, out_p);
}

void milli_fprem1(uint64_t a_m, uint64_t a_se,
                  uint64_t b_m, uint64_t b_se,
                  millicode_fp80_res_t *out_p) {
    fprem_common(a_m, a_se, b_m, b_se, 1, out_p);
}
