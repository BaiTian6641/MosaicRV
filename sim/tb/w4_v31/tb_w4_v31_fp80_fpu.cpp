// SPDX-License-Identifier: Apache-2.0
// ============================================================================
// tb_w4_v31_fp80_fpu.cpp -- W4 Chimera-Omni v3.1 Phase 3A Verification Suite
//
// Pure-integer (128b/256b) IEEE-754 extFloat80 + FP64/32/16/BF16 + RV64M
// golden reference oracle (zero reliance on host `long double`, safe on
// Apple Silicon arm64 where `long double` is 64-bit IEEE double).
//
// Compile modes:
//   -DTB_P3A_FPU_MODE    : top `Vmosaic_fpu` (test PIPE_FMA=0, PIPE_FMA=1,
//                          PIPE_FMA_DEEP=1, PIPE_FMA_SPLIT=1, and verify all 4
//                          MOSAIC_FPU_MUTANT_* kills)
//     -DTB_PIPE_FMA=0|1
//     -DTB_PIPE_DEEP=0|1
//     -DTB_FAST_DIV=0|1
//   -DTB_P3A_MDU_4S_MODE : top `Vmosaic_md_unit` with PIPE_MUL_4S=1
//                          (II=1 4-stage streaming, dual-dest MAC, pflush, DIV/REM)
// ============================================================================

#ifndef TB_PIPE_DEEP
#define TB_PIPE_DEEP 0
#endif

#include <algorithm>
#include <array>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <limits>
#include <memory>
#include <string>
#include <vector>

#include <verilated.h>

#if defined(TB_P3A_FPU_MODE)
#include "Vmosaic_fpu.h"
#elif defined(TB_P3A_MDU_4S_MODE)
#include "Vmosaic_md_unit.h"
#else
#error "Define TB_P3A_FPU_MODE or TB_P3A_MDU_4S_MODE"
#endif

namespace {

using u128 = unsigned __int128;
using i128 = __int128;

uint64_t g_checks = 0;
uint64_t g_errors = 0;

void Check(bool ok, const std::string& msg) {
  ++g_checks;
  if (!ok) {
    ++g_errors;
    if (g_errors <= 30) {
      std::fprintf(stderr, "FAIL [tb_w4_v31_fp80_fpu]: %s\n", msg.c_str());
    }
  }
}

struct Rng64 {
  uint64_t s = 0x31A0F80D9E3779B9ULL;
  uint64_t Next() {
    uint64_t x = s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    s = x;
    return x * 0x2545F4914F6CDD1DULL;
  }
};

// ============================================================================
// Pure-integer 256-bit unsigned helper for exact extFloat80 FMA/SQRT oracle
// ============================================================================
struct U256 {
  uint64_t w[4] = {0, 0, 0, 0}; // little-endian: w[0] = bits [63:0]

