// ============================================================================
// fp_numeric_ref.h -- independent reference for the numeric operations this
// slice adds to `mosaic_fpu`: the R4 fused multiply-add family, the square
// root, and the half-precision instances of division, square root and FMA.
//
// The DUT is never its own oracle, and the two oracles here are independent of
// the RTL algorithm:
//
//   * FOR S AND D, ALL FOUR HOST-REPRESENTABLE MODES come from the HOST's own
//     correctly rounded `fma`/`sqrt` under `fesetround`, exactly as the existing
//     `fp.operation_matrix` driver takes its fadd/fsub/fmul/fdiv expectations.
//     The host is a second IEEE-754 implementation on this machine.
//   * FOR RMM -- WHICH NO HOST MODE PROVIDES -- and for every H operation,
//     the expectation comes from an EXACT integer model written from the ISA:
//     operands are decoded to (sign, integer significand, exponent), the
//     operation is evaluated exactly as a 256-bit fixed-point integer with one
//     sticky bit for anything below the window, and the exact value is rounded
//     once, from the window, at the destination precision.  The model is not a
//     transcription of the RTL: it builds the full 2p-bit exact product, a
//     256-bit alignment window, exact long division for the quotient and
//     bit-by-bit integer square root for the root, and a rounder parameterised
//     by (significand width, bias).  A 256-bit window is provably wide enough:
//     the deepest cancellation that can reach the rounding position is bounded
//     by 2p+2, so the round position never lies more than 3p+4 = 163 (double)
//     bits below the window top.
//
// The driver uses the host for S/D RNE/RTZ/RDN/RUP and the exact model for RMM,
// and additionally cross-checks the model's RNE against the host on every S/D
// vector, so a model bug cannot pass unnoticed.
// ============================================================================
#ifndef MOSAIC_UNIT_FP_NUMERIC_REF_H_
#define MOSAIC_UNIT_FP_NUMERIC_REF_H_

#include <cfenv>
#include <cmath>
#include <cstdint>
#include <cstring>

#include "fp_ref.h"

#pragma STDC FENV_ACCESS ON

