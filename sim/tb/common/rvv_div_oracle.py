#!/usr/bin/env python3
"""Independent RVV 1.0 integer vector divide/remainder reference oracle.

Generates deterministic directed + randomized test vectors for:
  vdivu.vv / vdivu.vx / vdiv.vv / vdiv.vx / vremu.vv / vremu.vx / vrem.vv / vrem.vx
across SEW={8,16,32,64}, LMUL={mf2,m1,m2,m4}, vm={0,1}, vma={0,1}, vta={0,1},
vstart (0, mid-body, >=vl), vl=0, in-place overlap (vd==vs2, vd==vs1, vd==vs1==vs2),
div-by-zero, and signed INT_MIN / -1 overflow.
"""

from __future__ import annotations

import argparse
import pathlib
import random
import struct
from dataclasses import dataclass
from typing import List, Tuple

VLEN_BITS = 128
VLEN_BYTES = VLEN_BITS // 8

OP_CODES = {
    "vdivu": (0, 0b100000),
    "vdiv":  (1, 0b100001),
    "vremu": (2, 0b100010),
    "vrem":  (3, 0b100011),
}

LMUL_SPECS = {
    # name: (vlmul_enc, num, den, regs)
    "mf2": (7, 1, 2, 1),
    "m1":  (0, 1, 1, 1),
    "m2":  (1, 2, 1, 2),
    "m4":  (2, 4, 1, 4),
}


def rvv_div_elem(op: str, sew: int, a_raw: int, b_raw: int) -> int:
    """Exact RVV 1.0 element-wise integer divide/remainder (truncation toward zero)."""
    mask = (1 << sew) - 1
    sign_bit = 1 << (sew - 1)
    a_u = a_raw & mask
    b_u = b_raw & mask

    if op in ("vdivu", "vremu"):
        if b_u == 0:
            return mask if op == "vdivu" else a_u
        q = a_u // b_u
        r = a_u - q * b_u
        return (q if op == "vdivu" else r) & mask

    # Signed operations (vdiv / vrem)
    a_s = a_u - (1 << sew) if (a_u & sign_bit) else a_u
    b_s = b_u - (1 << sew) if (b_u & sign_bit) else b_u
    int_min = -(1 << (sew - 1))

    if b_s == 0:
        return mask if op == "vdiv" else a_u
    if a_s == int_min and b_s == -1:
        return sign_bit if op == "vdiv" else 0

    q_mag = abs(a_s) // abs(b_s)
    r_mag = abs(a_s) - q_mag * abs(b_s)
    q_s = -q_mag if ((a_s < 0) ^ (b_s < 0)) else q_mag
    r_s = -r_mag if (a_s < 0) else r_mag
    assert q_s * b_s + r_s == a_s, f"invariant failed: {a_s} / {b_s}"
    assert abs(r_s) < abs(b_s), f"remainder bound failed: {a_s} % {b_s}"
    return (q_s if op == "vdiv" else r_s) & mask


def _read_elem(buf: bytes, idx: int, sew: int) -> int:
    nbytes = sew // 8
    off = idx * nbytes
    return int.from_bytes(buf[off : off + nbytes], "little", signed=False)


def _write_elem(buf: bytearray, idx: int, sew: int, val: int) -> None:
    nbytes = sew // 8
    off = idx * nbytes
    buf[off : off + nbytes] = (val & ((1 << sew) - 1)).to_bytes(nbytes, "little", signed=False)