  static U256 Zero() { return U256{{0, 0, 0, 0}}; }
  static U256 FromU64(uint64_t v) { return U256{{v, 0, 0, 0}}; }
  static U256 FromU128(u128 v) {
    return U256{{static_cast<uint64_t>(v), static_cast<uint64_t>(v >> 64), 0, 0}};
  }
  bool IsZero() const { return (w[0] | w[1] | w[2] | w[3]) == 0; }
  bool Bit(int idx) const {
    if (idx < 0 || idx >= 256) return false;
    return ((w[idx >> 6] >> (idx & 63)) & 1ULL) != 0;
  }
  void SetBit(int idx) {
    if (idx >= 0 && idx < 256) w[idx >> 6] |= (1ULL << (idx & 63));
  }
  int Msb() const {
    for (int i = 3; i >= 0; --i) {
      if (w[i] != 0) return i * 64 + (63 - __builtin_clzll(w[i]));
    }
    return -1;
  }
  static int Cmp(const U256& a, const U256& b) {
    for (int i = 3; i >= 0; --i) {
      if (a.w[i] < b.w[i]) return -1;
      if (a.w[i] > b.w[i]) return 1;
    }
    return 0;
  }
  static U256 Add(const U256& a, const U256& b) {
    U256 r;
    u128 c = 0;
    for (int i = 0; i < 4; ++i) {
      u128 s = static_cast<u128>(a.w[i]) + b.w[i] + c;
      r.w[i] = static_cast<uint64_t>(s);
      c = s >> 64;
    }
    return r;
  }
  static U256 Sub(const U256& a, const U256& b) {
    U256 r;
    u128 borrow = 0;
    for (int i = 0; i < 4; ++i) {
      u128 bi = static_cast<u128>(b.w[i]) + borrow;
      if (static_cast<u128>(a.w[i]) >= bi) {
        r.w[i] = static_cast<uint64_t>(static_cast<u128>(a.w[i]) - bi);
        borrow = 0;
      } else {
        r.w[i] = static_cast<uint64_t>((static_cast<u128>(1) << 64) + a.w[i] - bi);
        borrow = 1;
      }
    }
    return r;
  }
  static U256 Shl(const U256& a, int sh) {
    if (sh <= 0) return a;
    if (sh >= 256) return Zero();
    U256 r = Zero();
    int ws = sh >> 6;
    int bs = sh & 63;
    for (int i = 3; i >= ws; --i) {
      uint64_t hi = a.w[i - ws] << bs;
      uint64_t lo = (bs != 0 && (i - ws - 1) >= 0) ? (a.w[i - ws - 1] >> (64 - bs)) : 0;
      r.w[i] = hi | lo;
    }
    return r;
  }
  static U256 ShrSticky(const U256& a, int sh, bool* sticky) {
    if (sh <= 0) {
      *sticky = false;
      return a;
    }
    if (sh >= 256) {
      *sticky = !a.IsZero();
      return Zero();
    }
    int ws = sh >> 6;
    int bs = sh & 63;
    bool st = false;
    for (int i = 0; i < ws; ++i) {
      if (a.w[i] != 0) st = true;
    }
    if (bs != 0) {
      uint64_t mask = (1ULL << bs) - 1ULL;
      if ((a.w[ws] & mask) != 0) st = true;
    }
    U256 r = Zero();
    for (int i = 0; i + ws < 4; ++i) {
      uint64_t lo = a.w[i + ws] >> bs;
      uint64_t hi = (bs != 0 && (i + ws + 1) < 4) ? (a.w[i + ws + 1] << (64 - bs)) : 0;
      r.w[i] = lo | hi;
    }
    *sticky = st;
    return r;
  }
  static U256 Mul128x128(u128 a, u128 b) {
    uint64_t a0 = static_cast<uint64_t>(a);
    uint64_t a1 = static_cast<uint64_t>(a >> 64);
    uint64_t b0 = static_cast<uint64_t>(b);
    uint64_t b1 = static_cast<uint64_t>(b >> 64);
    u128 p00 = static_cast<u128>(a0) * b0;
    u128 p01 = static_cast<u128>(a0) * b1;
    u128 p10 = static_cast<u128>(a1) * b0;
    u128 p11 = static_cast<u128>(a1) * b1;
    U256 r = Zero();
    r.w[0] = static_cast<uint64_t>(p00);
    u128 mid = (p00 >> 64) + static_cast<uint64_t>(p01) + static_cast<uint64_t>(p10);
    r.w[1] = static_cast<uint64_t>(mid);
    u128 hi = (mid >> 64) + (p01 >> 64) + (p10 >> 64) + static_cast<uint64_t>(p11);
    r.w[2] = static_cast<uint64_t>(hi);
    r.w[3] = static_cast<uint64_t>((hi >> 64) + (p11 >> 64));
    return r;
  }
};

// ============================================================================
// RV64M / FPU Encodings (from rtl/common/mosaic_pkg.sv)
// ============================================================================
constexpr uint8_t MD_MUL    = 0;
constexpr uint8_t MD_MULH   = 1;
constexpr uint8_t MD_MULHSU = 2;
constexpr uint8_t MD_MULHU  = 3;
constexpr uint8_t MD_DIV    = 4;
constexpr uint8_t MD_DIVU   = 5;
constexpr uint8_t MD_REM    = 6;
constexpr uint8_t MD_REMU   = 7;

constexpr uint8_t FP_ADD        = 0;
constexpr uint8_t FP_SUB        = 1;
constexpr uint8_t FP_MUL        = 2;
constexpr uint8_t FP_DIV        = 3;
constexpr uint8_t FP_SQRT       = 4;
constexpr uint8_t FP_SGNJ       = 5;
constexpr uint8_t FP_SGNJN      = 6;
constexpr uint8_t FP_SGNJX      = 7;
constexpr uint8_t FP_MIN        = 8;
constexpr uint8_t FP_MAX        = 9;
constexpr uint8_t FP_CMP_EQ     = 10;
constexpr uint8_t FP_CMP_LT     = 11;
constexpr uint8_t FP_CMP_LE     = 12;
constexpr uint8_t FP_CLASS      = 13;
constexpr uint8_t FP_MV_X       = 14;
constexpr uint8_t FP_MV_W       = 15;
constexpr uint8_t FP_CVT_FI     = 16;
constexpr uint8_t FP_CVT_IF     = 17;
constexpr uint8_t FP_MINM       = 27;
constexpr uint8_t FP_MAXM       = 28;
constexpr uint8_t FP_ROUND      = 29;
constexpr uint8_t FP_ROUNDNX    = 30;
constexpr uint8_t FP_CMP_LEQ    = 32;
constexpr uint8_t FP_CMP_LTQ    = 33;
constexpr uint8_t FP_MADD       = 34;
constexpr uint8_t FP_MSUB       = 35;
constexpr uint8_t FP_NMADD      = 36;
constexpr uint8_t FP_NMSUB      = 37;

constexpr uint8_t RM_RNE = 0;
constexpr uint8_t RM_RTZ = 1;
constexpr uint8_t RM_RDN = 2;
constexpr uint8_t RM_RUP = 3;
constexpr uint8_t RM_RMM = 4;

constexpr uint8_t FLG_NV = 0x10;
constexpr uint8_t FLG_DZ = 0x08;
constexpr uint8_t FLG_OF = 0x04;
constexpr uint8_t FLG_UF = 0x02;
constexpr uint8_t FLG_NX = 0x01;

constexpr uint8_t FMT_D    = 0;
constexpr uint8_t FMT_S    = 1;
constexpr uint8_t FMT_H    = 2;
constexpr uint8_t FMT_BF16 = 3;
constexpr uint8_t FMT_FP80 = 4;

// Canonical NaN encodings matching rtl/core/fpu_vpu/mosaic_fpu_numeric.svh
constexpr uint64_t CANON_NAN_D    = 0x7FF8000000000000ULL;
constexpr uint64_t CANON_NAN_S    = 0x000000007FC00000ULL;
constexpr uint64_t CANON_NAN_H    = 0x0000000000007E00ULL;
constexpr uint64_t CANON_NAN_BF16 = 0x0000000000007FC0ULL;
constexpr uint16_t CANON_NAN_E_HI = 0xFFFFu;
constexpr uint64_t CANON_NAN_E_LO = 0xC000000000000000ULL;

struct FpVal {
  uint64_t lo = 0;
  uint16_t hi16 = 0;
  uint8_t  flags = 0;
  uint8_t  cc = 0;
};

struct Unp {
  bool     sign = false;
  int32_t  exp = 0;       // unbiased exponent; mant64 has leading 1 at bit 63
  uint64_t mant = 0;      // normalized 64-bit significand (bit 63 == 1 for finite non-zero)
  bool     is_zero = false;
  bool     is_sub = false;
  bool     is_pseudo_den = false;
  bool     is_unnormal = false;
  bool     is_inf = false;
  bool     is_nan = false;
  bool     is_snan = false;
};

uint64_t CanonNanLo(uint8_t fmt) {
  switch (fmt) {
    case FMT_FP80: return CANON_NAN_E_LO;
    case FMT_D:    return CANON_NAN_D;
    case FMT_S:    return CANON_NAN_S;
    case FMT_H:    return CANON_NAN_H;
    default:       return CANON_NAN_BF16;
  }
}
uint16_t CanonNanHi(uint8_t fmt) { return (fmt == FMT_FP80) ? CANON_NAN_E_HI : 0; }

uint64_t ZeroLo(bool sign, uint8_t fmt) {
  switch (fmt) {
    case FMT_FP80: return 0ULL;
    case FMT_D:    return sign ? (1ULL << 63) : 0ULL;
    case FMT_S:    return sign ? (1ULL << 31) : 0ULL;
    default:       return sign ? (1ULL << 15) : 0ULL;
  }
}
uint16_t ZeroHi(bool sign, uint8_t fmt) {
  return (fmt == FMT_FP80) ? (sign ? 0x8000u : 0x0000u) : 0u;
}

uint64_t InfLo(bool sign, uint8_t fmt) {
  switch (fmt) {
    case FMT_FP80: return 0x8000000000000000ULL;
    case FMT_D:    return (sign ? (1ULL << 63) : 0ULL) | 0x7FF0000000000000ULL;
    case FMT_S:    return (sign ? (1ULL << 31) : 0ULL) | 0x7F800000ULL;
    case FMT_H:    return (sign ? (1ULL << 15) : 0ULL) | 0x7C00ULL;
    default:       return (sign ? (1ULL << 15) : 0ULL) | 0x7F80ULL;
  }
}
uint16_t InfHi(bool sign, uint8_t fmt) {
  return (fmt == FMT_FP80) ? (sign ? 0xFFFFu : 0x7FFFu) : 0u;
}

uint64_t MaxFiniteLo(bool sign, uint8_t fmt, uint8_t pc) {
  switch (fmt) {
    case FMT_FP80:
      if (pc == 0) return 0xFFFFFF0000000000ULL;
      if (pc == 2) return 0xFFFFFFFFFFFFF800ULL;
      return 0xFFFFFFFFFFFFFFFFULL;
    case FMT_D:    return (sign ? (1ULL << 63) : 0ULL) | 0x7FEFFFFFFFFFFFFFULL;
    case FMT_S:    return (sign ? (1ULL << 31) : 0ULL) | 0x7F7FFFFFULL;
    case FMT_H:    return (sign ? (1ULL << 15) : 0ULL) | 0x7BFFULL;
    default:       return (sign ? (1ULL << 15) : 0ULL) | 0x7F7FULL;
  }
}
uint16_t MaxFiniteHi(bool sign, uint8_t fmt) {
  return (fmt == FMT_FP80) ? (sign ? 0xFFFEu : 0x7FFEu) : 0u;
}

Unp UnpackAny(uint64_t lo, uint16_t hi16, uint8_t fmt) {
  Unp u;
  if (fmt == FMT_FP80) {
    u.sign = ((hi16 >> 15) & 1u) != 0;
    uint16_t exp15 = hi16 & 0x7FFFu;
    bool j = (lo >> 63) != 0;
    uint64_t frac63 = lo & 0x7FFFFFFFFFFFFFFFULL;
    if (exp15 == 0) {
      if (!j && frac63 == 0) {
        u.is_zero = true;
        u.exp = -20000;
      } else if (!j) {
        u.is_sub = true;
        int lz = __builtin_clzll(frac63); // 1..63
        u.mant = frac63 << lz;            // bit 63 = 1
        u.exp = -16382 - lz;
      } else {
        u.is_pseudo_den = true;
        u.mant = lo;
        u.exp = -16382;
      }
    } else if (!j) {
      // Unnormal / Pseudo-Inf / Pseudo-NaN -> unsupported -> NV + indefinite QNaN
      u.is_unnormal = true;
      u.is_nan = true;
      u.is_snan = true;
      u.mant = lo;
    } else if (exp15 == 0x7FFFu) {
      if (frac63 == 0) {
        u.is_inf = true;
      } else {
        u.is_nan = true;
        u.is_snan = ((lo >> 62) & 1ULL) == 0;
      }
      u.mant = lo;
    } else {
      u.mant = lo;
      u.exp = static_cast<int32_t>(exp15) - 16383;
    }
    return u;
  }

  uint32_t exp_raw = 0, exp_max = 0;
  int32_t bias = 0;
  uint64_t frac63 = 0; // left-aligned into bits [62:0]
  if (fmt == FMT_D) {
    u.sign = (lo >> 63) != 0;
    exp_raw = static_cast<uint32_t>((lo >> 52) & 0x7FFu);
    exp_max = 0x7FFu;
    bias = 1023;
    frac63 = (lo & 0x000FFFFFFFFFFFFFULL) << 11;
  } else if (fmt == FMT_S) {
    u.sign = ((lo >> 31) & 1ULL) != 0;
    exp_raw = static_cast<uint32_t>((lo >> 23) & 0xFFu);
    exp_max = 0xFFu;
    bias = 127;
    frac63 = (lo & 0x007FFFFFULL) << 40;
  } else if (fmt == FMT_H) {
    u.sign = ((lo >> 15) & 1ULL) != 0;
    exp_raw = static_cast<uint32_t>((lo >> 10) & 0x1Fu);
    exp_max = 0x1Fu;
    bias = 15;
    frac63 = (lo & 0x3FFULL) << 53;
  } else { // BF16
    u.sign = ((lo >> 15) & 1ULL) != 0;
    exp_raw = static_cast<uint32_t>((lo >> 7) & 0xFFu);
    exp_max = 0xFFu;
    bias = 127;
    frac63 = (lo & 0x7FULL) << 56;
  }

  if (exp_raw == 0) {
    if (frac63 == 0) {
      u.is_zero = true;
      u.exp = -4096;
    } else {
      u.is_sub = true;
      int lz = __builtin_clzll(frac63);
      u.mant = frac63 << lz;
      u.exp = (1 - bias) - lz;
    }
  } else if (exp_raw == exp_max) {
    if (frac63 == 0) {
      u.is_inf = true;
    } else {
      u.is_nan = true;
      u.is_snan = ((frac63 >> 62) & 1ULL) == 0;
    }
    u.mant = frac63;
  } else {
    u.mant = (1ULL << 63) | frac63;
    u.exp = static_cast<int32_t>(exp_raw) - bias;
  }
  return u;
}

// Pure-integer exact IEEE-754 rounder (after-rounding tininess).
// Input represents value = (-1)^sign * 2^exp * (sig_top / 2^63 + sticky_below),
// where sig_top has its leading 1 at bit 63 (or sig_hi/sig_lo for >64b).
// Specifically: takes exact (U256 mag, int32_t lsb_exp, bool sticky_below) where
// value = (mag + eps*sticky_below) * 2^lsb_exp, mag != 0.
FpVal RoundPackExact(bool sign, const U256& mag, int32_t lsb_exp, bool sticky_below,
                     uint8_t fmt, uint8_t pc, uint8_t rm, bool set_fp80_cc) {
  FpVal r;
  int msb = mag.Msb();
  if (msb < 0) {
    r.lo = ZeroLo(sign, fmt);
    r.hi16 = ZeroHi(sign, fmt);
    return r;
  }
  int32_t exp = lsb_exp + msb; // value in [2^exp, 2^(exp+1))

  int prec = 64;
  int32_t emin = -16382;
  int32_t emax = 16383;
  int32_t bias = 16383;
  if (fmt == FMT_FP80) {
    if (pc == 0)      prec = 24;
    else if (pc == 2) prec = 53;
    else              prec = 64;
    emin = -16382;
    emax = 16383;
    bias = 16383;
  } else if (fmt == FMT_D) {
    prec = 53; emin = -1022; emax = 1023; bias = 1023;
  } else if (fmt == FMT_S) {
    prec = 24; emin = -126;  emax = 127;  bias = 127;
  } else if (fmt == FMT_H) {
    prec = 11; emin = -14;   emax = 15;   bias = 15;
  } else {
    prec = 8;  emin = -126;  emax = 127;  bias = 127;
  }

  // Target LSB exponent for significand of width `prec`:
  // Normal: exp - (prec - 1). Subnormal: emin - (prec - 1).
  int32_t eff_exp = (exp < emin) ? emin : exp;
  int32_t target_lsb = eff_exp - (prec - 1);
  int32_t shift = target_lsb - lsb_exp; // shift right if >0, left if <0

  u128 q = 0;
  bool g = false, st = sticky_below;
  if (shift <= 0) {
    // Exact shift left (no bits lost)
    U256 sh = U256::Shl(mag, -shift);
    q = static_cast<u128>(sh.w[0]) | (static_cast<u128>(sh.w[1]) << 64);
    g = false;
  } else {
    bool lost = false;
    U256 sh = U256::ShrSticky(mag, shift, &lost);
    q = static_cast<u128>(sh.w[0]) | (static_cast<u128>(sh.w[1]) << 64);
    g = mag.Bit(shift - 1);
    bool below_g = false;
    if (shift >= 2) {
      U256::ShrSticky(mag, shift - 1, &below_g);
    }
    st = st || below_g;
  }

  bool inexact = g || st;
  bool inc = false;
  switch (rm) {
    case RM_RNE: inc = g && (st || ((q & 1u) != 0)); break;
    case RM_RTZ: inc = false; break;
    case RM_RDN: inc = sign && inexact; break;
    case RM_RUP: inc = !sign && inexact; break;
    case RM_RMM: inc = g; break;
    default:     inc = g && (st || ((q & 1u) != 0)); break;
  }

  u128 q_rnd = q + (inc ? 1u : 0u);
  int32_t exp_field = 0;
  bool carry = (q_rnd >= (static_cast<u128>(1) << prec));
  bool hidden = ((q_rnd >> (prec - 1)) & 1u) != 0;

  if (exp < emin) {
    if (carry)       exp_field = 2;
    else if (hidden) exp_field = 1;
    else             exp_field = 0;
  } else {
    int32_t base = exp - emin; // >= 0
    if (carry)       exp_field = base + 2;
    else             exp_field = base + 1;
  }

  int32_t max_field = emax + bias + 1;
  if (exp_field >= max_field) {
    r.flags = FLG_OF | FLG_NX;
    bool to_max = (rm == RM_RTZ) || (rm == RM_RUP && sign) || (rm == RM_RDN && !sign);
    if (to_max) {
      r.lo = MaxFiniteLo(sign, fmt, pc);
      r.hi16 = MaxFiniteHi(sign, fmt);
      r.cc = 0;
    } else {
      r.lo = InfLo(sign, fmt);
      r.hi16 = InfHi(sign, fmt);
      r.cc = set_fp80_cc ? 0x2u : 0u;
    }
    return r;
  }

  if (inexact) r.flags |= FLG_NX;
  // Intel x87 FP80 detects underflow tininess before rounding (SDM Vol. 1 4.9.1.5);
  // RISC-V FP64/32/16/BF16 detect tininess strictly after rounding.
  if (((fmt == FMT_FP80) ? (exp < emin) : (exp_field == 0)) && inexact) r.flags |= FLG_UF;
  if (set_fp80_cc && inc) r.cc = 0x2u; // C1

  if (carry) q_rnd >>= 1;
  uint64_t q64 = static_cast<uint64_t>(q_rnd);

  if (fmt == FMT_FP80) {
    r.hi16 = static_cast<uint16_t>((sign ? 0x8000u : 0u) | (exp_field & 0x7FFFu));
    r.lo = q64 << (64 - prec);
  } else if (fmt == FMT_D) {
    r.lo = (sign ? (1ULL << 63) : 0ULL) |
           (static_cast<uint64_t>(exp_field & 0x7FF) << 52) |
           (q64 & 0x000FFFFFFFFFFFFFULL);
  } else if (fmt == FMT_S) {
    r.lo = (sign ? (1ULL << 31) : 0ULL) |
           (static_cast<uint64_t>(exp_field & 0xFF) << 23) |
           (q64 & 0x007FFFFFULL);
  } else if (fmt == FMT_H) {
    r.lo = (sign ? (1ULL << 15) : 0ULL) |
           (static_cast<uint64_t>(exp_field & 0x1F) << 10) |
           (q64 & 0x3FFULL);
  } else {
    r.lo = (sign ? (1ULL << 15) : 0ULL) |
           (static_cast<uint64_t>(exp_field & 0xFF) << 7) |
           (q64 & 0x7FULL);
  }
  return r;
}

FpVal RefFma(uint64_t a_lo, uint16_t a_hi, uint64_t b_lo, uint16_t b_hi,
             uint64_t c_lo, uint16_t c_hi, uint8_t fmt, uint8_t pc, uint8_t rm,
             bool neg_p, bool neg_c, bool is_addsub, bool is_mul) {
  Unp ua = UnpackAny(a_lo, a_hi, fmt);
  Unp ub, uc;
  if (is_addsub) {
    ub.sign = false;
    ub.exp = 0;
    ub.mant = 1ULL << 63; // exact +1.0
    uc = UnpackAny(b_lo, b_hi, fmt);
  } else {
    ub = UnpackAny(b_lo, b_hi, fmt);
    uc = is_mul ? Unp{} : UnpackAny(c_lo, c_hi, fmt);
  }
  bool p_sign = ua.sign ^ ub.sign ^ neg_p;
  bool c_sign = is_mul ? p_sign : (uc.sign ^ neg_c);

  FpVal r;
  if ((ua.is_inf && ub.is_zero) || (ua.is_zero && ub.is_inf)) {
    r.flags = FLG_NV;
    r.lo = CanonNanLo(fmt);
    r.hi16 = CanonNanHi(fmt);
    return r;
  }
  if (ua.is_nan || ub.is_nan || (!is_mul && uc.is_nan)) {
    if (ua.is_snan || ub.is_snan || (!is_mul && uc.is_snan)) r.flags = FLG_NV;
    r.lo = CanonNanLo(fmt);
    r.hi16 = CanonNanHi(fmt);
    return r;
  }
  if (ua.is_inf || ub.is_inf) {
    if (!is_mul && uc.is_inf && (c_sign != p_sign)) {
      r.flags = FLG_NV;
      r.lo = CanonNanLo(fmt);
      r.hi16 = CanonNanHi(fmt);
    } else {
      r.lo = InfLo(p_sign, fmt);
      r.hi16 = InfHi(p_sign, fmt);
    }
    return r;
  }
  if (!is_mul && uc.is_inf) {
    r.lo = InfLo(c_sign, fmt);
    r.hi16 = InfHi(c_sign, fmt);
    return r;
  }
  if (ua.is_zero || ub.is_zero) {
    if (is_mul || uc.is_zero) {
      bool zs = (p_sign == c_sign) ? p_sign : (rm == RM_RDN);
      r.lo = ZeroLo(zs, fmt);
      r.hi16 = ZeroHi(zs, fmt);
      return r;
    }
    // Finite addend c: round to target fmt/pc (for FP80 applies FCW.PC & pseudo-denormal norm)
    return RoundPackExact(c_sign, U256::FromU64(uc.mant), uc.exp - 63, false,
                          fmt, pc, rm, fmt == FMT_FP80);
  }

  // Exact product P = ua.mant * ub.mant * 2^(ua.exp + ub.exp - 126)
  u128 prod = static_cast<u128>(ua.mant) * static_cast<u128>(ub.mant);
  int32_t p_lsb = ua.exp + ub.exp - 126;

  if (is_mul || uc.is_zero) {
    return RoundPackExact(p_sign, U256::FromU128(prod), p_lsb, false,
                          fmt, pc, rm, fmt == FMT_FP80);
  }

  // Exact addend C = uc.mant * 2^(uc.exp - 63)
  int32_t p_msb = (prod >> 127) ? (ua.exp + ub.exp + 1) : (ua.exp + ub.exp);
  int32_t c_msb = uc.exp;
  int32_t top_exp = std::max(p_msb, c_msb);
  // Align both operands at bit 240 for top_exp -> lsb_exp = top_exp - 240.
  // Any bits below lsb_exp fold into sticky!
  int32_t base_lsb = top_exp - 240;

  auto align_to_base = [&](const U256& val, int32_t val_lsb, bool* st) -> U256 {
    int32_t d = val_lsb - base_lsb;
    if (d >= 0) {
      *st = false;
      return U256::Shl(val, d);
    }
    return U256::ShrSticky(val, -d, st);
  };

  bool st_p = false, st_c = false;
  U256 vp = align_to_base(U256::FromU128(prod), p_lsb, &st_p);
  U256 vc = align_to_base(U256::FromU64(uc.mant), uc.exp - 63, &st_c);

  if (p_sign == c_sign) {
    U256 sum = U256::Add(vp, vc);
    return RoundPackExact(p_sign, sum, base_lsb, st_p || st_c,
                          fmt, pc, rm, fmt == FMT_FP80);
  }

  int cmp = U256::Cmp(vp, vc);
  if (cmp == 0 && st_p == st_c) {
    bool zs = (rm == RM_RDN);
    r.lo = ZeroLo(zs, fmt);
    r.hi16 = ZeroHi(zs, fmt);
    return r;
  }
  bool p_bigger = (cmp > 0) || (cmp == 0 && st_p && !st_c);
  U256 big = p_bigger ? vp : vc;
  U256 sml = p_bigger ? vc : vp;
  bool big_st = p_bigger ? st_p : st_c;
  bool sml_st = p_bigger ? st_c : st_p;
  bool res_sign = p_bigger ? p_sign : c_sign;

  // Compute exact (big + big_st*eps) - (sml + sml_st*eps):
  U256 diff = U256::Sub(big, sml);
  bool res_st = false;
  if (sml_st && !big_st) {
    diff = U256::Sub(diff, U256::FromU64(1));
    res_st = true; // borrowed 1 ULP, remainder (1 - eps) > 0
  } else {
    res_st = big_st;
  }
  return RoundPackExact(res_sign, diff, base_lsb, res_st,
                        fmt, pc, rm, fmt == FMT_FP80);
}

FpVal RefDiv(uint64_t a_lo, uint16_t a_hi, uint64_t b_lo, uint16_t b_hi,
             uint8_t fmt, uint8_t pc, uint8_t rm) {
  Unp ua = UnpackAny(a_lo, a_hi, fmt);
  Unp ub = UnpackAny(b_lo, b_hi, fmt);
  bool sres = ua.sign ^ ub.sign;
  FpVal r;
  if (ua.is_nan || ub.is_nan) {
    if (ua.is_snan || ub.is_snan) r.flags = FLG_NV;
    r.lo = CanonNanLo(fmt);
    r.hi16 = CanonNanHi(fmt);
    return r;
  }
  if ((ua.is_inf && ub.is_inf) || (ua.is_zero && ub.is_zero)) {
    r.flags = FLG_NV;
    r.lo = CanonNanLo(fmt);
    r.hi16 = CanonNanHi(fmt);
    return r;
  }
  if (ua.is_inf) { r.lo = InfLo(sres, fmt); r.hi16 = InfHi(sres, fmt); return r; }
  if (ub.is_inf) { r.lo = ZeroLo(sres, fmt); r.hi16 = ZeroHi(sres, fmt); return r; }
  if (ub.is_zero) {
    r.flags = FLG_DZ;
    r.lo = InfLo(sres, fmt);
    r.hi16 = InfHi(sres, fmt);
    return r;
  }
  if (ua.is_zero) { r.lo = ZeroLo(sres, fmt); r.hi16 = ZeroHi(sres, fmt); return r; }

  // Produce 68 quotient bits: integer bit + 67 fractional bits
  u128 rem = ua.mant;
  u128 div = ub.mant;
  u128 q = 0;
  for (int i = 0; i < 68; ++i) {
    q <<= 1;
    if (rem >= div) {
      rem -= div;
      q |= 1u;
    }
    rem <<= 1;
  }
  int32_t lsb_exp = (ua.exp - ub.exp) - 67;
  return RoundPackExact(sres, U256::FromU128(q), lsb_exp, rem != 0,
                        fmt, pc, rm, fmt == FMT_FP80);
}

FpVal RefSqrt(uint64_t a_lo, uint16_t a_hi, uint8_t fmt, uint8_t pc, uint8_t rm) {
  Unp ua = UnpackAny(a_lo, a_hi, fmt);
  FpVal r;
  if (ua.is_nan) {
    if (ua.is_snan) r.flags = FLG_NV;
    r.lo = CanonNanLo(fmt);
    r.hi16 = CanonNanHi(fmt);
    return r;
  }
  if (ua.is_inf) {
    if (ua.sign) {
      r.flags = FLG_NV;
      r.lo = CanonNanLo(fmt);
      r.hi16 = CanonNanHi(fmt);
    } else {
      r.lo = InfLo(false, fmt);
      r.hi16 = InfHi(false, fmt);
    }
    return r;
  }
  if (ua.is_zero) {
    r.lo = ZeroLo(ua.sign, fmt);
    r.hi16 = ZeroHi(ua.sign, fmt);
    return r;
  }
  if (ua.sign) {
    r.flags = FLG_NV;
    r.lo = CanonNanLo(fmt);
    r.hi16 = CanonNanHi(fmt);
    return r;
  }

  // Value = ua.mant * 2^(ua.exp - 63).
  // Scale so scaled_exp is even and root has 67 bits (bit 66 = 1).
  // Specifically: value = rad * 2^(2*k) where rad in [2^132, 2^134):
  // If (ua.exp & 1) == 0: value = (ua.mant * 2^69) * 2^(ua.exp - 132) -> k = ua.exp/2 - 66
  // If (ua.exp & 1) != 0: value = (ua.mant * 2^70) * 2^(ua.exp - 133) -> k = (ua.exp-1)/2 - 66
  bool odd = (ua.exp & 1) != 0;
  U256 rad = U256::Shl(U256::FromU64(ua.mant), odd ? 70 : 69);
  int32_t k = (odd ? (ua.exp - 1) : ua.exp) / 2 - 66;

  // Binary digit-by-digit integer sqrt of U256 -> u128 q (67 bits)
  u128 q = 0;
  for (int b = 66; b >= 0; --b) {
    u128 cand = q | (static_cast<u128>(1) << b);
    U256 sq = U256::Mul128x128(cand, cand);
    if (U256::Cmp(sq, rad) <= 0) q = cand;
  }
  U256 sq = U256::Mul128x128(q, q);
  bool rem_nz = (U256::Cmp(sq, rad) != 0);
  return RoundPackExact(false, U256::FromU128(q), k, rem_nz,
                        fmt, pc, rm, fmt == FMT_FP80);
}

FpVal RefCvtFF(uint64_t a_lo, uint16_t a_hi, uint8_t src_fmt, uint8_t dst_fmt,
               uint8_t rm, bool set_fp80_cc) {
  Unp ua = UnpackAny(a_lo, a_hi, src_fmt);
  FpVal r;
  if (ua.is_nan) {
    if (ua.is_snan) r.flags = FLG_NV;
    r.lo = CanonNanLo(dst_fmt);
    r.hi16 = CanonNanHi(dst_fmt);
    return r;
  }
  if (ua.is_inf) {
    r.lo = InfLo(ua.sign, dst_fmt);
    r.hi16 = InfHi(ua.sign, dst_fmt);
    return r;
  }
  if (ua.is_zero) {
    r.lo = ZeroLo(ua.sign, dst_fmt);
    r.hi16 = ZeroHi(ua.sign, dst_fmt);
    return r;
  }
  return RoundPackExact(ua.sign, U256::FromU64(ua.mant), ua.exp - 63, false,
                        dst_fmt, 3, rm, set_fp80_cc);
}

FpVal RefCvtIF(uint64_t a_raw, uint8_t dst_fmt, uint8_t rm,
               bool iw, bool is_signed, bool is_i16, bool set_fp80_cc) {
  uint64_t src = 0;
  if (is_i16) {
    src = is_signed ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(a_raw)))
                    : (a_raw & 0xFFFFULL);
  } else if (iw) {
    src = a_raw;
  } else {
    src = is_signed ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(a_raw)))
                    : (a_raw & 0xFFFFFFFFULL);
  }
  bool sign = is_signed && ((src >> 63) != 0);
  uint64_t mag = sign ? (~src + 1ULL) : src;
  FpVal r;
  if (mag == 0) {
    r.lo = ZeroLo(false, dst_fmt);
    r.hi16 = ZeroHi(false, dst_fmt);
    return r;
  }
  return RoundPackExact(sign, U256::FromU64(mag), 0, false,
                        dst_fmt, 3, rm, set_fp80_cc);
}

