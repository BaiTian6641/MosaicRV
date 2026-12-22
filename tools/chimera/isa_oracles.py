#!/usr/bin/env python3
"""Independent architectural reference interpreters (oracles) for Project Chimera v0.4 packs.

Strictly independent of tools/chimera/pack_compiler.py:
  - NEVER imports pack_compiler or reads CAM/ParseVM/MicroVM implementation sections.
  - Decodes raw architectural instruction byte streams directly per each ISA spec.
  - Includes exact IEEE-754 binary32/binary64 FP oracle (all rounding modes, canonical
    NaNs, NaN-boxing, subnormals, tininess-after-rounding, and {NV,DZ,OF,UF,NX} flags),
    128b integer/FP vector & ordered reduction oracles, and R01 RTL compliance checker.
  - Produces exact per-instruction architectural commit records:
      (commit_pc, next_pc, insn_len, modified_slots_mask, guest_slots[0..31],
       aux6, fp_aux5, fp_rm, vl, vsew, vmask, modified_fp_slots_mask, fp_slots,
       modified_vec_slots_mask, vec_slots, mem_write, fault_valid, fault_code)
"""

from __future__ import annotations

import argparse
import dataclasses
from fractions import Fraction
import glob
import math
import os
import random
import re
import sys
from typing import Dict, List, Optional, Tuple


MASK64 = 0xFFFF_FFFF_FFFF_FFFF
MASK32 = 0xFFFF_FFFF
MASK16 = 0xFFFF

# Fault codes matching spec/chimera_idl.json
FAULT_NONE = 0
FAULT_PARSE_REJECT = 1
FAULT_PARSE_STEP_LIMIT = 2
FAULT_PARSE_TRUNCATED = 3
FAULT_PARSE_UNDEF = 4
FAULT_EXEC_PERM = 5
FAULT_IMEM_FETCH = 6
FAULT_MICRO_UNDEF_TPL = 7
FAULT_MICRO_STEP_LIMIT = 8
FAULT_MICRO_DELTA_OVF = 9
FAULT_MICRO_TRAP = 10
FAULT_MEM_LOAD = 11
FAULT_MEM_STORE = 12


@dataclasses.dataclass
class CommitRecord:
    commit_valid: bool
    commit_pc: int
    next_pc: int
    insn_len: int
    modified_slots_mask: int
    guest_slots: List[int]
    aux6: int
    mem_write: Optional[Tuple[int, ...]]  # (addr, data_lo, size_bytes[, data_hi])
    fault_valid: bool
    fault_code: int
    fp_aux5: int = 0
    fp_rm: int = 0
    vl: int = 0
    vsew: int = 0
    vmask: int = 0xFFFF
    modified_fp_slots_mask: int = 0
    fp_slots: List[int] = dataclasses.field(default_factory=lambda: [0] * 32)
    modified_vec_slots_mask: int = 0
    vec_slots: List[Tuple[int, int]] = dataclasses.field(default_factory=lambda: [(0, 0)] * 32)


# IEEE-754 / Chimera FP subops & rounding modes matching spec/chimera_idl.json
FP_SUB_FADD = 0
FP_SUB_FSUB = 1
FP_SUB_FMUL = 2
FP_SUB_FDIV = 3
FP_SUB_FSQRT = 4
FP_SUB_FMADD = 5
FP_SUB_FMIN = 6
FP_SUB_FMAX = 7
FP_SUB_FCMP_EQ = 8
FP_SUB_FCMP_LT = 9
FP_SUB_FCMP_LE = 10
FP_SUB_FCVT_I2F = 11
FP_SUB_FCVT_F2I = 12
FP_SUB_FCVT_F2F = 13
FP_SUB_FMV_I2F = 14
FP_SUB_FMV_F2I = 15
FP_SUB_FMSUB = 16
FP_SUB_FNMADD = 17
FP_SUB_FNMSUB = 18
FP_SUB_FCLASS = 19

FP_RM_RNE = 0
FP_RM_RTZ = 1
FP_RM_RDN = 2
FP_RM_RUP = 3
FP_RM_RMM = 4

FFLAG_NX = 1 << 0
FFLAG_UF = 1 << 1
FFLAG_OF = 1 << 2
FFLAG_DZ = 1 << 3
FFLAG_NV = 1 << 4

CANON_QNAN_F32 = 0x7FC0_0000
CANON_QNAN_F64 = 0x7FF8_0000_0000_0000


def box_f32(u32: int) -> int:
    return 0xFFFF_FFFF_0000_0000 | (u32 & MASK32)


def unbox_f32(raw64: int) -> int:
    if ((raw64 >> 32) & MASK32) == MASK32:
        return raw64 & MASK32
    return CANON_QNAN_F32


def _fp_params(fmt: int) -> Tuple[int, int, int, int, int, int, int]:
    """Return (width, ebits, fbits, bias, emin, emax, canon_nan)."""
    if fmt == 1:
        return 32, 8, 23, 127, -126, 127, CANON_QNAN_F32
    return 64, 11, 52, 1023, -1022, 1023, CANON_QNAN_F64


def _fp_unpack(bits: int, fmt: int) -> dict:
    width, ebits, fbits, bias, emin, _emax, _ = _fp_params(fmt)
    raw = (bits & MASK32) if fmt == 1 else (bits & MASK64)
    sign = (raw >> (width - 1)) & 1
    exp_mask = (1 << ebits) - 1
    frac_mask = (1 << fbits) - 1
    exp = (raw >> fbits) & exp_mask
    frac = raw & frac_mask
    is_zero = (exp == 0) and (frac == 0)
    is_sub = (exp == 0) and (frac != 0)
    is_inf = (exp == exp_mask) and (frac == 0)
    is_nan = (exp == exp_mask) and (frac != 0)
    is_snan = is_nan and (((frac >> (fbits - 1)) & 1) == 0)
    val: Optional[Fraction] = None
    if not is_inf and not is_nan:
        if is_zero:
            val = Fraction(0)
        elif is_sub:
            val = Fraction(frac) * (Fraction(2) ** (emin - fbits))
            if sign:
                val = -val
        else:
            val = Fraction((1 << fbits) + frac) * (Fraction(2) ** (exp - bias - fbits))
            if sign:
                val = -val
    return {
        "raw": raw,
        "sign": sign,
        "exp": exp,
        "frac": frac,
        "is_zero": is_zero,
        "is_sub": is_sub,
        "is_inf": is_inf,
        "is_nan": is_nan,
        "is_snan": is_snan,
        "val": val,
    }


def _fp_pack_zero(sign: int, fmt: int) -> int:
    width, _, _, _, _, _, _ = _fp_params(fmt)
    return (sign & 1) << (width - 1)


def _fp_pack_inf(sign: int, fmt: int) -> int:
    width, ebits, fbits, _, _, _, _ = _fp_params(fmt)
    return ((sign & 1) << (width - 1)) | (((1 << ebits) - 1) << fbits)


def _fp_pack_max_finite(sign: int, fmt: int) -> int:
    width, ebits, fbits, _, _, _, _ = _fp_params(fmt)
    exp_max_fin = (1 << ebits) - 2
    frac_all1 = (1 << fbits) - 1
    return ((sign & 1) << (width - 1)) | (exp_max_fin << fbits) | frac_all1


def _fp_floor_log2_pos(val: Fraction) -> int:
    """Exact floor(log2(val)) for positive Fraction val."""
    e = val.numerator.bit_length() - val.denominator.bit_length()
    pow2 = Fraction(2) ** e if e >= 0 else Fraction(1, 1 << (-e))
    while val < pow2:
        e -= 1
        pow2 /= 2
    while val >= pow2 * 2:
        e += 1
        pow2 *= 2
    return e


def _fp_round_inc(sign: int, q_int: int, rem: Fraction, rm: int) -> bool:
    if rem == 0:
        return False
    if rm == FP_RM_RNE:
        half = Fraction(1, 2)
        return (rem > half) or (rem == half and (q_int & 1) == 1)
    if rm == FP_RM_RTZ:
        return False
    if rm == FP_RM_RDN:
        return sign == 1
    if rm == FP_RM_RUP:
        return sign == 0
    if rm == FP_RM_RMM:
        return rem >= Fraction(1, 2)
    half = Fraction(1, 2)
    return (rem > half) or (rem == half and (q_int & 1) == 1)


def _round_pack_rational(sign: int, abs_val: Fraction, fmt: int, rm: int) -> Tuple[int, int]:
    """Round positive non-zero exact Fraction to binary32/binary64 + IEEE-754 flags."""
    width, ebits, fbits, bias, emin, emax, _ = _fp_params(fmt)
    p = fbits + 1
    if abs_val == 0:
        return _fp_pack_zero(sign, fmt), 0

    e = _fp_floor_log2_pos(abs_val)
    ulp_exp = (e - fbits) if e >= emin else (emin - fbits)
    step = Fraction(2) ** ulp_exp if ulp_exp >= 0 else Fraction(1, 1 << (-ulp_exp))
    scaled = abs_val / step
    q_int = scaled.numerator // scaled.denominator
    rem = scaled - q_int
    inexact = rem != 0
    inc = _fp_round_inc(sign, q_int, rem, rm)
    q_rnd = q_int + (1 if inc else 0)
    mag_rnd = Fraction(q_rnd) * step

    # IEEE-754 tininess after rounding: round at unbounded precision at threshold 2^emin
    uf = 0
    if inexact:
        if e < emin:
            # Check unbounded exponent rounding with step_unb = 2^(e - fbits) if e == emin-1 else mag < 2^emin
            unb_exp = e - fbits
            step_unb = Fraction(2) ** unb_exp if unb_exp >= 0 else Fraction(1, 1 << (-unb_exp))
            sc_u = abs_val / step_unb
            qu = sc_u.numerator // sc_u.denominator
            inc_u = _fp_round_inc(sign, qu, sc_u - qu, rm)
            mag_unb = Fraction(qu + (1 if inc_u else 0)) * step_unb
            thresh = Fraction(1, 1 << (-emin))
            if mag_unb < thresh:
                uf = FFLAG_UF

    limit_of = Fraction(1 << (emax + 1))
    if mag_rnd >= limit_of:
        flags = FFLAG_OF | FFLAG_NX
        if (rm == FP_RM_RNE) or (rm == FP_RM_RMM) or (rm == FP_RM_RUP and sign == 0) or (rm == FP_RM_RDN and sign == 1):
            return _fp_pack_inf(sign, fmt), flags
        return _fp_pack_max_finite(sign, fmt), flags

    flags = (FFLAG_NX if inexact else 0) | uf
    thresh_min_norm = Fraction(2) ** emin if emin >= 0 else Fraction(1, 1 << (-emin))
    if mag_rnd < thresh_min_norm:
        raw = ((sign & 1) << (width - 1)) | (q_rnd & ((1 << fbits) - 1))
        return raw, flags

    e_out = _fp_floor_log2_pos(mag_rnd)
    shift_out = e_out - fbits
    step_out = Fraction(2) ** shift_out if shift_out >= 0 else Fraction(1, 1 << (-shift_out))
    sig_out = (mag_rnd / step_out).numerator
    exp_bits = e_out + bias
    frac_bits = sig_out - (1 << fbits)
    raw = ((sign & 1) << (width - 1)) | (exp_bits << fbits) | frac_bits
    return raw, flags


def _round_pack_sqrt(abs_val: Fraction, fmt: int, rm: int) -> Tuple[int, int]:
    """Exact IEEE-754 FSQRT for positive rational abs_val via integer isqrt."""
    width, _ebits, fbits, bias, emin, _emax, _ = _fp_params(fmt)
    e2 = _fp_floor_log2_pos(abs_val)
    e = e2 // 2
    # Adjust if 2^e <= sqrt(abs_val) < 2^(e+1)
    # Since 2^(2e) <= abs_val < 2^(2e+2), floor(log2(sqrt)) == e automatically!
    ulp_exp = (e - fbits) if e >= emin else (emin - fbits)
    # Scaled radicand N = abs_val / 2^(2 * ulp_exp)
    shift_pow = -2 * ulp_exp
    n_frac = abs_val * (Fraction(2) ** shift_pow if shift_pow >= 0 else Fraction(1, 1 << (-shift_pow)))
    n_floor = n_frac.numerator // n_frac.denominator
    k = math.isqrt(n_floor)
    exact = (n_frac.denominator == 1) and (k * k == n_frac.numerator)
    inexact = not exact
    inc = False
    if inexact:
        # Compare sqrt(n_frac) against k + 0.5 => compare 4 * n_frac against (2*k + 1)^2
        lhs = 4 * n_frac.numerator
        rhs = ((2 * k + 1) ** 2) * n_frac.denominator
        if rm == FP_RM_RNE:
            inc = (lhs > rhs) or (lhs == rhs and (k & 1) == 1)
        elif rm == FP_RM_RTZ:
            inc = False
        elif rm == FP_RM_RDN:
            inc = False
        elif rm == FP_RM_RUP:
            inc = True
        elif rm == FP_RM_RMM:
            inc = lhs >= rhs
        else:
            inc = (lhs > rhs) or (lhs == rhs and (k & 1) == 1)
    q_rnd = k + (1 if inc else 0)
    if q_rnd >= (1 << (fbits + 1)):
        exp_bits = (e + 1) + bias
        frac_bits = 0
    else:
        exp_bits = e + bias
        frac_bits = q_rnd - (1 << fbits)
    raw = (exp_bits << fbits) | frac_bits
    return raw, (FFLAG_NX if inexact else 0)