def rvv_div_vector(
    *,
    op: str,
    form: str,
    sew: int,
    lmul_name: str,
    vl: int,
    vstart: int,
    vm: int,
    vma: int,
    vta: int,
    vs2_bytes: bytes,
    vs1_bytes: bytes,
    scalar_val: int,
    vd_init_bytes: bytes,
    v0_bytes: bytes,
) -> bytes:
    """Exact RVV 1.0 vector-register group oracle for vdivu/vdiv/vremu/vrem."""
    _, num, den, regs = LMUL_SPECS[lmul_name]
    vlmax = (VLEN_BITS * num) // (sew * den)
    assert len(vd_init_bytes) == regs * VLEN_BYTES
    assert len(vs2_bytes) == regs * VLEN_BYTES
    assert len(vs1_bytes) == regs * VLEN_BYTES
    assert 0 <= vl <= vlmax

    out = bytearray(vd_init_bytes)
    if vl == 0 or vstart >= vl:
        # RVV 1.0 §3.7 / §5.4: no destination elements modified at all.
        return bytes(out)

    all_ones = (1 << sew) - 1
    for i in range(vstart, vl):
        active = True if vm == 1 else bool((v0_bytes[i >> 3] >> (i & 7)) & 1)
        if active:
            a = _read_elem(vs2_bytes, i, sew)
            b = _read_elem(vs1_bytes, i, sew) if form == "vv" else scalar_val
            _write_elem(out, i, sew, rvv_div_elem(op, sew, a, b))
        elif vma == 1:
            _write_elem(out, i, sew, all_ones)

    if vta == 1:
        for i in range(vl, vlmax):
            _write_elem(out, i, sew, all_ones)

    return bytes(out)


@dataclass
class DivTestCase:
    name: str
    op: str
    form: str       # "vv" or "vx"
    sew: int        # 8, 16, 32, 64
    lmul_name: str  # "mf2", "m1", "m2", "m4"
    vl: int
    vstart: int
    vm: int         # 1=unmasked, 0=masked (v0.t)
    vma: int
    vta: int
    alias_mode: int # 0=vd=v8,vs2=v4,vs1=v12; 1=vd==vs2(v4); 2=vd==vs1(v12); 3=vd==vs1==vs2(v4)
    vs2_bytes: bytes
    vs1_bytes: bytes
    scalar_val: int
    vd_init_bytes: bytes
    v0_bytes: bytes
    expected_bytes: bytes


def _edge_pairs(sew: int) -> List[Tuple[int, int]]:
    mask = (1 << sew) - 1
    int_min = 1 << (sew - 1)
    int_max = int_min - 1
    neg1 = mask
    neg2 = (-2) & mask
    neg3 = (-3) & mask
    neg7 = (-7) & mask
    return [
        (0, 0),
        (1, 0),
        (int_min, 0),
        (mask, 0),
        (int_min, neg1),
        (int_min, 1),
        (int_min, 2),
        (int_min, neg2),
        (int_min, int_min),
        (int_max, neg1),
        (int_max, 2),
        (neg7, 3),
        (7, neg3),
        (neg7, neg3),
        (mask, 1),
        (mask, mask),
        (mask, (mask - 1) & mask),
        (0, 1),
        (1, int_min),
        (neg1, 2),
        (42, 7),
        (100, 9),
        (0x55 & mask, 0x13 & mask),
        ((0xCAFEBABE_DEADBEEF & mask), (0x00010003_00000007 & mask) | 1),
    ]


def _pack_elems(vals: List[int], sew: int, nregs: int) -> bytes:
    buf = bytearray(nregs * VLEN_BYTES)
    total = (nregs * VLEN_BITS) // sew
    for i in range(total):
        _write_elem(buf, i, sew, vals[i % len(vals)])
    return bytes(buf)