FpVal RefCvtFI(uint64_t a_lo, uint16_t a_hi, uint8_t src_fmt, uint8_t rm,
               bool iw, bool is_signed, bool is_i16) {
  Unp ua = UnpackAny(a_lo, a_hi, src_fmt);
  FpVal r;
  uint64_t smax = is_i16 ? 0x7FFFULL : (iw ? 0x7FFFFFFFFFFFFFFFULL : 0x7FFFFFFFULL);
  uint64_t smin = is_i16 ? 0xFFFFFFFFFFFF8000ULL : (iw ? 0x8000000000000000ULL : 0xFFFFFFFF80000000ULL);
  uint64_t umax = is_i16 ? 0xFFFFULL : (iw ? 0xFFFFFFFFFFFFFFFFULL : 0xFFFFFFFFULL);
  u128 neg_lim = is_i16 ? 0x8000u : (iw ? (static_cast<u128>(1) << 63) : 0x80000000u);
  u128 pos_lim = is_i16 ? 0x7FFFu : (iw ? 0x7FFFFFFFFFFFFFFFULL : 0x7FFFFFFFu);

  bool is_fp80 = (src_fmt == FMT_FP80);
  uint64_t s_indef = is_fp80 ? smin : smax;
  if (ua.is_nan) {
    r.flags = FLG_NV;
    r.lo = is_signed ? s_indef : umax;
    return r;
  }
  if (ua.is_inf || ua.exp >= 64) {
    r.flags = FLG_NV;
    r.lo = is_signed ? ((is_fp80 || ua.sign) ? smin : smax) : (ua.sign ? 0ULL : umax);
    return r;
  }
  if (ua.is_zero) {
    r.lo = 0ULL;
    return r;
  }

  int32_t sh = 63 - ua.exp; // >= 0 since exp <= 63
  uint64_t q = 0;
  bool g = false, st = false;
  if (sh == 0) {
    q = ua.mant;
  } else if (sh < 64) {
    q = ua.mant >> sh;
    g = ((ua.mant >> (sh - 1)) & 1ULL) != 0;
    if (sh >= 2) st = (ua.mant & ((1ULL << (sh - 1)) - 1ULL)) != 0;
  } else if (sh == 64) {
    q = 0;
    g = (ua.mant >> 63) != 0;
    st = (ua.mant & 0x7FFFFFFFFFFFFFFFULL) != 0;
  } else {
    q = 0;
    g = false;
    st = (ua.mant != 0);
  }
  bool inexact = g || st;
  bool inc = false;
  switch (rm) {
    case RM_RNE: inc = g && (st || ((q & 1ULL) != 0)); break;
    case RM_RTZ: inc = false; break;
    case RM_RDN: inc = ua.sign && inexact; break;
    case RM_RUP: inc = !ua.sign && inexact; break;
    case RM_RMM: inc = g; break;
    default:     inc = g && (st || ((q & 1ULL) != 0)); break;
  }
  u128 mag = static_cast<u128>(q) + (inc ? 1u : 0u);
  if (!is_signed) {
    if (ua.sign) {
      if (mag != 0) r.flags = FLG_NV;
      else if (inexact) r.flags = FLG_NX;
      r.lo = 0ULL;
    } else if (mag > umax) {
      r.flags = FLG_NV;
      r.lo = umax;
    } else {
      r.lo = static_cast<uint64_t>(mag);
      if (inexact) r.flags = FLG_NX;
    }
  } else {
    if (ua.sign) {
      if (mag > neg_lim) {
        r.flags = FLG_NV;
        r.lo = smin;
      } else {
        uint64_t v = static_cast<uint64_t>(0u - mag);
        if (is_i16)      v = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int16_t>(v)));
        else if (!iw)    v = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(v)));
        r.lo = v;
        if (inexact) r.flags = FLG_NX;
      }
    } else {
      if (mag > pos_lim) {
        r.flags = FLG_NV;
        r.lo = s_indef;
      } else {
        r.lo = static_cast<uint64_t>(mag);
        if (inexact) r.flags = FLG_NX;
      }
    }
  }
  if (src_fmt == FMT_FP80 && (r.flags & FLG_NV) == 0 && inc) r.cc = 0x2u;
  return r;
}

FpVal RefFrndint(uint64_t a_lo, uint16_t a_hi, uint8_t rm) {
  Unp ua = UnpackAny(a_lo, a_hi, FMT_FP80);
  FpVal r;
  if (ua.is_nan) {
    if (ua.is_snan) r.flags = FLG_NV;
    r.lo = CANON_NAN_E_LO;
    r.hi16 = CANON_NAN_E_HI;
    return r;
  }
  if (ua.is_zero) { r.lo = ZeroLo(ua.sign, FMT_FP80); r.hi16 = ZeroHi(ua.sign, FMT_FP80); return r; }
  if (ua.is_inf)  { r.lo = InfLo(ua.sign, FMT_FP80);  r.hi16 = InfHi(ua.sign, FMT_FP80);  return r; }
  if (ua.exp >= 63) {
    r.lo = a_lo;
    r.hi16 = a_hi;
    return r;
  }
  int32_t sh = 63 - ua.exp; // >= 1
  uint64_t q = 0;
  bool g = false, st = false;
  if (sh < 64) {
    q = ua.mant >> sh;
    g = ((ua.mant >> (sh - 1)) & 1ULL) != 0;
    if (sh >= 2) st = (ua.mant & ((1ULL << (sh - 1)) - 1ULL)) != 0;
  } else if (sh == 64) {
    g = (ua.mant >> 63) != 0;
    st = (ua.mant & 0x7FFFFFFFFFFFFFFFULL) != 0;
  } else {
    st = (ua.mant != 0);
  }
  bool inexact = g || st;
  bool inc = false;
  switch (rm) {
    case RM_RNE: inc = g && (st || ((q & 1ULL) != 0)); break;
    case RM_RTZ: inc = false; break;
    case RM_RDN: inc = ua.sign && inexact; break;
    case RM_RUP: inc = !ua.sign && inexact; break;
    case RM_RMM: inc = g; break;
    default:     inc = g && (st || ((q & 1ULL) != 0)); break;
  }
  uint64_t ip = q + (inc ? 1ULL : 0ULL);
  if (ip == 0) {
    r.lo = ZeroLo(ua.sign, FMT_FP80);
    r.hi16 = ZeroHi(ua.sign, FMT_FP80);
    if (inexact) r.flags = FLG_NX;
    return r;
  }
  r = RoundPackExact(ua.sign, U256::FromU64(ip), 0, false, FMT_FP80, 3, rm, true);
  r.flags = inexact ? FLG_NX : 0;
  r.cc = inc ? 0x2u : 0u;
  return r;
}