def eval_fp_op(
    subop: int,
    fmt: int,
    rm: int,
    a_raw64: int,
    b_raw64: int = 0,
    c_raw64: int = 0,
    is_unsigned: bool = False,
    i_width_64: bool = True,
) -> Tuple[int, int]:
    """Bit-accurate IEEE-754 binary32/binary64 oracle matching mosaic_fpu.sv."""
    if subop == FP_SUB_FMV_I2F:
        return (box_f32(a_raw64) if fmt == 1 else (a_raw64 & MASK64)), 0
    if subop == FP_SUB_FMV_F2I:
        if fmt == 1:
            u32 = a_raw64 & MASK32
            return (u32 if is_unsigned else (sext(u32, 32) & MASK64)), 0
        return (a_raw64 & MASK64), 0

    if subop == FP_SUB_FCVT_I2F:
        if is_unsigned:
            val_int = a_raw64 & (MASK64 if i_width_64 else MASK32)
        else:
            val_int = sext(a_raw64, 64 if i_width_64 else 32)
        if val_int == 0:
            res, fl = _fp_pack_zero(0, fmt), 0
        else:
            sign = 1 if val_int < 0 else 0
            res, fl = _round_pack_rational(sign, Fraction(abs(val_int)), fmt, rm)
        return (box_f32(res) if fmt == 1 else res), fl

    if subop == FP_SUB_FCVT_F2F:
        # fmt is destination format: 1=f64->f32, 0=f32->f64
        src_fmt = 0 if fmt == 1 else 1
        a_in = unbox_f32(a_raw64) if src_fmt == 1 else (a_raw64 & MASK64)
        ua = _fp_unpack(a_in, src_fmt)
        _, _, _, _, _, _, cnan_dst = _fp_params(fmt)
        if ua["is_nan"]:
            res = cnan_dst
            fl = FFLAG_NV if ua["is_snan"] else 0
        elif ua["is_inf"]:
            res, fl = _fp_pack_inf(ua["sign"], fmt), 0
        elif ua["is_zero"]:
            res, fl = _fp_pack_zero(ua["sign"], fmt), 0
        else:
            res, fl = _round_pack_rational(ua["sign"], abs(ua["val"]), fmt, rm)
        return (box_f32(res) if fmt == 1 else res), fl

    a_bits = unbox_f32(a_raw64) if fmt == 1 else (a_raw64 & MASK64)
    b_bits = unbox_f32(b_raw64) if fmt == 1 else (b_raw64 & MASK64)
    c_bits = unbox_f32(c_raw64) if fmt == 1 else (c_raw64 & MASK64)
    ua = _fp_unpack(a_bits, fmt)
    ub = _fp_unpack(b_bits, fmt)
    uc = _fp_unpack(c_bits, fmt)
    _, _, _, _, _, _, cnan = _fp_params(fmt)

    def wrap_fp(raw: int, fl: int) -> Tuple[int, int]:
        return (box_f32(raw) if fmt == 1 else (raw & MASK64)), fl

    if subop == FP_SUB_FCLASS:
        m = 0
        if ua["is_inf"] and ua["sign"]: m |= 1 << 0
        elif ua["sign"] and not ua["is_zero"] and not ua["is_sub"] and not ua["is_inf"] and not ua["is_nan"]: m |= 1 << 1
        elif ua["sign"] and ua["is_sub"]: m |= 1 << 2
        elif ua["sign"] and ua["is_zero"]: m |= 1 << 3
        elif (not ua["sign"]) and ua["is_zero"]: m |= 1 << 4
        elif (not ua["sign"]) and ua["is_sub"]: m |= 1 << 5
        elif (not ua["sign"]) and not ua["is_zero"] and not ua["is_sub"] and not ua["is_inf"] and not ua["is_nan"]: m |= 1 << 6
        elif (not ua["sign"]) and ua["is_inf"]: m |= 1 << 7
        elif ua["is_nan"] and ua["is_snan"]: m |= 1 << 8
        elif ua["is_nan"] and not ua["is_snan"]: m |= 1 << 9
        return m, 0

    if subop == FP_SUB_FCVT_F2I:
        smax = 0x7FFF_FFFF_FFFF_FFFF if i_width_64 else 0x0000_0000_7FFF_FFFF
        umax = 0xFFFF_FFFF_FFFF_FFFF if i_width_64 else 0x0000_0000_FFFF_FFFF
        smin = 0x8000_0000_0000_0000 if i_width_64 else 0xFFFF_FFFF_8000_0000
        if ua["is_nan"]:
            return (umax if is_unsigned else smax), FFLAG_NV
        if ua["is_inf"]:
            if is_unsigned:
                return (0 if ua["sign"] else umax), FFLAG_NV
            return (smin if ua["sign"] else smax), FFLAG_NV
        if ua["is_zero"]:
            return 0, 0
        abs_v: Fraction = abs(ua["val"])
        q_int = abs_v.numerator // abs_v.denominator
        rem = abs_v - q_int
        inexact = rem != 0
        inc = _fp_round_inc(ua["sign"], q_int, rem, rm)
        mag = q_int + (1 if inc else 0)
        if is_unsigned:
            if ua["sign"]:
                return 0, (FFLAG_NV if mag != 0 else 0)
            if mag > umax:
                return umax, FFLAG_NV
            return mag, (FFLAG_NX if inexact else 0)
        if ua["sign"]:
            lim = (1 << 63) if i_width_64 else (1 << 31)
            if mag > lim:
                return smin, FFLAG_NV
            res = (-mag) & MASK64
            if not i_width_64:
                res = sext(res & MASK32, 32) & MASK64
            return res, (FFLAG_NX if inexact else 0)
        if mag > smax:
            return smax, FFLAG_NV
        res = mag & MASK64
        if not i_width_64:
            res = res & MASK32
        return res, (FFLAG_NX if inexact else 0)

    if subop in (FP_SUB_FCMP_EQ, FP_SUB_FCMP_LT, FP_SUB_FCMP_LE):
        if ua["is_nan"] or ub["is_nan"]:
            if subop == FP_SUB_FCMP_EQ:
                nv = FFLAG_NV if (ua["is_snan"] or ub["is_snan"]) else 0
            else:
                nv = FFLAG_NV
            return 0, nv
        if ua["is_zero"] and ub["is_zero"]:
            eq = True
            lt = False
        elif ua["is_inf"] or ub["is_inf"]:
            va = (-math.inf if ua["sign"] else math.inf) if ua["is_inf"] else (0.0)
            vb = (-math.inf if ub["sign"] else math.inf) if ub["is_inf"] else (0.0)
            if ua["is_inf"] and ub["is_inf"]:
                eq = ua["sign"] == ub["sign"]
                lt = (ua["sign"] == 1) and (ub["sign"] == 0)
            elif ua["is_inf"]:
                eq = False
                lt = ua["sign"] == 1
            else:
                eq = False
                lt = ub["sign"] == 0
            _ = (va, vb)
        else:
            eq = ua["val"] == ub["val"]
            lt = ua["val"] < ub["val"]
        if subop == FP_SUB_FCMP_EQ:
            return (1 if eq else 0), 0
        if subop == FP_SUB_FCMP_LT:
            return (1 if lt else 0), 0
        return (1 if (lt or eq) else 0), 0

    if subop in (FP_SUB_FMIN, FP_SUB_FMAX):
        is_min = subop == FP_SUB_FMIN
        if ua["is_nan"] and ub["is_nan"]:
            nv = FFLAG_NV if (ua["is_snan"] or ub["is_snan"]) else 0
            return wrap_fp(cnan, nv)
        if ua["is_nan"]:
            return wrap_fp(b_bits, FFLAG_NV if ua["is_snan"] else 0)
        if ub["is_nan"]:
            return wrap_fp(a_bits, FFLAG_NV if ub["is_snan"] else 0)
        if ua["is_zero"] and ub["is_zero"]:
            zsign = (ua["sign"] | ub["sign"]) if is_min else (ua["sign"] & ub["sign"])
            return wrap_fp(_fp_pack_zero(zsign, fmt), 0)
        # Normal/subnormal/inf compare
        if ua["is_inf"] and ub["is_inf"]:
            a_lt_b = (ua["sign"] == 1) and (ub["sign"] == 0)
        elif ua["is_inf"]:
            a_lt_b = ua["sign"] == 1
        elif ub["is_inf"]:
            a_lt_b = ub["sign"] == 0
        else:
            a_lt_b = ua["val"] < ub["val"]
        pick_a = a_lt_b if is_min else (not a_lt_b)
        return wrap_fp(a_bits if pick_a else b_bits, 0)

    if subop in (FP_SUB_FADD, FP_SUB_FSUB):
        eff_b_sign = ub["sign"] ^ (1 if subop == FP_SUB_FSUB else 0)
        if ua["is_nan"] or ub["is_nan"]:
            nv = FFLAG_NV if (ua["is_snan"] or ub["is_snan"]) else 0
            return wrap_fp(cnan, nv)
        if ua["is_inf"] and ub["is_inf"]:
            if ua["sign"] != eff_b_sign:
                return wrap_fp(cnan, FFLAG_NV)
            return wrap_fp(_fp_pack_inf(ua["sign"], fmt), 0)
        if ua["is_inf"]:
            return wrap_fp(_fp_pack_inf(ua["sign"], fmt), 0)
        if ub["is_inf"]:
            return wrap_fp(_fp_pack_inf(eff_b_sign, fmt), 0)
        if ua["is_zero"] and ub["is_zero"]:
            if ua["sign"] == eff_b_sign:
                zsign = ua["sign"]
            else:
                zsign = 1 if rm == FP_RM_RDN else 0
            return wrap_fp(_fp_pack_zero(zsign, fmt), 0)
        exact = ua["val"] + (-ub["val"] if subop == FP_SUB_FSUB else ub["val"])
        if exact == 0:
            zsign = 1 if rm == FP_RM_RDN else 0
            return wrap_fp(_fp_pack_zero(zsign, fmt), 0)
        raw, fl = _round_pack_rational(1 if exact < 0 else 0, abs(exact), fmt, rm)
        return wrap_fp(raw, fl)

    if subop == FP_SUB_FMUL:
        psign = ua["sign"] ^ ub["sign"]
        if ua["is_nan"] or ub["is_nan"]:
            nv = FFLAG_NV if (ua["is_snan"] or ub["is_snan"]) else 0
            return wrap_fp(cnan, nv)
        if (ua["is_inf"] and ub["is_zero"]) or (ua["is_zero"] and ub["is_inf"]):
            return wrap_fp(cnan, FFLAG_NV)
        if ua["is_inf"] or ub["is_inf"]:
            return wrap_fp(_fp_pack_inf(psign, fmt), 0)
        if ua["is_zero"] or ub["is_zero"]:
            return wrap_fp(_fp_pack_zero(psign, fmt), 0)
        exact = abs(ua["val"] * ub["val"])
        raw, fl = _round_pack_rational(psign, exact, fmt, rm)
        return wrap_fp(raw, fl)

    if subop == FP_SUB_FDIV:
        qsign = ua["sign"] ^ ub["sign"]
        if ua["is_nan"] or ub["is_nan"]:
            nv = FFLAG_NV if (ua["is_snan"] or ub["is_snan"]) else 0
            return wrap_fp(cnan, nv)
        if (ua["is_zero"] and ub["is_zero"]) or (ua["is_inf"] and ub["is_inf"]):
            return wrap_fp(cnan, FFLAG_NV)
        if ub["is_zero"]:
            return wrap_fp(_fp_pack_inf(qsign, fmt), FFLAG_DZ)
        if ua["is_inf"]:
            return wrap_fp(_fp_pack_inf(qsign, fmt), 0)
        if ua["is_zero"] or ub["is_inf"]:
            return wrap_fp(_fp_pack_zero(qsign, fmt), 0)
        exact = abs(ua["val"] / ub["val"])
        raw, fl = _round_pack_rational(qsign, exact, fmt, rm)
        return wrap_fp(raw, fl)

    if subop == FP_SUB_FSQRT:
        if ua["is_nan"]:
            return wrap_fp(cnan, FFLAG_NV if ua["is_snan"] else 0)
        if ua["is_zero"]:
            return wrap_fp(_fp_pack_zero(ua["sign"], fmt), 0)
        if ua["sign"]:
            return wrap_fp(cnan, FFLAG_NV)
        if ua["is_inf"]:
            return wrap_fp(_fp_pack_inf(0, fmt), 0)
        raw, fl = _round_pack_sqrt(abs(ua["val"]), fmt, rm)
        return wrap_fp(raw, fl)

    if subop in (FP_SUB_FMADD, FP_SUB_FMSUB, FP_SUB_FNMADD, FP_SUB_FNMSUB):
        neg_p = 1 if subop in (FP_SUB_FNMADD, FP_SUB_FNMSUB) else 0
        neg_c = 1 if subop in (FP_SUB_FMSUB, FP_SUB_FNMADD) else 0
        psign = ua["sign"] ^ ub["sign"] ^ neg_p
        csign = uc["sign"] ^ neg_c
        zero_inf_nv = (ua["is_zero"] and ub["is_inf"]) or (ua["is_inf"] and ub["is_zero"])
        if zero_inf_nv:
            return wrap_fp(cnan, FFLAG_NV)
        if ua["is_nan"] or ub["is_nan"] or uc["is_nan"]:
            nv = FFLAG_NV if (ua["is_snan"] or ub["is_snan"] or uc["is_snan"]) else 0
            return wrap_fp(cnan, nv)
        p_is_inf = ua["is_inf"] or ub["is_inf"]
        p_is_zero = ua["is_zero"] or ub["is_zero"]
        if p_is_inf and uc["is_inf"]:
            if psign != csign:
                return wrap_fp(cnan, FFLAG_NV)
            return wrap_fp(_fp_pack_inf(psign, fmt), 0)
        if p_is_inf:
            return wrap_fp(_fp_pack_inf(psign, fmt), 0)
        if uc["is_inf"]:
            return wrap_fp(_fp_pack_inf(csign, fmt), 0)
        if p_is_zero and uc["is_zero"]:
            if psign == csign:
                zsign = psign
            else:
                zsign = 1 if rm == FP_RM_RDN else 0
            return wrap_fp(_fp_pack_zero(zsign, fmt), 0)
        p_val = ua["val"] * ub["val"]
        if neg_p:
            p_val = -p_val
        c_val = -uc["val"] if neg_c else uc["val"]
        exact = p_val + c_val
        if exact == 0:
            zsign = 1 if rm == FP_RM_RDN else 0
            return wrap_fp(_fp_pack_zero(zsign, fmt), 0)
        raw, fl = _round_pack_rational(1 if exact < 0 else 0, abs(exact), fmt, rm)
        return wrap_fp(raw, fl)

    raise ValueError(f"Unsupported FP subop {subop}")


def _strip_sv_comments(text: str) -> str:
    """Single-pass lexical SystemVerilog comment stripper preserving line numbers and string literals.

    Prevents comment-strip parser differentials such as `// note /* ... // */` hiding code lines.
    """
    return re.sub(
        r'"(?:\\.|[^"\\])*"|//[^\n]*|/\*.*?\*/',
        lambda m: m.group(0) if m.group(0).startswith('"') else "\n" * m.group(0).count("\n"),
        text,
        flags=re.DOTALL,
    )