def build_suite() -> List[DivTestCase]:
    rng = random.Random(0x20261205)
    cases: List[DivTestCase] = []

    def add_case(
        name: str,
        op: str,
        form: str,
        sew: int,
        lmul_name: str,
        vl: int,
        vstart: int,
        vm: int,
        vma: int,
        vta: int,
        vs2_elems: List[int],
        vs1_elems: List[int],
        scalar_val: int,
        v0_mask: int = 0xA55A_5AA5_3C3C_C3C3,
        alias_mode: int = 0,
    ) -> None:
        _, _, _, nregs = LMUL_SPECS[lmul_name]
        vs2_b = _pack_elems(vs2_elems, sew, nregs)
        vs1_b = _pack_elems(vs1_elems, sew, nregs)
        # Sentinel pattern in destination to catch accidental writes to prestart/inactive/tail
        vd_init_b = bytes(((0xA0 + ((i * 7 + 3) & 0x3F)) for i in range(nregs * VLEN_BYTES)))
        v0_b = v0_mask.to_bytes(16, "little", signed=False)
        if alias_mode == 1:
            vd_init_b = vs2_b
        elif alias_mode == 2:
            vd_init_b = vs1_b
        elif alias_mode == 3:
            vs1_b = vs2_b
            vd_init_b = vs2_b
        exp_b = rvv_div_vector(
            op=op,
            form=form,
            sew=sew,
            lmul_name=lmul_name,
            vl=vl,
            vstart=vstart,
            vm=vm,
            vma=vma,
            vta=vta,
            vs2_bytes=vs2_b,
            vs1_bytes=vs1_b,
            scalar_val=scalar_val,
            vd_init_bytes=vd_init_b,
            v0_bytes=v0_b,
        )
        cases.append(
            DivTestCase(
                name=name,
                op=op,
                form=form,
                sew=sew,
                lmul_name=lmul_name,
                vl=vl,
                vstart=vstart,
                vm=vm,
                vma=vma,
                vta=vta,
                alias_mode=alias_mode,
                vs2_bytes=vs2_b,
                vs1_bytes=vs1_b,
                scalar_val=scalar_val,
                vd_init_bytes=vd_init_b,
                v0_bytes=v0_b,
                expected_bytes=exp_b,
            )
        )

    # 1. Exhaustive SEW={8,16,32,64} x op={vdivu,vdiv,vremu,vrem} x .vv with directed edge pairs (LMUL=m2 for >=4..32 elems)
    for sew in (8, 16, 32, 64):
        pairs = _edge_pairs(sew)
        lmul = "m4" if sew == 64 else ("m2" if sew >= 16 else "m2")
        _, num, den, _ = LMUL_SPECS[lmul]
        vlmax = (VLEN_BITS * num) // (sew * den)
        a_list = [p[0] for p in pairs]
        b_list = [p[1] for p in pairs]
        for op in ("vdivu", "vdiv", "vremu", "vrem"):
            add_case(
                f"edge_{op}_vv_e{sew}_{lmul}",
                op, "vv", sew, lmul, vlmax, 0, 1, 0, 0, a_list, b_list, 0,
            )
        # Also test SEW=64 explicit INT_MIN/-1 & div-by-0 & mixed signs on a second m4 batch
        if sew == 64:
            a2 = [p[0] for p in pairs[8:16]]
            b2 = [p[1] for p in pairs[8:16]]
            for op in ("vdivu", "vdiv", "vremu", "vrem"):
                add_case(
                    f"edge2_{op}_vv_e64_m4",
                    op, "vv", 64, "m4", 8, 0, 1, 0, 0, a2, b2, 0,
                )

    # 2. All 4 ops x .vx across SEW={8,16,32,64}, including divisor=0, divisor=-1 (INT_MIN overflow), and upper-bit truncation!
    for sew in (8, 16, 32, 64):
        pairs = _edge_pairs(sew)
        a_list = [p[0] for p in pairs]
        vlmax = VLEN_BITS // sew
        # Non-zero scalar with dirty upper bits above SEW to verify proper truncation
        dirty_scalar = (0xDEAD_BEEF_CAFE_0000 | ((-3) & ((1 << sew) - 1))) & MASK64
        zero_dirty_scalar = (0xDEAD_BEEF_CAFE_0000 & ~((1 << sew) - 1)) & MASK64
        neg1_scalar = 0xFFFF_FFFF_FFFF_FFFF
        for op in ("vdivu", "vdiv", "vremu", "vrem"):
            add_case(f"vx_neg3_{op}_e{sew}_m1", op, "vx", sew, "m1", vlmax, 0, 1, 0, 0, a_list, [1], dirty_scalar)
        # Div-by-zero via .vx (with non-zero upper bits for SEW < 64!)
        add_case(f"vx_div0_vdivu_e{sew}_m1", "vdivu", "vx", sew, "m1", vlmax, 0, 1, 0, 0, a_list, [1], zero_dirty_scalar)
        add_case(f"vx_div0_vrem_e{sew}_m1",  "vrem",  "vx", sew, "m1", vlmax, 0, 1, 0, 0, a_list, [1], zero_dirty_scalar)
        # Signed overflow INT_MIN / -1 via .vx
        add_case(f"vx_ovf_vdiv_e{sew}_m1",   "vdiv",  "vx", sew, "m1", vlmax, 0, 1, 0, 0, a_list, [1], neg1_scalar)
        add_case(f"vx_ovf_vrem_e{sew}_m1",   "vrem",  "vx", sew, "m1", vlmax, 0, 1, 0, 0, a_list, [1], neg1_scalar)

    # 3. Masking (vm=0): both vma=0 (undisturbed) and vma=1 (agnostic) across SEW=8/16/32/64
    for sew in (8, 16, 32, 64):
        vlmax = (VLEN_BITS * 2) // sew
        a_r = [rng.getrandbits(sew) for _ in range(vlmax)]
        b_r = [rng.getrandbits(sew) if (i % 5 != 0) else 0 for i in range(vlmax)]
        add_case(f"mask_vma0_vdiv_vv_e{sew}_m2",  "vdiv",  "vv", sew, "m2", vlmax - 1, 0, 0, 0, 0, a_r, b_r, 0, v0_mask=0x5A3C_A5C3)
        add_case(f"mask_vma1_vremu_vv_e{sew}_m2", "vremu", "vv", sew, "m2", vlmax - 1, 0, 0, 1, 1, a_r, b_r, 0, v0_mask=0x33CC_55AA)

    # 4. Tail policy (vta=0 undisturbed vs vta=1 agnostic) + fractional LMUL=mf2
    for sew in (8, 16, 32):
        vlmax_mf2 = VLEN_BITS // (sew * 2)
        vl_part = max(1, vlmax_mf2 - 1)
        a_r = [rng.getrandbits(sew) for _ in range(vlmax_mf2)]
        b_r = [rng.getrandbits(sew) | 1 for _ in range(vlmax_mf2)]
        add_case(f"mf2_vta0_vdivu_vv_e{sew}", "vdivu", "vv", sew, "mf2", vl_part, 0, 1, 0, 0, a_r, b_r, 0)
        add_case(f"mf2_vta1_vrem_vx_e{sew}",  "vrem",  "vx", sew, "mf2", vl_part, 0, 1, 0, 1, a_r, b_r, 0xFFFF_FFFF_FFFF_FFF9)

    # 5. Non-zero vstart (mid-body AND vstart >= vl no-op) + vl == 0 no-op!
    a32 = [0x80000000, 100, 0xFFFFFFF9, 77, 123456, 0xFFFFFFFF, 999, 0]
    b32 = [0xFFFFFFFF, 0, 3, 7, 11, 2, 0, 5]
    add_case("vstart_mid_vdiv_vv_e32_m2",  "vdiv",  "vv", 32, "m2", 7, 3, 1, 0, 1, a32, b32, 0)
    add_case("vstart_mid_mask_vrem_e32_m2","vrem",  "vv", 32, "m2", 7, 2, 0, 0, 0, a32, b32, 0, v0_mask=0x55)
    add_case("vstart_ge_vl_noop_e32_m1",   "vdivu", "vv", 32, "m1", 3, 3, 1, 1, 1, a32[:4], [0, 0, 0, 0], 0)
    add_case("vl0_noop_vdiv_e32_m1",       "vdiv",  "vv", 32, "m1", 0, 0, 1, 1, 1, a32[:4], [0, 0, 0, 0], 0)

    # 6. In-place register overlap (vd == vs2, vd == vs1, vd == vs1 == vs2)
    add_case("alias_vd_vs2_vdiv_e32_m2",     "vdiv",  "vv", 32, "m2", 8, 0, 1, 0, 0, a32, b32, 0, alias_mode=1)
    add_case("alias_vd_vs1_vremu_e32_m2",    "vremu", "vv", 32, "m2", 8, 0, 1, 0, 0, a32, b32, 0, alias_mode=2)
    add_case("alias_vd_both_vdivu_e16_m1",   "vdivu", "vv", 16, "m1", 8, 0, 1, 0, 0, [0, 1, 7, 0x8000, 0xFFFF, 42, 0x1234, 0x9999], [1], 0, alias_mode=3)

    # 7. Randomized stress across SEW={8,16,32,64}
    for idx in range(8):
        sew = (8, 16, 32, 64)[idx % 4]
        op = ("vdivu", "vdiv", "vremu", "vrem")[idx % 4]
        form = "vv" if (idx < 4) else "vx"
        lmul = "m2"
        vlmax = (VLEN_BITS * 2) // sew
        a_r = [rng.getrandbits(sew) for _ in range(vlmax)]
        b_r = [0 if (rng.randrange(8) == 0) else rng.getrandbits(sew) for _ in range(vlmax)]
        sc = rng.getrandbits(64)
        add_case(f"rand_{idx}_{op}_{form}_e{sew}_m2", op, form, sew, lmul, vlmax, 0, 1, 0, 0, a_r, b_r, sc)

    return cases