FpVal RefFscale(uint64_t a_lo, uint16_t a_hi, uint64_t b_lo, uint16_t b_hi,
                bool use_i64, uint8_t rm) {
  Unp ua = UnpackAny(a_lo, a_hi, FMT_FP80);
  FpVal r;
  if (!use_i64) {
    Unp ub = UnpackAny(b_lo, b_hi, FMT_FP80);
    if (ua.is_nan || ub.is_nan) {
      if (ua.is_snan || ub.is_snan) r.flags = FLG_NV;
      r.lo = CANON_NAN_E_LO;
      r.hi16 = CANON_NAN_E_HI;
      return r;
    }
    if (ub.is_inf) {
      if ((ua.is_zero && !ub.sign) || (ua.is_inf && ub.sign)) {
        r.flags = FLG_NV;
        r.lo = CANON_NAN_E_LO;
        r.hi16 = CANON_NAN_E_HI;
      } else if (!ub.sign) {
        r.lo = InfLo(ua.sign, FMT_FP80);
        r.hi16 = InfHi(ua.sign, FMT_FP80);
      } else {
        r.lo = ZeroLo(ua.sign, FMT_FP80);
        r.hi16 = ZeroHi(ua.sign, FMT_FP80);
      }
      return r;
    }
    if (ua.is_inf)  { r.lo = InfLo(ua.sign, FMT_FP80);  r.hi16 = InfHi(ua.sign, FMT_FP80);  return r; }
    if (ua.is_zero) { r.lo = ZeroLo(ua.sign, FMT_FP80); r.hi16 = ZeroHi(ua.sign, FMT_FP80); return r; }
    int32_t k = 0;
    if (ub.is_zero || ub.exp < 0) {
      k = 0;
    } else if (ub.exp >= 16) {
      k = ub.sign ? -65536 : 65536;
    } else {
      uint32_t mag = static_cast<uint32_t>(ub.mant >> (63 - ub.exp));
      k = ub.sign ? -static_cast<int32_t>(mag) : static_cast<int32_t>(mag);
    }
    return RoundPackExact(ua.sign, U256::FromU64(ua.mant), ua.exp + k - 63, false,
                          FMT_FP80, 3, rm, true);
  } else {
    if (ua.is_nan) {
      if (ua.is_snan) r.flags = FLG_NV;
      r.lo = CANON_NAN_E_LO;
      r.hi16 = CANON_NAN_E_HI;
      return r;
    }
    if (ua.is_inf)  { r.lo = InfLo(ua.sign, FMT_FP80);  r.hi16 = InfHi(ua.sign, FMT_FP80);  return r; }
    if (ua.is_zero) { r.lo = ZeroLo(ua.sign, FMT_FP80); r.hi16 = ZeroHi(ua.sign, FMT_FP80); return r; }
    int64_t bs = static_cast<int64_t>(b_lo);
    int32_t k = (bs > 65536) ? 65536 : ((bs < -65536) ? -65536 : static_cast<int32_t>(bs));
    return RoundPackExact(ua.sign, U256::FromU64(ua.mant), ua.exp + k - 63, false,
                          FMT_FP80, 3, rm, true);
  }
}

FpVal RefCmpFp80(uint64_t a_lo, uint16_t a_hi, uint64_t b_lo, uint16_t b_hi, uint8_t op) {
  Unp ua = UnpackAny(a_lo, a_hi, FMT_FP80);
  Unp ub = UnpackAny(b_lo, b_hi, FMT_FP80);
  FpVal r;
  if (ua.is_nan || ub.is_nan) {
    bool quiet_op = (op == FP_CMP_EQ || op == FP_CMP_LEQ || op == FP_CMP_LTQ);
    r.flags = (!quiet_op || ua.is_snan || ub.is_snan) ? FLG_NV : 0;
    r.lo = 0;
    r.cc = 0xDu; // C3=1, C2=1, C1=0, C0=1
    return r;
  }
  bool eq = false, lt = false;
  if (ua.is_inf || ub.is_inf) {
    eq = ua.is_inf && ub.is_inf && (ua.sign == ub.sign);
    if (ua.is_inf && ub.is_inf) lt = ua.sign && !ub.sign;
    else if (ua.is_inf)         lt = ua.sign;
    else                        lt = !ub.sign;
  } else if (ua.is_zero && ub.is_zero) {
    eq = true;
    lt = false;
  } else if (ua.sign != ub.sign) {
    lt = ua.sign;
  } else {
    bool mag_lt = (ua.exp < ub.exp) || (ua.exp == ub.exp && ua.mant < ub.mant);
    bool mag_gt = (ua.exp > ub.exp) || (ua.exp == ub.exp && ua.mant > ub.mant);
    eq = (ua.exp == ub.exp) && (ua.mant == ub.mant);
    lt = ua.sign ? mag_gt : mag_lt;
  }
  if (op == FP_CMP_EQ) r.lo = eq ? 1ULL : 0ULL;
  else if (op == FP_CMP_LT || op == FP_CMP_LTQ) r.lo = lt ? 1ULL : 0ULL;
  else r.lo = (lt || eq) ? 1ULL : 0ULL;
  r.cc = eq ? 0x8u : (lt ? 0x1u : 0x0u);
  return r;
}

uint64_t RefMulDiv(uint8_t op, bool w, uint64_t a, uint64_t b) {
  if (w) {
    int32_t sa = static_cast<int32_t>(static_cast<uint32_t>(a));
    int32_t sb = static_cast<int32_t>(static_cast<uint32_t>(b));
    uint32_t ua = static_cast<uint32_t>(a);
    uint32_t ub = static_cast<uint32_t>(b);
    int32_t r = 0;
    switch (op) {
      case MD_MUL:  r = static_cast<int32_t>(ua * ub); break;
      case MD_DIV:  r = (ub == 0) ? -1 : ((sa == INT32_MIN && sb == -1) ? INT32_MIN : (sa / sb)); break;
      case MD_DIVU: r = (ub == 0) ? static_cast<int32_t>(0xFFFFFFFFu) : static_cast<int32_t>(ua / ub); break;
      case MD_REM:  r = (ub == 0) ? sa : ((sa == INT32_MIN && sb == -1) ? 0 : (sa % sb)); break;
      case MD_REMU: r = (ub == 0) ? static_cast<int32_t>(ua) : static_cast<int32_t>(ua % ub); break;
      default:      r = 0; break;
    }
    return static_cast<uint64_t>(static_cast<int64_t>(r));
  }
  switch (op) {
    case MD_MUL:    return a * b;
    case MD_MULH:   return static_cast<uint64_t>(static_cast<u128>(static_cast<i128>(static_cast<int64_t>(a)) * static_cast<i128>(static_cast<int64_t>(b))) >> 64);
    case MD_MULHSU: return static_cast<uint64_t>(static_cast<u128>(static_cast<i128>(static_cast<int64_t>(a)) * static_cast<i128>(static_cast<u128>(b))) >> 64);
    case MD_MULHU:  return static_cast<uint64_t>((static_cast<u128>(a) * static_cast<u128>(b)) >> 64);
    case MD_DIV: {
      int64_t sa = static_cast<int64_t>(a), sb = static_cast<int64_t>(b);
      if (b == 0) return ~0ULL;
      if (sa == INT64_MIN && sb == -1) return static_cast<uint64_t>(INT64_MIN);
      return static_cast<uint64_t>(sa / sb);
    }
    case MD_DIVU: return (b == 0) ? ~0ULL : (a / b);
    case MD_REM: {
      int64_t sa = static_cast<int64_t>(a), sb = static_cast<int64_t>(b);
      if (b == 0) return a;
      if (sa == INT64_MIN && sb == -1) return 0ULL;
      return static_cast<uint64_t>(sa % sb);
    }
    case MD_REMU: return (b == 0) ? a : (a % b);
    default:      return 0ULL;
  }
}

void RandExt80(Rng64& rng, uint64_t* lo, uint16_t* hi, bool allow_unnormal = true) {
  uint32_t sel = static_cast<uint32_t>(rng.Next() % 100u);
  uint16_t sign = static_cast<uint16_t>((rng.Next() & 1ULL) << 15);
  if (sel < 5) { // zero
    *hi = sign;
    *lo = 0ULL;
  } else if (sel < 10) { // Inf
    *hi = sign | 0x7FFFu;
    *lo = 0x8000000000000000ULL;
  } else if (sel < 14) { // QNaN / SNaN
    *hi = sign | 0x7FFFu;
    bool q = (rng.Next() & 1ULL) != 0;
    uint64_t payload = (rng.Next() & 0x3FFFFFFFFFFFFFFFULL) | 1ULL;
    *lo = (1ULL << 63) | (q ? (1ULL << 62) : 0ULL) | payload;
  } else if (sel < 20 && allow_unnormal) { // Unnormal / Pseudo-Inf / Pseudo-NaN
    uint16_t e = static_cast<uint16_t>((rng.Next() % 0x7FFFu) + 1u);
    if ((rng.Next() & 3ULL) == 0) e = 0x7FFFu;
    *hi = sign | e;
    *lo = ((rng.Next() & 3ULL) == 0) ? 0ULL : (rng.Next() & 0x7FFFFFFFFFFFFFFFULL);
  } else if (sel < 28) { // Subnormal
    *hi = sign;
    uint64_t f = rng.Next() & 0x7FFFFFFFFFFFFFFFULL;
    if ((rng.Next() & 3ULL) == 0) f = 1ULL << (rng.Next() % 63u);
    if (f == 0) f = 1ULL;
    *lo = f;
  } else if (sel < 34) { // Pseudo-denormal (exp==0, J==1)
    *hi = sign;
    *lo = (1ULL << 63) | (rng.Next() & 0x7FFFFFFFFFFFFFFFULL);
  } else if (sel < 50) { // Extreme / near-overflow / near-underflow exponents
    int mode = static_cast<int>(rng.Next() & 3ULL);
    uint16_t e = 1;
    if (mode == 0) e = static_cast<uint16_t>(1 + (rng.Next() % 8u));
    else if (mode == 1) e = static_cast<uint16_t>(0x7FFEu - (rng.Next() % 8u));
    else if (mode == 2) e = static_cast<uint16_t>(16383 - 70 + (rng.Next() % 140u));
    else e = static_cast<uint16_t>(16383 + static_cast<int>(rng.Next() % 200u) - 100);
    *hi = sign | e;
    uint64_t m = (1ULL << 63) | rng.Next();
    if ((rng.Next() & 3ULL) == 0) m = 0xFFFFFFFFFFFFFFFFULL;
    else if ((rng.Next() & 3ULL) == 1) m = 0x8000000000000000ULL;
    *lo = m;
  } else { // Mid-range normals (for cancellation, rounding ties, FMA overlap)
    int32_t e = 16383 + static_cast<int32_t>(rng.Next() % 180u) - 90;
    *hi = sign | static_cast<uint16_t>(e);
    uint64_t m = (1ULL << 63) | rng.Next();
    if ((rng.Next() & 7ULL) == 0) {
      // Craft rounding ties at 24b, 53b, or 64b boundaries
      int k = static_cast<int>(rng.Next() % 3u);
      if (k == 0) m = (m & 0xFFFFFF0000000000ULL) | (1ULL << 39);
      else if (k == 1) m = (m & 0xFFFFFFFFFFFFF800ULL) | (1ULL << 10);
      else m = (m & 0xFFFFFFFFFFFFFFFCULL) | 2ULL;
    }
    *lo = m;
  }
}

#if defined(TB_P3A_FPU_MODE)

#ifndef TB_PIPE_FMA
#define TB_PIPE_FMA 1
#endif
#ifndef TB_FAST_DIV
#define TB_FAST_DIV 1
#endif

struct FpuReq {
  uint8_t  op = FP_ADD;
  bool     fmt_s = false;
  bool     fmt_ext_en = false;
  uint8_t  fmt_ext = 0;
  uint8_t  rm = RM_RNE;
  bool     iw = false;
  bool     is_signed = false;
  uint64_t a = 0;
  uint64_t b = 0;
  uint64_t c = 0;
  uint16_t a_hi = 0;
  uint16_t b_hi = 0;
  uint16_t c_hi = 0;
  bool     fp80_en = false;
  uint8_t  fp80_pc = 3;
  uint8_t  fp80_aux_op = 0;
  bool     fp80_to_narrow = false;
  bool     int_borrow_en = false;
  uint8_t  int_borrow_op = 0;
  uint8_t  rob = 0;
  uint8_t  gen = 0;
  uint8_t  uop = 0;
};

struct FpuHarness {
  std::unique_ptr<Vmosaic_fpu> dut;
  uint64_t cyc = 0;

  FpuHarness() : dut(std::make_unique<Vmosaic_fpu>()) {}