def check_r01(
    repo_root: Optional[str] = None,
    scan_roots: Optional[List[str]] = None,
) -> List[str]:
    """Verify R01: zero external ISA names, hardcoded guest opcodes, disguised decoders, or aliases in Chimera RTL.

    Audits ALL Chimera RTL across BOTH `rtl/core/chimera/` (W4 / unified v3.2) and W1.5 `mcu_core/`
    (as well as `archive/rtl_legacy_chimera/`), permanently closing the CN-P0-01 blind spot
    (disguised Thumb-2 8'hBF/8'b1011_1111/8'o277, greg32_mod_imm, J1/J2 XNOR descrambling,
    and arbitrary-signal-name x86/Python/JS/Wasm opcode byte comparisons).
    """
    if scan_roots:
        roots = [os.path.abspath(r) for r in scan_roots]
    elif repo_root is not None:
        roots = [os.path.abspath(repo_root)]
    else:
        roots = [os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))]

    # Tier 1 (all lines, code + comments) on pure Chimera RTL: zero ISA names/registers/disguised symbols.
    strict_all_lines_rx = re.compile(
        r"\b(x86|x86_64|arm64|aarch64|amd64|riscv|risc-v|rv64|rv32|"
        r"[a-z0-9_]*ebpf[a-z0-9_]*|[a-z0-9_]*bpf_[a-z0-9_]+|[a-z0-9_]*ld_imm64[a-z0-9_]*|[a-z0-9_]*alu64[a-z0-9_]*|[a-z0-9_]*jmp32[a-z0-9_]*|"
        r"thumb|thumb1|thumb2|armv6|armv7|armv8|cortex|"
        r"eax|ebx|ecx|edx|rax|rbx|rcx|rdx|rsi|rdi|rsp|rbp|"
        r"rflags|eflags|nzcv|cpsr|apsr|xzr|wzr|"
        r"modrm|sib|rex|evex|"
        r"micropython|quickjs|mp_obj[a-z0-9_]*|mp_bc_[a-z0-9_]+|jsvalue[a-z0-9_]*|js_tag_[a-z0-9_]+|jsshape[a-z0-9_]*|js_freevalue[a-z0-9_]*|"
        r"op_get_field[a-z0-9_]*|greg32_mod_imm[a-z0-9_]*|g32_p1_op4[a-z0-9_]*|g32_rn15[a-z0-9_]*|g32_rd15[a-z0-9_]*|"
        r"op0_greg_it[a-z0-9_]*|s_is_greg_it[a-z0-9_]*|p2_is_greg_it[a-z0-9_]*|"
        r"s0_greg_cbz[a-z0-9_]*|s_is_greg_cbz[a-z0-9_]*|j1_j2[a-z0-9_]*)\b",
        re.IGNORECASE,
    )

    # Foreign-only all-lines check for non-Chimera MCU core files (e.g. mcu_core_pkg.sv, mcu_if_stage.sv).
    # Avoids hyphenated bus shorthand like `D-rsp` / `I-rsp` while banning all foreign ISA/guest tokens.
    foreign_all_lines_rx = re.compile(
        r"(?<![A-Za-z0-9_-])(x86|x86_64|arm64|aarch64|amd64|"
        r"[a-z0-9_]*ebpf[a-z0-9_]*|[a-z0-9_]*bpf_[a-z0-9_]+|[a-z0-9_]*ld_imm64[a-z0-9_]*|[a-z0-9_]*alu64[a-z0-9_]*|[a-z0-9_]*jmp32[a-z0-9_]*|"
        r"thumb|thumb1|thumb2|armv6|armv7|armv8|cortex|"
        r"eax|ebx|ecx|edx|rax|rbx|rcx|rdx|rsi|rdi|rsp|rbp|"
        r"rflags|eflags|cpsr|apsr|xzr|wzr|"
        r"modrm|sib|rex|evex|"
        r"micropython|quickjs|mp_obj[a-z0-9_]*|mp_bc_[a-z0-9_]+|jsvalue[a-z0-9_]*|js_tag_[a-z0-9_]+|jsshape[a-z0-9_]*|js_freevalue[a-z0-9_]*|"
        r"op_get_field[a-z0-9_]*|greg32_mod_imm[a-z0-9_]*|g32_p1_op4[a-z0-9_]*|g32_rn15[a-z0-9_]*|g32_rd15[a-z0-9_]*|"
        r"op0_greg_it[a-z0-9_]*|s_is_greg_it[a-z0-9_]*|p2_is_greg_it[a-z0-9_]*|"
        r"s0_greg_cbz[a-z0-9_]*|s_is_greg_cbz[a-z0-9_]*|j1_j2[a-z0-9_]*)\b",
        re.IGNORECASE,
    )

    # Tier 2 (comment-stripped SystemVerilog CODE): catches disguised guest opcodes, J1/J2 (both orders & ~^/^~),
    # binary/octal/hex/decimal 0xBF literals, mod_imm byte replication, NaN-box tags, and guest opcode switches.
    shared_code_only_rules = [
        (
            "foreign guest ISA/VM identifier in RTL code",
            re.compile(
                r"\b(arm|mips\d*|loongarch|wasm|webassembly|jvm|dalvik|lua\d*|"
                r"[a-z0-9_]*ebpf[a-z0-9_]*|[a-z0-9_]*bpf_[a-z0-9_]+|[a-z0-9_]*ld_imm64[a-z0-9_]*|[a-z0-9_]*alu64[a-z0-9_]*|[a-z0-9_]*jmp32[a-z0-9_]*|"
                r"cpython|python|javascript|jerryscript|vex|"
                r"load_fast_multi|load_attr|binary_op|mod_imm|it_cond|it_mask|thumb_it|"
                r"j1_bit|j2_bit|op_add|op_sub|op_mul|op_drop|op_put_loc|op_get_loc|"
                r"mp_binary_op|js_callinternal)\b",
                re.IGNORECASE,
            ),
        ),
        (
            "hardcoded Thumb-2 IT opcode literal (0xBF / 8'b1011_1111 / 8'o277 / 191)",
            re.compile(
                r"\b8'[hH][bB][fF]\b|\b8'[bB]1011_?1111\b|\b8'[oO]277\b|"
                r"\b16'[hH][bB][fF][0-9a-fA-F_]{2,3}\b|\b16'[bB]1011_?1111_[01_]+\b|"
                r"(?:==|!=)\s*8'[dD]191\b|\b8'[dD]191\s*(?:==|!=)"
            ),
        ),
        (
            "hardcoded Thumb-2 J1/J2 XNOR branch descrambler",
            re.compile(
                r"~\s*\(\s*(?:[A-Za-z_]\w*\s*\[\s*(?:29|27|13|11)\s*\]\s*\^\s*[A-Za-z_]\w*|"
                r"[A-Za-z_]\w*\s*\^\s*[A-Za-z_]\w*\s*\[\s*(?:29|27|13|11)\s*\])\s*\)|"
                r"[A-Za-z_]\w*\s*\[\s*(?:29|27|13|11)\s*\]\s*(?:~\^|\^~)\s*[A-Za-z_]\w*|"
                r"[A-Za-z_]\w*\s*(?:~\^|\^~)\s*[A-Za-z_]\w*\s*\[\s*(?:29|27|13|11)\s*\]"
            ),
        ),
        (
            "hardcoded Thumb-2 modified-immediate byte replication",
            re.compile(
                r"\{\s*8'd0\s*,\s*(\w+)\s*,\s*8'd0\s*,\s*\1\s*\}|"
                r"\{\s*(\w+)\s*,\s*8'd0\s*,\s*\2\s*,\s*8'd0\s*\}"
            ),
        ),
        (
            "hardcoded foreign guest constant literal (AArch64 NOP / JS NaN-box tag)",
            re.compile(r"\b32'[hH][dD]503_?201[fF]\b|\b16'[hH]7[fF][fF][89a-fA-F]\b"),
        ),
        (
            "hardcoded guest opcode byte comparison in RTL code",
            re.compile(
                r"(?:\b[A-Za-z0-9_]*(?:op_?byte|op_?key|guest_?op|insn_?op|byte0|hw0|hw1|eff_greg_w\w*|p2_greg_w\w*|"
                r"pkt_?data|raw_?b|insn_?w|win_?bytes|sbuf|d0_?bytes)"
                r"\s*(?:\[[^\]]+\])?\s*(?:==|!=)\s*8'(?:[hH](?!00\b|FF\b|ff\b|FE\b|fe\b)[0-9a-fA-F_]+|"
                r"[bB](?!0000_?0000\b|1111_?1111\b|1111_?1110\b)[01_]+|[oO](?!000\b|377\b|376\b)[0-7_]+)\b|"
                r"\b8'(?:[hH](?!00\b|FF\b|ff\b|FE\b|fe\b)[0-9a-fA-F_]+|"
                r"[bB](?!0000_?0000\b|1111_?1111\b|1111_?1110\b)[01_]+|[oO](?!000\b|377\b|376\b)[0-7_]+)\s*(?:==|!=)\s*"
                r"[A-Za-z0-9_]*(?:op_?byte|op_?key|guest_?op|insn_?op|byte0|hw0|hw1|eff_greg_w\w*|p2_greg_w\w*|"
                r"pkt_?data|raw_?b|insn_?w|win_?bytes|sbuf|d0_?bytes)\b)"
            ),
        ),
        (
            "direct case-switch on raw guest opcode byte in RTL code",
            re.compile(
                r"\bcase[xz]?\s*\(\s*[A-Za-z0-9_]*(?:op_?byte|op_?key|guest_?op|insn_?op|byte0|insn_?byte|"
                r"raw_?b|win_?bytes|pkt_?data|sbuf|d0_?bytes)[A-Za-z0-9_\[\]:]*\s*\)"
            ),
        ),
    ]

    # Strict pure-Chimera RTL additionally bans ANY non-boundary 8-bit hex/bin/oct equality comparison
    # regardless of signal name (so renamed variables like `x == 8'h0F` or `y == 8'b0110_0110` cannot smuggle opcodes).
    strict_only_code_rules = [
        (
            "hardcoded 8-bit opcode literal equality in Chimera RTL (signal-name-agnostic)",
            re.compile(
                r"(?:(?:==|!=)\s*8'(?:[hH](?!00\b|01\b|FF\b|ff\b|FE\b|fe\b)[0-9a-fA-F_]+|"
                r"[bB](?!0000_?0000\b|0000_?0001\b|1111_?1111\b|1111_?1110\b)[01_]+|"
                r"[oO](?!000\b|001\b|377\b|376\b)[0-7_]+)\b|"
                r"\b8'(?:[hH](?!00\b|01\b|FF\b|ff\b|FE\b|fe\b)[0-9a-fA-F_]+|"
                r"[bB](?!0000_?0000\b|0000_?0001\b|1111_?1111\b|1111_?1110\b)[01_]+|"
                r"[oO](?!000\b|001\b|377\b|376\b)[0-7_]+)\s*(?:==|!=))"
            ),
        ),
    ]

    # Map absolute file path -> (root, strict_mode)
    candidates: Dict[str, Tuple[str, bool]] = {}
    for root in roots:
        strict_globs = (
            os.path.join(root, "rtl", "core", "chimera", "*.sv"),
            os.path.join(root, "rtl", "core", "chimera", "*.svh"),
            os.path.join(root, "rtl", "**", "mosaic_chimera_*.sv"),
            os.path.join(root, "rtl", "**", "mosaic_chimera_*.svh"),
            os.path.join(root, "rtl", "**", "mosaic_slot0_*.sv"),
            os.path.join(root, "rtl", "**", "mosaic_slot0_*.svh"),
            os.path.join(root, "archive", "rtl_legacy_chimera", "*.sv"),
            os.path.join(root, "archive", "rtl_legacy_chimera", "*.svh"),
            os.path.join(root, "products", "**", "rtl", "core", "chimera", "*.sv"),
            os.path.join(root, "products", "**", "rtl", "core", "chimera", "*.svh"),
            os.path.join(root, "products", "**", "rtl", "chimera_v32", "*.sv"),
            os.path.join(root, "products", "**", "rtl", "chimera_v32", "*.svh"),
            os.path.join(root, "rtl", "chimera_v32", "*.sv"),
            os.path.join(root, "rtl", "chimera_v32", "*.svh"),
            os.path.join(root, "products", "**", "rtl", "**", "mosaic_chimera_*.sv"),
            os.path.join(root, "products", "**", "rtl", "**", "mosaic_chimera_*.svh"),
            os.path.join(root, "products", "**", "rtl", "**", "mosaic_slot0_*.sv"),
            os.path.join(root, "products", "**", "rtl", "**", "mosaic_slot0_*.svh"),
            os.path.join(root, "products", "**", "rtl", "mcu_core", "*chimera*.sv"),
            os.path.join(root, "products", "**", "rtl", "mcu_core", "*chimera*.svh"),
            os.path.join(root, "products", "**", "rtl", "mcu_core", "mcu_bsram_uoc.sv"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "*chimera*.sv"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "*chimera*.svh"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "mosaic_slot0_*.sv"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "mosaic_slot0_*.svh"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "mcu_bsram_uoc.sv"),
            os.path.join(root, "rtl", "mcu_core", "*chimera*.sv"),
            os.path.join(root, "rtl", "mcu_core", "*chimera*.svh"),
            os.path.join(root, "rtl", "mcu_core", "mcu_bsram_uoc.sv"),
        )
        foreign_only_globs = (
            os.path.join(root, "products", "**", "rtl", "mcu_core", "*.sv"),
            os.path.join(root, "products", "**", "rtl", "mcu_core", "*.svh"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "*.sv"),
            os.path.join(root, "products", "**", "pnr", "**", "rtl_*_overrides", "*.svh"),
            os.path.join(root, "rtl", "mcu_core", "*.sv"),
            os.path.join(root, "rtl", "mcu_core", "*.svh"),
        )
        for pat in strict_globs:
            for p in glob.glob(pat, recursive=True):
                if os.path.isfile(p) and os.path.basename(p) != "w4_chimera_mpu_bus_macro.sv":
                    candidates[os.path.abspath(p)] = (root, True)
        for pat in foreign_only_globs:
            for p in glob.glob(pat, recursive=True):
                ap = os.path.abspath(p)
                if os.path.isfile(ap) and ap not in candidates:
                    candidates[ap] = (root, False)

    checked_paths = sorted(candidates.keys())
    if not checked_paths:
        raise AssertionError(
            f"R01 check failed: zero Chimera RTL files discovered under scan root(s): {roots}!"
        )

    violations: List[str] = []
    for path in checked_paths:
        root, is_strict = candidates[path]
        rel = os.path.relpath(path, root)
        raw_text = open(path, "r", encoding="utf-8").read()
        all_rx = strict_all_lines_rx if is_strict else foreign_all_lines_rx
        for lno, line in enumerate(raw_text.splitlines(), 1):
            m = all_rx.search(line)
            if m:
                violations.append(
                    f"{rel}:{lno}: forbidden R01 token '{m.group(0)}' in {line.strip()}"
                )
        code_text = _strip_sv_comments(raw_text)
        active_code_rules = (
            shared_code_only_rules + strict_only_code_rules
            if is_strict
            else shared_code_only_rules
        )
        for lno, line in enumerate(code_text.splitlines(), 1):
            if not line.strip():
                continue
            for desc, rx in active_code_rules:
                m = rx.search(line)
                if m:
                    violations.append(
                        f"{rel}:{lno}: forbidden R01 {desc} ('{m.group(0)}') in {line.strip()}"
                    )

    if violations:
        raise AssertionError("R01 compliance violations found:\n" + "\n".join(violations))
    return [os.path.relpath(p, candidates[p][0]) for p in checked_paths]


def sext(val: int, bits: int) -> int:
    sign = 1 << (bits - 1)
    mask = (1 << bits) - 1
    v = val & mask
    return (v ^ sign) - sign


def _even_parity_low8(val: int) -> int:
    b = val & 0xFF
    return 1 if (bin(b).count("1") % 2 == 0) else 0


def _eval_cond_from_aux6(cond: int, aux6: int) -> bool:
    # aux6 = {C(5), V(4), Z(3), S(2), PF(1), HC(0)}
    hc = (aux6 >> 0) & 1  # noqa: F841
    pf = (aux6 >> 1) & 1  # noqa: F841
    s = (aux6 >> 2) & 1
    z = (aux6 >> 3) & 1
    v = (aux6 >> 4) & 1
    c = (aux6 >> 5) & 1
    if cond == 0:
        return True
    if cond == 1:
        return z == 1
    if cond == 2:
        return z == 0
    if cond == 3:
        return c == 1
    if cond == 4:
        return c == 0
    if cond == 5:
        return s == 1
    if cond == 6:
        return s == 0
    if cond == 7:
        return v == 1
    if cond == 8:
        return v == 0
    if cond == 9:
        return s != v
    if cond == 10:
        return s == v
    if cond == 11:
        return (z == 1) or (s != v)
    if cond == 12:
        return (z == 0) and (s == v)
    if cond == 13:
        return (c == 1) or (z == 1)
    if cond == 14:
        return (c == 0) and (z == 0)
    raise ValueError(f"Unsupported cond code {cond}")


class MemoryModel:
    """Sparse little-endian byte memory matching RTL 64b-beat imem and dmem."""

    def __init__(self) -> None:
        self.imem: Dict[int, int] = {}
        self.imem_fault_qwords: set[int] = set()
        self.dmem: Dict[int, int] = {}
        self.dmem_fault_addrs: set[int] = set()

    def write_imem_bytes(self, addr: int, data: bytes) -> None:
        for i, b in enumerate(data):
            self.imem[(addr + i) & MASK64] = b & 0xFF

    def write_dmem_int(self, addr: int, val: int, nbytes: int) -> None:
        for i in range(nbytes):
            self.dmem[(addr + i) & MASK64] = (val >> (8 * i)) & 0xFF

    def read_dmem_int(self, addr: int, nbytes: int) -> int:
        out = 0
        for i in range(nbytes):
            out |= (self.dmem.get((addr + i) & MASK64, 0) & 0xFF) << (8 * i)
        return out

    def fetch_window(self, pc: int) -> Tuple[bytes, int, bool]:
        """Mirror mosaic_chimera_top 16-byte fetch window assembler."""
        base = pc & ~7
        align = pc & 7
        beats_needed = 2 if align == 0 else 3
        collected = bytearray()
        for beat in range(beats_needed):
            qaddr = (base + beat * 8) & MASK64
            if qaddr in self.imem_fault_qwords:
                if beat == 0:
                    return b"", 0, True
                break
            qbytes = bytes(self.imem.get((qaddr + b) & MASK64, 0) for b in range(8))
            if beat == 0:
                collected.extend(qbytes[align:])
            else:
                collected.extend(qbytes)
        win = bytes(collected[:16])
        return win, len(win), False