namespace mosaic_fpnum {

enum : int { RM_RNE = 0, RM_RTZ = 1, RM_RDN = 2, RM_RUP = 3, RM_RMM = 4 };

// The format codes: double, single, half.
enum : int { FMT_D = 0, FMT_S = 1, FMT_H = 2 };

enum : uint32_t {
  F_NX = 1u << 0,
  F_UF = 1u << 1,
  F_OF = 1u << 2,
  F_DZ = 1u << 3,
  F_NV = 1u << 4
};

struct Ref {
  uint64_t bits;
  uint32_t flags;
};

// ---------------------------------------------------------------- host S/D
inline int HostMode(int rm) {
  switch (rm) {
    case RM_RTZ: return FE_TOWARDZERO;
    case RM_RDN: return FE_DOWNWARD;
    case RM_RUP: return FE_UPWARD;
    default: return FE_TONEAREST;
  }
}

inline uint32_t MapFlags(int f) {
  uint32_t r = 0;
  if (f & FE_INEXACT) r |= F_NX;
  if (f & FE_UNDERFLOW) r |= F_UF;
  if (f & FE_OVERFLOW) r |= F_OF;
  if (f & FE_DIVBYZERO) r |= F_DZ;
  if (f & FE_INVALID) r |= F_NV;
  return r;
}

inline uint64_t CanonNaN(int fc) {
  switch (fc) {
    case FMT_H: return 0x7E00ull;
    case FMT_S: return 0x7FC0'0000ull;
    default:    return 0x7FF8'0000'0000'0000ull;
  }
}

inline uint64_t TBits(float v) { uint32_t u = 0; std::memcpy(&u, &v, 4); return u; }
inline uint64_t TBits(double v) { uint64_t u = 0; std::memcpy(&u, &v, 8); return u; }

// op: 0 fmadd, 1 fmsub, 2 fnmadd, 3 fnmsub.  The negations are applied to the
// operands exactly as the ISA defines the operations -- fnmadd is
// (-a)*b + (-c), not -(fma(a,b,c)) -- because the two differ in the sign of an
// exact-zero result.
template <typename T>
inline Ref HostFmaT(int op, T a, T b, T c, int rm, int fc) {
  feclearexcept(FE_ALL_EXCEPT);
  fesetround(HostMode(rm));
  volatile T va = a, vb = b, vc = c;
  T r = 0;
  switch (op) {
    case 0: r = std::fma(va, vb, vc); break;      // a*b + c
    case 1: r = std::fma(va, vb, -vc); break;     // a*b - c
    case 2: r = std::fma(-va, vb, -vc); break;    // -(a*b) - c
    default: r = std::fma(-va, vb, vc); break;    // -(a*b) + c
  }
  const bool single = (fc == FMT_S);
  const uint64_t bits = std::isnan(r) ? CanonNaN(fc) : TBits(r);
  uint32_t flags = MapFlags(fetestexcept(FE_ALL_EXCEPT));
  flags = mosaic_ref::AfterRoundingFlags(flags, bits, single);
  fesetround(FE_TONEAREST);
  return Ref{bits, flags};
}

inline Ref HostFma(int fc, int op, uint64_t a, uint64_t b, uint64_t c, int rm) {
  if (fc == FMT_S) {
    float fa = 0, fb = 0, fce = 0;
    const uint32_t ua = static_cast<uint32_t>(a), ub = static_cast<uint32_t>(b),
                   uc = static_cast<uint32_t>(c);
    std::memcpy(&fa, &ua, 4);
    std::memcpy(&fb, &ub, 4);
    std::memcpy(&fce, &uc, 4);
    return HostFmaT<float>(op, fa, fb, fce, rm, fc);
  }
  double da = 0, db = 0, dce = 0;
  std::memcpy(&da, &a, 8);
  std::memcpy(&db, &b, 8);
  std::memcpy(&dce, &c, 8);
  return HostFmaT<double>(op, da, db, dce, rm, fc);
}

template <typename T>
inline Ref HostSqrtT(T a, int rm, int fc) {
  feclearexcept(FE_ALL_EXCEPT);
  fesetround(HostMode(rm));
  volatile T va = a;
  T r = std::sqrt(va);
  const uint64_t bits = std::isnan(r) ? CanonNaN(fc) : TBits(r);
  uint32_t flags = MapFlags(fetestexcept(FE_ALL_EXCEPT));
  flags = mosaic_ref::AfterRoundingFlags(flags, bits, fc == FMT_S);
  fesetround(FE_TONEAREST);
  return Ref{bits, flags};
}

inline Ref HostSqrt(int fc, uint64_t a, int rm) {
  if (fc == FMT_S) {
    float fa = 0;
    const uint32_t ua = static_cast<uint32_t>(a);
    std::memcpy(&fa, &ua, 4);
    return HostSqrtT<float>(fa, rm, fc);
  }
  double da = 0;
  std::memcpy(&da, &a, 8);
  return HostSqrtT<double>(da, rm, fc);
}

// ============================================================================
// A 256-bit unsigned magnitude, used by the exact model.
// ============================================================================
struct U256 {
  unsigned __int128 hi = 0, lo = 0;
};

inline int Msb128(unsigned __int128 v) {
  int h = -1;
  for (int i = 127; i >= 0; --i) {
    if ((v >> i) & 1u) { h = i; break; }
  }
  return h;
}

inline bool UZero(U256 a) { return a.hi == 0 && a.lo == 0; }

inline int UMsb(U256 a) {
  if (a.hi != 0) return 128 + Msb128(a.hi);
  if (a.lo != 0) return Msb128(a.lo);
  return -1;
}

inline U256 UShl(U256 a, int n) {
  if (n <= 0) return a;
  if (n >= 256) return U256{};
  if (n >= 128) return U256{static_cast<unsigned __int128>(a.lo << (n - 128)), 0};
  return U256{(a.hi << n) | (a.lo >> (128 - n)), a.lo << n};
}

inline U256 UShr(U256 a, int n) {
  if (n <= 0) return a;
  if (n >= 256) return U256{};
  if (n >= 128) return U256{0, static_cast<unsigned __int128>(a.hi >> (n - 128))};
  return U256{a.hi >> n, (a.lo >> n) | (a.hi << (128 - n))};
}

inline bool UBit(U256 a, int i) {
  if (i < 0 || i >= 256) return false;
  if (i < 128) return ((a.lo >> i) & 1u) != 0;
  return ((a.hi >> (i - 128)) & 1u) != 0;
}

// Any bit strictly below position n?
inline bool UAnyBelow(U256 a, int n) {
  if (n <= 0) return false;
  if (n >= 256) return !UZero(a);
  if (n < 128) return (a.lo & ((static_cast<unsigned __int128>(1) << n) - 1)) != 0;
  if (n == 128) return a.lo != 0;
  return (a.lo != 0) ||
         ((a.hi & ((static_cast<unsigned __int128>(1) << (n - 128)) - 1)) != 0);
}

inline U256 UAdd(U256 a, U256 b) {
  U256 r;
  r.lo = a.lo + b.lo;
  r.hi = a.hi + b.hi;
  if (r.lo < a.lo) r.hi += 1;
  return r;
}

inline U256 USub(U256 a, U256 b) {
  U256 r;
  r.lo = a.lo - b.lo;
  r.hi = a.hi - b.hi;
  if (a.lo < b.lo) r.hi -= 1;
  return r;
}

inline int UCmp(U256 a, U256 b) {
  if (a.hi != b.hi) return (a.hi < b.hi) ? -1 : 1;
  if (a.lo != b.lo) return (a.lo < b.lo) ? -1 : 1;
  return 0;
}

// Divide a 256-bit magnitude by a 64-bit divisor (base-2^64 long division,
// valid because the running remainder stays below the divisor), returning the
// quotient and remainder.
inline U256 UDivSmall(U256 n, uint64_t d, uint64_t* rem) {
  const uint64_t limb[4] = {
      static_cast<uint64_t>(n.lo),
      static_cast<uint64_t>(n.lo >> 64),
      static_cast<uint64_t>(n.hi),
      static_cast<uint64_t>(n.hi >> 64)};
  uint64_t ql[4] = {0, 0, 0, 0};
  unsigned __int128 r = 0;
  for (int i = 3; i >= 0; --i) {
    const unsigned __int128 cur = (r << 64) | limb[i];
    ql[i] = static_cast<uint64_t>(cur / d);
    r = cur % d;
  }
  U256 q;
  q.lo = static_cast<unsigned __int128>(ql[0]) |
         (static_cast<unsigned __int128>(ql[1]) << 64);
  q.hi = static_cast<unsigned __int128>(ql[2]) |
         (static_cast<unsigned __int128>(ql[3]) << 64);
  *rem = static_cast<uint64_t>(r);
  return q;
}

// ============================================================================
// Decoding and packing for the three formats.
// ============================================================================
struct FmtCfg { int fw; int bias; int maxfield; };

inline FmtCfg Cfg(int fc) {
  switch (fc) {
    case FMT_H: return FmtCfg{10, 15, 31};
    case FMT_S: return FmtCfg{23, 127, 255};
    default:    return FmtCfg{52, 1023, 2047};
  }
}

inline uint64_t PackFp(int fc, bool sign, uint32_t expfield, uint64_t frac) {
  switch (fc) {
    case FMT_H:
      return static_cast<uint64_t>((sign ? 0x8000u : 0u) |
                                   ((expfield & 0x1Fu) << 10) | (frac & 0x3FFu));
    case FMT_S:
      return static_cast<uint64_t>((sign ? 0x80000000u : 0u) |
                                   ((expfield & 0xFFu) << 23) | (frac & 0x7FFFFFu));
    default:
      return static_cast<uint64_t>((sign ? 0x8000000000000000ull : 0ull) |
                                   (static_cast<uint64_t>(expfield & 0x7FFu) << 52) |
                                   (frac & 0xFFFFFFFFFFFFFull));
  }
}

struct Dec {
  bool sign = false, is_nan = false, is_snan = false, is_inf = false,
       is_zero = false, is_sub = false;
  uint64_t M = 0;  // integer significand with the implicit one for a normal
  int E = 0;       // exponent of M's least significant bit
};

inline Dec DecodeFp(int fc, uint64_t bits) {
  const FmtCfg c = Cfg(fc);
  Dec d;
  uint32_t exp;
  uint64_t frac;
  switch (fc) {
    case FMT_H:
      exp = static_cast<uint32_t>((bits >> 10) & 0x1Fu);
      frac = bits & 0x3FFu;
      d.sign = ((bits >> 15) & 1u) != 0;
      break;
    case FMT_S:
      exp = static_cast<uint32_t>((bits >> 23) & 0xFFu);
      frac = bits & 0x7FFFFFu;
      d.sign = ((bits >> 31) & 1u) != 0;
      break;
    default:
      exp = static_cast<uint32_t>((bits >> 52) & 0x7FFu);
      frac = bits & 0xFFFFFFFFFFFFFull;
      d.sign = ((bits >> 63) & 1u) != 0;
      break;
  }
  if (exp == 0) {
    if (frac == 0) {
      d.is_zero = true;
      d.M = 0;
      d.E = 1 - c.bias - c.fw;
    } else {
      d.is_sub = true;
      d.M = frac;
      d.E = 1 - c.bias - c.fw;
    }
  } else if (exp == static_cast<uint32_t>(c.maxfield)) {
    d.is_inf = (frac == 0);
    d.is_nan = (frac != 0);
    d.is_snan = d.is_nan && (((frac >> (c.fw - 1)) & 1u) == 0);
    d.M = frac;
    d.E = 0;
  } else {
    d.M = (1ull << c.fw) | frac;
    d.E = static_cast<int>(exp) - c.bias - c.fw;
  }
  return d;
}

// ============================================================================
// The one exact rounding step, from a 256-bit magnitude and its exponent.
//   value = sign * m * 2^e, with `sticky` marking nonzero bits below m's LSB.
// ============================================================================
inline Ref RoundU(int fc, bool sign, U256 m, int e, bool sticky, int rm) {
  const FmtCfg c = Cfg(fc);
  const int h = UMsb(m);
  if (h < 0) {
    if (!sticky) return Ref{PackFp(fc, sign, 0, 0), 0};
    if (rm == RM_RUP && !sign) {
      return Ref{PackFp(fc, sign, 0, 1), F_NX | F_UF};
    }
    return Ref{PackFp(fc, sign, 0, 0), F_NX | F_UF};
  }
  const int elead = e + h;
  const int emin = 1 - c.bias;
  const int eeff = elead < emin ? emin : elead;
  const int drop = (eeff - c.fw) - e;
  U256 q;
  bool g = false, rb = false, sb = sticky;
  if (drop <= 0) {
    q = UShl(m, -drop);
  } else {
    q = UShr(m, drop);
    g = UBit(m, drop - 1);
    rb = (drop >= 2) && UBit(m, drop - 2);
    sb = sb || UAnyBelow(m, drop - 2);
  }
  const bool inexact = g || rb || sb;
  bool inc = false;
  switch (rm) {
    case RM_RNE: inc = g && (rb || sb || UBit(q, 0)); break;
    case RM_RTZ: inc = false; break;
    case RM_RDN: inc = sign && inexact; break;
    case RM_RUP: inc = !sign && inexact; break;
    default:     inc = g; break;  // RMM
  }
  U256 w = q;
  if (inc) w = UAdd(q, U256{0, 1});
  int expfield;
  if (UBit(w, c.fw + 1)) {
    expfield = (eeff - emin) + 2;
  } else if (UBit(w, c.fw)) {
    expfield = (eeff - emin) + 1;
  } else {
    expfield = 0;
  }
  if (expfield >= c.maxfield) {
    const bool to_max =
        (rm == RM_RTZ) || (rm == RM_RUP && sign) || (rm == RM_RDN && !sign);
    const uint64_t frac_mask =
        (static_cast<uint64_t>(1) << c.fw) - 1u;
    const uint64_t bits = to_max
        ? PackFp(fc, sign, static_cast<uint32_t>(c.maxfield - 1), frac_mask)
        : PackFp(fc, sign, static_cast<uint32_t>(c.maxfield), 0);
    return Ref{bits, F_OF | F_NX};
  }
  uint32_t f = inexact ? F_NX : 0u;
  if (expfield == 0 && inexact) f |= F_UF;
  const uint64_t frac_mask = (static_cast<uint64_t>(1) << c.fw) - 1u;
  const uint64_t frac = static_cast<uint64_t>(w.lo) & frac_mask;
  return Ref{PackFp(fc, sign, static_cast<uint32_t>(expfield), frac), f};
}

// ============================================================================
// The exact fused multiply-add / subtract.
// ============================================================================
inline Ref ExactFma(int fc, int op, uint64_t abits, uint64_t bbits,
                    uint64_t cbits, int rm) {
  const FmtCfg cfg = Cfg(fc);
  const Dec A = DecodeFp(fc, abits), B = DecodeFp(fc, bbits),
            C = DecodeFp(fc, cbits);
  const bool negp = (op == 2) || (op == 3);
  const bool negc = (op == 1) || (op == 2);
  const bool psign = A.sign ^ B.sign ^ negp;
  const bool csign = C.sign ^ negc;

  if ((A.is_inf && B.is_zero) || (A.is_zero && B.is_inf)) {
    // ISA precedence: 0*inf is invalid even with a quiet-NaN addend, so this
    // is tested before NaN propagation -- matching the RTL.
    return Ref{CanonNaN(fc), F_NV};
  }
  if (A.is_nan || B.is_nan || C.is_nan) {
    return Ref{CanonNaN(fc), (A.is_snan || B.is_snan || C.is_snan) ? F_NV : 0u};
  }
  if (A.is_inf || B.is_inf) {
    if (C.is_inf && csign != psign) return Ref{CanonNaN(fc), F_NV};
    return Ref{PackFp(fc, psign, static_cast<uint32_t>(cfg.maxfield), 0), 0};
  }
  if (C.is_inf) {
    return Ref{PackFp(fc, csign, static_cast<uint32_t>(cfg.maxfield), 0), 0};
  }
  if (A.is_zero || B.is_zero) {
    if (C.is_zero) {
      const bool zs = (psign == csign) ? psign : (rm == RM_RDN);
      return Ref{PackFp(fc, zs, 0, 0), 0};
    }
    // +/-C exactly.
    uint64_t cb = cbits;
    const uint64_t signbit =
        (fc == FMT_H) ? 0x8000ull : (fc == FMT_S ? 0x80000000ull : 0x8000000000000000ull);
    if (csign) cb |= signbit;
    else cb &= ~signbit;
    const uint64_t mask = (fc == FMT_H) ? 0xFFFFull : (fc == FMT_S ? 0xFFFFFFFFull : ~0ull);
    return Ref{cb & mask, 0};
  }

  // Exact product: M values are at most 2^53, so the product is at most 2^106.
  const unsigned __int128 pa =
      static_cast<unsigned __int128>(A.M) * static_cast<unsigned __int128>(B.M);
  const int ep = A.E + B.E;
  const U256 pw = UShl(U256{0, pa}, 0);
  const U256 cw = U256{0, static_cast<unsigned __int128>(C.M)};

  const int top_p = ep + Msb128(pa);
  const int top_c = C.E + static_cast<int>(Msb128(static_cast<unsigned __int128>(C.M)));
  const int etop = (top_p > top_c) ? top_p : top_c;
  // Window bit 0 is 2^ebot; the largest term's leading one lands at bit 254, so
  // bit 255 is the carry position.  The usable span of 254 bits is far wider
  // than the 3p+4 = 163 bits the rounding position can ever need.
  const int ebot = etop - 254;

  // Place the product at window bit 0 = 2^ebot.
  U256 pw_win;
  bool p_sticky = false;
  {
    const int sh = ep - ebot;
    if (sh >= 0) {
      pw_win = UShl(pw, sh);
    } else {
      pw_win = UShr(pw, -sh);
      p_sticky = UAnyBelow(pw, -sh);
    }
  }
  U256 cw_win = U256{};
  bool c_sticky = false;
  if (C.M != 0) {
    const int sh = C.E - ebot;
    if (sh >= 0) {
      cw_win = UShl(cw, sh);
    } else {
      cw_win = UShr(cw, -sh);
      c_sticky = UAnyBelow(cw, -sh);
    }
  }

  U256 sum;
  bool sticky;
  bool sign;
  if (psign == csign) {
    sum = UAdd(pw_win, cw_win);
    sticky = p_sticky || c_sticky;
    sign = psign;
  } else {
    const bool p_ge = (UCmp(pw_win, cw_win) > 0) ||
                      (UCmp(pw_win, cw_win) == 0 && p_sticky && !c_sticky);
    if (p_ge) {
      sum = USub(USub(pw_win, cw_win), U256{0, c_sticky ? 1u : 0u});
      sticky = c_sticky;
      sign = psign;
    } else {
      sum = USub(USub(cw_win, pw_win), U256{0, p_sticky ? 1u : 0u});
      sticky = p_sticky;
      sign = csign;
    }
  }
  if (UZero(sum) && !sticky) {
    return Ref{PackFp(fc, rm == RM_RDN, 0, 0), 0};
  }
  return RoundU(fc, sign, sum, ebot, sticky, rm);
}

// ============================================================================
// The exact square root.
// ============================================================================
inline Ref ExactSqrt(int fc, uint64_t abits, int rm) {
  const FmtCfg cfg = Cfg(fc);
  const Dec A = DecodeFp(fc, abits);
  if (A.is_nan) return Ref{CanonNaN(fc), A.is_snan ? F_NV : 0u};
  if (A.is_inf) {
    return A.sign ? Ref{CanonNaN(fc), F_NV}
                  : Ref{PackFp(fc, false, static_cast<uint32_t>(cfg.maxfield), 0), 0};
  }
  if (A.is_zero) return Ref{PackFp(fc, A.sign, 0, 0), 0};
  if (A.sign) return Ref{CanonNaN(fc), F_NV};

  unsigned __int128 m = static_cast<unsigned __int128>(A.M);
  int e = A.E;
  if ((e & 1) != 0) { m <<= 1; e -= 1; }
  // Scale so the integer square root carries at least fw+3 bits.
  const int bits = Msb128(m) + 1;
  int k = 0;
  while (bits + 2 * k < 2 * (cfg.fw + 3)) ++k;
  const unsigned __int128 n = m << (2 * k);
  unsigned __int128 bit = static_cast<unsigned __int128>(1) << 126;  // 4^63
  unsigned __int128 q = 0;
  unsigned __int128 nn = n;
  while (bit > nn) bit >>= 2;
  for (; bit != 0; bit >>= 2) {
    const unsigned __int128 t = q + bit;
    q >>= 1;
    if (nn >= t) { nn -= t; q += bit; }
  }
  return RoundU(fc, false, U256{0, q}, e / 2 - k, nn != 0, rm);
}

// ============================================================================
// The exact quotient.
// ============================================================================
inline Ref ExactDiv(int fc, uint64_t abits, uint64_t bbits, int rm) {
  const FmtCfg cfg = Cfg(fc);
  const Dec A = DecodeFp(fc, abits), B = DecodeFp(fc, bbits);
  const bool sign = A.sign ^ B.sign;
  if (A.is_nan || B.is_nan) {
    return Ref{CanonNaN(fc), (A.is_snan || B.is_snan) ? F_NV : 0u};
  }
  if ((A.is_inf && B.is_inf) || (A.is_zero && B.is_zero)) {
    return Ref{CanonNaN(fc), F_NV};
  }
  if (A.is_inf) return Ref{PackFp(fc, sign, static_cast<uint32_t>(cfg.maxfield), 0), 0};
  if (B.is_inf) return Ref{PackFp(fc, sign, 0, 0), 0};
  if (B.is_zero) return Ref{PackFp(fc, sign, static_cast<uint32_t>(cfg.maxfield), 0), F_DZ};
  if (A.is_zero) return Ref{PackFp(fc, sign, 0, 0), 0};

  const int msb_a = Msb128(static_cast<unsigned __int128>(A.M));
  const int msb_b = Msb128(static_cast<unsigned __int128>(B.M));
  int s = cfg.fw + 3 + msb_b - msb_a;
  if (s < 0) s = 0;
  // num has fw + 4 + msb_b significant bits at most, so it always fits in the
  // 128-bit intermediate even when A is subnormal.
  const unsigned __int128 num = static_cast<unsigned __int128>(A.M) << s;
  uint64_t r = 0;
  const U256 q = UDivSmall(U256{0, num}, B.M, &r);
  return RoundU(fc, sign, q, A.E - B.E - s, r != 0, rm);
}

}  // namespace mosaic_fpnum

#endif  // MOSAIC_UNIT_FP_NUMERIC_REF_H_