  void ClearReq() {
    dut->req_valid_i          = 0;
    dut->req_op_i             = FP_ADD;
    dut->req_fmt_i            = 0;
    dut->req_fmt_ext_en_i     = 0;
    dut->req_fmt_ext_i        = 0;
    dut->req_rm_i             = RM_RNE;
    dut->req_iw_i             = 0;
    dut->req_is_i             = 0;
    dut->req_a_i              = 0;
    dut->req_b_i              = 0;
    dut->req_c_i              = 0;
    dut->req_rob_index_i      = 0;
    dut->req_rob_gen_i        = 0;
    dut->req_uop_index_i      = 0;
    dut->req_fp80_en_i        = 0;
    dut->req_a_hi16_i         = 0;
    dut->req_b_hi16_i         = 0;
    dut->req_c_hi16_i         = 0;
    dut->req_fp80_pc_i        = 3;
    dut->req_fp80_aux_op_i    = 0;
    dut->req_fp80_to_narrow_i = 0;
    dut->req_int_borrow_en_i  = 0;
    dut->req_int_borrow_op_i  = 0;
  }

  void DriveReq(const FpuReq& q, bool valid) {
    dut->req_valid_i          = valid ? 1 : 0;
    dut->req_op_i             = q.op;
    dut->req_fmt_i            = q.fmt_s ? 1 : 0;
    dut->req_fmt_ext_en_i     = q.fmt_ext_en ? 1 : 0;
    dut->req_fmt_ext_i        = q.fmt_ext;
    dut->req_rm_i             = q.rm;
    dut->req_iw_i             = q.iw ? 1 : 0;
    dut->req_is_i             = q.is_signed ? 1 : 0;
    dut->req_a_i              = q.a;
    dut->req_b_i              = q.b;
    dut->req_c_i              = q.c;
    dut->req_rob_index_i      = q.rob;
    dut->req_rob_gen_i        = q.gen;
    dut->req_uop_index_i      = q.uop;
    dut->req_fp80_en_i        = q.fp80_en ? 1 : 0;
    dut->req_a_hi16_i         = q.a_hi;
    dut->req_b_hi16_i         = q.b_hi;
    dut->req_c_hi16_i         = q.c_hi;
    dut->req_fp80_pc_i        = q.fp80_pc;
    dut->req_fp80_aux_op_i    = q.fp80_aux_op;
    dut->req_fp80_to_narrow_i = q.fp80_to_narrow ? 1 : 0;
    dut->req_int_borrow_en_i  = q.int_borrow_en ? 1 : 0;
    dut->req_int_borrow_op_i  = q.int_borrow_op;
  }

  void Step() {
    dut->clk_i = 0;
    dut->eval();
    dut->clk_i = 1;
    dut->eval();
    ++cyc;
  }

  void Reset() {
    ClearReq();
    dut->rst_i          = 1;
    dut->flush_i        = 0;
    dut->res_ready_i    = 1;
    dut->fast_div_en_i  = TB_FAST_DIV;
    dut->pflush_valid_i = 0;
    dut->pflush_head_i  = 0;
    dut->pflush_keep_i  = 0;
    for (int i = 0; i < 3; ++i) Step();
    dut->rst_i         = 0;
    dut->fast_div_en_i = TB_FAST_DIV;
    dut->res_ready_i   = 1;
    dut->eval();
  }

  FpVal RunOne(const FpuReq& q, uint32_t* lat_out = nullptr) {
    dut->res_ready_i = 1;
    dut->flush_i = 0;
    dut->pflush_valid_i = 0;
    DriveReq(q, true);
    dut->eval();
    int wait = 0;
    while (!dut->req_ready_o && wait < 200) {
      Step();
      ++wait;
    }
    Check(dut->req_ready_o != 0, "FPU req_ready_o timeout");
    uint64_t t_acc = cyc;
    Step();
    ClearReq();
    dut->eval();
    wait = 0;
    while (!dut->res_valid_o && wait < 200) {
      Step();
      ++wait;
    }
    Check(dut->res_valid_o != 0, "FPU res_valid_o timeout");
    FpVal out;
    out.lo    = dut->res_data_o;
    out.hi16  = dut->res_data_hi16_o;
    out.flags = dut->res_fflags_o;
    out.cc    = dut->res_fp80_cc_o;
    if (lat_out) *lat_out = static_cast<uint32_t>(cyc - t_acc);
    Step(); // consume response
    return out;
  }
};

void CheckFpVal(const FpVal& got, const FpVal& exp, const char* tag, bool check_cc = true) {
  bool ok = (got.lo == exp.lo) && (got.hi16 == exp.hi16) && (got.flags == exp.flags) &&
            (!check_cc || (got.cc == exp.cc));
  if (!ok) {
    char buf[256];
    std::snprintf(buf, sizeof(buf),
                  "%s got=(%04x:%016llx fl=%02x cc=%x) exp=(%04x:%016llx fl=%02x cc=%x)",
                  tag, got.hi16, static_cast<unsigned long long>(got.lo), got.flags, got.cc,
                  exp.hi16, static_cast<unsigned long long>(exp.lo), exp.flags, exp.cc);
    Check(false, buf);
  } else {
    ++g_checks;
  }
}