class Fixed32Oracle:
    """Independent reference interpreter for Pack A (fixed32_isa).

    Architectural state:
      - slots[0..7]: R0..R7 (R0 is writable!)
      - slots[31]: NZCV at bits [31:28] (N=31, Z=30, C=29, V=28)
      - aux6: {C_a64, V, Z, N, PF, HC}
      - pc: 64-bit byte address
    """

    MODE_DEFAULT = 0x01
    NZCV_MASK = 0xF000_0000

    # Major opcodes (bits [31:26])
    OP_ADD = 0x01
    OP_SUB = 0x02
    OP_ADDS = 0x03
    OP_SUBS = 0x04
    OP_AND = 0x05
    OP_ORR = 0x06
    OP_EOR = 0x07
    OP_ADDI = 0x08
    OP_SUBI = 0x09
    OP_LDR = 0x10
    OP_STR = 0x11
    OP_LDR_POST = 0x12
    OP_BCOND = 0x18
    OP_FADD_S = 0x26
    OP_FADD_D = 0x27
    OP_FMUL_D = 0x28
    OP_FMADD_D = 0x29
    OP_FCMP_D = 0x2A
    OP_FLDR_D = 0x2B
    OP_FSTR_D = 0x2C
    OP_VADD_32 = 0x2D
    OP_VMUL_32 = 0x2E
    OP_VFADD_S = 0x2F
    OP_VREDSUM_32 = 0x30
    OP_VLD_128 = 0x31
    OP_VST_128 = 0x32

    def __init__(self) -> None:
        self.slots: List[int] = [0] * 32
        self.aux6: int = 0
        self.pc: int = 0
        self.fp_slots: List[int] = [0] * 32
        self.vec_slots: List[Tuple[int, int]] = [(0, 0)] * 32
        self.fp_aux5: int = 0
        self.fp_rm: int = 0
        self.vl: int = 0
        self.vsew: int = 0
        self.vmask: int = 0xFFFF

    def clone_state(self) -> Tuple[List[int], int, int]:
        return list(self.slots), self.aux6, self.pc

    def _fault(self, pc0: int, code: int) -> CommitRecord:
        return CommitRecord(
            commit_valid=False,
            commit_pc=pc0,
            next_pc=pc0,
            insn_len=0,
            modified_slots_mask=0,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=None,
            fault_valid=True,
            fault_code=code,
            fp_aux5=self.fp_aux5,
            fp_rm=self.fp_rm,
            vl=self.vl,
            vsew=self.vsew,
            vmask=self.vmask,
            modified_fp_slots_mask=0,
            fp_slots=list(self.fp_slots),
            modified_vec_slots_mask=0,
            vec_slots=list(self.vec_slots),
        )

    def _pack_nzcv(self, n: int, z: int, c: int, v: int) -> int:
        old = self.slots[31] & ~self.NZCV_MASK
        return old | ((n & 1) << 31) | ((z & 1) << 30) | ((c & 1) << 29) | ((v & 1) << 28)

    def step(self, mem: MemoryModel, mode_key: int = MODE_DEFAULT, exec_perm_ok: bool = True) -> CommitRecord:
        pc0 = self.pc & MASK64
        if not exec_perm_ok:
            return self._fault(pc0, FAULT_EXEC_PERM)

        win, valid_bytes, beat0_fault = mem.fetch_window(pc0)
        if beat0_fault:
            return self._fault(pc0, FAULT_IMEM_FETCH)
        if valid_bytes < 4:
            return self._fault(pc0, FAULT_PARSE_TRUNCATED)
        if (mode_key & 0xFF) != self.MODE_DEFAULT:
            return self._fault(pc0, FAULT_PARSE_REJECT)

        word = int.from_bytes(win[:4], "little")
        op6 = (word >> 26) & 0x3F
        sf = (word >> 25) & 1
        rd = (word >> 21) & 0xF
        rn = (word >> 17) & 0xF
        rm = (word >> 13) & 0xF
        rsvd13 = word & 0x1FFF
        bit16 = (word >> 16) & 1
        imm16 = word & 0xFFFF
        simm16 = sext(imm16, 16)
        simm21 = sext(word & 0x1FFFFF, 21)

        width = 64 if sf else 32
        wmask = MASK64 if sf else MASK32
        next_pc = (pc0 + 4) & MASK64
        mod_mask = 0
        mod_fp_mask = 0
        mod_vec_mask = 0
        mem_write: Optional[Tuple[int, ...]] = None

        if op6 in (self.OP_ADD, self.OP_SUB, self.OP_ADDS, self.OP_SUBS, self.OP_AND, self.OP_ORR, self.OP_EOR):
            if rd >= 8 or rn >= 8 or rm >= 8 or rsvd13 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            a = self.slots[rn] & wmask
            b = self.slots[rm] & wmask
            if op6 == self.OP_ADD:
                res = (a + b) & wmask
            elif op6 == self.OP_SUB:
                res = (a - b) & wmask
            elif op6 == self.OP_ADDS:
                wide = a + b
                res = wide & wmask
                c = (wide >> width) & 1
                sbit = (res >> (width - 1)) & 1
                abit = (a >> (width - 1)) & 1
                bbit = (b >> (width - 1)) & 1
                v = 1 if (abit == bbit and sbit != abit) else 0
                z = 1 if res == 0 else 0
                hc = 1 if ((a & 0xF) + (b & 0xF)) >= 16 else 0
                pf = _even_parity_low8(res)
                self.aux6 = (c << 5) | (v << 4) | (z << 3) | (sbit << 2) | (pf << 1) | hc
                self.slots[31] = self._pack_nzcv(sbit, z, c, v)
                mod_mask |= 1 << 31
            elif op6 == self.OP_SUBS:
                res = (a - b) & wmask
                borrow = 1 if a < b else 0
                c = 1 - borrow  # A64 carry = NOT borrow
                sbit = (res >> (width - 1)) & 1
                abit = (a >> (width - 1)) & 1
                bbit = (b >> (width - 1)) & 1
                v = 1 if (abit != bbit and sbit != abit) else 0
                z = 1 if res == 0 else 0
                hc = 1 if (a & 0xF) < (b & 0xF) else 0
                pf = _even_parity_low8(res)
                self.aux6 = (c << 5) | (v << 4) | (z << 3) | (sbit << 2) | (pf << 1) | hc
                self.slots[31] = self._pack_nzcv(sbit, z, c, v)
                mod_mask |= 1 << 31
            elif op6 == self.OP_AND:
                res = (a & b) & wmask
            elif op6 == self.OP_ORR:
                res = (a | b) & wmask
            else:  # OP_EOR
                res = (a ^ b) & wmask
            self.slots[rd] = res & MASK64
            mod_mask |= 1 << rd

        elif op6 in (self.OP_ADDI, self.OP_SUBI):
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            a = self.slots[rn] & wmask
            if op6 == self.OP_ADDI:
                res = (a + imm16) & wmask
            else:
                res = (a - imm16) & wmask
            self.slots[rd] = res & MASK64
            mod_mask |= 1 << rd

        elif op6 == self.OP_LDR:
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_LOAD)
            nbytes = 8 if sf else 4
            val = mem.read_dmem_int(ea, nbytes)
            self.slots[rd] = val & wmask
            mod_mask |= 1 << rd

        elif op6 == self.OP_STR:
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            nbytes = 8 if sf else 4
            wdata = self.slots[rd] & wmask
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_STORE)
            mem.write_dmem_int(ea, wdata, nbytes)
            mem_write = (ea, wdata, nbytes)

        elif op6 == self.OP_LDR_POST:
            if rd >= 8 or rn >= 8 or bit16 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = self.slots[rn] & MASK64
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_LOAD)
            nbytes = 8 if sf else 4
            loaded = mem.read_dmem_int(ea, nbytes) & wmask
            new_base = (ea + simm16) & MASK64
            self.slots[rn] = new_base
            self.slots[rd] = loaded
            mod_mask |= (1 << rn) | (1 << rd)

        elif op6 == self.OP_BCOND:
            if sf != 0 or rd >= 13:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if _eval_cond_from_aux6(rd, self.aux6):
                next_pc = (pc0 + simm21) & MASK64

        elif op6 in (self.OP_FADD_S, self.OP_FADD_D, self.OP_FMUL_D, self.OP_FCMP_D):
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or ((word >> 16) & 1):
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if rd >= 8 or rn >= 8 or rm >= 8 or rsvd13 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            sub_map = {
                self.OP_FADD_S: (FP_SUB_FADD, 1),
                self.OP_FADD_D: (FP_SUB_FADD, 0),
                self.OP_FMUL_D: (FP_SUB_FMUL, 0),
                self.OP_FCMP_D: (FP_SUB_FCMP_LT, 0),
            }
            subop, fmt = sub_map[op6]
            res64, fl = eval_fp_op(subop, fmt, self.fp_rm, self.fp_slots[rn], self.fp_slots[rm])
            self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
            if op6 == self.OP_FCMP_D:
                self.slots[rd] = res64 & 1
                mod_mask |= 1 << rd
            else:
                self.fp_slots[rd] = res64 & MASK64
                mod_fp_mask |= 1 << rd

        elif op6 == self.OP_FMADD_D:
            ra = (word >> 9) & 0xF
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or ((word >> 16) & 1) or ((word >> 12) & 1) or (word & 0x1FF) != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if rd >= 8 or rn >= 8 or rm >= 8 or ra >= 8:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            res64, fl = eval_fp_op(FP_SUB_FMADD, 0, self.fp_rm, self.fp_slots[rn], self.fp_slots[rm], self.fp_slots[ra])
            self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
            self.fp_slots[rd] = res64 & MASK64
            mod_fp_mask |= 1 << rd

        elif op6 == self.OP_FLDR_D:
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or bit16 != 0 or rd >= 8 or rn >= 8:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_LOAD)
            self.fp_slots[rd] = mem.read_dmem_int(ea, 8)
            mod_fp_mask |= 1 << rd

        elif op6 == self.OP_FSTR_D:
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or bit16 != 0 or rd >= 8 or rn >= 8:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            if ea in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_STORE)
            wdata = self.fp_slots[rd] & MASK64
            mem.write_dmem_int(ea, wdata, 8)
            mem_write = (ea, wdata, 8, 0)

        elif op6 in (self.OP_VADD_32, self.OP_VMUL_32, self.OP_VFADD_S):
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or ((word >> 16) & 1):
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if rd >= 8 or rn >= 8 or rm >= 8 or rsvd13 != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            a_lo, a_hi = self.vec_slots[rn]
            b_lo, b_hi = self.vec_slots[rm]
            lanes_a = [a_lo & MASK32, (a_lo >> 32) & MASK32, a_hi & MASK32, (a_hi >> 32) & MASK32]
            lanes_b = [b_lo & MASK32, (b_lo >> 32) & MASK32, b_hi & MASK32, (b_hi >> 32) & MASK32]
            out_l = [0, 0, 0, 0]
            for ln in range(4):
                if op6 == self.OP_VADD_32:
                    out_l[ln] = (lanes_a[ln] + lanes_b[ln]) & MASK32
                elif op6 == self.OP_VMUL_32:
                    out_l[ln] = (lanes_a[ln] * lanes_b[ln]) & MASK32
                else:
                    r64, fl = eval_fp_op(FP_SUB_FADD, 1, self.fp_rm, box_f32(lanes_a[ln]), box_f32(lanes_b[ln]))
                    self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                    out_l[ln] = r64 & MASK32
            self.vec_slots[rd] = (out_l[0] | (out_l[1] << 32), out_l[2] | (out_l[3] << 32))
            mod_vec_mask |= 1 << rd

        elif op6 == self.OP_VREDSUM_32:
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or (word & 0x1_FFFF) != 0 or rd >= 8 or rn >= 8:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            a_lo, a_hi = self.vec_slots[rn]
            s32 = ((a_lo & MASK32) + ((a_lo >> 32) & MASK32) + (a_hi & MASK32) + ((a_hi >> 32) & MASK32)) & MASK32
            self.vec_slots[rd] = (s32, 0)
            mod_vec_mask |= 1 << rd

        elif op6 == self.OP_VLD_128:
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or bit16 != 0 or rd >= 8 or rn >= 8:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            if ea in mem.dmem_fault_addrs or ((ea + 8) & MASK64) in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_LOAD)
            lo64 = mem.read_dmem_int(ea, 8)
            hi64 = mem.read_dmem_int((ea + 8) & MASK64, 8)
            self.vec_slots[rd] = (lo64, hi64)
            mod_vec_mask |= 1 << rd

        elif op6 == self.OP_VST_128:
            if sf != 0 or ((word >> 24) & 1) or ((word >> 20) & 1) or bit16 != 0 or rd >= 8 or rn >= 8:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            ea = (self.slots[rn] + simm16) & MASK64
            if ea in mem.dmem_fault_addrs or ((ea + 8) & MASK64) in mem.dmem_fault_addrs:
                return self._fault(pc0, FAULT_MEM_STORE)
            lo64, hi64 = self.vec_slots[rd]
            mem.write_dmem_int(ea, lo64, 8)
            mem.write_dmem_int((ea + 8) & MASK64, hi64, 8)
            mem_write = (ea, lo64, 16, hi64)

        else:
            return self._fault(pc0, FAULT_PARSE_REJECT)

        self.pc = next_pc
        return CommitRecord(
            commit_valid=True,
            commit_pc=pc0,
            next_pc=next_pc,
            insn_len=4,
            modified_slots_mask=mod_mask,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=mem_write,
            fault_valid=False,
            fault_code=FAULT_NONE,
            fp_aux5=self.fp_aux5,
            fp_rm=self.fp_rm,
            vl=self.vl,
            vsew=self.vsew,
            vmask=self.vmask,
            modified_fp_slots_mask=mod_fp_mask,
            fp_slots=list(self.fp_slots),
            modified_vec_slots_mask=mod_vec_mask,
            vec_slots=list(self.vec_slots),
        )


