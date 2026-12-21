#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/millicode/verify_millicode_oracles.py -- Independent 160-Digit Pure-Python
Decimal Golden Oracle & 550+ Vector Generator / Verifier for W4 v3.1 Phase 5A
Native RV64 Millicode ROM.

Modes:
  --gen-vectors : Emit sw/millicode/fp80_test_vectors.h with 550+ diverse FP80
                  test vectors across all 10 x87 entries (normal, subnormal,
                  near-zero cancellation, near-pi/2, quadrant boundaries, huge
                  arguments, C2=1 out-of-range, partial FPREM/FPREM1, specials).
  --verify <h0.json> [--h1 <h1.json>] [--out <report.json>] :
                  Independently verify live W4 Verilator RTL outputs against
                  160-digit exact extFloat80 mathematics, asserting:
                    - max_ulp <= 1.0 across EVERY finite vector
                    - exact special-value & C0/C1/C2/C3 semantics
                    - 100% bit-exact H0 == H1 parity!
"""

from __future__ import annotations

import argparse
import decimal
from decimal import Decimal
import json
from pathlib import Path
import random
import sys
from typing import Any

# Independent 160-digit arbitrary-precision context
PREC = 160
decimal.getcontext().prec = PREC

FP80_BIAS = 16383
FP80_JBIT = 1 << 63
FP80_QNAN_BIT = 1 << 62
FP80_CANON_NAN = (0xC000000000000000, 0xFFFF)

# Entry IDs matching sw/millicode/millicode_abi.h
ID_FSIN = 0
ID_FCOS = 1
ID_FSINCOS = 2
ID_FPTAN = 3
ID_FPATAN = 4
ID_F2XM1 = 5
ID_FYL2X = 6
ID_FYL2XP1 = 7
ID_FPREM = 8
ID_FPREM1 = 9

OP_NAMES = {
    ID_FSIN: "FSIN",
    ID_FCOS: "FCOS",
    ID_FSINCOS: "FSINCOS",
    ID_FPTAN: "FPTAN",
    ID_FPATAN: "FPATAN",
    ID_F2XM1: "F2XM1",
    ID_FYL2X: "FYL2X",
    ID_FYL2XP1: "FYL2XP1",
    ID_FPREM: "FPREM",
    ID_FPREM1: "FPREM1",
}

CC_C0 = 1 << 0
CC_C1 = 1 << 1
CC_C2 = 1 << 2
CC_C3 = 1 << 3
FF_NX = 1 << 8
FF_UF = 1 << 9
FF_OF = 1 << 10
FF_DZ = 1 << 11
FF_NV = 1 << 12


# ============================================================================
# Independent 160-digit Transcendental Math Functions
# ============================================================================
def _atan_tiny(x: Decimal) -> Decimal:
    x2 = x * x
    term = x
    s = x
    k = 1
    eps = Decimal(10) ** (-(PREC - 10))
    while True:
        term = -term * x2
        add = term / Decimal(2 * k + 1)
        if abs(add) < eps:
            break
        s += add
        k += 1
    return s


PI = Decimal(4) * (
    Decimal(4) * _atan_tiny(Decimal(1) / Decimal(5))
    - _atan_tiny(Decimal(1) / Decimal(239))
)
PI_HALF = PI / Decimal(2)
TWO_PI = PI * Decimal(2)


def _ln_raw_near1(x: Decimal) -> Decimal:
    y = x
    for _ in range(5):
        y = y.sqrt()
    u = (y - Decimal(1)) / (y + Decimal(1))
    u2 = u * u
    term = u
    s = u
    n = 1
    eps = Decimal(10) ** (-(PREC - 10))
    while True:
        term = term * u2
        add = term / Decimal(2 * n + 1)
        if abs(add) < eps:
            break
        s += add
        n += 1
    return Decimal(64) * s


LN2 = _ln_raw_near1(Decimal(2))


def _ln_pos(x: Decimal) -> Decimal:
    """160-digit natural log for any positive Decimal x."""
    assert x > 0
    k = 0
    approx_e = int(x.adjusted() * 3.321928094887362)
    if approx_e > 0:
        x = x / Decimal(1 << approx_e)
        k += approx_e
    elif approx_e < 0:
        x = x * Decimal(1 << (-approx_e))
        k += approx_e
    while x >= Decimal(2):
        x /= Decimal(2)
        k += 1
    while x < Decimal("0.5"):
        x *= Decimal(2)
        k -= 1
    ln_m = _ln_raw_near1(x)
    if k == 0:
        return ln_m
    return ln_m + Decimal(k) * LN2


def dec_exp(x: Decimal) -> Decimal:
    """160-digit exp(x) for |x| <= 20000."""
    # Argument reduction: x = k * ln2 + r, |r| <= ln2/2
    k = int((x / LN2).to_integral_value(rounding=decimal.ROUND_HALF_EVEN))
    r = x - Decimal(k) * LN2
    # Further halve 4 times so |r| <= 0.022
    rh = r / Decimal(16)
    term = Decimal(1)
    s = Decimal(1)
    n = 1
    eps = Decimal(10) ** (-(PREC - 10))
    while True:
        term = term * rh / Decimal(n)
        if abs(term) < eps:
            break
        s += term
        n += 1
    for _ in range(4):
        s = s * s
    if k >= 0:
        return s * Decimal(1 << k)
    return s / Decimal(1 << (-k))


def dec_expm1(x: Decimal) -> Decimal:
    """Cancellation-free 160-digit exp(x) - 1."""
    if abs(x) < Decimal("0.1"):
        term = x
        s = x
        n = 2
        eps = Decimal(10) ** (-(PREC - 10))
        while True:
            term = term * x / Decimal(n)
            if abs(term) < eps:
                break
            s += term
            n += 1
        return s
    return dec_exp(x) - Decimal(1)


def dec_sincos(x: Decimal) -> tuple[Decimal, Decimal]:
    """160-digit (sin(x), cos(x)) for arbitrary |x| < 2^64."""
    # Exact modulo pi/2 in 160-digit Decimal!
    q = int((x / PI_HALF).to_integral_value(rounding=decimal.ROUND_HALF_EVEN))
    r = x - Decimal(q) * PI_HALF
    # Halve 3 times so |r| <= pi/32
    rh = r / Decimal(8)
    r2 = rh * rh
    # sin(rh)
    ts = rh
    ss = rh
    # cos(rh)
    tc = Decimal(1)
    sc = Decimal(1)
    eps = Decimal(10) ** (-(PREC - 10))
    k = 1
    while True:
        tc = -tc * r2 / Decimal((2 * k - 1) * (2 * k))
        ts = -ts * r2 / Decimal((2 * k) * (2 * k + 1))
        sc += tc
        ss += ts
        if abs(tc) < eps and abs(ts) < eps:
            break
        k += 1
    # Double-angle 3 times
    for _ in range(3):
        ns = Decimal(2) * ss * sc
        nc = sc * sc - ss * ss
        ss, sc = ns, nc
    qm = q & 3
    if qm == 0:
        return ss, sc
    if qm == 1:
        return sc, -ss
    if qm == 2:
        return -ss, -sc
    return -sc, ss


def dec_atan2(y: Decimal, x: Decimal) -> Decimal:
    """160-digit atan2(y, x) for finite non-zero (y, x)."""
    ay, ax = abs(y), abs(x)
    swapped = ay > ax
    t = (ax / ay) if swapped else (ay / ax)
    # 5 half-angle reductions -> |t| < 1/32
    v = t
    for _ in range(5):
        v = v / (Decimal(1) + (Decimal(1) + v * v).sqrt())
    ang = Decimal(32) * _atan_tiny(v)
    if swapped:
        ang = PI_HALF - ang
    if x < 0:
        ang = PI - ang
    return -ang if y < 0 else ang


def dec_log2(x: Decimal) -> Decimal:
    return _ln_pos(x) / LN2


def dec_log2p1(x: Decimal) -> Decimal:
    """Cancellation-free 160-digit log2(1 + x)."""
    if abs(x) < Decimal("0.25"):
        u = x / (Decimal(2) + x)
        u2 = u * u
        term = u
        s = u
        k = 1
        eps = Decimal(10) ** (-(PREC - 10))
        while True:
            term = term * u2
            add = term / Decimal(2 * k + 1)
            if abs(add) < eps:
                break
            s += add
            k += 1
        return (Decimal(2) * s) / LN2
    return _ln_pos(Decimal(1) + x) / LN2


# ============================================================================
# Exact FP80 (extFloat80) Encode / Decode / Classification / ULP Error
# ============================================================================
def fp80_classify(mant: int, se: int) -> str:
    e = se & 0x7FFF
    if e == 0:
        return "ZERO" if mant == 0 else "SUBNORM"
    if e == 0x7FFF:
        if (mant & FP80_JBIT) == 0:
            return "UNSUPP"
        if (mant & ~FP80_JBIT) == 0:
            return "INF"
        return "QNAN" if (mant & FP80_QNAN_BIT) else "SNAN"
    if (mant & FP80_JBIT) == 0:
        return "UNSUPP"
    return "NORM"


def fp80_canon_input(mant: int, se: int) -> tuple[int, int]:
    """Canonicalize x87 pseudo-denormals (biased exp == 0, J-bit == 1) to min normal."""
    rse = se & 0xFFFF
    if (rse & 0x7FFF) == 0 and (mant & FP80_JBIT) != 0:
        rse |= 1
    return (mant, rse)


def fp80_to_exact_rat(mant: int, se: int) -> tuple[int, int]:
    """Return exact signed value as (signed_int, shift) representing signed_int * 2^shift."""
    sign = (se >> 15) & 1
    e = se & 0x7FFF
    if e == 0:
        if mant == 0:
            return (0, 0)
        shift = -16382 - 63
    else:
        shift = (e - FP80_BIAS) - 63
    return (-mant if sign else mant, shift)


def fp80_to_dec(mant: int, se: int) -> Decimal:
    num, sh = fp80_to_exact_rat(mant, se)
    if num == 0:
        return Decimal(0)
    if sh >= 0:
        return Decimal(num) * Decimal(1 << sh)
    # Note: for huge negative shifts (-16445), Decimal(1<<16445) has ~4950 digits!
    # Temporarily raise precision to avoid rounding intermediate power-of-2 conversion!
    with decimal.localcontext() as ctx:
        ctx.prec = max(PREC, 200)
        return Decimal(num) * (Decimal(2) ** Decimal(sh))


def dec_to_fp80(val: Decimal, neg_zero: bool = False) -> tuple[int, int]:
    """Round exact Decimal to nearest-even FP80 (mant, sign_exp)."""
    if val == 0:
        return (0, 0x8000 if neg_zero else 0x0000)
    sign = 1 if val < 0 else 0
    av = abs(val)
    # Compute binary exponent floor(log2(av))
    with decimal.localcontext() as ctx:
        ctx.prec = max(PREC, 200)
        # Estimate using adjusted()
        est = int(av.adjusted() * 3.321928094887362)
        p2 = Decimal(2) ** Decimal(est)
        while av >= p2 * Decimal(2):
            p2 *= Decimal(2)
            est += 1
        while av < p2:
            p2 /= Decimal(2)
            est -= 1
        exp = est
        if exp > 16383:
            return (FP80_JBIT, (sign << 15) | 0x7FFF)
        if exp < -16446:
            return (0, sign << 15)
        if exp < -16382:
            # Subnormal: LSB is 2^(-16382 - 63) = 2^-16445
            scaled = av * (Decimal(2) ** Decimal(16445))
            m = int(scaled.to_integral_value(rounding=decimal.ROUND_HALF_EVEN))
            if m >= FP80_JBIT:
                return (FP80_JBIT, (sign << 15) | 1)
            return (m, sign << 15)
        scaled = (av / p2) * Decimal(1 << 63)
        m = int(scaled.to_integral_value(rounding=decimal.ROUND_HALF_EVEN))
        if m == (1 << 64):
            m = FP80_JBIT
            exp += 1
            if exp > 16383:
                return (FP80_JBIT, (sign << 15) | 0x7FFF)
        return (m, (sign << 15) | (exp + FP80_BIAS))


def fp80_ulp_distance(got_m: int, got_se: int, exact_val: Decimal) -> float:
    """Exact ULP distance in full 64-bit mantissa FP80 units."""
    cls = fp80_classify(got_m, got_se)
    if cls in ("QNAN", "SNAN", "UNSUPP"):
        return 1e9
    if exact_val == 0:
        return 0.0 if cls == "ZERO" else 1e9

    with decimal.localcontext() as ctx:
        ctx.prec = max(PREC, 200)
        av = abs(exact_val)
        # Overflow check: exact_val >= 2^16384 - 0.5*ulp -> should be inf
        max_fin = (Decimal(1 << 64) - Decimal("0.5")) * (Decimal(2) ** Decimal(16383 - 63))
        if av >= max_fin:
            exp_sign = 1 if exact_val < 0 else 0
            got_sign = (got_se >> 15) & 1
            return 0.0 if (cls == "INF" and got_sign == exp_sign) else 1e9
        if cls == "INF":
            return 1e9
        # Compute floor(log2(|exact_val|))
        est = int(av.adjusted() * 3.321928094887362)
        p2 = Decimal(2) ** Decimal(est)
        while av >= p2 * Decimal(2):
            p2 *= Decimal(2)
            est += 1
        while av < p2:
            p2 /= Decimal(2)
            est -= 1
        ulp_exp = max(est, -16382) - 63
        ulp = Decimal(2) ** Decimal(ulp_exp)
        got_d = fp80_to_dec(got_m, got_se)
        return float(abs(got_d - exact_val) / ulp)


def fp80_from_str(s: str) -> tuple[int, int]:
    neg_z = s.startswith("-") and Decimal(s) == 0
    return dec_to_fp80(Decimal(s), neg_zero=neg_z)


def fp80_pow2(exp: int, sign: int = 0, mant: int = FP80_JBIT) -> tuple[int, int]:
    if exp < -16382:
        sh = -16382 - exp
        return (mant >> sh, (sign << 15))
    return (mant, (sign << 15) | (exp + FP80_BIAS))


def fp80_add_ulps(m: int, se: int, delta: int) -> tuple[int, int]:
    sign = (se >> 15) & 1
    e = se & 0x7FFF
    nm = m + delta
    if nm >= (1 << 64):
        nm = FP80_JBIT
        e += 1
    elif nm < FP80_JBIT and e > 1:
        nm = (1 << 64) - 1
        e -= 1
    return (nm, (sign << 15) | e)


# ============================================================================
# Exact Independent Oracle Evaluator for Every Operation
# ============================================================================
def oracle_eval(op: int, a_m: int, a_se: int, b_m: int, b_se: int) -> dict[str, Any]:
    """Returns expected specification dict for verifying live RTL output."""
    ca = fp80_classify(a_m, a_se)
    sa = (a_se >> 15) & 1
    ea = (a_se & 0x7FFF) - FP80_BIAS

    # --- Trig family: FSIN, FCOS, FSINCOS, FPTAN ---
    if op in (ID_FSIN, ID_FCOS, ID_FSINCOS, ID_FPTAN):
        if ca in ("QNAN", "SNAN", "UNSUPP"):
            return {"kind": "NAN", "nv": ca in ("SNAN", "UNSUPP"), "c2": 0}
        if ca == "INF":
            return {"kind": "NAN", "nv": True, "c2": 0}
        if ca == "ZERO":
            if op == ID_FSIN:
                return {"kind": "EXACT", "r0": (0, sa << 15), "c2": 0}
            if op == ID_FCOS:
                return {"kind": "EXACT", "r0": (FP80_JBIT, FP80_BIAS), "c2": 0}
            if op == ID_FSINCOS:
                return {"kind": "EXACT2", "r0": (0, sa << 15), "r1": (FP80_JBIT, FP80_BIAS), "c2": 0}
            return {"kind": "EXACT2", "r0": (0, sa << 15), "r1": (FP80_JBIT, FP80_BIAS), "c2": 0}
        if ca == "NORM" and ea >= 63:
            return {"kind": "C2_OOR", "r0": (a_m, a_se), "c2": 1}

        # Tiny |x| < 2^-100: avoid expensive huge-precision Decimal series; exact analytic!
        _, sh = fp80_to_exact_rat(a_m, a_se)
        if sh + 63 < -100:
            ca_r0 = fp80_canon_input(a_m, a_se)
            if op == ID_FSIN:
                return {"kind": "EXACT", "r0": ca_r0, "c2": 0}
            if op == ID_FCOS:
                return {"kind": "EXACT", "r0": (FP80_JBIT, FP80_BIAS), "c2": 0}
            if op == ID_FSINCOS:
                return {"kind": "EXACT2", "r0": ca_r0, "r1": (FP80_JBIT, FP80_BIAS), "c2": 0}
            return {"kind": "EXACT2", "r0": ca_r0, "r1": (FP80_JBIT, FP80_BIAS), "c2": 0}

        x = fp80_to_dec(a_m, a_se)
        sv, cv = dec_sincos(x)
        if op == ID_FSIN:
            return {"kind": "FINITE", "v0": sv, "c2": 0}
        if op == ID_FCOS:
            return {"kind": "FINITE", "v0": cv, "c2": 0}
        if op == ID_FSINCOS:
            return {"kind": "FINITE2", "v0": sv, "v1": cv, "c2": 0}
        return {"kind": "FINITE_TAN", "v0": sv / cv, "r1": (FP80_JBIT, FP80_BIAS), "c2": 0}

    # --- FPATAN(y=a, x=b) ---
    if op == ID_FPATAN:
        cb = fp80_classify(b_m, b_se)
        sb = (b_se >> 15) & 1
        if ca in ("QNAN", "SNAN", "UNSUPP") or cb in ("QNAN", "SNAN", "UNSUPP"):
            nv = ca in ("SNAN", "UNSUPP") or cb in ("SNAN", "UNSUPP")
            return {"kind": "NAN", "nv": nv}
        if ca == "ZERO":
            if sb:
                return {"kind": "FINITE", "v0": -PI if sa else PI}
            return {"kind": "EXACT", "r0": (0, sa << 15)}
        if cb == "ZERO":
            return {"kind": "FINITE", "v0": -PI_HALF if sa else PI_HALF}
        if ca == "INF":
            if cb == "INF":
                ang = (Decimal(3) * PI / Decimal(4)) if sb else (PI / Decimal(4))
                return {"kind": "FINITE", "v0": -ang if sa else ang}
            return {"kind": "FINITE", "v0": -PI_HALF if sa else PI_HALF}
        if cb == "INF":
            if sb:
                return {"kind": "FINITE", "v0": -PI if sa else PI}
            return {"kind": "EXACT", "r0": (0, sa << 15)}

        # Finite non-zero: scale by common power of 2 to avoid Decimal exponent overflow!
        ya_num, ya_sh = fp80_to_exact_rat(a_m, a_se)
        xb_num, xb_sh = fp80_to_exact_rat(b_m, b_se)
        ediff = ya_sh - xb_sh
        if ediff < -100:
            if sb:
                return {"kind": "FINITE", "v0": -PI if sa else PI}
            # atan(y/x) == y/x
            with decimal.localcontext() as ctx:
                ctx.prec = max(PREC, 200)
                ratio = (Decimal(ya_num) / Decimal(abs(xb_num))) * (Decimal(2) ** Decimal(ediff))
                return {"kind": "FINITE", "v0": ratio}
        if ediff > 100:
            return {"kind": "FINITE", "v0": -PI_HALF if sa else PI_HALF}
        base = min(ya_sh, xb_sh)
        yd = Decimal(ya_num) * Decimal(1 << (ya_sh - base))
        xd = Decimal(xb_num) * Decimal(1 << (xb_sh - base))
        return {"kind": "FINITE", "v0": dec_atan2(yd, xd)}

    # --- F2XM1(x=a) ---
    if op == ID_F2XM1:
        if ca in ("QNAN", "SNAN", "UNSUPP"):
            return {"kind": "NAN", "nv": ca in ("SNAN", "UNSUPP")}
        if ca == "ZERO":
            return {"kind": "EXACT", "r0": (0, sa << 15)}
        if ca == "INF":
            if sa:
                return {"kind": "EXACT", "r0": (FP80_JBIT, 0x8000 | FP80_BIAS)}
            return {"kind": "EXACT", "r0": (FP80_JBIT, 0x7FFF)}
        if ca == "NORM" and ea >= 14:
            if sa:
                return {"kind": "EXACT", "r0": (FP80_JBIT, 0x8000 | FP80_BIAS)}
            return {"kind": "EXACT", "r0": (FP80_JBIT, 0x7FFF)}
        num, sh = fp80_to_exact_rat(a_m, a_se)
        if sh + 63 < -100:
            with decimal.localcontext() as ctx:
                ctx.prec = max(PREC, 200)
                v = Decimal(num) * (Decimal(2) ** Decimal(sh)) * LN2
                return {"kind": "FINITE", "v0": v}
        x = fp80_to_dec(a_m, a_se)
        return {"kind": "FINITE", "v0": dec_expm1(x * LN2)}

    # --- FYL2X(y=a, x=b) ---
    if op == ID_FYL2X:
        cb = fp80_classify(b_m, b_se)
        sb = (b_se >> 15) & 1
        if ca in ("QNAN", "SNAN", "UNSUPP") or cb in ("QNAN", "SNAN", "UNSUPP"):
            nv = ca in ("SNAN", "UNSUPP") or cb in ("SNAN", "UNSUPP")
            return {"kind": "NAN", "nv": nv}
        if cb == "ZERO":
            if ca == "ZERO":
                return {"kind": "NAN", "nv": True}
            return {"kind": "EXACT", "r0": (FP80_JBIT, ((sa ^ 1) << 15) | 0x7FFF)}
        if sb:
            return {"kind": "NAN", "nv": True}
        if cb == "INF":
            if ca == "ZERO":
                return {"kind": "NAN", "nv": True}
            return {"kind": "EXACT", "r0": (FP80_JBIT, (sa << 15) | 0x7FFF)}
        if b_m == FP80_JBIT and b_se == FP80_BIAS:
            if ca == "INF":
                return {"kind": "NAN", "nv": True}
            return {"kind": "EXACT", "r0": (0, sa << 15)}
        xb_num, xb_sh = fp80_to_exact_rat(b_m, b_se)
        eb_true = xb_sh + xb_num.bit_length() - 1
        log_neg = 1 if eb_true < 0 else 0
        if ca == "ZERO":
            return {"kind": "EXACT", "r0": (0, (sa ^ log_neg) << 15)}
        if ca == "INF":
            return {"kind": "EXACT", "r0": (FP80_JBIT, ((sa ^ log_neg) << 15) | 0x7FFF)}
        # Exact log2(x) = eb_true + log2(m_norm), where m_norm in [1, 2)
        m_dec = Decimal(xb_num) / Decimal(1 << (xb_num.bit_length() - 1))
        log2_x = Decimal(eb_true) + dec_log2(m_dec)
        ya_num, ya_sh = fp80_to_exact_rat(a_m, a_se)
        with decimal.localcontext() as ctx:
            ctx.prec = max(PREC, 200)
            y_val = Decimal(ya_num) * (Decimal(2) ** Decimal(ya_sh))
            return {"kind": "FINITE", "v0": y_val * log2_x}

    # --- FYL2XP1(y=a, x=b) ---
    if op == ID_FYL2XP1:
        cb = fp80_classify(b_m, b_se)
        sb = (b_se >> 15) & 1
        if ca in ("QNAN", "SNAN", "UNSUPP") or cb in ("QNAN", "SNAN", "UNSUPP"):
            nv = ca in ("SNAN", "UNSUPP") or cb in ("SNAN", "UNSUPP")
            return {"kind": "NAN", "nv": nv}
        if cb == "ZERO":
            if ca == "INF":
                return {"kind": "NAN", "nv": True}
            return {"kind": "EXACT", "r0": (0, (sa ^ sb) << 15)}
        if sb and (cb == "INF" or ((b_se & 0x7FFF) > FP80_BIAS) or ((b_se & 0x7FFF) == FP80_BIAS and b_m > FP80_JBIT)):
            return {"kind": "NAN", "nv": True}
        if sb and (b_se & 0x7FFF) == FP80_BIAS and b_m == FP80_JBIT:
            if ca == "ZERO":
                return {"kind": "NAN", "nv": True}
            return {"kind": "EXACT", "r0": (FP80_JBIT, ((sa ^ 1) << 15) | 0x7FFF)}
        if cb == "INF":
            if ca == "ZERO":
                return {"kind": "NAN", "nv": True}
            return {"kind": "EXACT", "r0": (FP80_JBIT, (sa << 15) | 0x7FFF)}
        if ca == "ZERO":
            return {"kind": "EXACT", "r0": (0, (sa ^ sb) << 15)}
        if ca == "INF":
            return {"kind": "EXACT", "r0": (FP80_JBIT, ((sa ^ sb) << 15) | 0x7FFF)}
        xb_num, xb_sh = fp80_to_exact_rat(b_m, b_se)
        ya_num, ya_sh = fp80_to_exact_rat(a_m, a_se)
        with decimal.localcontext() as ctx:
            ctx.prec = max(PREC, 200)
            y_val = Decimal(ya_num) * (Decimal(2) ** Decimal(ya_sh))
            if xb_sh + xb_num.bit_length() - 1 < -100:
                x_val = Decimal(xb_num) * (Decimal(2) ** Decimal(xb_sh))
                return {"kind": "FINITE", "v0": y_val * (x_val / LN2)}
            x_val = Decimal(xb_num) * (Decimal(2) ** Decimal(xb_sh))
            return {"kind": "FINITE", "v0": y_val * dec_log2p1(x_val)}

    # --- FPREM / FPREM1 ---
    if op in (ID_FPREM, ID_FPREM1):
        ieee = op == ID_FPREM1
        cb = fp80_classify(b_m, b_se)
        if ca in ("QNAN", "SNAN", "UNSUPP") or cb in ("QNAN", "SNAN", "UNSUPP"):
            nv = ca in ("SNAN", "UNSUPP") or cb in ("SNAN", "UNSUPP")
            return {"kind": "NAN", "nv": nv, "c2": 0}
        if ca == "INF" or cb == "ZERO":
            return {"kind": "NAN", "nv": True, "c2": 0}
        if ca == "ZERO":
            return {"kind": "EXACT_CC", "r0": (0, sa << 15), "cc": 0}
        if cb == "INF":
            return {"kind": "EXACT_CC", "r0": fp80_canon_input(a_m, a_se), "cc": 0}

        an, ash = fp80_to_exact_rat(a_m, a_se)
        bn, bsh = fp80_to_exact_rat(b_m, b_se)
        # Normalize magnitudes
        am = abs(an)
        bm = abs(bn)
        ea_t = ash + am.bit_length() - 1
        eb_t = bsh + bm.bit_length() - 1
        D = ea_t - eb_t
        if D >= 64:
            # Partial reduction with N=60 (matching our millicode contract, valid in Intel [32,63])
            # Exact: |a| mod (|b| * 2^(D - 60))
            step_sh = D - 60
            # Compute using exact integers: scale both to common shift
            b_scaled_sh = bsh + step_sh
            min_sh = min(ash, b_scaled_sh)
            A_int = am << (ash - min_sh)
            B_int = bm << (b_scaled_sh - min_sh)
            rem_int = A_int % B_int
            if rem_int == 0:
                return {"kind": "EXACT_CC", "r0": (0, sa << 15), "cc": CC_C2}
            with decimal.localcontext() as ctx:
                ctx.prec = max(PREC, 200)
                rem_d = Decimal(-rem_int if sa else rem_int) * (Decimal(2) ** Decimal(min_sh))
                return {"kind": "EXACT_CC", "r0": dec_to_fp80(rem_d, neg_zero=bool(sa)), "cc": CC_C2}

        # Complete reduction D < 64
        min_sh = min(ash, bsh)
        A_int = am << (ash - min_sh)
        B_int = bm << (bsh - min_sh)
        q, rem_int = divmod(A_int, B_int)
        rsign = sa
        if ieee:
            if rem_int * 2 > B_int or (rem_int * 2 == B_int and (q & 1)):
                q += 1
                rem_int = B_int - rem_int
                rsign = sa ^ 1
        cc = 0
        if q & 1:
            cc |= CC_C1
        if q & 2:
            cc |= CC_C3
        if q & 4:
            cc |= CC_C0
        if rem_int == 0:
            return {"kind": "EXACT_CC", "r0": (0, sa << 15), "cc": cc}
        with decimal.localcontext() as ctx:
            ctx.prec = max(PREC, 200)
            rem_d = Decimal(-rem_int if rsign else rem_int) * (Decimal(2) ** Decimal(min_sh))
            return {"kind": "EXACT_CC", "r0": dec_to_fp80(rem_d, neg_zero=bool(rsign)), "cc": cc}

    raise ValueError(f"Unknown op {op}")


# ============================================================================
# Comprehensive 560+ Vector Suite Generator
# ============================================================================
def build_vector_suite() -> list[dict[str, Any]]:
    rng = random.Random(0x57343331)
    vecs: list[dict[str, Any]] = []

    def add(op: int, tag: str, a: tuple[int, int], b: tuple[int, int] = (0, 0)) -> None:
        vecs.append({
            "idx": len(vecs),
            "op": op,
            "tag": tag,
            "a_m": a[0],
            "a_se": a[1],
            "b_m": b[0],
            "b_se": b[1],
        })

    POS_ZERO = (0, 0x0000)
    NEG_ZERO = (0, 0x8000)
    POS_INF = (FP80_JBIT, 0x7FFF)
    NEG_INF = (FP80_JBIT, 0xFFFF)
    QNAN = (0xC000000000001234, 0x7FFF)
    SNAN = (0x8000000000005678, 0x7FFF)
    UNNORM = (0x4000000000000001, 0x3FFF)
    ONE = (FP80_JBIT, FP80_BIAS)
    NEG_ONE = (FP80_JBIT, 0x8000 | FP80_BIAS)
    HALF = (FP80_JBIT, FP80_BIAS - 1)
    TWO = (FP80_JBIT, FP80_BIAS + 1)

    PI_FP = dec_to_fp80(PI)
    PI2_FP = dec_to_fp80(PI_HALF)
    PI4_FP = dec_to_fp80(PI / Decimal(4))
    PI32_FP = dec_to_fp80(Decimal(3) * PI_HALF)
    TWOPI_FP = dec_to_fp80(TWO_PI)

    # Common trig inputs (70+ vectors for FSIN, 65+ FCOS, 55+ FSINCOS, 55+ FPTAN)
    trig_core: list[tuple[str, tuple[int, int]]] = [
        ("+0", POS_ZERO),
        ("-0", NEG_ZERO),
        ("+inf", POS_INF),
        ("-inf", NEG_INF),
        ("qNaN", QNAN),
        ("sNaN", SNAN),
        ("unnormal", UNNORM),
        ("OOR_+2^63", fp80_pow2(63, 0)),
        ("OOR_-2^63", fp80_pow2(63, 1)),
        ("OOR_+2^100", fp80_pow2(100, 0)),
        ("max_inrange_2^63-1ulp", fp80_pow2(62, 0, 0xFFFFFFFFFFFFFFFF)),
        ("tiny_1e-18", fp80_from_str("1e-18")),
        ("tiny_-1e-18", fp80_from_str("-1e-18")),
        ("tiny_1e-12", fp80_from_str("1e-12")),
        ("tiny_2^-33", fp80_pow2(-33, 0)),
        ("tiny_2^-32", fp80_pow2(-32, 0)),
        ("tiny_2^-60", fp80_pow2(-60, 1)),
        ("min_norm", fp80_pow2(-16382, 0)),
        ("subnorm_2^-16400", fp80_pow2(-16400, 0)),
        ("subnorm_min", (1, 0x0000)),
        ("small_pi/256_m1", fp80_add_ulps(*dec_to_fp80(PI / Decimal(256)), -1)),
        ("small_pi/256_p1", fp80_add_ulps(*dec_to_fp80(PI / Decimal(256)), 1)),
        ("pi/6", dec_to_fp80(PI / Decimal(6))),
        ("pi/4", PI4_FP),
        ("pi/3", dec_to_fp80(PI / Decimal(3))),
        ("pi/2-1ulp", fp80_add_ulps(*PI2_FP, -1)),
        ("pi/2", PI2_FP),
        ("pi/2+1ulp", fp80_add_ulps(*PI2_FP, 1)),
        ("-pi/2", (PI2_FP[0], PI2_FP[1] | 0x8000)),
        ("pi-1ulp", fp80_add_ulps(*PI_FP, -1)),
        ("pi", PI_FP),
        ("pi+1ulp", fp80_add_ulps(*PI_FP, 1)),
        ("3pi/2-1ulp", fp80_add_ulps(*PI32_FP, -1)),
        ("3pi/2", PI32_FP),
        ("3pi/2+1ulp", fp80_add_ulps(*PI32_FP, 1)),
        ("2pi-1ulp", fp80_add_ulps(*TWOPI_FP, -1)),
        ("2pi", TWOPI_FP),
        ("1.0", ONE),
        ("-1.0", NEG_ONE),
        ("0.5", HALF),
        ("1000.0", fp80_from_str("1000.0")),
        ("-1000.0", fp80_from_str("-1000.0")),
        ("1e5", fp80_from_str("100000.0")),
        ("-1e5", fp80_from_str("-100000.0")),
        ("1e9", fp80_from_str("1000000000.0")),
        ("2^30", fp80_pow2(30, 0)),
        ("2^45+frac", fp80_pow2(45, 0, 0xB504F333F9DE6484)),
        ("2^58+frac", fp80_pow2(58, 1, 0xC90FDAA22168C235)),
        ("2^62+frac", fp80_pow2(62, 0, 0x921FB54442D18469)),
        # Red-team regressions: P0-3 fast-path cancellation, P0-4 e-32/e-33 cutoffs, P1-3 subnorm/pden
        ("p03_fp_e15_N20893", (0x8032A5CCC4014564, 0x400E)),
        ("p03_fp_e15_N20916", (0x8056C6A60D234636, 0x400E)),
        ("p03_fp_e15_N24572", (0x96C59B7AC3FD8662, 0x400E)),
        ("p03_ph_cf_2549491779", (0x97F6284300000000, 0x401E)),
        ("p03_near_1pi2_m1", (0xC90FDAA12168C235, 0x3FFF)),
        ("p03_near_100pi2_p1", (0x9D1462CEAC19D7B9, 0x4006)),
        ("p03_near_10000pi2_p1", (0xF56FDA62E9D06111, 0x400C)),
        ("p04_e-32_mc", (0xC000000000000000, 0x3FDF)),
        ("p04_e-32_mf", (0xFFFFFFFFFFFFFFFF, 0x3FDF)),
        ("p04_e-33_mf", (0xFFFFFFFFFFFFFFFF, 0x3FDE)),
        ("p13_subnorm_max", (0x7FFFFFFFFFFFFFFF, 0x0000)),
        ("p13_pseudo_den", (0x8000000000000001, 0x0000)),
    ]

    for tag, v in trig_core:
        add(ID_FSIN, f"fsin_{tag}", v)
        add(ID_FCOS, f"fcos_{tag}", v)
        add(ID_FSINCOS, f"fsincos_{tag}", v)
        add(ID_FPTAN, f"fptan_{tag}", v)

    # Extra pseudorandom trig vectors covering all k in [0..63] and exponents [-20..+61]
    for i in range(25):
        sign = i & 1
        exp = rng.choice([-20, -10, -7, -4, -1, 0, 1, 2, 5, 10, 20, 35, 50, 61])
        mant = FP80_JBIT | rng.getrandbits(63)
        v = (mant, (sign << 15) | (exp + FP80_BIAS))
        add(ID_FSIN, f"fsin_rnd{i}", v)
        add(ID_FCOS, f"fcos_rnd{i}", v)
        if i < 15:
            add(ID_FSINCOS, f"fsincos_rnd{i}", v)
            add(ID_FPTAN, f"fptan_rnd{i}", v)

    # --- FPATAN (y, x) (~75 vectors) ---
    atan_cases = [
        ("qNaN_y", QNAN, ONE),
        ("sNaN_x", ONE, SNAN),
        ("unnorm", UNNORM, ONE),
        ("+0_+0", POS_ZERO, POS_ZERO),
        ("-0_+0", NEG_ZERO, POS_ZERO),
        ("+0_-0", POS_ZERO, NEG_ZERO),
        ("-0_-0", NEG_ZERO, NEG_ZERO),
        ("+1_+0", ONE, POS_ZERO),
        ("-1_-0", NEG_ONE, NEG_ZERO),
        ("+inf_+inf", POS_INF, POS_INF),
        ("-inf_+inf", NEG_INF, POS_INF),
        ("+inf_-inf", POS_INF, NEG_INF),
        ("-inf_-inf", NEG_INF, NEG_INF),
        ("+inf_1", POS_INF, ONE),
        ("-inf_-1", NEG_INF, NEG_ONE),
        ("1_+inf", ONE, POS_INF),
        ("-1_-inf", NEG_ONE, NEG_INF),
        ("Q1_1_1", ONE, ONE),
        ("Q2_1_-1", ONE, NEG_ONE),
        ("Q3_-1_-1", NEG_ONE, NEG_ONE),
        ("Q4_-1_1", NEG_ONE, ONE),
        ("tiny_ratio_1e-18", fp80_from_str("1e-18"), ONE),
        ("tiny_ratio_-1e-18", fp80_from_str("-1e-18"), ONE),
        ("huge_ratio_1e18", fp80_from_str("1e18"), ONE),
        ("huge_ratio_negx", fp80_from_str("1e-18"), NEG_ONE),
        ("extreme_same_hi", fp80_pow2(16000, 0, 0xC000000000000001), fp80_pow2(16000, 0, 0x9000000000000003)),
        ("extreme_same_lo", fp80_pow2(-16000, 1, 0xA000000000000007), fp80_pow2(-16000, 1, 0xF000000000000005)),
        ("extreme_subnorm_y", (0x123456789ABCDEF, 0x0000), ONE),
        ("extreme_subnorm_both", (0x100000000000000, 0x0000), (0x300000000000000, 0x0000)),
        ("extreme_diff_hi", fp80_pow2(16000, 0), fp80_pow2(-100, 0)),
        ("extreme_diff_lo", fp80_pow2(-16000, 0), fp80_pow2(100, 0)),
        ("boundary_1_64", fp80_pow2(-6, 0), ONE),
        ("boundary_1_64_p1", fp80_add_ulps(*fp80_pow2(-6, 0), 1), ONE),
        ("boundary_1_32", fp80_pow2(-5, 0), ONE),
        ("boundary_31_32", dec_to_fp80(Decimal(31) / Decimal(32)), ONE),
        ("sqrt3_1", dec_to_fp80(Decimal(3).sqrt()), ONE),
        ("1_sqrt3", ONE, dec_to_fp80(Decimal(3).sqrt())),
        # Red-team regression P0-4: exp=-32/-33 polynomial cutoff boundary
        ("p04_e-32_p", (0xFFFFFFFFFFFFFFFF, 0x3FDF), ONE),
        ("p04_e-32_n", (0xFFFFFFFFFFFFFFFF, 0xBFDF), ONE),
        ("p04_e-33_p", (0xFFFFFFFFFFFFFFFF, 0x3FDE), ONE),
    ]
    for tag, yv, xv in atan_cases:
        add(ID_FPATAN, f"fpatan_{tag}", yv, xv)
    for i in range(32):
        sy = (i >> 0) & 1
        sx = (i >> 1) & 1
        ey = rng.randint(-12, 12)
        ex = ey + rng.randint(-8, 8)
        my = FP80_JBIT | rng.getrandbits(63)
        mx = FP80_JBIT | rng.getrandbits(63)
        add(ID_FPATAN, f"fpatan_rnd{i}", (my, (sy << 15) | (ey + FP80_BIAS)), (mx, (sx << 15) | (ex + FP80_BIAS)))

    # --- F2XM1 (~65 vectors) ---
    f2xm1_cases = [
        ("+0", POS_ZERO),
        ("-0", NEG_ZERO),
        ("+1.0", ONE),
        ("-1.0", NEG_ONE),
        ("+0.5", HALF),
        ("-0.5", (FP80_JBIT, 0x8000 | (FP80_BIAS - 1))),
        ("+0.25", fp80_pow2(-2, 0)),
        ("-0.25", fp80_pow2(-2, 1)),
        ("+1e-18", fp80_from_str("1e-18")),
        ("-1e-18", fp80_from_str("-1e-18")),
        ("+1e-12", fp80_from_str("1e-12")),
        ("-1e-12", fp80_from_str("-1e-12")),
        ("+2^-60", fp80_pow2(-60, 0)),
        ("-2^-60", fp80_pow2(-60, 1)),
        ("+2^-100", fp80_pow2(-100, 0)),
        ("subnorm_2^-16400", fp80_pow2(-16400, 0)),
        ("+1/128-1ulp", fp80_add_ulps(*fp80_pow2(-7, 0), -1)),
        ("+1/128", fp80_pow2(-7, 0)),
        ("+1/128+1ulp", fp80_add_ulps(*fp80_pow2(-7, 0), 1)),
        ("-1/128", fp80_pow2(-7, 1)),
        ("+1/64", fp80_pow2(-6, 0)),
        ("-1/64", fp80_pow2(-6, 1)),
        ("+1-1ulp", fp80_add_ulps(*ONE, -1)),
        ("-1+1ulp", (0xFFFFFFFFFFFFFFFF, 0x8000 | (FP80_BIAS - 1))),
        ("+inf", POS_INF),
        ("-inf", NEG_INF),
        ("qNaN", QNAN),
        ("sNaN", SNAN),
        ("unnorm", UNNORM),
        ("ext_+1.5", fp80_from_str("1.5")),
        ("ext_-1.5", fp80_from_str("-1.5")),
        ("ext_+10.25", fp80_from_str("10.25")),
        # Red-team regressions P0-2 (128-bit shift overflow at |x| in [2^n-1/128, 2^n)) & P2-3 (NX at x>=121)
        ("p02_e0_ff00_p", (0xFF00000000000000, 0x3FFF)),
        ("p02_e0_ff00_n", (0xFF00000000000000, 0xBFFF)),
        ("p02_e0_ffff_p", (0xFFFFFFFFFFFFFFFF, 0x3FFF)),
        ("p02_e0_ffff_n", (0xFFFFFFFFFFFFFFFF, 0xBFFF)),
        ("p02_e1_ffff_p", (0xFFFFFFFFFFFFFFFF, 0x4000)),
        ("p02_e1_ffff_n", (0xFFFFFFFFFFFFFFFF, 0xC000)),
        ("p02_e4_ffff_p", (0xFFFFFFFFFFFFFFFF, 0x4003)),
        ("p02_e4_ffff_n", (0xFFFFFFFFFFFFFFFF, 0xC003)),
        ("p02_e12_ffff_p", (0xFFFFFFFFFFFFFFFF, 0x400B)),
        ("p02_e13_ffff_p", (0xFFFFFFFFFFFFFFFF, 0x400C)),
        ("p23_int121", fp80_from_str("121.0")),
        ("p23_int125", fp80_from_str("125.0")),
    ]
    for tag, v in f2xm1_cases:
        add(ID_F2XM1, f"f2xm1_{tag}", v)
    for i in range(32):
        sign = i & 1
        exp = rng.choice([-40, -15, -8, -7, -6, -4, -2, -1])
        mant = FP80_JBIT | rng.getrandbits(63)
        add(ID_F2XM1, f"f2xm1_rnd{i}", (mant, (sign << 15) | (exp + FP80_BIAS)))

    # --- FYL2X(y, x) (~65 vectors) ---
    fyl2x_cases = [
        ("qNaN_x", ONE, QNAN),
        ("sNaN_y", SNAN, TWO),
        ("x_neg", ONE, NEG_ONE),
        ("x_neginf", ONE, NEG_INF),
        ("x_zero_y_pos", ONE, POS_ZERO),
        ("x_zero_y_neg", NEG_ONE, NEG_ZERO),
        ("x_zero_y_zero", POS_ZERO, POS_ZERO),
        ("x_one_y_pos", ONE, ONE),
        ("x_one_y_neg", NEG_ONE, ONE),
        ("x_one_y_inf", POS_INF, ONE),
        ("x_inf_y_pos", ONE, POS_INF),
        ("x_inf_y_zero", POS_ZERO, POS_INF),
        ("y_zero_x_2", POS_ZERO, TWO),
        ("y_zero_x_half", POS_ZERO, HALF),
        ("y_inf_x_2", POS_INF, TWO),
        ("y_inf_x_half", POS_INF, HALF),
        ("1_2", ONE, TWO),
        ("1_half", ONE, HALF),
        ("1_1+1ulp", ONE, fp80_add_ulps(*ONE, 1)),
        ("1_1-1ulp", ONE, (0xFFFFFFFFFFFFFFFF, FP80_BIAS - 1)),
        ("1_1+1e-12", ONE, dec_to_fp80(Decimal("1") + Decimal("1e-12"))),
        ("1_1-1e-12", ONE, dec_to_fp80(Decimal("1") - Decimal("1e-12"))),
        ("1_1+1e-18", ONE, dec_to_fp80(Decimal("1") + Decimal("1e-18"))),
        ("1_1-1e-18", ONE, dec_to_fp80(Decimal("1") - Decimal("1e-18"))),
        ("pi_e", PI_FP, dec_to_fp80(dec_exp(Decimal(1)))),
        ("1_2^16383", ONE, fp80_pow2(16383, 0)),
        ("1_2^-16382", ONE, fp80_pow2(-16382, 0)),
        ("1_subnorm_min", ONE, (1, 0x0000)),
        ("1_j64_fold", ONE, (0xFF80000000000001, FP80_BIAS)),
        ("1_j64_e0", ONE, (0xFF00000000000001, FP80_BIAS - 1)),
        ("ovf_y_big", fp80_pow2(16380, 0), fp80_pow2(100, 0)),
        ("udf_y_tiny", fp80_pow2(-16382, 0), fp80_add_ulps(*ONE, 16)),
        # Red-team regressions P0-4 (u_exp=-32/-33) & P2-2 (no DZ on +-Inf * log2(0))
        ("p04_u_m32", (0xB17217F56A24E1E2, 0x3FFF), (0x80000001FFFFFFFF, 0x3FFF)),
        ("p04_u_m33", ONE, (0x80000000FFFFFFFF, 0x3FFF)),
        ("p22_inf_p0", POS_INF, POS_ZERO),
        ("p22_ninf_p0", NEG_INF, POS_ZERO),
    ]
    for tag, yv, xv in fyl2x_cases:
        add(ID_FYL2X, f"fyl2x_{tag}", yv, xv)
    for i in range(32):
        sy = i & 1
        ey = rng.randint(-10, 10)
        ex = rng.choice([-16000, -100, -5, -1, 0, 1, 5, 100, 16000])
        my = FP80_JBIT | rng.getrandbits(63)
        mx = FP80_JBIT | rng.getrandbits(63)
        add(ID_FYL2X, f"fyl2x_rnd{i}", (my, (sy << 15) | (ey + FP80_BIAS)), (mx, ex + FP80_BIAS))

    # --- FYL2XP1(y, x) (~65 vectors) ---
    fyl2xp1_cases = [
        ("qNaN_x", ONE, QNAN),
        ("sNaN_y", SNAN, HALF),
        ("x_+0_y_1", ONE, POS_ZERO),
        ("x_-0_y_1", ONE, NEG_ZERO),
        ("x_+0_y_inf", POS_INF, POS_ZERO),
        ("x_-1_y_1", ONE, NEG_ONE),
        ("x_-1_y_0", POS_ZERO, NEG_ONE),
        ("x_-2_invalid", ONE, fp80_pow2(1, 1)),
        ("x_+inf_y_1", ONE, POS_INF),
        ("x_+inf_y_0", POS_ZERO, POS_INF),
        ("x_1e-18", ONE, fp80_from_str("1e-18")),
        ("x_-1e-18", ONE, fp80_from_str("-1e-18")),
        ("x_1e-12", ONE, fp80_from_str("1e-12")),
        ("x_-1e-12", ONE, fp80_from_str("-1e-12")),
        ("x_2^-60", ONE, fp80_pow2(-60, 0)),
        ("x_-2^-60", ONE, fp80_pow2(-60, 1)),
        ("x_2^-100", ONE, fp80_pow2(-100, 0)),
        ("x_subnorm", ONE, fp80_pow2(-16400, 0)),
        ("x_1/128-1ulp", ONE, fp80_add_ulps(*fp80_pow2(-7, 0), -1)),
        ("x_1/128+1ulp", ONE, fp80_add_ulps(*fp80_pow2(-7, 0), 1)),
        ("x_-1/128", ONE, fp80_pow2(-7, 1)),
        ("x_+0.2928", PI_FP, dec_to_fp80(Decimal(1) - Decimal(2).sqrt() / Decimal(2))),
        ("x_-0.2928", PI_FP, dec_to_fp80(-(Decimal(1) - Decimal(2).sqrt() / Decimal(2)))),
        ("x_+1.0", ONE, ONE),
        ("x_-0.5", ONE, (FP80_JBIT, 0x8000 | (FP80_BIAS - 1))),
        ("x_-1+2^-50", ONE, dec_to_fp80(Decimal(-1) + (Decimal(2) ** Decimal(-50)))),
        ("x_2^70", ONE, fp80_pow2(70, 0)),
        # Red-team regressions P0-4 (u_exp=-32/-33) & P2-2 (no DZ on +-Inf * log2(1-1))
        ("p04_u_m32", (0xB17217F56A24E1E2, 0x3FFF), (0xFFFFFFFFFFFFFFFF, 0x3FE0)),
        ("p04_u_m32_one", ONE, (0xFFFFFFFFFFFFFFFF, 0x3FE0)),
        ("p04_u_m33", ONE, (0xFFFFFFFFFFFFFFFF, 0x3FDF)),
        ("p22_inf_neg1", POS_INF, NEG_ONE),
        ("p22_ninf_neg1", NEG_INF, NEG_ONE),
    ]
    for tag, yv, xv in fyl2xp1_cases:
        add(ID_FYL2XP1, f"fyl2xp1_{tag}", yv, xv)
    for i in range(32):
        sy = i & 1
        sx = (i >> 1) & 1
        ey = rng.randint(-10, 10)
        ex = rng.choice([-60, -25, -10, -8, -7, -5, -3, -2])
        my = FP80_JBIT | rng.getrandbits(63)
        mx = FP80_JBIT | rng.getrandbits(63)
        add(ID_FYL2XP1, f"fyl2xp1_rnd{i}", (my, (sy << 15) | (ey + FP80_BIAS)), (mx, (sx << 15) | (ex + FP80_BIAS)))

    # --- FPREM & FPREM1 (~64 vectors total) ---
    fprem_pairs = [
        ("qNaN", QNAN, ONE),
        ("sNaN", ONE, SNAN),
        ("inf_div", POS_INF, ONE),
        ("div_zero", ONE, POS_ZERO),
        ("+0_1", POS_ZERO, ONE),
        ("-0_1", NEG_ZERO, ONE),
        ("1_inf", ONE, POS_INF),
        ("lt_small", fp80_from_str("0.25"), ONE),
        ("lt_tie_half", HALF, ONE),
        ("lt_gt_half", fp80_from_str("0.75"), ONE),
        ("exact_q0", fp80_from_str("0.375"), ONE),
        ("exact_q1", fp80_from_str("1.5"), ONE),
        ("exact_q2", fp80_from_str("2.5"), ONE),
        ("exact_q3", fp80_from_str("3.5"), ONE),
        ("exact_q4", fp80_from_str("4.25"), ONE),
        ("exact_q5", fp80_from_str("5.75"), ONE),
        ("exact_q6", fp80_from_str("6.5"), ONE),
        ("exact_q7", fp80_from_str("7.5"), ONE),
        ("neg_a_exact_zero", fp80_from_str("-6.0"), fp80_from_str("3.0")),
        ("neg_a_neg_b", fp80_from_str("-17.25"), fp80_from_str("-5.0")),
        ("pi_mod_1", PI_FP, ONE),
        ("1000_mod_pi", fp80_from_str("1000.0"), PI_FP),
        ("D63_max_complete", fp80_pow2(63, 0, 0xFEDCBA9876543211), fp80_pow2(0, 0, 0x8123456789ABCDEF)),
        ("D64_partial", fp80_pow2(64, 0, 0xFEDCBA9876543211), fp80_pow2(0, 0, 0x8123456789ABCDEF)),
        ("D125_partial", fp80_pow2(125, 1, 0xA5A5A5A5A5A5A5A5), fp80_pow2(0, 0, 0x9999999999999999)),
        ("D500_partial", fp80_pow2(500, 0, 0xC90FDAA22168C235), fp80_pow2(0, 0, 0xB17217F7D1CF79AB)),
        ("subnorm_rem", (0x7000000000000000, 0x0000), (0x3000000000000000, 0x0000)),
        ("norm_by_subnorm_D10", fp80_pow2(-16375, 0, 0xA000000000000001), (0x0100000000000001, 0x0000)),
        # Red-team regression P1-3: pseudo-denormal canonicalization on unchanged-return paths
        ("p13_pden_lt_one", (0x8000000000000001, 0x0000), ONE),
        ("p13_pden_inf", (0x8000000000000001, 0x0000), POS_INF),
    ]
    for tag, av, bv in fprem_pairs:
        add(ID_FPREM, f"fprem_{tag}", av, bv)
        add(ID_FPREM1, f"fprem1_{tag}", av, bv)
    for i in range(6):
        sa = i & 1
        sb = (i >> 1) & 1
        D = rng.choice([0, 1, 15, 31, 62, 63])
        eb = rng.randint(-100, 100)
        ea = eb + D
        ma = FP80_JBIT | rng.getrandbits(63)
        mb = FP80_JBIT | rng.getrandbits(63)
        add(ID_FPREM, f"fprem_rnd{i}", (ma, (sa << 15) | (ea + FP80_BIAS)), (mb, (sb << 15) | (eb + FP80_BIAS)))
        add(ID_FPREM1, f"fprem1_rnd{i}", (ma, (sa << 15) | (ea + FP80_BIAS)), (mb, (sb << 15) | (eb + FP80_BIAS)))

    return vecs


def emit_vectors_header(out_path: Path, vecs: list[dict[str, Any]]) -> None:
    lines = [
        "/* SPDX-License-Identifier: Apache-2.0 */",
        "/* AUTO-GENERATED by sw/millicode/verify_millicode_oracles.py */",
        "#ifndef MOSAIC_W4_V31_FP80_TEST_VECTORS_H_",
        "#define MOSAIC_W4_V31_FP80_TEST_VECTORS_H_",
        "",
        "#include <stdint.h>",
        "",
        "typedef struct {",
        "    uint32_t op;",
        "    uint32_t pad;",
        "    uint64_t a_m;",
        "    uint64_t a_se;",
        "    uint64_t b_m;",
        "    uint64_t b_se;",
        "    const char *tag;",
        "} fp80_test_vec_t;",
        "",
        f"#define FP80_TEST_VEC_COUNT {len(vecs)}U",
        "",
        f"static const fp80_test_vec_t kFp80TestVecs[{len(vecs)}] = {{",
    ]
    for v in vecs:
        lines.append(
            f"    {{ {v['op']}U, 0U, 0x{v['a_m']:016X}ULL, 0x{v['a_se']:04X}ULL, "
            f"0x{v['b_m']:016X}ULL, 0x{v['b_se']:04X}ULL, \"{v['tag']}\" }},"
        )
    lines.append("};")
    lines.append("")
    lines.append("#endif /* MOSAIC_W4_V31_FP80_TEST_VECTORS_H_ */")
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"Generated {out_path} ({len(vecs)} diverse FP80 vectors)")


def verify_dump(h0_path: Path, h1_path: Path | None, out_report: Path | None) -> int:
    vecs = build_vector_suite()
    h0 = json.loads(h0_path.read_text(encoding="utf-8"))
    h0_res = h0["fp80_results"]
    assert len(h0_res) == len(vecs), f"Vector count mismatch: {len(h0_res)} vs {len(vecs)}"

    h1_parity_ok = True
    if h1_path is not None:
        h1 = json.loads(h1_path.read_text(encoding="utf-8"))
        if (
            h0["rom_size_bytes"] != h1["rom_size_bytes"]
            or h0["rom_crc32c"] != h1["rom_crc32c"]
            or h0["pass"] != h1["pass"]
            or h0["fail"] != 0
            or h1["fail"] != 0
            or h0["parity_hash"] != h1["parity_hash"]
            or h0["fp80_results"] != h1["fp80_results"]
        ):
            h1_parity_ok = False
            sys.stderr.write("FAIL: H0 vs H1 architectural parity mismatch!\n")

    per_op: dict[str, dict[str, Any]] = {}
    for op_id, name in OP_NAMES.items():
        per_op[name] = {
            "count": 0,
            "pass": 0,
            "fail": 0,
            "max_ulp": 0.0,
            "worst_tag": "",
        }

    failures: list[str] = []
    for v, got in zip(vecs, h0_res):
        op = v["op"]
        op_name = OP_NAMES[op]
        st_rec = per_op[op_name]
        st_rec["count"] += 1

        gm0 = int(got["m0"], 16)
        gse0 = int(got["se0"], 16)
        gm1 = int(got["m1"], 16)
        gse1 = int(got["se1"], 16)
        gst = int(got["st"], 16)

        exp = oracle_eval(op, v["a_m"], v["a_se"], v["b_m"], v["b_se"])
        kind = exp["kind"]
        ok = True
        ulp = 0.0
        reason = ""

        if kind == "NAN":
            if fp80_classify(gm0, gse0) != "QNAN":
                ok = False
                reason = f"expected QNAN got ({gm0:#x}, {gse0:#x})"
            if exp.get("nv", False) and not (gst & FF_NV):
                ok = False
                reason += " missing NV"
            if "c2" in exp and (((gst & CC_C2) != 0) != bool(exp["c2"])):
                ok = False
                reason += " bad C2"
        elif kind == "C2_OOR":
            if not (gst & CC_C2) or (gm0, gse0) != exp["r0"]:
                ok = False
                reason = f"expected C2=1 & unchanged input, got st={gst:#x} ({gm0:#x},{gse0:#x})"
        elif kind == "EXACT":
            if (gm0, gse0) != exp["r0"]:
                ok = False
                reason = f"exact mismatch got=({gm0:#x},{gse0:#x}) exp=({exp['r0'][0]:#x},{exp['r0'][1]:#x})"
            if "c2" in exp and (((gst & CC_C2) != 0) != bool(exp["c2"])):
                ok = False
                reason += " bad C2"
        elif kind == "EXACT2":
            if (gm0, gse0) != exp["r0"] or (gm1, gse1) != exp["r1"]:
                ok = False
                reason = f"exact2 mismatch"
        elif kind == "EXACT_CC":
            got_cc = gst & 0xF
            if (gm0, gse0) != exp["r0"] or got_cc != exp["cc"]:
                ok = False
                reason = (
                    f"fprem mismatch got=({gm0:#x},{gse0:#x},cc={got_cc:#x}) "
                    f"exp=({exp['r0'][0]:#x},{exp['r0'][1]:#x},cc={exp['cc']:#x})"
                )
        elif kind == "FINITE":
            ulp = fp80_ulp_distance(gm0, gse0, exp["v0"])
            if ulp > 1.0:
                ok = False
                reason = f"ULP={ulp:.4f} > 1.0 got=({gm0:#x},{gse0:#x})"
            if "c2" in exp and (((gst & CC_C2) != 0) != bool(exp["c2"])):
                ok = False
                reason += " bad C2"
        elif kind == "FINITE2":
            u0 = fp80_ulp_distance(gm0, gse0, exp["v0"])
            u1 = fp80_ulp_distance(gm1, gse1, exp["v1"])
            ulp = max(u0, u1)
            if ulp > 1.0:
                ok = False
                reason = f"ULP=({u0:.4f},{u1:.4f}) > 1.0"
        elif kind == "FINITE_TAN":
            ulp = fp80_ulp_distance(gm0, gse0, exp["v0"])
            if ulp > 1.0 or (gm1, gse1) != exp["r1"]:
                ok = False
                reason = f"FPTAN ULP={ulp:.4f}, r1=({gm1:#x},{gse1:#x})"

        # Strict canonical & IEEE/x87 flag regressions (P1-3, P2-2, P2-3)
        if (gse0 & 0x7FFF) == 0 and (gm0 & FP80_JBIT) != 0:
            ok = False
            reason += " pseudo-denormal r0 output"
        if op in (ID_FSIN, ID_FSINCOS, ID_FPTAN):
            if (v["a_se"] & 0x7FFF) == 0 and v["a_m"] != 0 and (v["a_m"] & FP80_JBIT) == 0:
                if (gst & FF_UF) == 0:
                    ok = False
                    reason += " missing UF on subnormal trig"
        if op == ID_F2XM1 and v["tag"] in ("f2xm1_p23_int121", "f2xm1_p23_int125"):
            if (gst & FF_NX) == 0:
                ok = False
                reason += " missing NX on F2XM1(x>=121)"
        if op == ID_FYL2X and v["tag"] in ("fyl2x_p22_inf_p0", "fyl2x_p22_ninf_p0"):
            if (gst & FF_DZ) != 0:
                ok = False
                reason += " spurious DZ on FYL2X(+-Inf, 0)"
        if op == ID_FYL2XP1 and v["tag"] in ("fyl2xp1_p22_inf_neg1", "fyl2xp1_p22_ninf_neg1"):
            if (gst & FF_DZ) != 0:
                ok = False
                reason += " spurious DZ on FYL2XP1(+-Inf, -1)"

        if ulp >= st_rec["max_ulp"]:
            st_rec["max_ulp"] = round(ulp, 6)
            st_rec["worst_tag"] = v["tag"]

        if ok:
            st_rec["pass"] += 1
        else:
            st_rec["fail"] += 1
            failures.append(f"[{v['idx']}] {op_name} {v['tag']}: {reason}")

    total_pass = sum(r["pass"] for r in per_op.values())
    total_fail = sum(r["fail"] for r in per_op.values())
    global_max_ulp = max(r["max_ulp"] for r in per_op.values())

    report = {
        "verdict": "PASS" if (total_fail == 0 and h1_parity_ok and global_max_ulp <= 1.0) else "FAIL",
        "total_vectors": len(vecs),
        "total_pass": total_pass,
        "total_fail": total_fail,
        "global_max_ulp": global_max_ulp,
        "h0_eq_h1_parity": h1_parity_ok,
        "per_op": per_op,
        "failures": failures[:30],
    }

    if out_report is not None:
        out_report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    print(f"=== W4 v3.1 FP80 160-Digit Golden Oracle Verification ({report['verdict']}) ===")
    print(f"Total vectors: {total_pass}/{len(vecs)} PASS | Global max ULP: {global_max_ulp:.6f} | H0==H1: {h1_parity_ok}")
    for name, rec in per_op.items():
        print(
            f"  {name:8s}: {rec['pass']:3d}/{rec['count']:3d} PASS | "
            f"max_ulp={rec['max_ulp']:.6f} (worst={rec['worst_tag']})"
        )
    if failures:
        print("First failures:")
        for f in failures[:15]:
            print("  ", f)
    return 0 if report["verdict"] == "PASS" else 1


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--gen-vectors", action="store_true")
    ap.add_argument("--verify", type=Path)
    ap.add_argument("--h1", type=Path)
    ap.add_argument("--out", type=Path)
    args = ap.parse_args()
    milli_dir = Path(__file__).resolve().parent

    if args.gen_vectors:
        vecs = build_vector_suite()
        emit_vectors_header(milli_dir / "fp80_test_vectors.h", vecs)
        return
    if args.verify:
        raise SystemExit(verify_dump(args.verify, args.h1, args.out))
    ap.print_help()


if __name__ == "__main__":
    main()