void RunFpuSuite() {
  FpuHarness h;
  h.Reset();
  Rng64 rng;

  // 1. Directed x87 extFloat80 corner cases:
  //    unnormals, pseudo-Inf, pseudo-NaN, pseudo-denormals, subnormals,
  //    FABS/FCHS, FXAM, FCOM/FCOMI/FUCOMIP, FCW.PC=24/53/64, FILD/FIST, FRNDINT, FSCALE.
  {
    struct CornerPair { uint16_t hi; uint64_t lo; const char* name; };
    const CornerPair unnormals[] = {
        {0x0001u, 0x0000000000000000ULL, "unnormal_zero_sig"},
        {0x3FFFu, 0x4000000000000000ULL, "unnormal_exp0_j0"},
        {0xBFFFU, 0x7FFFFFFFFFFFFFFFULL, "unnormal_neg_j0"},
        {0x7FFFu, 0x0000000000000000ULL, "pseudo_inf_pos"},
        {0xFFFFu, 0x0000000000000000ULL, "pseudo_inf_neg"},
        {0x7FFFu, 0x4000000000000001ULL, "pseudo_nan_q"},
        {0x7FFFu, 0x0000000000000001ULL, "pseudo_nan_s"},
    };
    const uint8_t arith_ops[] = {FP_ADD, FP_SUB, FP_MUL, FP_MADD, FP_DIV, FP_SQRT};
    for (const auto& u : unnormals) {
      for (uint8_t op : arith_ops) {
        FpuReq q;
        q.op = op;
        q.fp80_en = true;
        q.a = u.lo; q.a_hi = u.hi;
        q.b = 0x8000000000000000ULL; q.b_hi = 0x3FFFu; // +1.0
        q.c = 0x8000000000000000ULL; q.c_hi = 0x3FFFu;
        FpVal got = h.RunOne(q);
        FpVal exp{CANON_NAN_E_LO, CANON_NAN_E_HI, FLG_NV, 0};
        CheckFpVal(got, exp, u.name);
      }
      // FXAM (FP_CLASS) on unnormal: C3=0,C2=0,C0=0,C1=sign, NV=0, mask=0
      {
        FpuReq q;
        q.op = FP_CLASS;
        q.fp80_en = true;
        q.a = u.lo; q.a_hi = u.hi;
        FpVal got = h.RunOne(q);
        FpVal exp{0ULL, 0u, 0u, static_cast<uint8_t>((u.hi >> 15) ? 0x2u : 0x0u)};
        CheckFpVal(got, exp, "fxam_unnormal");
      }
      // FABS (FP_SGNJ with +0) and FCHS (FP_SGNJN with self): bitwise sign-only, NV=0
      {
        FpuReq q;
        q.op = FP_SGNJ;
        q.fp80_en = true;
        q.a = u.lo; q.a_hi = u.hi;
        q.b = 0; q.b_hi = 0x0000u;
        FpVal got = h.RunOne(q);
        FpVal exp{u.lo, static_cast<uint16_t>(u.hi & 0x7FFFu), 0u, 0u};
        CheckFpVal(got, exp, "fabs_unnormal");
        q.op = FP_SGNJN;
        q.b_hi = u.hi;
        got = h.RunOne(q);
        exp.hi16 = static_cast<uint16_t>(u.hi ^ 0x8000u);
        CheckFpVal(got, exp, "fchs_unnormal");
      }
      // FCOM / FUCOM on unnormal: unordered (CC=1101) + NV=1
      for (uint8_t cmp_op : {FP_CMP_EQ, FP_CMP_LT, FP_CMP_LE, FP_CMP_LTQ, FP_CMP_LEQ}) {
        FpuReq q;
        q.op = cmp_op;
        q.fp80_en = true;
        q.a = u.lo; q.a_hi = u.hi;
        q.b = 0x8000000000000000ULL; q.b_hi = 0x3FFFu;
        FpVal got = h.RunOne(q);
        FpVal exp{0ULL, 0u, FLG_NV, 0xDu};
        CheckFpVal(got, exp, "fcom_unnormal");
      }
    }

    // Pseudo-denormal (exp==0, J==1) + 0.0 -> normalizes to exp==1 with identical sig!
    {
      FpuReq q;
      q.op = FP_ADD;
      q.fp80_en = true;
      q.a = 0x8000000000000123ULL; q.a_hi = 0x0000u;
      q.b = 0ULL; q.b_hi = 0x0000u;
      FpVal got = h.RunOne(q);
      FpVal exp = RefFma(q.a, q.a_hi, q.b, q.b_hi, 0, 0, FMT_FP80, 3, RM_RNE, false, false, true, false);
      CheckFpVal(got, exp, "pseudo_denormal_add0");
    }

    // Dynamic FCW.PC test (24b, 53b, 64b) on 1.0 + 2^-60 and 1.0 + 2^-30
    for (uint8_t pc : {uint8_t{0}, uint8_t{1}, uint8_t{2}, uint8_t{3}}) {
      for (uint8_t rm = 0; rm < 5; ++rm) {
        FpuReq q;
        q.op = FP_ADD;
        q.fp80_en = true;
        q.fp80_pc = pc;
        q.rm = rm;
        q.a = 0x8000000000000000ULL; q.a_hi = 0x3FFFu; // 1.0
        q.b = 0x8000000000000001ULL; q.b_hi = 0x3FBFu; // 2^-64*(1 + ...) -> wait exp=16383-64
        q.b_hi = static_cast<uint16_t>(16383 - 30);
        FpVal got = h.RunOne(q);
        FpVal exp = RefFma(q.a, q.a_hi, q.b, q.b_hi, 0, 0, FMT_FP80, pc, rm, false, false, true, false);
        CheckFpVal(got, exp, "fcw_pc_1p2m30");
        // Verify exact bit-63..0 precision (kills MOSAIC_FPU_MUTANT_FP80_TRUNC53 and PC_IGNORE!)
        q.b_hi = static_cast<uint16_t>(16383 - 60);
        got = h.RunOne(q);
        exp = RefFma(q.a, q.a_hi, q.b, q.b_hi, 0, 0, FMT_FP80, pc, rm, false, false, true, false);
        CheckFpVal(got, exp, "fcw_pc_1p2m60");
      }
    }

    // Directed Red-Team regression vectors:
    // (a) FSCALE |b| in [98306, 131072) positive & negative wrap guard (P0-2)
    {
      const struct { uint16_t ahi; uint64_t alo; uint16_t bhi; uint64_t blo; } fscale_cases[] = {
          {0x3FFFu, 0x8000000000000000ULL, 0x400Fu, 0xEA60000000000000ULL}, // 1.0 * 2^+120000
          {0x3FFFu, 0x8000000000000000ULL, 0x400Fu, 0xE001000000000000ULL}, // 1.0 * 2^+114689
          {0x7FFEu, 0x8000000000000000ULL, 0x400Fu, 0xEA60000000000000ULL}, // 2^16383 * 2^+120000
          {0x0000u, 0x0000000000000001ULL, 0xC00Fu, 0xEA60000000000000ULL}, // 2^-16445 * 2^-120000
          {0x0000u, 0x0000000000000001ULL, 0xC00Fu, 0xFFFF800000000000ULL}, // 2^-16445 * 2^-131071
      };
      for (const auto& fc : fscale_cases) {
        FpuReq q;
        q.fp80_en = true;
        q.fp80_aux_op = 2;
        q.a = fc.alo; q.a_hi = fc.ahi;
        q.b = fc.blo; q.b_hi = fc.bhi;
        q.rm = RM_RNE;
        CheckFpVal(h.RunOne(q), RefFscale(q.a, q.a_hi, q.b, q.b_hi, false, q.rm), "directed_fscale_wrap");
      }
    }
    // (b) Negative fraction -> unsigned 0 preserves NX (P1-1) & x87 FISTP indefinite smin (P1-2)
    {
      for (int kind = 0; kind < 3; ++kind) {
        FpuReq q;
        q.op = FP_CVT_FI;
        q.fp80_en = true;
        q.iw = (kind == 2);
        q.is_signed = false;
        q.fmt_ext_en = (kind == 0);
        q.fmt_ext = (kind == 0) ? FMT_H : 0;
        q.rm = RM_RTZ;
        q.a = 0x8000000000000000ULL; q.a_hi = 0xBFFDu; // -0.25
        FpVal got = h.RunOne(q);
        CheckFpVal(got, RefCvtFI(q.a, q.a_hi, FMT_FP80, q.rm, q.iw, false, q.fmt_ext_en), "directed_neg_uint_nx");
        Check(got.flags == FLG_NX && got.lo == 0ULL, "directed_neg_uint_nx_flags");
      }
      FpuReq q;
      q.op = FP_CVT_FI; q.fp80_en = true; q.iw = true; q.is_signed = true; q.rm = RM_RNE;
      q.a = 0xC000000000000000ULL; q.a_hi = 0xFFFFu; // QNaN -> 0x8000...
      CheckFpVal(h.RunOne(q), FpVal{0x8000000000000000ULL, 0u, FLG_NV, 0u}, "directed_fistp_qnan_smin");
      q.a = 0x8000000000000000ULL; q.a_hi = 0x403Eu; // +2^63 -> 0x8000...
      CheckFpVal(h.RunOne(q), FpVal{0x8000000000000000ULL, 0u, FLG_NV, 0u}, "directed_fistp_ovf_smin");
    }
    // (c) FP80 pre-rounding tininess boundary: 2^-16382 * (1 - 2^-64) rounds to 2^-16382 with UF=1, NX=1 (P2-1)
    {
      FpuReq q;
      q.op = FP_MUL; q.fp80_en = true; q.fp80_pc = 3; q.rm = RM_RNE;
      q.a = 0x8000000000000000ULL; q.a_hi = 0x0001u; // +2^-16382
      q.b = 0xFFFFFFFFFFFFFFFFULL; q.b_hi = 0x3FFEu; // 1 - 2^-64 -> product = 2^-16382 * (1 - 2^-64)
      FpVal got = h.RunOne(q);
      FpVal exp = RefFma(q.a, q.a_hi, q.b, q.b_hi, 0, 0, FMT_FP80, 3, RM_RNE, false, false, false, true);
      CheckFpVal(got, exp, "directed_fp80_preround_uf");
      Check((got.flags & (FLG_UF | FLG_NX)) == (FLG_UF | FLG_NX), "directed_fp80_preround_uf_flag");
    }
    // (d) Simultaneous res_ready_i=1 + req_valid_i=1 + pflush_valid_i=1 duplicate-WB guard (P0-3)
    {
      h.Reset();
      FpuReq q;
      q.op = FP_ADD; q.fp80_en = true; q.rob = 5;
      q.a = 0x8000000000000000ULL; q.a_hi = 0x3FFFu;
      q.b = 0x8000000000000000ULL; q.b_hi = 0x4000u;
      h.dut->res_ready_i = 1;
      h.DriveReq(q, true);
      h.Step();
      h.ClearReq();
      for (int w = 0; w < 16 && !h.dut->res_valid_o; ++w) h.Step();
      Check(h.dut->res_valid_o != 0, "pflush_dupwb_first_res");
      q.rob = 6;
      h.DriveReq(q, true);
      h.dut->pflush_valid_i = 1;
      h.dut->pflush_head_i = 5;
      h.dut->pflush_keep_i = 1;
      h.dut->res_ready_i = 1;
      h.Step();
      h.ClearReq();
      h.dut->pflush_valid_i = 0;
      h.dut->eval();
      Check(h.dut->res_valid_o == 0, "pflush_dupwb_no_phantom");
      Check(h.dut->o_accepted_ctr == 1 && h.dut->o_completed_ctr == 1, "pflush_dupwb_ctrs");
    }
  }

  // 2. Randomized extFloat80 suite (>= 24,000 vectors across ALL ops & RMs & PCs)
  uint64_t fp80_vecs = 0;
  // 2a. FADD / FSUB / FMUL / FMADD / FMSUB / FNMADD / FNMSUB: 14,000 vectors
  {
    const uint8_t ops[] = {FP_ADD, FP_SUB, FP_MUL, FP_MADD, FP_MSUB, FP_NMADD, FP_NMSUB};
    for (int i = 0; i < 14000; ++i) {
      FpuReq q;
      q.op = ops[i % 7];
      q.fp80_en = true;
      q.rm = static_cast<uint8_t>(rng.Next() % 5u);
      q.fp80_pc = static_cast<uint8_t>(rng.Next() & 3u);
      RandExt80(rng, &q.a, &q.a_hi);
      RandExt80(rng, &q.b, &q.b_hi);
      RandExt80(rng, &q.c, &q.c_hi);
      // Inject frequent near-cancellation for add/sub/fma
      if ((i % 9) == 0 && (q.a_hi & 0x7FFFu) != 0 && (q.a_hi & 0x7FFFu) != 0x7FFFu) {
        q.b_hi = q.a_hi ^ 0x8000u;
        q.b = q.a ^ (rng.Next() & 0xFFULL);
      }
      bool neg_p = (q.op == FP_NMADD || q.op == FP_NMSUB);
      bool neg_c = (q.op == FP_SUB || q.op == FP_MSUB || q.op == FP_NMADD);
      bool is_addsub = (q.op == FP_ADD || q.op == FP_SUB);
      bool is_mul = (q.op == FP_MUL);
      FpVal exp = RefFma(q.a, q.a_hi, q.b, q.b_hi, q.c, q.c_hi,
                         FMT_FP80, q.fp80_pc, q.rm, neg_p, neg_c, is_addsub, is_mul);
      FpVal got = h.RunOne(q);
      CheckFpVal(got, exp, "fp80_fma");
      ++fp80_vecs;
    }
  }

  // 2b. FP80 FDIV & FSQRT: 2,000 vectors (1,000 FDIV + 1,000 FSQRT)
  for (int i = 0; i < 1000; ++i) {
    FpuReq q;
    q.op = FP_DIV;
    q.fp80_en = true;
    q.rm = static_cast<uint8_t>(rng.Next() % 5u);
    q.fp80_pc = static_cast<uint8_t>(rng.Next() & 3u);
    RandExt80(rng, &q.a, &q.a_hi);
    RandExt80(rng, &q.b, &q.b_hi);
    FpVal exp = RefDiv(q.a, q.a_hi, q.b, q.b_hi, FMT_FP80, q.fp80_pc, q.rm);
    FpVal got = h.RunOne(q);
    CheckFpVal(got, exp, "fp80_div");
    ++fp80_vecs;
  }
  for (int i = 0; i < 1000; ++i) {
    FpuReq q;
    q.op = FP_SQRT;
    q.fp80_en = true;
    q.rm = static_cast<uint8_t>(rng.Next() % 5u);
    q.fp80_pc = static_cast<uint8_t>(rng.Next() & 3u);
    RandExt80(rng, &q.a, &q.a_hi);
    if ((i % 3) != 0) q.a_hi &= 0x7FFFu; // bias positive so real sqrt runs often
    FpVal exp = RefSqrt(q.a, q.a_hi, FMT_FP80, q.fp80_pc, q.rm);
    FpVal got = h.RunOne(q);
    CheckFpVal(got, exp, "fp80_sqrt");
    ++fp80_vecs;
  }

  // 2c. FRNDINT (1,500), FSCALE FP80 & int64 (1,500), FCVT FP80<->D/S/H/BF16 (2,000),
  //     FILD/FIST INT16/UINT16/INT32/UINT32/INT64/UINT64 (2,000), FCOM/FXAM (1,000)
  for (int i = 0; i < 1500; ++i) {
    FpuReq q;
    q.fp80_en = true;
    q.fp80_aux_op = 1; // FRNDINT
    q.rm = static_cast<uint8_t>(rng.Next() % 5u);
    RandExt80(rng, &q.a, &q.a_hi);
    if ((i % 2) == 0 && (q.a_hi & 0x7FFFu) != 0 && (q.a_hi & 0x7FFFu) != 0x7FFFu) {
      int32_t e = 16383 + static_cast<int32_t>(rng.Next() % 72u) - 6;
      q.a_hi = (q.a_hi & 0x8000u) | static_cast<uint16_t>(e);
    }
    FpVal exp = RefFrndint(q.a, q.a_hi, q.rm);
    FpVal got = h.RunOne(q);
    CheckFpVal(got, exp, "fp80_frndint");
    ++fp80_vecs;
  }
  for (int i = 0; i < 1500; ++i) {
    FpuReq q;
    q.fp80_en = true;
    q.fp80_aux_op = 2; // FSCALE
    q.is_signed = (i & 1) != 0; // 0 = FP80 b, 1 = int64 b
    q.rm = static_cast<uint8_t>(rng.Next() % 5u);
    RandExt80(rng, &q.a, &q.a_hi);
    if (!q.is_signed) {
      RandExt80(rng, &q.b, &q.b_hi);
      if ((i % 3) != 0 && (q.b_hi & 0x7FFFu) != 0 && (q.b_hi & 0x7FFFu) != 0x7FFFu) {
        int32_t e = 16383 + static_cast<int32_t>(rng.Next() % 18u) - 2;
        q.b_hi = (q.b_hi & 0x8000u) | static_cast<uint16_t>(e);
      }
    } else {
      int sel = i % 5;
      if (sel == 0)      q.b = static_cast<uint64_t>(static_cast<int64_t>(rng.Next() % 40000u) - 20000);
      else if (sel == 1) q.b = static_cast<uint64_t>(INT64_MAX);
      else if (sel == 2) q.b = static_cast<uint64_t>(INT64_MIN);
      else if (sel == 3) q.b = 0ULL;
      else               q.b = static_cast<uint64_t>(static_cast<int64_t>(rng.Next() % 200u) - 100);
    }
    FpVal exp = RefFscale(q.a, q.a_hi, q.b, q.b_hi, q.is_signed, q.rm);
    FpVal got = h.RunOne(q);
    CheckFpVal(got, exp, "fp80_fscale");
    ++fp80_vecs;
  }
  for (int i = 0; i < 2000; ++i) {
    uint8_t nfmt = static_cast<uint8_t>(i & 3);
    bool to_narrow = ((i >> 2) & 1) != 0;
    FpuReq q;
    q.fp80_en = true;
    q.fp80_aux_op = 3; // FCVT_FP80_FMT
    q.fp80_to_narrow = to_narrow;
    q.fmt_ext_en = true;
    q.fmt_ext = nfmt;
    q.fmt_s = (nfmt == FMT_S);
    q.rm = static_cast<uint8_t>(rng.Next() % 5u);
    if (to_narrow) {
      RandExt80(rng, &q.a, &q.a_hi);
      if ((i % 2) == 0 && (q.a_hi & 0x7FFFu) != 0 && (q.a_hi & 0x7FFFu) != 0x7FFFu) {
        int32_t span = (nfmt == FMT_D) ? 2100 : ((nfmt == FMT_H) ? 40 : 270);
        int32_t e = 16383 + static_cast<int32_t>(rng.Next() % static_cast<uint32_t>(span)) - (span / 2);
        q.a_hi = (q.a_hi & 0x8000u) | static_cast<uint16_t>(e);
      }
      FpVal exp = RefCvtFF(q.a, q.a_hi, FMT_FP80, nfmt, q.rm, true);
      FpVal got = h.RunOne(q);
      CheckFpVal(got, exp, "fp80_to_narrow");
    } else {
      q.a = rng.Next();
      if (nfmt == FMT_S) q.a &= 0xFFFFFFFFULL;
      else if (nfmt == FMT_H || nfmt == FMT_BF16) q.a &= 0xFFFFULL;
      FpVal exp = RefCvtFF(q.a, 0, nfmt, FMT_FP80, q.rm, true);
      FpVal got = h.RunOne(q);
      CheckFpVal(got, exp, "narrow_to_fp80");
    }
    ++fp80_vecs;
  }
  for (int i = 0; i < 2000; ++i) {
    bool is_fild = (i & 1) == 0;
    int kind = (i >> 1) % 6; // 0:I16 1:U16 2:I32 3:U32 4:I64 5:U64
    bool is_i16 = (kind < 2);
    bool iw = (kind >= 4);
    bool is_s = (kind % 2) == 0;
    FpuReq q;
    q.op = is_fild ? FP_CVT_IF : FP_CVT_FI;
    q.fp80_en = true;
    q.iw = iw;
    q.is_signed = is_s;
    q.fmt_ext_en = is_i16;
    q.fmt_ext = is_i16 ? FMT_H : 0;
    q.rm = static_cast<uint8_t>(rng.Next() % 5u);
    if (is_fild) {
      static const uint64_t edges[] = {
          0ULL, 1ULL, ~0ULL, 0x8000ULL, 0x7FFFULL, 0xFFFFULL,
          0x80000000ULL, 0x7FFFFFFFULL, 0xFFFFFFFFULL,
          0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL
      };
      q.a = (i < 120) ? edges[i % 11] : rng.Next();
      FpVal exp = RefCvtIF(q.a, FMT_FP80, q.rm, iw, is_s, is_i16, true);
      FpVal got = h.RunOne(q);
      CheckFpVal(got, exp, "fp80_fild");
    } else {
      RandExt80(rng, &q.a, &q.a_hi);
      if ((i % 2) == 0 && (q.a_hi & 0x7FFFu) != 0 && (q.a_hi & 0x7FFFu) != 0x7FFFu) {
        int32_t e = 16383 + static_cast<int32_t>(rng.Next() % 72u) - 4;
        q.a_hi = (q.a_hi & 0x8000u) | static_cast<uint16_t>(e);
      }
      FpVal exp = RefCvtFI(q.a, q.a_hi, FMT_FP80, q.rm, iw, is_s, is_i16);
      FpVal got = h.RunOne(q);
      CheckFpVal(got, exp, "fp80_fist");
    }
    ++fp80_vecs;
  }
  for (int i = 0; i < 1000; ++i) {
    const uint8_t cops[] = {FP_CMP_EQ, FP_CMP_LT, FP_CMP_LE, FP_CMP_LTQ, FP_CMP_LEQ};
    FpuReq q;
    q.op = cops[i % 5];
    q.fp80_en = true;
    RandExt80(rng, &q.a, &q.a_hi);
    RandExt80(rng, &q.b, &q.b_hi);
    if ((i % 7) == 0) { q.b = q.a; q.b_hi = q.a_hi; }
    FpVal exp = RefCmpFp80(q.a, q.a_hi, q.b, q.b_hi, q.op);
    FpVal got = h.RunOne(q);
    CheckFpVal(got, exp, "fp80_fcom");
    ++fp80_vecs;
  }

  // 3. Native RV64 FP64/FP32/FP16/BF16 zero-regression cross-check with FP80_EN=1 (4,000 vectors)
  uint64_t legacy_vecs = 0;
  {
    const uint8_t ops[] = {FP_ADD, FP_SUB, FP_MUL, FP_MADD, FP_DIV, FP_SQRT};
    for (int i = 0; i < 4000; ++i) {
      uint8_t fmt = static_cast<uint8_t>(i & 3);
      uint8_t op = ops[(i >> 2) % 6];
      FpuReq q;
      q.op = op;
      q.fp80_en = false;
      q.fmt_ext_en = true;
      q.fmt_ext = fmt;
      q.fmt_s = (fmt == FMT_S);
      q.rm = static_cast<uint8_t>(rng.Next() % 5u);
      auto mask_fmt = [&](uint64_t v) -> uint64_t {
        if (fmt == FMT_D) return v;
        if (fmt == FMT_S) return v & 0xFFFFFFFFULL;
        return v & 0xFFFFULL;
      };
      q.a = mask_fmt(rng.Next());
      q.b = mask_fmt(rng.Next());
      q.c = mask_fmt(rng.Next());
      FpVal exp;
      if (op == FP_DIV) {
        exp = RefDiv(q.a, 0, q.b, 0, fmt, 3, q.rm);
      } else if (op == FP_SQRT) {
        exp = RefSqrt(q.a, 0, fmt, 3, q.rm);
      } else {
        bool neg_c = (op == FP_SUB);
        bool is_addsub = (op == FP_ADD || op == FP_SUB);
        bool is_mul = (op == FP_MUL);
        exp = RefFma(q.a, 0, q.b, 0, q.c, 0, fmt, 3, q.rm, false, neg_c, is_addsub, is_mul);
      }
      FpVal got = h.RunOne(q);
      CheckFpVal(got, exp, "legacy_fp_with_fp80_en");
      ++legacy_vecs;
    }
  }

  // 4. Reverse-Empowerment Idle Integer Borrow (MUL*/DIV*/REM* + *W, incl. edges & Zkt)
  uint64_t int_vecs = 0;
  {
    const uint64_t edges[] = {
        0ULL, 1ULL, ~0ULL, 0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL,
        0x0000000080000000ULL, 0x000000007FFFFFFFULL, 0x00000000FFFFFFFFULL,
        0xFFFFFFFF80000000ULL, 0xFFFFFFFFFFFFFFFFULL
    };
    uint32_t expected_div_lat = 0;
    for (int i = 0; i < 4000; ++i) {
      FpuReq q;
      q.int_borrow_en = true;
      bool is_div = (i < 600);
      uint8_t iop = is_div ? static_cast<uint8_t>(4 + (i % 4))
                           : static_cast<uint8_t>(i % 4);
      bool iw = (iop == MD_MUL || is_div) ? (((i >> 2) & 1) != 0) : false;
      q.int_borrow_op = iop;
      q.iw = iw;
      if (i < 200) {
        q.a = edges[i % 10];
        q.b = edges[(i / 10) % 10];
      } else if (i < 400) {
        q.a = (i & 1) ? 0x8000000000000000ULL : 0x0000000080000000ULL;
        q.b = (i & 2) ? 0ULL : ~0ULL;
      } else {
        q.a = rng.Next();
        q.b = rng.Next();
        if ((i % 25) == 0) q.b = 0ULL;
      }
      uint32_t lat = 0;
      FpVal got = h.RunOne(q, &lat);
      uint64_t exp_val = RefMulDiv(iop, iw, q.a, q.b);
      FpVal exp{exp_val, 0u, 0u, 0u};
      CheckFpVal(got, exp, "int_borrow");
      // Constant-time Zkt verification for integer DIV/REM (including /0 and INT64_MIN/-1!)
      if (is_div) {
        if (expected_div_lat == 0) expected_div_lat = lat;
        else Check(lat == expected_div_lat, "int_borrow DIV/REM Zkt constant latency violation");
      }
      ++int_vecs;
    }
  }

  // 5. Back-to-back II=1 streaming + pflush partial flush + flush_i (PIPE_FMA=1)
#if TB_PIPE_FMA
  {
    h.Reset();
    // 5a. Stream 200 mixed FP80 + FP64 + int_borrow MUL ops at II=1 with zero bubbles
    std::deque<std::pair<uint8_t, FpVal>> sb;
    uint32_t issued = 0, retired = 0;
    uint64_t t_start = h.cyc;
    for (int cyc = 0; cyc < 300 && retired < 200; ++cyc) {
      h.dut->res_ready_i = 1;
      FpuReq q;
      bool send = (issued < 200);
      if (send) {
        q.rob = static_cast<uint8_t>(issued & 0xFu);
        if ((issued % 3) == 0) {
          q.fp80_en = true;
          q.op = FP_MADD;
          q.fp80_pc = static_cast<uint8_t>(issued & 3u);
          q.rm = static_cast<uint8_t>(issued % 5u);
          RandExt80(rng, &q.a, &q.a_hi, false);
          RandExt80(rng, &q.b, &q.b_hi, false);
          RandExt80(rng, &q.c, &q.c_hi, false);
        } else if ((issued % 3) == 1) {
          q.int_borrow_en = true;
          q.int_borrow_op = static_cast<uint8_t>(issued & 3u);
          q.iw = (q.int_borrow_op == MD_MUL) && ((issued & 4u) != 0);
          q.a = rng.Next();
          q.b = rng.Next();
        } else {
          q.fp80_en = false;
          q.op = FP_ADD;
          q.a = rng.Next();
          q.b = rng.Next();
        }
        h.DriveReq(q, true);
      } else {
        h.ClearReq();
      }
      h.dut->eval();
      if (h.dut->res_valid_o) {
        Check(!sb.empty(), "II=1 unexpected response");
        if (!sb.empty()) {
          uint8_t erob = sb.front().first;
          FpVal eval = sb.front().second;
          sb.pop_front();
          Check(h.dut->res_rob_index_o == erob, "II=1 ROB tag mismatch");
          FpVal got{h.dut->res_data_o, h.dut->res_data_hi16_o, h.dut->res_fflags_o, h.dut->res_fp80_cc_o};
          CheckFpVal(got, eval, "ii1_stream");
          ++retired;
        }
      }
      if (send && h.dut->req_ready_o) {
        FpVal exp;
        if (q.int_borrow_en) {
          exp.lo = RefMulDiv(q.int_borrow_op, q.iw, q.a, q.b);
        } else if (q.fp80_en) {
          exp = RefFma(q.a, q.a_hi, q.b, q.b_hi, q.c, q.c_hi,
                       FMT_FP80, q.fp80_pc, q.rm, false, false, false, false);
        } else {
          exp = RefFma(q.a, 0, q.b, 0, 0, 0, FMT_D, 3, RM_RNE, false, false, true, false);
        }
        sb.push_back({q.rob, exp});
        ++issued;
      }
      h.Step();
    }
    uint64_t elapsed = h.cyc - t_start;
    Check(retired == 200, "II=1 stream did not retire 200 ops");
    Check(elapsed <= (TB_PIPE_DEEP ? 215ULL : 205ULL), "II=1 stream throughput degraded");
    Check(h.dut->o_accepted_ctr == h.dut->o_completed_ctr + h.dut->o_cancelled_ctr,
          "II=1 counter conservation mismatch");

    // 5b. pflush partial flush: inject 3 ops (ROB 2, 3, 4), flush head=2 keep=2 -> keep ROB 2,3 and kill ROB 4!
    h.Reset();
    FpVal exp2, exp3;
    for (int k = 0; k < 3; ++k) {
      FpuReq q;
      q.int_borrow_en = true;
      q.int_borrow_op = MD_MUL;
      q.a = 100ULL + k;
      q.b = 7ULL;
      q.rob = static_cast<uint8_t>(2 + k);
      if (k == 0) exp2.lo = q.a * q.b;
      if (k == 1) exp3.lo = q.a * q.b;
      h.dut->res_ready_i = 0; // hold in pipeline
      h.DriveReq(q, true);
      h.dut->eval();
      Check(h.dut->req_ready_o != 0, "pflush fill ready");
      h.Step();
    }
    // Now ROB 2 is in res, ROB 3 is in p2, ROB 4 is in p1. Issue pflush(head=2, keep=2).
    h.ClearReq();
    h.dut->res_ready_i    = 0;
    h.dut->pflush_valid_i = 1;
    h.dut->pflush_head_i  = 2;
    h.dut->pflush_keep_i  = 2;
    h.Step();
    h.dut->pflush_valid_i = 0;
    h.dut->res_ready_i    = 1;
    std::vector<std::pair<uint8_t, uint64_t>> got_pf;
    for (int k = 0; k < 24; ++k) {
      h.dut->eval();
      if (h.dut->res_valid_o) {
        got_pf.push_back({h.dut->res_rob_index_o, h.dut->res_data_o});
      }
      h.Step();
    }
    Check(got_pf.size() == 2, "pflush expected exactly 2 surviving ops");
    if (got_pf.size() == 2) {
      Check(got_pf[0].first == 2 && got_pf[0].second == exp2.lo, "pflush ROB 2 mismatch");
      Check(got_pf[1].first == 3 && got_pf[1].second == exp3.lo, "pflush ROB 3 mismatch");
    }
    Check(h.dut->o_accepted_ctr == 3 && h.dut->o_completed_ctr == 2 && h.dut->o_cancelled_ctr == 1,
          "pflush counter conservation mismatch");

    // 5c. Hard flush_i mid-DIV cancels cleanly
    h.Reset();
    {
      FpuReq q;
      q.op = FP_DIV;
      q.fp80_en = true;
      q.a = 0xC000000000000000ULL; q.a_hi = 0x3FFFu;
      q.b = 0x9000000000000000ULL; q.b_hi = 0x3FFFu;
      h.DriveReq(q, true);
      h.Step();
      h.ClearReq();
      for (int k = 0; k < 5; ++k) h.Step();
      Check(h.dut->o_busy != 0, "DIV should be busy before flush");
      h.dut->flush_i = 1;
      h.Step();
      h.dut->flush_i = 0;
      h.dut->eval();
      Check(h.dut->o_busy == 0 && h.dut->res_valid_o == 0, "flush_i failed to clear DIV");
      Check(h.dut->o_accepted_ctr == 1 && h.dut->o_cancelled_ctr == 1, "flush_i counter mismatch");
    }
  }
#endif

  std::printf("PASS tb_w4_v31_fp80_fpu [PIPE_FMA=%d PIPE_DEEP=%d FAST_DIV=%d]: "
              "fp80=%llu legacy_fp=%llu int_borrow=%llu total_checks=%llu errors=%llu\n",
              TB_PIPE_FMA, TB_PIPE_DEEP, TB_FAST_DIV,
              static_cast<unsigned long long>(fp80_vecs),
              static_cast<unsigned long long>(legacy_vecs),
              static_cast<unsigned long long>(int_vecs),
              static_cast<unsigned long long>(g_checks),
              static_cast<unsigned long long>(g_errors));
}