class VarlenCiscOracle:
    """Independent reference interpreter for Pack B (varlen_cisc_isa).

    Variable-length 1..6 byte CISC ISA:
      - mode_key: 0x10 (32-bit default) or 0x11 (16-bit default); others REJECT
      - optional 0x66 prefix toggles width (eff_16 = (mode_key==0x11) ^ has_66)
      - 16-bit writes preserve upper 48 bits [63:16]; 32-bit writes zero-extend [63:32]=0
      - RFLAGS in slots[31] at {OF@11, SF@7, ZF@6, AF@4, PF@2, CF@0}
    """

    MODE_32 = 0x10
    MODE_16 = 0x11
    RFLAGS_MASK = (1 << 11) | (1 << 7) | (1 << 6) | (1 << 4) | (1 << 2) | (1 << 0)

    def __init__(self) -> None:
        self.slots: List[int] = [0] * 32
        self.aux6: int = 0
        self.pc: int = 0
        self.fp_slots: List[int] = [0] * 32
        self.vec_slots: List[Tuple[int, int]] = [(0, 0)] * 32
        self.fp_aux5: int = 0
        self.fp_rm: int = 0
        self.vl: int = 0
        self.vsew: int = 0
        self.vmask: int = 0xFFFF

    def _fault(self, pc0: int, code: int) -> CommitRecord:
        return CommitRecord(
            commit_valid=False,
            commit_pc=pc0,
            next_pc=pc0,
            insn_len=0,
            modified_slots_mask=0,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=None,
            fault_valid=True,
            fault_code=code,
            fp_aux5=self.fp_aux5,
            fp_rm=self.fp_rm,
            vl=self.vl,
            vsew=self.vsew,
            vmask=self.vmask,
            modified_fp_slots_mask=0,
            fp_slots=list(self.fp_slots),
            modified_vec_slots_mask=0,
            vec_slots=list(self.vec_slots),
        )

    def _pack_rflags(self, cf: int, pf: int, af: int, zf: int, sf: int, of: int) -> int:
        old = self.slots[31] & ~self.RFLAGS_MASK
        return (
            old
            | ((of & 1) << 11)
            | ((sf & 1) << 7)
            | ((zf & 1) << 6)
            | ((af & 1) << 4)
            | ((pf & 1) << 2)
            | (cf & 1)
        )

    def _write_width(self, reg: int, val: int, eff_16: bool) -> None:
        if eff_16:
            self.slots[reg] = (self.slots[reg] & ~MASK16) | (val & MASK16)
        else:
            self.slots[reg] = val & MASK32

    def _alu_op(self, op_ext: int, a: int, b: int, eff_16: bool) -> Tuple[int, bool]:
        width = 16 if eff_16 else 32
        wmask = MASK16 if eff_16 else MASK32
        a_m = a & wmask
        b_m = b & wmask
        old_c = (self.aux6 >> 5) & 1
        old_v = (self.aux6 >> 4) & 1
        old_hc = self.aux6 & 1

        if op_ext == 0:  # ADD
            wide = a_m + b_m
            res = wide & wmask
            cf = (wide >> width) & 1
            of = 1 if (((a_m >> (width - 1)) & 1) == ((b_m >> (width - 1)) & 1) and ((res >> (width - 1)) & 1) != ((a_m >> (width - 1)) & 1)) else 0
            hc = 1 if ((a_m & 0xF) + (b_m & 0xF)) >= 16 else 0
            write_res = True
        elif op_ext in (5, 7):  # SUB, CMP
            res = (a_m - b_m) & wmask
            cf = 1 if a_m < b_m else 0
            of = 1 if (((a_m >> (width - 1)) & 1) != ((b_m >> (width - 1)) & 1) and ((res >> (width - 1)) & 1) != ((a_m >> (width - 1)) & 1)) else 0
            hc = 1 if (a_m & 0xF) < (b_m & 0xF) else 0
            write_res = (op_ext == 5)
        elif op_ext == 4:  # AND
            res = (a_m & b_m) & wmask
            cf, of, hc = 0, 0, 0
            write_res = True
        elif op_ext == 1:  # OR
            res = (a_m | b_m) & wmask
            cf, of, hc = 0, 0, 0
            write_res = True
        elif op_ext == 6:  # XOR
            res = (a_m ^ b_m) & wmask
            cf, of, hc = 0, 0, 0
            write_res = True
        else:
            raise ValueError(f"Unsupported alu op_ext {op_ext}")

        zf = 1 if res == 0 else 0
        sf = (res >> (width - 1)) & 1
        pf = _even_parity_low8(res)
        # Check unused old flags aren't accidentally kept; all ops above set cf/of/hc
        _ = (old_c, old_v, old_hc)
        self.aux6 = (cf << 5) | (of << 4) | (zf << 3) | (sf << 2) | (pf << 1) | hc
        self.slots[31] = self._pack_rflags(cf, pf, hc, zf, sf, of)
        return res, write_res

    def step(self, mem: MemoryModel, mode_key: int = MODE_32, exec_perm_ok: bool = True) -> CommitRecord:
        pc0 = self.pc & MASK64
        if not exec_perm_ok:
            return self._fault(pc0, FAULT_EXEC_PERM)

        win, valid_bytes, beat0_fault = mem.fetch_window(pc0)
        if beat0_fault:
            return self._fault(pc0, FAULT_IMEM_FETCH)
        if (mode_key & 0xFF) not in (self.MODE_32, self.MODE_16):
            return self._fault(pc0, FAULT_PARSE_REJECT)
        if valid_bytes < 1:
            return self._fault(pc0, FAULT_PARSE_TRUNCATED)

        idx = 0
        has_66 = False
        if win[0] == 0x66:
            has_66 = True
            idx = 1
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            if win[1] == 0x66:
                return self._fault(pc0, FAULT_PARSE_REJECT)

        eff_16 = (mode_key == self.MODE_16) ^ has_66
        op = win[idx]
        idx += 1
        mod_mask = 0
        mod_fp_mask = 0
        mod_vec_mask = 0
        mem_write: Optional[Tuple[int, ...]] = None
        next_pc: Optional[int] = None

        if op == 0x90 and not has_66:  # NOP (1B)
            insn_len = 1
            next_pc = (pc0 + 1) & MASK64

        elif op == 0xEB and not has_66:  # JMP rel8 (2B)
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            rel8 = sext(win[1], 8)
            insn_len = 2
            next_pc = (pc0 + 2 + rel8) & MASK64

        elif op == 0x0F and not has_66:  # 0F prefix (Jcc rel32 + FP/Vec extensions)
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            op2 = win[1]
            if op2 in (0x84, 0x85):
                if valid_bytes < 6:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                rel32 = sext(int.from_bytes(win[2:6], "little"), 32)
                insn_len = 6
                cond = 1 if op2 == 0x84 else 2  # EQ=1, NE=2
                taken = _eval_cond_from_aux6(cond, self.aux6)
                next_pc = (pc0 + 6 + (rel32 if taken else 0)) & MASK64
            elif op2 in (0x14, 0x15, 0x16, 0x17):  # FLDR.D, FSTR.D, VLD.128, VST.128
                if valid_bytes < 3:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                modrm = win[2]
                mod = modrm >> 6
                reg = (modrm >> 3) & 0x7
                base = modrm & 0x7
                if mod not in (0, 1):
                    return self._fault(pc0, FAULT_PARSE_REJECT)
                if mod == 0:
                    disp = 0
                    insn_len = 3
                else:
                    if valid_bytes < 4:
                        return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                    disp = sext(win[3], 8)
                    insn_len = 4
                ea = (self.slots[base] + disp) & MASK64
                if op2 == 0x14:  # FLDR.D
                    if ea in mem.dmem_fault_addrs:
                        return self._fault(pc0, FAULT_MEM_LOAD)
                    self.fp_slots[reg] = mem.read_dmem_int(ea, 8)
                    mod_fp_mask |= 1 << reg
                elif op2 == 0x15:  # FSTR.D
                    if ea in mem.dmem_fault_addrs:
                        return self._fault(pc0, FAULT_MEM_STORE)
                    wdata = self.fp_slots[reg] & MASK64
                    mem.write_dmem_int(ea, wdata, 8)
                    mem_write = (ea, wdata, 8, 0)
                elif op2 == 0x16:  # VLD.128
                    if ea in mem.dmem_fault_addrs or ((ea + 8) & MASK64) in mem.dmem_fault_addrs:
                        return self._fault(pc0, FAULT_MEM_LOAD)
                    self.vec_slots[reg] = (mem.read_dmem_int(ea, 8), mem.read_dmem_int((ea + 8) & MASK64, 8))
                    mod_vec_mask |= 1 << reg
                else:  # 0x17: VST.128
                    if ea in mem.dmem_fault_addrs or ((ea + 8) & MASK64) in mem.dmem_fault_addrs:
                        return self._fault(pc0, FAULT_MEM_STORE)
                    lo64, hi64 = self.vec_slots[reg]
                    mem.write_dmem_int(ea, lo64, 8)
                    mem.write_dmem_int((ea + 8) & MASK64, hi64, 8)
                    mem_write = (ea, lo64, 16, hi64)
            elif 0x18 <= op2 <= 0x1F:  # 3B mod=11 FP/Vec ALU
                if valid_bytes < 3:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                modrm = win[2]
                if (modrm >> 6) != 3:
                    return self._fault(pc0, FAULT_PARSE_REJECT)
                reg = (modrm >> 3) & 0x7
                rm = modrm & 0x7
                insn_len = 3
                if op2 == 0x18:  # FADD.S
                    r64, fl = eval_fp_op(FP_SUB_FADD, 1, self.fp_rm, self.fp_slots[reg], self.fp_slots[rm])
                    self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                    self.fp_slots[reg] = r64 & MASK64
                    mod_fp_mask |= 1 << reg
                elif op2 == 0x19:  # FADD.D
                    r64, fl = eval_fp_op(FP_SUB_FADD, 0, self.fp_rm, self.fp_slots[reg], self.fp_slots[rm])
                    self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                    self.fp_slots[reg] = r64 & MASK64
                    mod_fp_mask |= 1 << reg
                elif op2 == 0x1A:  # FMUL.D
                    r64, fl = eval_fp_op(FP_SUB_FMUL, 0, self.fp_rm, self.fp_slots[reg], self.fp_slots[rm])
                    self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                    self.fp_slots[reg] = r64 & MASK64
                    mod_fp_mask |= 1 << reg
                elif op2 == 0x1B:  # FCMP.D rd, fm -> GPR[rd] = (fp[rd] < fp[fm])
                    r64, fl = eval_fp_op(FP_SUB_FCMP_LT, 0, self.fp_rm, self.fp_slots[reg], self.fp_slots[rm])
                    self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                    self.slots[reg] = r64 & 1
                    mod_mask |= 1 << reg
                elif op2 in (0x1C, 0x1D, 0x1E):  # VADD.32, VMUL.32, VFADD.S
                    a_lo, a_hi = self.vec_slots[reg]
                    b_lo, b_hi = self.vec_slots[rm]
                    lanes_a = [a_lo & MASK32, (a_lo >> 32) & MASK32, a_hi & MASK32, (a_hi >> 32) & MASK32]
                    lanes_b = [b_lo & MASK32, (b_lo >> 32) & MASK32, b_hi & MASK32, (b_hi >> 32) & MASK32]
                    out_l = [0, 0, 0, 0]
                    for ln in range(4):
                        if op2 == 0x1C:
                            out_l[ln] = (lanes_a[ln] + lanes_b[ln]) & MASK32
                        elif op2 == 0x1D:
                            out_l[ln] = (lanes_a[ln] * lanes_b[ln]) & MASK32
                        else:
                            r64, fl = eval_fp_op(FP_SUB_FADD, 1, self.fp_rm, box_f32(lanes_a[ln]), box_f32(lanes_b[ln]))
                            self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                            out_l[ln] = r64 & MASK32
                    self.vec_slots[reg] = (out_l[0] | (out_l[1] << 32), out_l[2] | (out_l[3] << 32))
                    mod_vec_mask |= 1 << reg
                else:  # 0x1F: VREDSUM.32 vd, vm
                    b_lo, b_hi = self.vec_slots[rm]
                    s32 = ((b_lo & MASK32) + ((b_lo >> 32) & MASK32) + (b_hi & MASK32) + ((b_hi >> 32) & MASK32)) & MASK32
                    self.vec_slots[reg] = (s32, 0)
                    mod_vec_mask |= 1 << reg
            elif op2 == 0x20:  # 4B FMADD.D ModRM imm8 (f0=fd, f1=fn, f2=imm[2:0]=fm, f3=imm[6:4]=fa)
                if valid_bytes < 4:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                modrm = win[2]
                imm8 = win[3]
                if (modrm >> 6) != 3:
                    return self._fault(pc0, FAULT_PARSE_REJECT)
                fd = (modrm >> 3) & 0x7
                fn = modrm & 0x7
                fm = imm8 & 0x7
                fa = (imm8 >> 4) & 0x7
                insn_len = 4
                r64, fl = eval_fp_op(FP_SUB_FMADD, 0, self.fp_rm, self.fp_slots[fn], self.fp_slots[fm], self.fp_slots[fa])
                self.fp_aux5 = (self.fp_aux5 | fl) & 0x1F
                self.fp_slots[fd] = r64 & MASK64
                mod_fp_mask |= 1 << fd
            else:
                return self._fault(pc0, FAULT_PARSE_REJECT)

        elif 0x70 <= op <= 0x7F and not has_66:  # Jcc rel8 (2B)
            # Supported Jcc table matching CAM rules: 0..5, 8..9, 12..15
            jcc_map = {
                0x70: 7,   # JO -> VS
                0x71: 8,   # JNO -> VC
                0x72: 3,   # JB -> CS
                0x73: 4,   # JAE -> CC
                0x74: 1,   # JE -> EQ
                0x75: 2,   # JNE -> NE
                0x78: 5,   # JS -> MI
                0x79: 6,   # JNS -> PL
                0x7C: 9,   # JL -> LT
                0x7D: 10,  # JGE -> GE
                0x7E: 11,  # JLE -> LE
                0x7F: 12,  # JG -> GT
            }
            if op not in jcc_map:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < 2:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            rel8 = sext(win[1], 8)
            insn_len = 2
            taken = _eval_cond_from_aux6(jcc_map[op], self.aux6)
            next_pc = (pc0 + 2 + (rel8 if taken else 0)) & MASK64

        elif 0x40 <= op <= 0x47:  # INC reg (1B / 2B with 0x66)
            reg = op & 0x7
            insn_len = idx
            res, _ = self._alu_op(0, self.slots[reg], 1, eff_16)
            self._write_width(reg, res, eff_16)
            mod_mask |= (1 << reg) | (1 << 31)

        elif 0xB8 <= op <= 0xBF:  # MOV reg, imm16/32 (3B/4B/5B/6B)
            reg = op & 0x7
            imm_bytes = 2 if eff_16 else 4
            if valid_bytes < idx + imm_bytes:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            imm_val = int.from_bytes(win[idx : idx + imm_bytes], "little")
            insn_len = idx + imm_bytes
            self._write_width(reg, imm_val, eff_16)
            mod_mask |= 1 << reg

        elif (op & 0xC7) == 0x01 and ((op >> 3) & 0x7) not in (2, 3):  # RR ALU (2B/3B)
            op_ext = (op >> 3) & 0x7
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            if (modrm >> 6) != 3:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            reg = (modrm >> 3) & 0x7
            rm = modrm & 0x7
            insn_len = idx
            res, wr = self._alu_op(op_ext, self.slots[reg], self.slots[rm], eff_16)
            mod_mask |= 1 << 31
            if wr:
                self._write_width(reg, res, eff_16)
                mod_mask |= 1 << reg

        elif op == 0x83:  # IMM8 ALU (3B/4B)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            mod = modrm >> 6
            op_ext = (modrm >> 3) & 0x7
            rm = modrm & 0x7
            if mod != 3 or op_ext in (2, 3):
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            imm8 = sext(win[idx], 8)
            idx += 1
            insn_len = idx
            res, wr = self._alu_op(op_ext, self.slots[rm], imm8, eff_16)
            mod_mask |= 1 << 31
            if wr:
                self._write_width(rm, res, eff_16)
                mod_mask |= 1 << rm

        elif op == 0x81 and not has_66:  # IMM32 ADD (6B, op_ext=0, mode 0x10 only)
            if mode_key != self.MODE_32:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            mod = modrm >> 6
            op_ext = (modrm >> 3) & 0x7
            rm = modrm & 0x7
            if mod != 3 or op_ext != 0:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if valid_bytes < idx + 4:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            imm32 = sext(int.from_bytes(win[idx : idx + 4], "little"), 32)
            idx += 4
            insn_len = idx
            res, _ = self._alu_op(0, self.slots[rm], imm32, eff_16)
            self._write_width(rm, res, eff_16)
            mod_mask |= (1 << rm) | (1 << 31)

        elif op in (0x03, 0x8B, 0x89):  # MEM ops (mod=00,01,10; 2B..6B)
            if valid_bytes < idx + 1:
                return self._fault(pc0, FAULT_PARSE_TRUNCATED)
            modrm = win[idx]
            idx += 1
            mod = modrm >> 6
            reg = (modrm >> 3) & 0x7
            base = modrm & 0x7
            if mod == 3:
                return self._fault(pc0, FAULT_PARSE_REJECT)
            if mod == 0:
                disp = 0
            elif mod == 1:
                if valid_bytes < idx + 1:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                disp = sext(win[idx], 8)
                idx += 1
            else:  # mod == 2 (disp32 -> 6B without 0x66, mode 0x10 only)
                if has_66 or mode_key != self.MODE_32:
                    return self._fault(pc0, FAULT_PARSE_REJECT)
                if valid_bytes < idx + 4:
                    return self._fault(pc0, FAULT_PARSE_TRUNCATED)
                disp = sext(int.from_bytes(win[idx : idx + 4], "little"), 32)
                idx += 4

            insn_len = idx
            ea = (self.slots[base] + disp) & MASK64
            nbytes = 2 if eff_16 else 4

            if op == 0x03:  # REG += [BASE+DISP]
                if ea in mem.dmem_fault_addrs:
                    return self._fault(pc0, FAULT_MEM_LOAD)
                mval = mem.read_dmem_int(ea, nbytes)
                res, _ = self._alu_op(0, self.slots[reg], mval, eff_16)
                self._write_width(reg, res, eff_16)
                mod_mask |= (1 << reg) | (1 << 31)
            elif op == 0x8B:  # MOV reg, [base+disp]
                if ea in mem.dmem_fault_addrs:
                    return self._fault(pc0, FAULT_MEM_LOAD)
                mval = mem.read_dmem_int(ea, nbytes)
                self._write_width(reg, mval, eff_16)
                mod_mask |= 1 << reg
            else:  # 0x89: MOV [base+disp], reg
                wmask = MASK16 if eff_16 else MASK32
                wdata = self.slots[reg] & wmask
                if ea in mem.dmem_fault_addrs:
                    return self._fault(pc0, FAULT_MEM_STORE)
                mem.write_dmem_int(ea, wdata, nbytes)
                mem_write = (ea, wdata, nbytes)

        else:
            return self._fault(pc0, FAULT_PARSE_REJECT)

        if next_pc is None:
            next_pc = (pc0 + insn_len) & MASK64
        self.pc = next_pc
        return CommitRecord(
            commit_valid=True,
            commit_pc=pc0,
            next_pc=next_pc,
            insn_len=insn_len,
            modified_slots_mask=mod_mask,
            guest_slots=list(self.slots),
            aux6=self.aux6,
            mem_write=mem_write,
            fault_valid=False,
            fault_code=FAULT_NONE,
            fp_aux5=self.fp_aux5,
            fp_rm=self.fp_rm,
            vl=self.vl,
            vsew=self.vsew,
            vmask=self.vmask,
            modified_fp_slots_mask=mod_fp_mask,
            fp_slots=list(self.fp_slots),
            modified_vec_slots_mask=mod_vec_mask,
            vec_slots=list(self.vec_slots),
        )