def emit_cpp_header(cases: List[DivTestCase], out_path: pathlib.Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    lines = [
        "// GENERATED BY sim/tb/common/rvv_div_oracle.py -- independent RVV 1.0 oracle vectors.",
        "#ifndef RVV_DIV_VECTORS_H_",
        "#define RVV_DIV_VECTORS_H_",
        "",
        "#include <cstdint>",
        "#include <cstddef>",
        "",
        "struct RvvDivCase {",
        "  const char* name;",
        "  uint8_t  funct6;",
        "  uint8_t  is_vx;",
        "  uint8_t  sew_enc;    // 0=8b, 1=16b, 2=32b, 3=64b",
        "  uint8_t  lmul_enc;   // raw vtype[2:0]",
        "  uint8_t  nregs;      // 1, 2, or 4",
        "  uint8_t  vl;",
        "  uint8_t  vstart;",
        "  uint8_t  vm;         // 1=unmasked, 0=masked",
        "  uint8_t  vma;",
        "  uint8_t  vta;",
        "  uint8_t  alias_mode; // 0=disjoint, 1=vd==vs2, 2=vd==vs1, 3=vd==vs1==vs2",
        "  uint64_t scalar_val;",
        "  uint8_t  v0[16];",
        "  uint8_t  vs2[64];",
        "  uint8_t  vs1[64];",
        "  uint8_t  vd_init[64];",
        "  uint8_t  expected[64];",
        "};",
        "",
        "static const RvvDivCase kRvvDivCases[] = {",
    ]

    sew_to_enc = {8: 0, 16: 1, 32: 2, 64: 3}

    def fmt_arr(b: bytes, width: int) -> str:
        padded = b + bytes(width - len(b))
        return "{" + ",".join(f"0x{x:02x}" for x in padded) + "}"

    for c in cases:
        _, f6 = OP_CODES[c.op]
        lmul_enc, _, _, nregs = LMUL_SPECS[c.lmul_name]
        lines.append(
            f'  {{"{c.name}", 0x{f6:02x}u, {1 if c.form == "vx" else 0}u, '
            f"{sew_to_enc[c.sew]}u, {lmul_enc}u, {nregs}u, {c.vl}u, {c.vstart}u, "
            f"{c.vm}u, {c.vma}u, {c.vta}u, {c.alias_mode}u, 0x{c.scalar_val:016x}ULL,"
        )
        lines.append(f"   {fmt_arr(c.v0_bytes, 16)},")
        lines.append(f"   {fmt_arr(c.vs2_bytes, 64)},")
        lines.append(f"   {fmt_arr(c.vs1_bytes, 64)},")
        lines.append(f"   {fmt_arr(c.vd_init_bytes, 64)},")
        lines.append(f"   {fmt_arr(c.expected_bytes, 64)}}},")

    lines.append("};")
    lines.append("static constexpr size_t kNumRvvDivCases = sizeof(kRvvDivCases) / sizeof(kRvvDivCases[0]);")
    lines.append("#endif  // RVV_DIV_VECTORS_H_")
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--emit-header", required=True, help="Output C++ header path")
    args = ap.parse_args()
    cases = build_suite()
    out_path = pathlib.Path(args.emit_header)
    emit_cpp_header(cases, out_path)
    print(f"Generated {len(cases)} RVV 1.0 div/rem oracle test vectors -> {out_path}")
    return 0


MASK64 = (1 << 64) - 1

if __name__ == "__main__":
    raise SystemExit(main())