#elif defined(TB_P3A_MDU_4S_MODE)

// ============================================================================
// MODE 2: mosaic_md_unit (PIPE_MUL_4S=1) Verification
// ============================================================================
struct Mdu4sHarness {
  std::unique_ptr<Vmosaic_md_unit> dut;
  uint64_t cyc = 0;

  Mdu4sHarness() : dut(std::make_unique<Vmosaic_md_unit>()) {}

  void ClearReq() {
    dut->req_valid        = 0;
    dut->req_op           = MD_MUL;
    dut->req_w            = 0;
    dut->req_a            = 0;
    dut->req_b            = 0;
    dut->req_rob_index    = 0;
    dut->req_rob_gen      = 0;
    dut->req_uop_index    = 0;
    dut->req_dst_tag      = 1;
    dut->req_dst_gen      = 0;
    dut->req_mac_valid_i  = 0;
    dut->req_mac_addw_i   = 0;
    dut->req_mac_dst2_v_i = 0;
    dut->req_mac_c_i      = 0;
    dut->req_dst2_tag_i   = 0;
    dut->req_dst2_gen_i   = 0;
  }

  void Step() {
    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
    ++cyc;
  }

  void Reset() {
    ClearReq();
    dut->rst            = 1;
    dut->flush_i        = 0;
    dut->wb_ready       = 1;
    dut->wb2_ready_i    = 1;
    dut->fast_mul_en_i  = 1;
    dut->pflush_valid_i = 0;
    dut->pflush_head_i  = 0;
    dut->pflush_keep_i  = 0;
    for (int i = 0; i < 3; ++i) Step();
    dut->rst           = 0;
    dut->fast_mul_en_i = 1;
    dut->wb_ready      = 1;
    dut->wb2_ready_i   = 1;
    dut->eval();
  }
};

// Extract fields from packed wb_event_t (matching p0/p3 geometry: ROB_W=6, RGEN_W=7,
// UOP_W=3, TAG_W=7, PGEN_W=8).
template <std::size_t N>
uint64_t ExtractBits(const VlWide<N>& w, int lsb, int width) {
  uint64_t out = 0;
  for (int i = 0; i < width; ++i) {
    int bit = lsb + i;
    if ((w[bit / 32] >> (bit % 32)) & 1u) out |= (1ULL << i);
  }
  return out;
}

struct WbInfo {
  uint64_t value = 0;
  bool     value_valid = false;
  bool     x0 = false;
  uint16_t dst_gen = 0;
  uint8_t  dst_tag = 0;
  uint8_t  uop_idx = 0;
  uint8_t  rob_gen = 0;
  uint8_t  rob_idx = 0;
};

template <std::size_t N>
WbInfo DecodeWb(const VlWide<N>& w) {
  WbInfo f;
  f.value       = ExtractBits(w, 131, 64);
  f.value_valid = ExtractBits(w, 195, 1) != 0;
  f.x0          = ExtractBits(w, 196, 1) != 0;
  f.dst_gen     = static_cast<uint16_t>(ExtractBits(w, 197, 8));
  f.dst_tag     = static_cast<uint8_t>(ExtractBits(w, 205, 7));
  f.uop_idx     = static_cast<uint8_t>(ExtractBits(w, 212, 3));
  f.rob_gen     = static_cast<uint8_t>(ExtractBits(w, 215, 7));
  f.rob_idx     = static_cast<uint8_t>(ExtractBits(w, 222, 6));
  return f;
}