# ---------------------------------------------------------------------------
# Architectural Encoders & Test Suite Generators (Independent of PackCompiler!)
# ---------------------------------------------------------------------------

def enc_f32_r(op6: int, sf: int, rd: int, rn: int, rm: int, rsvd: int = 0) -> bytes:
    w = ((op6 & 0x3F) << 26) | ((sf & 1) << 25) | ((rd & 0xF) << 21) | ((rn & 0xF) << 17) | ((rm & 0xF) << 13) | (rsvd & 0x1FFF)
    return w.to_bytes(4, "little")


def enc_f32_im(op6: int, sf: int, rd: int, rn: int, imm16: int, bit16: int = 0) -> bytes:
    w = ((op6 & 0x3F) << 26) | ((sf & 1) << 25) | ((rd & 0xF) << 21) | ((rn & 0xF) << 17) | ((bit16 & 1) << 16) | (imm16 & 0xFFFF)
    return w.to_bytes(4, "little")


def enc_f32_br(cond: int, simm21: int, sf: int = 0) -> bytes:
    w = (Fixed32Oracle.OP_BCOND << 26) | ((sf & 1) << 25) | ((cond & 0xF) << 21) | (simm21 & 0x1FFFFF)
    return w.to_bytes(4, "little")


def enc_cisc_modrm(mod: int, reg_or_ext: int, rm: int) -> int:
    return ((mod & 3) << 6) | ((reg_or_ext & 7) << 3) | (rm & 7)


def enc_f32_fp4(op6: int, rd: int, rn: int, rm: int, ra: int) -> bytes:
    w = ((op6 & 0x3F) << 26) | ((rd & 0x7) << 21) | ((rn & 0x7) << 17) | ((rm & 0x7) << 13) | ((ra & 0x7) << 9)
    return w.to_bytes(4, "little")


def generate_fixed32_suite(seed: int = 1, rand_target_dynamic: int = 240) -> dict:
    """Build deterministic directed, >=200-insn randomized, and fault suites for Pack A."""
    # 1. Directed suite exercising EVERY Pack A v0.3 + v0.4 feature
    dir_base = 0x1000
    dir_init_slots = [0] * 32
    dir_init_slots[0] = 0x1111_2222_3333_4444  # R0 starts non-zero & is writable!
    dir_init_slots[1] = 0x0000_0001_0000_0010
    dir_init_slots[2] = 0x0000_0002_7FFF_FFFF
    dir_init_slots[3] = 0x0000_0000_0000_0005
    dir_init_slots[4] = 0x0000_0000_0000_4000  # data base
    dir_init_slots[5] = 0xFFFF_FFFF_FFFF_FFFB  # -5
    dir_init_slots[6] = 0x0000_0000_0000_0000
    dir_init_slots[7] = 0xDEAD_BEEF_CAFE_BABE

    dir_init_fp_slots = [0] * 32
    dir_init_fp_slots[0] = box_f32(0x3FC0_0000)          # 1.5f
    dir_init_fp_slots[1] = box_f32(0x4010_0000)          # 2.25f
    dir_init_fp_slots[2] = 0x4004_0000_0000_0000         # 2.5
    dir_init_fp_slots[3] = 0x400E_0000_0000_0000         # 3.75
    dir_init_fp_slots[4] = 0xBFD0_0000_0000_0000         # -0.25

    dir_init_vec_slots = [(0, 0)] * 32
    dir_init_vec_slots[0] = (0x00000002_00000001, 0x00000004_00000003)
    dir_init_vec_slots[1] = (0x00000020_00000010, 0x00000040_00000030)
    dir_init_vec_slots[2] = (
        0x3F800000 | (0x40000000 << 32),  # [1.0f, 2.0f]
        0x40400000 | (0x40800000 << 32),  # [3.0f, 4.0f]
    )
    dir_init_vec_slots[3] = (
        0x3F000000 | (0x3FA00000 << 32),  # [0.5f, 1.25f]
        0x3FC00000 | (0x40200000 << 32),  # [1.5f, 2.5f]
    )

    dir_dmem = {
        0x4000: 0x0123_4567_89AB_CDEF,
        0x4008: 0xAABB_CCDD_EEFF_0011,
        0x4010: 0x1122_3344_5566_7788,
        0x4018: 0xFEED_FACE_CAFE_BEEF,
        0x4030: 0x4025_0000_0000_0000,  # 10.5 double for FLDR.D
        0x4040: 0x0000_000A_0000_0005,  # VLD.128 lo
        0x4048: 0x0000_0014_0000_000F,  # VLD.128 hi
    }
    dir_insns = [
        # 0x1000: Write R0 (proves NOT RISC-V x0!): ADDI X0, X3, #100 -> R0 = 105 (CAM)
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 0, 3, 100),
        # 0x1004: ADD W0, W0, W2 (32-bit zero-ext clears upper 32b!): 105 + 0x7FFFFFFF -> 0x80000068 (CAM)
        enc_f32_r(Fixed32Oracle.OP_ADD, 0, 0, 0, 2),
        # 0x1008: SUB W6, W2, W3 (CAM)
        enc_f32_r(Fixed32Oracle.OP_SUB, 0, 6, 2, 3),
        # 0x100C: ADDS W1, W2, W3 -> 0x7FFFFFFF + 5 -> V=1, N=1, C=0, Z=0 (CAM)
        enc_f32_r(Fixed32Oracle.OP_ADDS, 0, 1, 2, 3),
        # 0x1010: B.VS +8 (taken -> skips 0x1014!) (ParseVM)
        enc_f32_br(7, 8),
        # 0x1014: skipped!
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 6, 6, 0xDEAD),
        # 0x1018: SUBS X6, X3, X3 -> 0 -> Z=1, C=1 (no borrow!), N=0, V=0 (ParseVM)
        enc_f32_r(Fixed32Oracle.OP_SUBS, 1, 6, 3, 3),
        # 0x101C: B.EQ +8 (taken -> skips 0x1020!) (CAM)
        enc_f32_br(1, 8),
        # 0x1020: skipped!
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 6, 6, 0xBEEF),
        # 0x1024: SUBS X6, X3, X2 -> 5 - 0x2_7FFFFFFF -> borrow -> C=0, N=1 (ParseVM)
        enc_f32_r(Fixed32Oracle.OP_SUBS, 1, 6, 3, 2),
        # 0x1028: B.CC +8 (taken! C==0) (CAM)
        enc_f32_br(4, 8),
        # 0x102C: skipped!
        enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 6, 6, 0xCAFE),
        # 0x1030: AND X6, X7, X2 (CAM)
        enc_f32_r(Fixed32Oracle.OP_AND, 1, 6, 7, 2),
        # 0x1034: ORR X6, X6, X3 (CAM)
        enc_f32_r(Fixed32Oracle.OP_ORR, 1, 6, 6, 3),
        # 0x1038: EOR X6, X6, X7 (ParseVM)
        enc_f32_r(Fixed32Oracle.OP_EOR, 1, 6, 6, 7),
        # 0x103C: SUBI X6, X6, #0x55 (ParseVM)
        enc_f32_im(Fixed32Oracle.OP_SUBI, 1, 6, 6, 0x55),
        # 0x1040: LDR X0, [X4, #8] -> R0 = 0xAABBCCDD_EEFF0011 (CAM, MPP)
        enc_f32_im(Fixed32Oracle.OP_LDR, 1, 0, 4, 8),
        # 0x1044: STR W0, [X4, #24] -> stores low 32b 0xEEFF0011 to 0x4018 (CAM, MPP)
        enc_f32_im(Fixed32Oracle.OP_STR, 0, 0, 4, 24),
        # 0x1048: LDR_POST X6, [X4], #16 -> R6=MEM64[0x4000], R4=0x4010 (ParseVM, AtomicMacro!)
        enc_f32_im(Fixed32Oracle.OP_LDR_POST, 1, 6, 4, 16),
        # 0x104C: LDR_POST W0, [X4], #-8 -> R0=zext32(MEM32[0x4010]), R4=0x4008 (ParseVM)
        enc_f32_im(Fixed32Oracle.OP_LDR_POST, 0, 0, 4, (-8) & 0xFFFF),
        # 0x1050: STR X6, [X4, #0x20] -> stores 64b to 0x4028
        enc_f32_im(Fixed32Oracle.OP_STR, 1, 6, 4, 0x20),
        # v0.4 FP + 128b Vector directed tests (note X4 == 0x4008 here!)
        enc_f32_r(Fixed32Oracle.OP_FADD_S, 0, 5, 0, 1),          # FADD.S F5 = F0 + F1 (3.75f boxed)
        enc_f32_r(Fixed32Oracle.OP_FADD_D, 0, 6, 2, 3),          # FADD.D F6 = F2 + F3 (6.25)
        enc_f32_r(Fixed32Oracle.OP_FMUL_D, 0, 7, 2, 3),          # FMUL.D F7 = F2 * F3 (9.375)
        enc_f32_fp4(Fixed32Oracle.OP_FMADD_D, 2, 6, 7, 4),       # FMADD.D F2 = F6 * F7 + F4
        enc_f32_r(Fixed32Oracle.OP_FCMP_D, 0, 6, 4, 2),          # FCMP.D R6 = (F4 < F2)
        enc_f32_im(Fixed32Oracle.OP_FLDR_D, 0, 4, 4, 0x28),      # FLDR.D F4, [X4 + 0x28] (0x4030 -> 10.5)
        enc_f32_im(Fixed32Oracle.OP_FSTR_D, 0, 2, 4, 0x30),      # FSTR.D F2, [X4 + 0x30] (0x4038)
        enc_f32_r(Fixed32Oracle.OP_VADD_32, 0, 4, 0, 1),         # VADD.32 V4 = V0 + V1
        enc_f32_r(Fixed32Oracle.OP_VMUL_32, 0, 5, 0, 1),         # VMUL.32 V5 = V0 * V1
        enc_f32_r(Fixed32Oracle.OP_VFADD_S, 0, 6, 2, 3),         # VFADD.S V6 = V2 + V3
        enc_f32_r(Fixed32Oracle.OP_VREDSUM_32, 0, 7, 5, 0),      # VREDSUM.32 V7 = sum(V5)
        enc_f32_im(Fixed32Oracle.OP_VLD_128, 0, 0, 4, 0x38),     # VLD.128 V0, [X4 + 0x38] (0x4040)
        enc_f32_im(Fixed32Oracle.OP_VST_128, 0, 4, 4, 0x48),     # VST.128 V4, [X4 + 0x48] (0x4050)
    ]
    dir_code = b"".join(dir_insns)

    mem_dir = MemoryModel()
    mem_dir.write_imem_bytes(dir_base, dir_code)
    for a, v in dir_dmem.items():
        mem_dir.write_dmem_int(a, v, 8)
    ora_dir = Fixed32Oracle()
    ora_dir.slots = list(dir_init_slots)
    ora_dir.fp_slots = list(dir_init_fp_slots)
    ora_dir.vec_slots = list(dir_init_vec_slots)
    ora_dir.pc = dir_base
    dir_commits: List[CommitRecord] = []
    end_dir = dir_base + len(dir_code)
    while ora_dir.pc != end_dir:
        rec = ora_dir.step(mem_dir, Fixed32Oracle.MODE_DEFAULT, True)
        assert not rec.fault_valid, f"Directed Pack A fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        dir_commits.append(rec)

    # 2. Seeded Randomized >=200-instruction corpus (Int + FP + 128b Vec + loop for CBC warming!)
    rng = random.Random(seed)
    rand_base = 0x2000
    rand_init_slots = [0] * 32
    for r in range(8):
        rand_init_slots[r] = rng.getrandbits(64)
    rand_init_slots[4] = 0x8000  # dedicated safe data pointer in [0x8000..0x8200]
    rand_init_slots[5] = 0x8080

    fp_pool_f64 = [
        0x3FF0_0000_0000_0000,  # 1.0
        0x4000_0000_0000_0000,  # 2.0
        0xBFE0_0000_0000_0000,  # -0.5
        0x3FE8_0000_0000_0000,  # 0.75
        0x0010_0000_0000_0000,  # min normal
        0x0000_0000_0000_0001,  # min subnormal
        0x8000_0000_0000_0000,  # -0.0
        0x4025_8000_0000_0000,  # 10.75
    ]
    fp_pool_f32 = [0x3F800000, 0x40000000, 0xBF000000, 0x3FC00000, 0x00800000, 0x00000001, 0x80000000, 0x412C0000]
    rand_init_fp_slots = [0] * 32
    rand_init_vec_slots = [(0, 0)] * 32
    for idx in range(8):
        if idx < 4:
            rand_init_fp_slots[idx] = box_f32(rng.choice(fp_pool_f32))
        else:
            rand_init_fp_slots[idx] = rng.choice(fp_pool_f64)
        l0 = rng.choice(fp_pool_f32)
        l1 = rng.choice(fp_pool_f32)
        l2 = rng.choice(fp_pool_f32)
        l3 = rng.choice(fp_pool_f32)
        rand_init_vec_slots[idx] = (l0 | (l1 << 32), l2 | (l3 << 32))

    rand_dmem = {0x8000 + i * 8: (rng.choice(fp_pool_f64) if i % 3 == 0 else rng.getrandbits(64)) for i in range(64)}
    rand_insns: List[bytes] = []
    safe_dsts = [0, 1, 2, 3, 6, 7]
    r_ops = [
        Fixed32Oracle.OP_ADD,
        Fixed32Oracle.OP_SUB,
        Fixed32Oracle.OP_ADDS,
        Fixed32Oracle.OP_SUBS,
        Fixed32Oracle.OP_AND,
        Fixed32Oracle.OP_ORR,
        Fixed32Oracle.OP_EOR,
    ]
    for idx in range(200):
        kind = rng.randint(0, 17)
        rd = rng.choice(safe_dsts)
        rn = rng.randint(0, 7)
        rm = rng.randint(0, 7)
        sf = rng.randint(0, 1)
        if kind <= 5:
            rand_insns.append(enc_f32_r(rng.choice(r_ops), sf, rd, rn, rm))
        elif kind <= 7:
            op6 = rng.choice([Fixed32Oracle.OP_ADDI, Fixed32Oracle.OP_SUBI])
            rand_insns.append(enc_f32_im(op6, sf, rd, rn, rng.randint(0, 0xFFFF)))
        elif kind == 8:
            disp = rng.randint(0, 15) * 8
            rand_insns.append(enc_f32_im(Fixed32Oracle.OP_LDR, sf, rd, 4, disp))
        elif kind == 9:
            disp = rng.randint(0, 15) * 8
            rand_insns.append(enc_f32_im(Fixed32Oracle.OP_STR, sf, rd, 4, disp))
        elif kind == 10:
            step_disp = 8 if (idx % 2 == 0) else (-8 & 0xFFFF)
            rt = rng.choice(safe_dsts)
            rand_insns.append(enc_f32_im(Fixed32Oracle.OP_LDR_POST, sf, rt, 5, step_disp))
        elif kind == 11:
            cond = rng.randint(1, 12)
            rand_insns.append(enc_f32_br(cond, 8))
        elif kind == 12:
            fop = rng.choice([Fixed32Oracle.OP_FADD_S, Fixed32Oracle.OP_FADD_D, Fixed32Oracle.OP_FMUL_D])
            rand_insns.append(enc_f32_r(fop, 0, rng.randint(0, 7), rn, rm))
        elif kind == 13:
            rand_insns.append(enc_f32_fp4(Fixed32Oracle.OP_FMADD_D, rng.randint(0, 7), rn, rm, rng.randint(0, 7)))
        elif kind == 14:
            rand_insns.append(enc_f32_r(Fixed32Oracle.OP_FCMP_D, 0, rd, rn, rm))
        elif kind == 15:
            disp = rng.randint(0, 14) * 8
            fmem = rng.choice([Fixed32Oracle.OP_FLDR_D, Fixed32Oracle.OP_FSTR_D])
            rand_insns.append(enc_f32_im(fmem, 0, rng.randint(0, 7), 4, disp))
        elif kind == 16:
            vop = rng.choice([Fixed32Oracle.OP_VADD_32, Fixed32Oracle.OP_VMUL_32, Fixed32Oracle.OP_VFADD_S])
            rand_insns.append(enc_f32_r(vop, 0, rng.randint(0, 7), rn, rm))
        else:
            subk = rng.randint(0, 2)
            if subk == 0:
                rand_insns.append(enc_f32_r(Fixed32Oracle.OP_VREDSUM_32, 0, rng.randint(0, 7), rn, 0))
            else:
                disp = rng.randint(0, 12) * 16
                vmem = Fixed32Oracle.OP_VLD_128 if subk == 1 else Fixed32Oracle.OP_VST_128
                rand_insns.append(enc_f32_im(vmem, 0, rng.randint(0, 7), 4, disp))

    # Append an 8-iteration loop (8 insns * 8 = 64 dynamic insns, total >= 240 dynamic!)
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_EOR, 1, 6, 6, 6))       # R6 = 0
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_ADDI, 1, 7, 6, 8))     # R7 = 8
    loop_top_idx = len(rand_insns)
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_ADDS, 1, 0, 0, 1))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_FADD_D, 0, 4, 4, 5))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_VADD_32, 0, 0, 0, 1))
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_STR, 1, 0, 4, 24))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_EOR, 1, 1, 1, 3))
    rand_insns.append(enc_f32_im(Fixed32Oracle.OP_SUBI, 1, 7, 7, 1))
    rand_insns.append(enc_f32_r(Fixed32Oracle.OP_SUBS, 1, 7, 7, 6))
    br_off = (loop_top_idx - len(rand_insns)) * 4
    rand_insns.append(enc_f32_br(2, br_off))

    rand_code = b"".join(rand_insns)
    mem_rand = MemoryModel()
    mem_rand.write_imem_bytes(rand_base, rand_code)
    for a, v in rand_dmem.items():
        mem_rand.write_dmem_int(a, v, 8)
    ora_rand = Fixed32Oracle()
    ora_rand.slots = list(rand_init_slots)
    ora_rand.fp_slots = list(rand_init_fp_slots)
    ora_rand.vec_slots = list(rand_init_vec_slots)
    ora_rand.pc = rand_base
    rand_commits: List[CommitRecord] = []
    end_rand = rand_base + len(rand_code)
    while ora_rand.pc != end_rand:
        rec = ora_rand.step(mem_rand, Fixed32Oracle.MODE_DEFAULT, True)
        assert not rec.fault_valid, f"Random Pack A fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        rand_commits.append(rec)
        if len(rand_commits) > 600:
            raise RuntimeError("Loop exceeded safety bound")
    assert len(rand_commits) >= rand_target_dynamic, f"Expected >={rand_target_dynamic}, got {len(rand_commits)}"

    return {
        "directed": {
            "init_pc": dir_base,
            "end_pc": end_dir,
            "init_slots": dir_init_slots,
            "init_fp_slots": dir_init_fp_slots,
            "init_vec_slots": dir_init_vec_slots,
            "dmem_init": dir_dmem,
            "imem_bytes": dir_code,
            "commits": dir_commits,
        },
        "randomized": {
            "seed": seed,
            "init_pc": rand_base,
            "end_pc": end_rand,
            "init_slots": rand_init_slots,
            "init_fp_slots": rand_init_fp_slots,
            "init_vec_slots": rand_init_vec_slots,
            "dmem_init": rand_dmem,
            "imem_bytes": rand_code,
            "commits": rand_commits,
        },
    }


def generate_varlen_cisc_suite(seed: int = 1, rand_target_dynamic: int = 240) -> dict:
    """Build deterministic directed, >=200-insn randomized, and fault suites for Pack B."""
    dir_base = 0x3000
    dir_init_slots = [0] * 32
    dir_init_slots[0] = 0xCAFE_BABE_1234_5678  # upper 48b tested for 16b MASK_MERGE preservation!
    dir_init_slots[1] = 0xDEAD_BEEF_0000_000F
    dir_init_slots[2] = 0xAAAA_BBBB_0000_0001
    dir_init_slots[3] = 0x0000_0000_0000_4000  # base reg (RBX)
    dir_init_slots[4] = 0x1111_2222_3333_4444
    dir_init_slots[5] = 0x0000_0000_0000_0000
    dir_init_slots[6] = 0x7FFF_FFFF_0000_0000
    dir_init_slots[7] = 0x0000_0000_8000_0000
    dir_init_slots[31] = 0x0000_0202  # IF@9 + bit1 preserved across BIT_PERMUTE_PACK!

    dir_init_fp_slots = [0] * 32
    dir_init_fp_slots[0] = box_f32(0x3FC0_0000)          # 1.5f
    dir_init_fp_slots[1] = box_f32(0x4010_0000)          # 2.25f
    dir_init_fp_slots[2] = 0x4004_0000_0000_0000         # 2.5
    dir_init_fp_slots[3] = 0x400E_0000_0000_0000         # 3.75
    dir_init_fp_slots[4] = 0xBFD0_0000_0000_0000         # -0.25

    dir_init_vec_slots = [(0, 0)] * 32
    dir_init_vec_slots[0] = (0x00000002_00000001, 0x00000004_00000003)
    dir_init_vec_slots[1] = (0x00000020_00000010, 0x00000040_00000030)
    dir_init_vec_slots[2] = (
        0x3F800000 | (0x40000000 << 32),  # [1.0f, 2.0f]
        0x40400000 | (0x40800000 << 32),  # [3.0f, 4.0f]
    )
    dir_init_vec_slots[3] = (
        0x3F000000 | (0x3FA00000 << 32),  # [0.5f, 1.25f]
        0x3FC00000 | (0x40200000 << 32),  # [1.5f, 2.5f]
    )

    dir_dmem = {
        0x4000: 0x0000_0020_0000_0010,
        0x4010: 0x1234_5678_9ABC_DEF0,
        0x4030: 0x4025_0000_0000_0000,
        0x4040: 0x0000_000A_0000_0005,
        0x4048: 0x0000_0014_0000_000F,
        0x4120: 0x0000_0005_0000_0003,
    }

    dir_chunks = [
        # 1B NOP (CAM)
        bytes([0x90]),
        # 2B 0x66 + INC RAX (16b MASK_MERGE preserves upper 48b 0xCAFE_BABE_1234_xxxx!) (CAM)
        bytes([0x66, 0x40]),
        # 2B ADD ECX, EDX (0x01, mod=11, reg=1, rm=2) -> 0x0F + 1 = 0x10 -> AF=1, PF=0 (ParseVM)
        bytes([0x01, enc_cisc_modrm(3, 1, 2)]),
        # 3B 0x66 ADD AX, CX (0x66 0x01 mod=11, reg=0, rm=1) -> 16b MASK_MERGE! (ParseVM)
        bytes([0x66, 0x01, enc_cisc_modrm(3, 0, 1)]),
        # 4B 0x66 ADD AX, [RBX + 0x10] (16b MASK_MERGE preserves 0xCAFE_BABE_1234!) (ParseVM)
        bytes([0x66, 0x03, enc_cisc_modrm(1, 0, 3), 0x10]),
        # 3B ADD RAX, [RBX + 0x10] (0x03 mod=01 disp8=0x10 -> 32b ZERO_EXT!) (ParseVM)
        bytes([0x03, enc_cisc_modrm(1, 0, 3), 0x10]),
        # 5B MOV RSI, 0x11223344 (CAM)
        bytes([0xBE]) + (0x11223344).to_bytes(4, "little"),
        # 4B 0x66 MOV SI, 0xABCD (MASK_MERGE preserves 0x1122 in [31:16] -> 0x1122ABCD!) (CAM)
        bytes([0x66, 0xBE]) + (0xABCD).to_bytes(2, "little"),
        # 6B ADD RAX, [RBX + 0x120] (0x03 mod=10 disp32=0x120) (CAM, MPP!)
        bytes([0x03, enc_cisc_modrm(2, 0, 3)]) + (0x00000120).to_bytes(4, "little"),
        # 6B 0x81 ADD RAX, 0x1000 (CAM)
        bytes([0x81, enc_cisc_modrm(3, 0, 0)]) + (0x00001000).to_bytes(4, "little"),
        # 3B 0x83 SUB RAX, 0x10 (ParseVM)
        bytes([0x83, enc_cisc_modrm(3, 5, 0), 0x10]),
        # 4B 0x66 0x83 CMP RAX, -1 (ParseVM) -> 16b cmp
        bytes([0x66, 0x83, enc_cisc_modrm(3, 7, 0), 0xFF]),
        # 2B JNE +3 (taken over 3B!) (CAM)
        bytes([0x75, 0x03]),
        # 3B skipped (0x83 ADD R4, 1)
        bytes([0x83, enc_cisc_modrm(3, 0, 4), 0x01]),
        # 2B MOV [RBX], RAX (0x89 mod=00) -> writes 32b to 0x4000 (ParseVM)
        bytes([0x89, enc_cisc_modrm(0, 0, 3)]),
        # 3B 0x66 MOV [RBX+4], RSI (0x66 0x89 mod=01) -> writes 16b to 0x4004 (ParseVM)
        bytes([0x66, 0x89, enc_cisc_modrm(1, 6, 3), 0x04]),
        # 6B MOV RDX, [RBX + 0x120] (0x8B mod=10 disp32) (CAM, MPP!)
        bytes([0x8B, enc_cisc_modrm(2, 2, 3)]) + (0x00000120).to_bytes(4, "little"),
        # 2B JMP +2 (skips 2B!) (CAM)
        bytes([0xEB, 0x02]),
        bytes([0x40, 0x40]),  # skipped!
        # 6B JNE rel32 (0x0F 0x85) (CAM): compare RDX vs RDX -> Z=1 so NOT taken!
        bytes([0x39, enc_cisc_modrm(3, 2, 2)]),  # CMP EDX, EDX -> ZF=1
        bytes([0x0F, 0x85]) + (0x00000010).to_bytes(4, "little"),  # JNE +16 (not taken)
        bytes([0x0F, 0x84]) + (0x00000002).to_bytes(4, "little"),  # JE +2 (taken over 2B!)
        bytes([0x40, 0x40]),  # skipped!
        bytes([0x47]),        # 1B INC RDI (CAM)
        # v0.4 FP + 128b Vector directed extensions (RBX == 0x4000)
        bytes([0x0F, 0x14, enc_cisc_modrm(1, 5, 3), 0x30]),         # FLDR.D F5, [RBX+0x30]
        bytes([0x0F, 0x18, enc_cisc_modrm(3, 0, 1)]),               # FADD.S F0 = F0 + F1
        bytes([0x0F, 0x19, enc_cisc_modrm(3, 2, 3)]),               # FADD.D F2 = F2 + F3
        bytes([0x0F, 0x1A, enc_cisc_modrm(3, 3, 5)]),               # FMUL.D F3 = F3 * F5
        bytes([0x0F, 0x20, enc_cisc_modrm(3, 6, 2), (4 << 4) | 3]), # FMADD.D F6 = F2*F3 + F4
        bytes([0x0F, 0x1B, enc_cisc_modrm(3, 4, 6)]),               # FCMP.D R4 = (F4 < F6)
        bytes([0x0F, 0x15, enc_cisc_modrm(1, 6, 3), 0x38]),         # FSTR.D [RBX+0x38], F6
        bytes([0x0F, 0x16, enc_cisc_modrm(1, 4, 3), 0x40]),         # VLD.128 V4, [RBX+0x40]
        bytes([0x0F, 0x1C, enc_cisc_modrm(3, 4, 1)]),               # VADD.32 V4 = V4 + V1
        bytes([0x0F, 0x1D, enc_cisc_modrm(3, 0, 4)]),               # VMUL.32 V0 = V0 * V4
        bytes([0x0F, 0x1E, enc_cisc_modrm(3, 2, 3)]),               # VFADD.S V2 = V2 + V3
        bytes([0x0F, 0x1F, enc_cisc_modrm(3, 7, 0)]),               # VREDSUM.32 V7 = sum(V0)
        bytes([0x0F, 0x17, enc_cisc_modrm(1, 0, 3), 0x50]),         # VST.128 [RBX+0x50], V0
    ]
    dir_code = b"".join(dir_chunks)
    mem_dir = MemoryModel()
    mem_dir.write_imem_bytes(dir_base, dir_code)
    for a, v in dir_dmem.items():
        mem_dir.write_dmem_int(a, v, 8)
    ora_dir = VarlenCiscOracle()
    ora_dir.slots = list(dir_init_slots)
    ora_dir.fp_slots = list(dir_init_fp_slots)
    ora_dir.vec_slots = list(dir_init_vec_slots)
    ora_dir.pc = dir_base
    dir_commits: List[CommitRecord] = []
    end_dir = dir_base + len(dir_code)
    while ora_dir.pc != end_dir:
        rec = ora_dir.step(mem_dir, VarlenCiscOracle.MODE_32, True)
        assert not rec.fault_valid, f"Directed Pack B fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        dir_commits.append(rec)

    # 2. Seeded Randomized >=200-instruction variable-length 1..6B corpus + Int/FP/Vec + loop
    rng = random.Random(seed)
    rand_base = 0x5000
    rand_init_slots = [0] * 32
    for r in range(8):
        rand_init_slots[r] = rng.getrandbits(64)
    rand_init_slots[3] = 0x9000  # RBX dedicated safe data base [0x9000..0x9200]
    rand_init_slots[31] = 0x0202

    fp_pool_f64 = [
        0x3FF0_0000_0000_0000,
        0x4000_0000_0000_0000,
        0xBFE0_0000_0000_0000,
        0x3FE8_0000_0000_0000,
        0x0010_0000_0000_0000,
        0x0000_0000_0000_0001,
        0x8000_0000_0000_0000,
        0x4025_8000_0000_0000,
    ]
    fp_pool_f32 = [0x3F800000, 0x40000000, 0xBF000000, 0x3FC00000, 0x00800000, 0x00000001, 0x80000000, 0x412C0000]
    rand_init_fp_slots = [0] * 32
    rand_init_vec_slots = [(0, 0)] * 32
    for i in range(8):
        rand_init_fp_slots[i] = box_f32(rng.choice(fp_pool_f32)) if i < 4 else rng.choice(fp_pool_f64)
        l0, l1, l2, l3 = (rng.choice(fp_pool_f32) for _ in range(4))
        rand_init_vec_slots[i] = (l0 | (l1 << 32), l2 | (l3 << 32))

    rand_dmem = {0x9000 + i * 8: (rng.choice(fp_pool_f64) if i % 3 == 0 else rng.getrandbits(64)) for i in range(64)}
    safe_regs = [0, 1, 2, 4, 5, 6, 7]
    rr_ops = [0x01, 0x09, 0x21, 0x29, 0x31, 0x39]
    imm8_exts = [0, 1, 4, 5, 6, 7]
    jcc_ops = [0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x78, 0x79, 0x7C, 0x7D, 0x7E, 0x7F]

    rand_chunks: List[bytes] = []
    for idx in range(200):
        kind = rng.randint(0, 19)
        reg = rng.choice(safe_regs)
        rm = rng.randint(0, 7)
        use66 = rng.randint(0, 1) == 1
        pfx = b"\x66" if use66 else b""
        if kind == 0:
            rand_chunks.append(b"\x90")  # 1B NOP
        elif kind == 1:
            rand_chunks.append(pfx + bytes([0x40 + reg]))  # 1B/2B INC
        elif kind == 2:
            op = rng.choice(rr_ops)
            rand_chunks.append(pfx + bytes([op, enc_cisc_modrm(3, reg, rm)]))  # 2B/3B RR ALU
        elif kind == 3:
            ext = rng.choice(imm8_exts)
            imm8 = rng.randint(0, 255)
            rand_chunks.append(pfx + bytes([0x83, enc_cisc_modrm(3, ext, reg), imm8]))  # 3B/4B IMM8 ALU
        elif kind == 4:
            imm32 = rng.getrandbits(32)
            rand_chunks.append(bytes([0x81, enc_cisc_modrm(3, 0, reg)]) + imm32.to_bytes(4, "little"))  # 6B
        elif kind == 5:
            if use66:
                rand_chunks.append(b"\x66" + bytes([0xB8 + reg]) + rng.getrandbits(16).to_bytes(2, "little"))  # 4B
            else:
                rand_chunks.append(bytes([0xB8 + reg]) + rng.getrandbits(32).to_bytes(4, "little"))  # 5B
        elif kind in (6, 7):
            m = rng.choice([0, 1, 2])
            if m == 0:
                rand_chunks.append(pfx + bytes([0x03, enc_cisc_modrm(0, reg, 3)]))
            elif m == 1:
                d8 = rng.randint(0, 30) * 4
                rand_chunks.append(pfx + bytes([0x03, enc_cisc_modrm(1, reg, 3), d8]))
            else:
                d32 = rng.randint(0, 30) * 4
                rand_chunks.append(bytes([0x03, enc_cisc_modrm(2, reg, 3)]) + d32.to_bytes(4, "little"))
        elif kind == 8:
            m = rng.choice([0, 1, 2])
            if m == 0:
                rand_chunks.append(pfx + bytes([0x8B, enc_cisc_modrm(0, reg, 3)]))
            elif m == 1:
                d8 = rng.randint(0, 30) * 4
                rand_chunks.append(pfx + bytes([0x8B, enc_cisc_modrm(1, reg, 3), d8]))
            else:
                d32 = rng.randint(0, 30) * 4
                rand_chunks.append(bytes([0x8B, enc_cisc_modrm(2, reg, 3)]) + d32.to_bytes(4, "little"))
        elif kind == 9:
            m = rng.choice([0, 1, 2])
            if m == 0:
                rand_chunks.append(pfx + bytes([0x89, enc_cisc_modrm(0, reg, 3)]))
            elif m == 1:
                d8 = rng.randint(0, 30) * 4
                rand_chunks.append(pfx + bytes([0x89, enc_cisc_modrm(1, reg, 3), d8]))
            else:
                d32 = rng.randint(0, 30) * 4
                rand_chunks.append(bytes([0x89, enc_cisc_modrm(2, reg, 3)]) + d32.to_bytes(4, "little"))
        elif kind in (10, 11):
            jop = rng.choice(jcc_ops)
            rand_chunks.append(bytes([jop, 0x01]))
            rand_chunks.append(b"\x90")
        elif kind == 12:
            op2 = rng.choice([0x18, 0x19, 0x1A])
            rand_chunks.append(bytes([0x0F, op2, enc_cisc_modrm(3, rng.randint(0, 7), rm)]))
        elif kind == 13:
            rand_chunks.append(bytes([0x0F, 0x20, enc_cisc_modrm(3, rng.randint(0, 7), rm), (rng.randint(0, 7) << 4) | rng.randint(0, 7)]))
        elif kind == 14:
            rand_chunks.append(bytes([0x0F, 0x1B, enc_cisc_modrm(3, reg, rm)]))
        elif kind == 15:
            m = rng.choice([0, 1])
            op2 = rng.choice([0x14, 0x15])
            if m == 0:
                rand_chunks.append(bytes([0x0F, op2, enc_cisc_modrm(0, rng.randint(0, 7), 3)]))
            else:
                d8 = rng.randint(0, 14) * 8
                rand_chunks.append(bytes([0x0F, op2, enc_cisc_modrm(1, rng.randint(0, 7), 3), d8]))
        elif kind in (16, 17):
            op2 = rng.choice([0x1C, 0x1D, 0x1E, 0x1F])
            rand_chunks.append(bytes([0x0F, op2, enc_cisc_modrm(3, rng.randint(0, 7), rm)]))
        else:
            m = rng.choice([0, 1])
            op2 = rng.choice([0x16, 0x17])
            if m == 0:
                rand_chunks.append(bytes([0x0F, op2, enc_cisc_modrm(0, rng.randint(0, 7), 3)]))
            else:
                d8 = rng.randint(0, 12) * 8
                rand_chunks.append(bytes([0x0F, op2, enc_cisc_modrm(1, rng.randint(0, 7), 3), d8]))

    # Append an 8-iteration loop (Int + FP + Vec loop!)
    rand_chunks.append(bytes([0xB9]) + (8).to_bytes(4, "little"))  # MOV ECX, 8
    loop_body = [
        bytes([0x03, enc_cisc_modrm(1, 0, 3), 0x04]),                  # 3B: ADD EAX, [RBX+4]
        bytes([0x0F, 0x19, enc_cisc_modrm(3, 4, 5)]),                  # 3B: FADD.D F4 += F5
        bytes([0x0F, 0x1C, enc_cisc_modrm(3, 0, 1)]),                  # 3B: VADD.32 V0 += V1
        bytes([0x89, enc_cisc_modrm(1, 6, 3), 0x08]),                  # 3B: MOV [RBX+8], ESI
        bytes([0x83, enc_cisc_modrm(3, 5, 1), 0x01]),                  # 3B: SUB ECX, 1 (sets ZF!)
    ]
    body_len = sum(len(c) for c in loop_body) + 2
    rand_chunks.extend(loop_body)
    rel_back = (-body_len) & 0xFF
    rand_chunks.append(bytes([0x75, rel_back]))

    rand_code = b"".join(rand_chunks)
    mem_rand = MemoryModel()
    mem_rand.write_imem_bytes(rand_base, rand_code)
    for a, v in rand_dmem.items():
        mem_rand.write_dmem_int(a, v, 8)
    ora_rand = VarlenCiscOracle()
    ora_rand.slots = list(rand_init_slots)
    ora_rand.fp_slots = list(rand_init_fp_slots)
    ora_rand.vec_slots = list(rand_init_vec_slots)
    ora_rand.pc = rand_base
    rand_commits: List[CommitRecord] = []
    end_rand = rand_base + len(rand_code)
    while ora_rand.pc != end_rand:
        rec = ora_rand.step(mem_rand, VarlenCiscOracle.MODE_32, True)
        assert not rec.fault_valid, f"Random Pack B fault at {hex(rec.commit_pc)}: {rec.fault_code}"
        rand_commits.append(rec)
        if len(rand_commits) > 600:
            raise RuntimeError("Pack B loop exceeded safety bound")
    assert len(rand_commits) >= rand_target_dynamic, f"Expected >={rand_target_dynamic}, got {len(rand_commits)}"

    return {
        "directed": {
            "init_pc": dir_base,
            "end_pc": end_dir,
            "init_slots": dir_init_slots,
            "init_fp_slots": dir_init_fp_slots,
            "init_vec_slots": dir_init_vec_slots,
            "dmem_init": dir_dmem,
            "imem_bytes": dir_code,
            "commits": dir_commits,
        },
        "randomized": {
            "seed": seed,
            "init_pc": rand_base,
            "end_pc": end_rand,
            "init_slots": rand_init_slots,
            "init_fp_slots": rand_init_fp_slots,
            "init_vec_slots": rand_init_vec_slots,
            "dmem_init": rand_dmem,
            "imem_bytes": rand_code,
            "commits": rand_commits,
        },
    }