void RunMdu4sSuite() {
  Mdu4sHarness h;
  Rng64 rng;
  const std::pair<uint8_t, bool> mul_ops[5] = {
      {MD_MUL, false}, {MD_MULH, false}, {MD_MULHSU, false},
      {MD_MULHU, false}, {MD_MUL, true}
  };
  const std::pair<uint8_t, bool> div_ops[8] = {
      {MD_DIV, false}, {MD_DIVU, false}, {MD_REM, false}, {MD_REMU, false},
      {MD_DIV, true},  {MD_DIVU, true},  {MD_REM, true},  {MD_REMU, true}
  };

  // 1. Exact 4-cycle DIEL latency check for ALL MUL* & MULW ops
  h.Reset();
  for (int i = 0; i < 64; ++i) {
    auto ow = mul_ops[i % 5];
    uint64_t a = (i < 8) ? 0ULL : rng.Next();
    uint64_t b = (i < 4) ? 0ULL : rng.Next();
    uint64_t exp = RefMulDiv(ow.first, ow.second, a, b);
    h.ClearReq();
    h.dut->req_valid     = 1;
    h.dut->req_op        = ow.first;
    h.dut->req_w         = ow.second ? 1 : 0;
    h.dut->req_a         = a;
    h.dut->req_b         = b;
    h.dut->req_rob_index = i & 63;
    h.dut->req_dst_tag   = 1 + (i % 60);
    h.dut->eval();
    Check(h.dut->req_ready != 0, "MDU4S DIEL req_ready");
    uint64_t t0 = h.cyc;
    h.Step();
    h.ClearReq();
    bool done = false;
    for (int g = 0; g < 10 && !done; ++g) {
      h.dut->eval();
      if (h.dut->wb_valid) {
        uint64_t lat = h.cyc - t0;
        Check(lat == 4, "MDU4S exact 4-cycle DIEL latency mismatch: got " + std::to_string(lat));
        WbInfo wb = DecodeWb(h.dut->wb_ev);
        Check(wb.value == exp, "MDU4S single MUL result mismatch");
        Check(wb.rob_idx == (i & 63), "MDU4S single MUL ROB mismatch");
        done = true;
      }
      h.Step();
    }
    Check(done, "MDU4S single MUL timed out");
  }

  // 2. True II=1 4-stage streaming + 1-dest & 2-dest MAC fusion (4,000 ops)
  struct ExpWb {
    uint8_t  rob = 0;
    uint8_t  tag1 = 0;
    uint8_t  tag2 = 0;
    uint64_t val1 = 0;
    uint64_t val2 = 0;
    bool     dual = false;
  };
  h.Reset();
  std::deque<ExpWb> exp_q;
  uint32_t issued = 0, retired = 0;
  uint64_t t_stream = h.cyc;
  for (int cyc = 0; cyc < 5000 && retired < 4000; ++cyc) {
    h.dut->wb_ready    = 1;
    h.dut->wb2_ready_i = 1;
    bool send = (issued < 4000);
    auto ow = mul_ops[issued % 5];
    uint64_t a = rng.Next();
    uint64_t b = rng.Next();
    uint64_t c = rng.Next();
    bool mac_v = (ow.first == MD_MUL) && ((issued % 3) != 0);
    bool addw  = mac_v && ((issued % 6) == 1);
    bool dual  = mac_v && ((issued % 2) == 0);
    uint8_t rob  = static_cast<uint8_t>(issued & 63u);
    uint8_t tag1 = static_cast<uint8_t>(1 + (issued % 60));
    uint8_t tag2 = static_cast<uint8_t>(61 + (issued % 30));
    if (send) {
      h.dut->req_valid        = 1;
      h.dut->req_op           = ow.first;
      h.dut->req_w            = ow.second ? 1 : 0;
      h.dut->req_a            = a;
      h.dut->req_b            = b;
      h.dut->req_rob_index    = rob;
      h.dut->req_rob_gen      = 1;
      h.dut->req_uop_index    = 0;
      h.dut->req_dst_tag      = tag1;
      h.dut->req_dst_gen      = 1;
      h.dut->req_mac_valid_i  = mac_v ? 1 : 0;
      h.dut->req_mac_addw_i   = addw ? 1 : 0;
      h.dut->req_mac_dst2_v_i = dual ? 1 : 0;
      h.dut->req_mac_c_i      = c;
      h.dut->req_dst2_tag_i   = tag2;
      h.dut->req_dst2_gen_i   = 2;
    } else {
      h.ClearReq();
    }
    h.dut->eval();
    if (h.dut->wb_valid) {
      Check(!exp_q.empty(), "MDU4S stream unexpected wb_valid");
      if (!exp_q.empty()) {
        ExpWb e = exp_q.front();
        exp_q.pop_front();
        WbInfo w1 = DecodeWb(h.dut->wb_ev);
        Check(w1.rob_idx == e.rob && w1.dst_tag == e.tag1 && w1.value == e.val1,
              "MDU4S stream WB1 mismatch");
        Check((h.dut->wb2_valid_o != 0) == e.dual, "MDU4S stream wb2_valid mismatch");
        if (e.dual) {
          WbInfo w2 = DecodeWb(h.dut->wb2_ev_o);
          Check(w2.rob_idx == e.rob && w2.dst_tag == e.tag2 && w2.value == e.val2 && w2.uop_idx == 1,
                "MDU4S stream WB2 mismatch");
        }
        ++retired;
      }
    }
    if (send && h.dut->req_ready) {
      uint64_t mul_r = RefMulDiv(ow.first, ow.second, a, b);
      uint64_t sum64 = mul_r + c;
      uint64_t mac_r = addw ? static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(sum64)))
                            : sum64;
      ExpWb e;
      e.rob  = rob;
      e.tag1 = tag1;
      e.tag2 = tag2;
      e.dual = dual;
      e.val1 = (mac_v && !dual) ? mac_r : mul_r;
      e.val2 = mac_r;
      exp_q.push_back(e);
      ++issued;
    }
    h.Step();
  }
  uint64_t stream_cycs = h.cyc - t_stream;
  Check(retired == 4000, "MDU4S stream retired != 4000");
  Check(stream_cycs <= 4010, "MDU4S II=1 throughput degraded: " + std::to_string(stream_cycs));
  Check(h.dut->o_accepted_ctr == 4000 && h.dut->o_completed_ctr == 4000 && h.dut->o_cancelled_ctr == 0,
        "MDU4S stream counter mismatch");

  // 3. Exhaustive 4-stage pflush younger-ROB cancellation across all 4 slots (M1a, M1b, M2, M3)
  //    Fill 4 ops (ROBs 10, 11, 12, 13) with wb_ready=0 so slots 3=10, 2=11, 1=12, 0=13,
  //    then test every keep in {0, 1, 2, 3, 4} + wraparound head=62 (ROBs 62, 63, 0, 1)!
  for (int wrap = 0; wrap < 2; ++wrap) {
    uint8_t base_head = wrap ? 62 : 10;
    for (uint8_t keep = 0; keep <= 4; ++keep) {
      h.Reset();
      uint64_t exp_vals[4];
      uint8_t  robs[4];
      for (int k = 0; k < 4; ++k) {
        robs[k] = static_cast<uint8_t>((base_head + k) & 63u);
        uint64_t a = 1000ULL + k * 37ULL + keep;
        uint64_t b = 13ULL + k;
        exp_vals[k] = a * b;
        h.ClearReq();
        h.dut->wb_ready      = 0;
        h.dut->req_valid     = 1;
        h.dut->req_op        = MD_MUL;
        h.dut->req_a         = a;
        h.dut->req_b         = b;
        h.dut->req_rob_index = robs[k];
        h.dut->req_dst_tag   = 10 + k;
        h.dut->eval();
        Check(h.dut->req_ready != 0, "MDU4S pflush fill ready");
        h.Step();
      }
      // Now all 4 stages hold ROBs [base+0(M3), base+1(M2), base+2(M1b), base+3(M1a)].
      // Issue 1-cycle pflush(head=base_head, keep=keep)!
      h.ClearReq();
      h.dut->wb_ready       = 0;
      h.dut->pflush_valid_i = 1;
      h.dut->pflush_head_i  = base_head;
      h.dut->pflush_keep_i  = keep;
      h.Step();
      h.dut->pflush_valid_i = 0;
      h.dut->wb_ready       = 1;
      std::vector<std::pair<uint8_t, uint64_t>> got;
      for (int k = 0; k < 12; ++k) {
        h.dut->eval();
        if (h.dut->wb_valid) {
          WbInfo wb = DecodeWb(h.dut->wb_ev);
          got.push_back({wb.rob_idx, wb.value});
        }
        h.Step();
      }
      Check(got.size() == keep, "MDU4S pflush survivor count mismatch");
      for (uint8_t k = 0; k < keep && k < got.size(); ++k) {
        Check(got[k].first == robs[k] && got[k].second == exp_vals[k],
              "MDU4S pflush survivor value/ROB mismatch");
      }
      Check(h.dut->o_accepted_ctr == 4 &&
            h.dut->o_completed_ctr == keep &&
            h.dut->o_cancelled_ctr == (4u - keep),
            "MDU4S pflush counter conservation mismatch");
    }
  }

  // 4. Random backpressure (split wb_ready/wb2_ready) + DIV/REM interleaving (200 DIV/REM + MUL)
  h.Reset();
  for (int i = 0; i < 200; ++i) {
    // Issue 2 MULs (1 with dual-dest MAC) followed by 1 DIV/REM
    std::deque<ExpWb> q;
    for (int m = 0; m < 2; ++m) {
      auto ow = mul_ops[(i + m) % 5];
      uint64_t a = rng.Next(), b = rng.Next(), c = rng.Next();
      bool dual = (m == 1) && (ow.first == MD_MUL);
      h.ClearReq();
      h.dut->wb_ready         = 1;
      h.dut->wb2_ready_i      = 1;
      h.dut->req_valid        = 1;
      h.dut->req_op           = ow.first;
      h.dut->req_w            = ow.second ? 1 : 0;
      h.dut->req_a            = a;
      h.dut->req_b            = b;
      h.dut->req_rob_index    = (i * 3 + m) & 63;
      h.dut->req_dst_tag      = 5 + m;
      h.dut->req_mac_valid_i  = dual ? 1 : 0;
      h.dut->req_mac_dst2_v_i = dual ? 1 : 0;
      h.dut->req_mac_c_i      = c;
      h.dut->req_dst2_tag_i   = 40 + m;
      h.dut->eval();
      Check(h.dut->req_ready != 0, "MDU4S mixed MUL ready");
      uint64_t mr = RefMulDiv(ow.first, ow.second, a, b);
      q.push_back({static_cast<uint8_t>((i * 3 + m) & 63), static_cast<uint8_t>(5 + m),
                   static_cast<uint8_t>(40 + m), mr, mr + c, dual});
      h.Step();
    }
    auto dow = div_ops[i % 8];
    uint64_t da = (i < 16) ? 0x8000000000000000ULL : rng.Next();
    uint64_t db = (i < 8) ? 0ULL : ((i < 16) ? ~0ULL : rng.Next());
    uint64_t dexp = RefMulDiv(dow.first, dow.second, da, db);
    uint8_t drob = static_cast<uint8_t>((i * 3 + 2) & 63);
    bool div_acc = false, div_done = false;
    bool got1 = false, got2 = false;
    for (int g = 0; g < 120 && !div_done; ++g) {
      h.dut->wb_ready    = ((g % 3) != 0) ? 1 : 0;
      h.dut->wb2_ready_i = ((g % 4) != 0) ? 1 : 0;
      h.ClearReq();
      if (!div_acc) {
        h.dut->req_valid     = 1;
        h.dut->req_op        = dow.first;
        h.dut->req_w         = dow.second ? 1 : 0;
        h.dut->req_a         = da;
        h.dut->req_b         = db;
        h.dut->req_rob_index = drob;
        h.dut->req_dst_tag   = 9;
      }
      h.dut->eval();
      if (!div_acc && h.dut->req_ready) div_acc = true;
      if (h.dut->wb_valid && h.dut->wb_ready) {
        if (!q.empty()) {
          WbInfo w1 = DecodeWb(h.dut->wb_ev);
          Check(w1.value == q.front().val1 && w1.rob_idx == q.front().rob, "MDU4S mixed MUL WB1");
          got1 = true;
        } else {
          WbInfo w1 = DecodeWb(h.dut->wb_ev);
          Check(div_acc && w1.value == dexp && w1.rob_idx == drob, "MDU4S mixed DIV WB");
          div_done = true;
        }
      }
      if (h.dut->wb2_valid_o && h.dut->wb2_ready_i) {
        Check(!q.empty() && q.front().dual, "MDU4S mixed unexpected WB2");
        if (!q.empty()) {
          WbInfo w2 = DecodeWb(h.dut->wb2_ev_o);
          Check(w2.value == q.front().val2 && w2.rob_idx == q.front().rob, "MDU4S mixed MUL WB2");
          got2 = true;
        }
      }
      if (!q.empty() && got1 && (!q.front().dual || got2)) {
        q.pop_front();
        got1 = false;
        got2 = false;
      }
      h.Step();
    }
    Check(div_done && q.empty(), "MDU4S mixed MUL+DIV drain failed");
  }
  Check(h.dut->o_accepted_ctr == h.dut->o_completed_ctr + h.dut->o_cancelled_ctr,
        "MDU4S mixed counter conservation");

  std::printf("PASS tb_w4_v31_fp80_fpu [MDU_4S PIPE_MUL_4S=1]: "
              "4000 II=1 MAC/MUL + 4-stage pflush + 200 mixed DIV/REM, checks=%llu errors=%llu\n",
              static_cast<unsigned long long>(g_checks),
              static_cast<unsigned long long>(g_errors));
}
#endif

} // namespace

int main(int argc, char** argv) {
  Verilated::commandArgs(argc, argv);
#if defined(TB_P3A_FPU_MODE)
  RunFpuSuite();
#elif defined(TB_P3A_MDU_4S_MODE)
  RunMdu4sSuite();
#endif
  return (g_errors == 0) ? 0 : 1;
}