def run_self_test(seed: int = 1) -> int:
    # 1. Verify Pack A directed + >=220 randomized + fault cases
    s_a = generate_fixed32_suite(seed=seed, rand_target_dynamic=240)
    # Check writable R0 and 32b W zero-extend in directed suite
    c0, c1 = s_a["directed"]["commits"][0], s_a["directed"]["commits"][1]
    assert c0.guest_slots[0] == 105, "Pack A R0 must be writable!"
    assert (c1.guest_slots[0] >> 32) == 0, "Pack A W-view must zero-extend!"

    # Fault & boundary tests for Pack A
    mem_f = MemoryModel()
    # Illegal op6=0x3F
    mem_f.write_imem_bytes(0x100, enc_f32_r(0x3F, 0, 0, 1, 2))
    # Illegal reg R8
    mem_f.write_imem_bytes(0x104, enc_f32_r(Fixed32Oracle.OP_ADD, 1, 8, 1, 2))
    # Illegal cond=14
    mem_f.write_imem_bytes(0x108, enc_f32_br(14, 4))
    # Faulting LDR_POST
    mem_f.write_imem_bytes(0x10C, enc_f32_im(Fixed32Oracle.OP_LDR_POST, 1, 2, 4, 16))
    mem_f.dmem_fault_addrs.add(0xBAD0)
    # Truncated fetch
    mem_f.imem_fault_qwords.add(0x208)
    mem_f.write_imem_bytes(0x206, b"\x00\x00")

    ora_a = Fixed32Oracle()
    ora_a.slots[4] = 0xBAD0
    for pc, exp_fault in [(0x100, FAULT_PARSE_REJECT), (0x104, FAULT_PARSE_REJECT), (0x108, FAULT_PARSE_REJECT), (0x10C, FAULT_MEM_LOAD), (0x206, FAULT_PARSE_TRUNCATED)]:
        ora_a.pc = pc
        before = list(ora_a.slots)
        rec = ora_a.step(mem_f, Fixed32Oracle.MODE_DEFAULT, True)
        assert rec.fault_valid and rec.fault_code == exp_fault, f"Pack A fault mismatch at {hex(pc)}: {rec.fault_code}"
        assert ora_a.slots == before, "Pre-fault state mutated!"

    # Bad mode_key and !exec_perm_ok
    ora_a.pc = 0x100
    assert ora_a.step(mem_f, 0x02, True).fault_code == FAULT_PARSE_REJECT
    assert ora_a.step(mem_f, 0x01, False).fault_code == FAULT_EXEC_PERM

    # 2. Verify Pack B directed + >=220 randomized + fault cases
    s_b = generate_varlen_cisc_suite(seed=seed, rand_target_dynamic=240)
    # Check 16b MASK_MERGE preserved upper 48b in directed commit[1]
    cb1 = s_b["directed"]["commits"][1]
    assert cb1.guest_slots[0] == 0xCAFE_BABE_1234_5679, f"Expected upper 48b preserved, got {hex(cb1.guest_slots[0])}"

    # Verify ModeKey decode separation on identical instruction bytes (0x01 0xC1 = ADD EAX/AX, ECX)
    mem_mk = MemoryModel()
    mem_mk.write_imem_bytes(0x1000, bytes([0x01, enc_cisc_modrm(3, 0, 1)]))
    ob32 = VarlenCiscOracle()
    ob32.slots[0] = 0xAAAA_BBBB_0000_0001
    ob32.slots[1] = 0x0000_0000_0000_0002
    ob32.pc = 0x1000
    r32 = ob32.step(mem_mk, VarlenCiscOracle.MODE_32, True)
    ob16 = VarlenCiscOracle()
    ob16.slots[0] = 0xAAAA_BBBB_0000_0001
    ob16.slots[1] = 0x0000_0000_0000_0002
    ob16.pc = 0x1000
    r16 = ob16.step(mem_mk, VarlenCiscOracle.MODE_16, True)
    assert r32.guest_slots[0] == 0x0000_0000_0000_0003
    assert r16.guest_slots[0] == 0xAAAA_BBBB_0000_0003

    checked_files = check_r01()

    # Exact IEEE-754 oracle self-checks (NaN-boxing, canonical NaNs, flags, RM, subnormals)
    assert eval_fp_op(FP_SUB_FADD, 1, FP_RM_RNE, box_f32(0x3FC0_0000), box_f32(0x4010_0000)) == (box_f32(0x4070_0000), 0)
    assert eval_fp_op(FP_SUB_FADD, 1, FP_RM_RNE, 0x0000_0000_3F80_0000, box_f32(0x3F80_0000)) == (box_f32(CANON_QNAN_F32), 0)
    assert eval_fp_op(FP_SUB_FDIV, 0, FP_RM_RNE, 0x3FF0_0000_0000_0000, 0) == (0x7FF0_0000_0000_0000, FFLAG_DZ)
    assert eval_fp_op(FP_SUB_FSQRT, 0, FP_RM_RNE, 0x4000_0000_0000_0000) == (0x3FF6_A09E_667F_3BCD, FFLAG_NX)
    assert eval_fp_op(FP_SUB_FMADD, 0, FP_RM_RNE, 0, 0x7FF0_0000_0000_0000, CANON_QNAN_F64) == (CANON_QNAN_F64, FFLAG_NV)
    assert eval_fp_op(FP_SUB_FMIN, 0, FP_RM_RNE, 0x8000_0000_0000_0000, 0) == (0x8000_0000_0000_0000, 0)
    assert eval_fp_op(FP_SUB_FMAX, 0, FP_RM_RNE, 0x8000_0000_0000_0000, 0) == (0, 0)
    assert eval_fp_op(FP_SUB_FCMP_LT, 0, FP_RM_RNE, CANON_QNAN_F64, 0x3FF0_0000_0000_0000) == (0, FFLAG_NV)
    assert eval_fp_op(FP_SUB_FCMP_EQ, 0, FP_RM_RNE, CANON_QNAN_F64, 0x3FF0_0000_0000_0000) == (0, 0)
    assert eval_fp_op(FP_SUB_FCLASS, 1, FP_RM_RNE, box_f32(0x0000_0001)) == (1 << 5, 0)  # +subnormal f32
    assert eval_fp_op(FP_SUB_FCLASS, 1, FP_RM_RNE, 0x0000_0001) == (1 << 9, 0)  # unboxed f32 -> qNaN

    # Tininess-after-rounding exact check vs exact subnormal:
    sub_exact, fl_sub_ex = eval_fp_op(FP_SUB_FMUL, 1, FP_RM_RNE, box_f32(0x0080_0000), box_f32(0x3F00_0000))
    assert sub_exact == box_f32(0x0040_0000) and fl_sub_ex == 0
    sub_uf, fl_sub_uf = eval_fp_op(FP_SUB_FMUL, 1, FP_RM_RNE, box_f32(0x0080_0001), box_f32(0x3F00_0000))
    assert fl_sub_uf == (FFLAG_UF | FFLAG_NX)

    # Fault & boundary tests for Pack B (incl. VLD_128 2nd-beat fault rollback)
    mem_fb = MemoryModel()
    mem_fb.write_imem_bytes(0x100, bytes([0xF4]))  # illegal opcode
    mem_fb.write_imem_bytes(0x104, bytes([0x0F, 0x14, enc_cisc_modrm(3, 0, 3)]))  # invalid mod=3 for mem op
    mem_fb.write_imem_bytes(0x108, bytes([0x0F, 0x14, enc_cisc_modrm(1, 1, 3), 8]))  # FLDR.D F1, [RBX+8]
    mem_fb.write_imem_bytes(0x10C, bytes([0x0F, 0x16, enc_cisc_modrm(0, 2, 3)]))  # VLD.128 V2, [RBX]
    mem_fb.dmem[0xBAD0] = 0x1122_3344_5566_7788
    mem_fb.dmem_fault_addrs.add(0xBAD8)
    ob_f = VarlenCiscOracle()
    ob_f.slots[3] = 0xBAD0
    for pc, exp_fault in [
        (0x100, FAULT_PARSE_REJECT),
        (0x104, FAULT_PARSE_REJECT),
        (0x108, FAULT_MEM_LOAD),
        (0x10C, FAULT_MEM_LOAD),
    ]:
        ob_f.pc = pc
        before = list(ob_f.slots)
        before_fp = list(ob_f.fp_slots)
        before_v = list(ob_f.vec_slots)
        rec = ob_f.step(mem_fb, VarlenCiscOracle.MODE_32, True)
        assert rec.fault_valid and rec.fault_code == exp_fault, f"Pack B fault mismatch at {hex(pc)}: {rec.fault_code}"
        assert ob_f.slots == before and ob_f.fp_slots == before_fp and ob_f.vec_slots == before_v

    print(
        f"isa_oracles.py --self-test PASS: r01_files={len(checked_files)}, "
        f"PackA(dir={len(s_a['directed']['commits'])}, rand={len(s_a['randomized']['commits'])}) "
        f"PackB(dir={len(s_b['directed']['commits'])}, rand={len(s_b['randomized']['commits'])})"
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Independent Project Chimera v0.4 / v3.2 ISA Oracles & R01 Checker")
    parser.add_argument("--self-test", action="store_true", help="Run oracle self-test")
    parser.add_argument("--check-r01", action="store_true", help="Verify R01 naming & opcode compliance across Chimera RTL")
    parser.add_argument(
        "--scan-root",
        action="append",
        default=None,
        help="Optional root directory to audit with --check-r01 (may be passed multiple times, e.g., W1.5 Nano worktree)",
    )
    parser.add_argument("--seed", type=int, default=1, help="PRNG seed for randomized corpus")
    args = parser.parse_args()
    if args.check_r01:
        files = check_r01(scan_roots=args.scan_root)
        print(f"R01 CHECK PASS: {len(files)} Chimera RTL files clean")
        if not args.self_test:
            return 0
    if args.self_test:
        return run_self_test(seed=args.seed)
    parser.print_help()
    return 0


if __name__ == "__main__":
    sys.exit(main())
