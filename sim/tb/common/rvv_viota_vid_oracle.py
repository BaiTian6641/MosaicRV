#!/usr/bin/env python3
"""Independent RVV 1.0 viota.m and vid.v reference oracle.

Generates deterministic directed + exhaustive SEW x LMUL + boundary + randomized
test vectors and mandatory illegal-instruction trap vectors for:
  - viota.m vd, vs2, vm  (OPMVV, funct6=010100, rs1=10000)
  - vid.v   vd, vm       (OPMVV, funct6=010100, rs1=10001, vs2=00000)

Covers:
  - Astra's dual-check example (vs2 all-1s, v0 enables {0,2,3} -> viota.m
    yields {0,1,2} while vid.v yields {0,2,3} at indices {0,2,3}) across all SEW
  - All 22 legal (SEW, LMUL) combinations for VLEN=128, ELEN=64:
    SEW in {8,16,32,64} x LMUL in {mf8,mf4,mf2,m1,m2,m4,m8} where SEW <= LMUL*ELEN
  - vl in {0, 1, mid, VLMAX} (up to VLMAX=128 at e8, m8)
  - vma in {0,1}, vta in {0,1} (strict undisturbed vs spec-allowed agnostic)
  - Register-group boundaries up to v31 (including vd=v0 unmasked, vs2=v0,
    adjacent single-reg mask vs2 below/above multi-reg vd group)
  - vid.v vstart resume (mid-body, vstart==vl, vstart>vl) + vstart clear on commit
  - Mandatory illegal-instruction traps: viota.m vstart!=0 (vl>0 and vl==0),
    viota.m vd overlapping vs2 (mf2/m1/m2/m4/m8), masked vd overlapping v0,
    unaligned vd for LMUL>1, vid.v vs2!=0 (vl>0 and vl==0), and vill=1.
"""

from __future__ import annotations

import argparse
import pathlib
import random
from dataclasses import dataclass
from typing import List, Tuple

VLEN_BITS = 128
VLEN_BYTES = VLEN_BITS // 8
ELEN_BITS = 64

# (vlmul_enc, num, den, nregs)
LMUL_SPECS = {
    "mf8": (5, 1, 8, 1),
    "mf4": (6, 1, 4, 1),
    "mf2": (7, 1, 2, 1),
    "m1":  (0, 1, 1, 1),
    "m2":  (1, 2, 1, 2),
    "m4":  (2, 4, 1, 4),
    "m8":  (3, 8, 1, 8),
}

SEW_TO_ENC = {8: 0, 16: 1, 32: 2, 64: 3}


def is_legal_sew_lmul(sew: int, lmul_name: str) -> bool:
    _, num, den, _ = LMUL_SPECS[lmul_name]
    # RVV 1.0 §3.4.2: LMUL >= SEW / ELEN  <=>  num * ELEN >= sew * den
    return (num * ELEN_BITS) >= (sew * den)


def vlmax_of(sew: int, lmul_name: str) -> int:
    _, num, den, _ = LMUL_SPECS[lmul_name]
    return (VLEN_BITS * num) // (sew * den)


def _write_elem(buf: bytearray, idx: int, sew: int, val: int) -> None:
    nbytes = sew // 8
    off = idx * nbytes
    buf[off : off + nbytes] = (val & ((1 << sew) - 1)).to_bytes(nbytes, "little", signed=False)


def _mark_elem(buf: bytearray, idx: int, sew: int, flag: int) -> None:
    nbytes = sew // 8
    off = idx * nbytes
    for k in range(nbytes):
        buf[off + k] = flag


def rvv_viota_vid_oracle(
    *,
    is_vid: bool,
    sew: int,
    lmul_name: str,
    vl: int,
    vstart: int,
    vm: int,
    vma: int,
    vta: int,
    vs2_mask_bytes: bytes,
    v0_mask_bytes: bytes,
    vd_init_bytes: bytes,
) -> Tuple[bytes, bytes]:
    """Exact RVV 1.0 oracle returning (expected_bytes, agnostic_byte_mask).

    For bytes with agnostic_byte_mask[b] == 0: DUT byte MUST strictly equal expected_bytes[b].
    For bytes with agnostic_byte_mask[b] == 1: element is RVV 1.0 agnostic, so DUT element
    MUST equal EITHER the original vd_init element OR all-ones ((1 << sew) - 1).
    """
    _, _, _, nregs = LMUL_SPECS[lmul_name]
    vlmax = vlmax_of(sew, lmul_name)
    total_elems = (nregs * VLEN_BITS) // sew
    assert len(vd_init_bytes) == nregs * VLEN_BYTES
    assert len(vs2_mask_bytes) == VLEN_BYTES
    assert len(v0_mask_bytes) == VLEN_BYTES
    assert 0 <= vl <= vlmax

    out = bytearray(vd_init_bytes)
    agn = bytearray(nregs * VLEN_BYTES)

    if vl == 0 or vstart >= vl:
        # RVV 1.0 §3.7 / §5.4: when vl == 0 or vstart >= vl, NO destination
        # elements (not even tail elements under vta=1) may be modified.
        return bytes(out), bytes(agn)

    if not is_vid:
        assert vstart == 0, "viota.m requires vstart == 0"

    all_ones = (1 << sew) - 1
    prefix_sum = 0
    for i in range(vstart, vl):
        active = True if vm == 1 else bool((v0_mask_bytes[i >> 3] >> (i & 7)) & 1)
        if active:
            if is_vid:
                _write_elem(out, i, sew, i & all_ones)
            else:
                _write_elem(out, i, sew, prefix_sum & all_ones)
                src_bit = (vs2_mask_bytes[i >> 3] >> (i & 7)) & 1
                prefix_sum += src_bit
            _mark_elem(agn, i, sew, 0)
        else:
            if vma == 1:
                _write_elem(out, i, sew, all_ones)
                _mark_elem(agn, i, sew, 1)
            else:
                # Undisturbed: exact old bytes
                _mark_elem(agn, i, sew, 0)

    # Tail elements: vl .. total_elems - 1 (for fractional LMUL, vlmax .. total_elems - 1
    # are also tail elements per RVV 1.0 §3.4.3).
    for i in range(vl, total_elems):
        if vta == 1:
            if i < vlmax:
                _write_elem(out, i, sew, all_ones)
            # Mark all tail elements agnostic (DUT may write all-1s or preserve old)
            _mark_elem(agn, i, sew, 1)
        else:
            _mark_elem(agn, i, sew, 0)

    return bytes(out), bytes(agn)


@dataclass
class ViotaVidCase:
    name: str
    is_vid: int
    sew: int
    lmul_name: str
    vd: int
    vs2: int
    vl: int
    vstart: int
    vm: int
    vma: int
    vta: int
    v0_bytes: bytes
    vs2_bytes: bytes
    vd_init_bytes: bytes
    expected_bytes: bytes
    agnostic_bytes: bytes


@dataclass
class ViotaVidTrapCase:
    name: str
    is_vid: int
    sew_enc: int
    lmul_enc: int
    vd: int
    vs2: int
    vl: int
    vstart: int
    vm: int
    nregs_check: int
    force_vill: int


def _mask_bytes(val: int) -> bytes:
    return (val & ((1 << 128) - 1)).to_bytes(16, "little", signed=False)


def _sentinel(nregs: int, salt: int) -> bytes:
    return bytes(((0x50 + ((i * 13 + salt * 7 + 5) & 0x7F)) & 0xFF) for i in range(nregs * VLEN_BYTES))


def build_functional_suite() -> List[ViotaVidCase]:
    rng = random.Random(0x20261205)
    cases: List[ViotaVidCase] = []
    salt_ctr = 0

    def add_case(
        name: str,
        is_vid: bool,
        sew: int,
        lmul_name: str,
        vd: int,
        vs2: int,
        vl: int,
        vstart: int,
        vm: int,
        vma: int,
        vta: int,
        v0_val: int,
        vs2_val: int,
    ) -> None:
        nonlocal salt_ctr
        salt_ctr += 1
        _, _, _, nregs = LMUL_SPECS[lmul_name]
        assert is_legal_sew_lmul(sew, lmul_name), f"illegal {sew}/{lmul_name}"
        assert (vd % nregs) == 0, f"unaligned vd={vd} for nregs={nregs}"
        if vm == 0:
            assert vd != 0, "masked vd overlaps v0"
        if not is_vid:
            assert not (vd <= vs2 < vd + nregs), f"viota vd=[{vd},{vd+nregs}) overlaps vs2={vs2}"
        else:
            assert vs2 == 0, f"vid vs2={vs2} != 0"

        v0_b = _mask_bytes(v0_val)
        vs2_b = _mask_bytes(v0_val if (not is_vid and vs2 == 0) else vs2_val)
        vd_init_b = _sentinel(nregs, salt_ctr)
        exp_b, agn_b = rvv_viota_vid_oracle(
            is_vid=is_vid,
            sew=sew,
            lmul_name=lmul_name,
            vl=vl,
            vstart=vstart,
            vm=vm,
            vma=vma,
            vta=vta,
            vs2_mask_bytes=vs2_b,
            v0_mask_bytes=v0_b,
            vd_init_bytes=vd_init_b,
        )
        cases.append(
            ViotaVidCase(
                name=name,
                is_vid=1 if is_vid else 0,
                sew=sew,
                lmul_name=lmul_name,
                vd=vd,
                vs2=vs2,
                vl=vl,
                vstart=vstart,
                vm=vm,
                vma=vma,
                vta=vta,
                v0_bytes=v0_b,
                vs2_bytes=vs2_b,
                vd_init_bytes=vd_init_b,
                expected_bytes=exp_b,
                agnostic_bytes=agn_b,
            )
        )

    all_ones_128 = (1 << 128) - 1

    # 1. Astra's Dual-Check Example (MANDATORY):
    #    vs2 all-1s, execution mask v0 enables {0, 2, 3} (0x0D) ->
    #    viota.m yields {0, 1, 2} at {0, 2, 3}, vid.v yields {0, 2, 3} at {0, 2, 3}!
    #    Tested across ALL SEW={8,16,32,64} and vma={0,1}, vta={0,1}!
    for sew in (8, 16, 32, 64):
        lmul = "m2" if sew == 64 else "m1"  # ensure VLMAX >= 4 even for SEW=64
        for vma, vta in ((0, 0), (1, 0), (0, 1), (1, 1)):
            add_case(
                f"astra_dual_viota_e{sew}_{lmul}_ma{vma}_ta{vta}",
                False, sew, lmul, 8, 4, 4, 0, 0, vma, vta, 0x0D, all_ones_128,
            )
            add_case(
                f"astra_dual_vid_e{sew}_{lmul}_ma{vma}_ta{vta}",
                True, sew, lmul, 8, 0, 4, 0, 0, vma, vta, 0x0D, 0,
            )

    # 2. Exhaustive 22/22 legal (SEW, LMUL) combinations for BOTH viota.m and vid.v!
    #    Tests VLMAX (including e8, m8 -> VLMAX=128!), vl=1, and mid-vl with both
    #    unmasked (vm=1) and masked (vm=0).
    all_lmuls = ("mf8", "mf4", "mf2", "m1", "m2", "m4", "m8")
    for sew in (8, 16, 32, 64):
        for lmul in all_lmuls:
            if not is_legal_sew_lmul(sew, lmul):
                continue
            vmx = vlmax_of(sew, lmul)
            vd = 16 if lmul == "m8" else 8
            vs2 = 4  # disjoint from both v8..v15 and v16..v23
            m_vs2 = rng.getrandbits(128) | 0x5  # ensure active bits present
            m_v0 = rng.getrandbits(128) | 0xD
            # Unmasked at full VLMAX
            add_case(
                f"mat_viota_um_e{sew}_{lmul}_vlmax",
                False, sew, lmul, vd, vs2, vmx, 0, 1, 0, 0, m_v0, m_vs2,
            )
            add_case(
                f"mat_vid_um_e{sew}_{lmul}_vlmax",
                True, sew, lmul, vd, 0, vmx, 0, 1, 0, 0, m_v0, 0,
            )
            # Masked at partial vl (max(1, vmx - 1)) with vma=0/1 & vta=0/1
            vl_p = max(1, vmx - 1)
            add_case(
                f"mat_viota_mk_e{sew}_{lmul}_vl{vl_p}_tu_mu",
                False, sew, lmul, vd, vs2, vl_p, 0, 0, 0, 0, m_v0, m_vs2,
            )
            add_case(
                f"mat_vid_mk_e{sew}_{lmul}_vl{vl_p}_ta_ma",
                True, sew, lmul, vd, 0, vl_p, 0, 0, 1, 1, m_v0, 0,
            )

    # 3. vl = 0 and vl = 1 edge cases across SEW={8,16,32,64} (with vta=1, vma=1!)
    for sew in (8, 16, 32, 64):
        add_case(f"vl0_viota_e{sew}_m1", False, sew, "m1", 8, 4, 0, 0, 0, 1, 1, all_ones_128, all_ones_128)
        add_case(f"vl0_vid_e{sew}_m1",   True,  sew, "m1", 8, 0, 0, 0, 0, 1, 1, all_ones_128, 0)
        add_case(f"vl1_viota_e{sew}_m1_b1", False, sew, "m1", 8, 4, 1, 0, 1, 0, 1, 0xFF, 0x01)
        add_case(f"vl1_viota_e{sew}_m1_m0", False, sew, "m1", 8, 4, 1, 0, 0, 0, 0, 0x00, 0xFF)
        add_case(f"vl1_vid_e{sew}_m1_um",   True,  sew, "m1", 8, 0, 1, 0, 1, 0, 1, 0xFF, 0)

    # 4. viota.m mask pattern & register-group boundary cases (up to v31!)
    #    - vs2 all zeros
    add_case("viota_vs2_allzero_e16_m2", False, 16, "m2", 8, 4, 16, 0, 1, 0, 0, all_ones_128, 0)
    #    - vs2 all ones (unmasked -> matches 0..127 across 8 registers v24..v31!)
    add_case("viota_vs2_allones_e8_m8_v24_v23", False, 8, "m8", 24, 23, 128, 0, 1, 0, 0, all_ones_128, all_ones_128)
    #    - vs2 has 1-bits ONLY at masked-off positions (v0 & vs2 == 0) -> every active elem MUST be 0!
    add_case("viota_vs2_only_masked_off_e8_m2", False, 8, "m2", 8, 4, 24, 0, 0, 0, 1, 0x5555_5555, 0xAAAA_AAAA)
    #    - vs2 bit 126 & bit 127 only at e8, m8 (high-bit boundary)
    add_case("viota_highbits_e8_m8", False, 8, "m8", 16, 15, 128, 0, 1, 0, 0, all_ones_128, (1 << 126) | (1 << 127) | (1 << 63))
    #    - vd = v0 unmasked (legal!)
    add_case("viota_vd_v0_unmasked_e32_m1", False, 32, "m1", 0, 5, 4, 0, 1, 0, 0, 0, 0x0B)
    add_case("vid_vd_v0_unmasked_e32_m2",   True,  32, "m2", 0, 0, 7, 0, 1, 0, 1, 0, 0)
    #    - vs2 == v0 AND vm == 0 (masked with v0 as both mask and source!)
    add_case("viota_vs2_eq_v0_masked_e16_m2", False, 16, "m2", 8, 0, 13, 0, 0, 0, 0, 0x1A5B, 0x1A5B)
    #    - adjacent single-reg mask vs2 below/above m2 group vd={v2,v3}
    add_case("viota_adj_below_m2_vd2_vs2_1", False, 32, "m2", 2, 1, 8, 0, 1, 0, 0, 0, 0xD5)
    add_case("viota_adj_above_m2_vd2_vs2_4", False, 32, "m2", 2, 4, 8, 0, 1, 0, 0, 0, 0x6B)
    #    - upper VRF boundary v24..v31 for vid.v
    add_case("vid_upper_v24_e8_m8_vl128", True, 8, "m8", 24, 0, 128, 0, 1, 0, 0, 0, 0)

    # 5. vid.v vstart resume cases (mid-body, masked/unmasked, vta/vma, vstart>=vl no-op!)
    add_case("vid_vstart_mid_e8_m1_um",   True,  8, "m1",  8, 0, 12, 5, 1, 0, 0, 0, 0)
    add_case("vid_vstart_mid_e16_m2_mk",  True, 16, "m2",  8, 0, 14, 4, 0, 0, 1, 0x35A9, 0)
    add_case("vid_vstart_mid_e32_m4_mk",  True, 32, "m4",  8, 0, 13, 6, 0, 1, 0, 0x1D6E, 0)
    add_case("vid_vstart_mid_e64_m8_um",  True, 64, "m8", 16, 0, 15, 7, 1, 0, 1, 0, 0)
    add_case("vid_vstart_eq_vl_noop",     True, 32, "m2",  8, 0,  5, 5, 1, 1, 1, 0xFF, 0)
    add_case("vid_vstart_gt_vl_noop",     True, 16, "m1",  8, 0,  3, 6, 0, 1, 1, 0xFF, 0)
    add_case("vid_vstart_last_elem_e8_m8",True,  8, "m8", 16, 0,128,127,1, 0, 0, 0, 0)

    return cases


def build_trap_suite() -> List[ViotaVidTrapCase]:
    """All 16 mandatory RVV 1.0 illegal-instruction trap cases for viota.m / vid.v."""
    return [
        # (T1-T2) viota.m with non-zero vstart MUST trap (both vl>0 and vl==0!)
        ViotaVidTrapCase("trap_viota_vstart_nz_vl4",      0, 2, 0,  8,  4, 4, 1, 1, 1, 0),
        ViotaVidTrapCase("trap_viota_vstart_nz_vl0",      0, 2, 0,  8,  4, 0, 3, 1, 1, 0),
        # (T3-T7) viota.m vd register group overlaps vs2 across mf2/m1/m2/m4/m8
        ViotaVidTrapCase("trap_viota_overlap_vs2_m1",     0, 2, 0,  4,  4, 4, 0, 1, 1, 0),
        ViotaVidTrapCase("trap_viota_overlap_vs2_m2_hi",  0, 2, 1,  4,  5, 8, 0, 1, 2, 0),
        ViotaVidTrapCase("trap_viota_overlap_vs2_m4_mid", 0, 1, 2,  8, 10, 16, 0, 1, 4, 0),
        ViotaVidTrapCase("trap_viota_overlap_vs2_m8_hi",  0, 0, 3, 16, 23, 32, 0, 1, 8, 0),
        ViotaVidTrapCase("trap_viota_overlap_vs2_mf2",    0, 1, 7,  3,  3, 4, 0, 1, 1, 0),
        # (T8-T9) viota.m masked (vm=0) vd overlaps v0 (m1 and m2)
        ViotaVidTrapCase("trap_viota_masked_vd_v0_m1",    0, 2, 0,  0,  4, 4, 0, 0, 1, 0),
        ViotaVidTrapCase("trap_viota_masked_vd_v0_m2",    0, 2, 1,  0,  4, 8, 0, 0, 2, 0),
        # (T10) viota.m unaligned vd for LMUL=m2
        ViotaVidTrapCase("trap_viota_unaligned_vd_m2",    0, 2, 1,  3,  6, 4, 0, 1, 2, 0),
        # (T11-T12) vid.v non-zero vs2 MUST trap (both vl>0 and vl==0!)
        ViotaVidTrapCase("trap_vid_vs2_nz_vl4",           1, 2, 0,  8,  1, 4, 0, 1, 1, 0),
        ViotaVidTrapCase("trap_vid_vs2_nz_vl0",           1, 2, 0,  8, 31, 0, 0, 1, 1, 0),
        # (T13-T14) vid.v masked (vm=0) vd overlaps v0 (m1 and m4)
        ViotaVidTrapCase("trap_vid_masked_vd_v0_m1",      1, 2, 0,  0,  0, 4, 0, 0, 1, 0),
        ViotaVidTrapCase("trap_vid_masked_vd_v0_m4",      1, 2, 2,  0,  0, 8, 0, 0, 4, 0),
        # (T15) vid.v unaligned vd for LMUL=m2
        ViotaVidTrapCase("trap_vid_unaligned_vd_m2",      1, 2, 1,  5,  0, 4, 0, 1, 2, 0),
        # (T16-T17) vill=1 (e64 + mf2 unsupported vtype) MUST trap for both viota.m & vid.v
        ViotaVidTrapCase("trap_viota_vill_e64_mf2",       0, 3, 7,  8,  4, 2, 0, 1, 1, 1),
        ViotaVidTrapCase("trap_vid_vill_e64_mf2",         1, 3, 7,  8,  0, 2, 0, 1, 1, 1),
    ]


def emit_cpp_header(
    func_cases: List[ViotaVidCase],
    trap_cases: List[ViotaVidTrapCase],
    out_path: pathlib.Path,
) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)

    def fmt_arr(b: bytes, width: int) -> str:
        padded = b + bytes(width - len(b))
        return "{" + ",".join(f"0x{x:02x}" for x in padded) + "}"

    lines = [
        "// GENERATED BY sim/tb/common/rvv_viota_vid_oracle.py -- independent RVV 1.0 oracle.",
        "#ifndef RVV_VIOTA_VID_VECTORS_H_",
        "#define RVV_VIOTA_VID_VECTORS_H_",
        "",
        "#include <cstdint>",
        "#include <cstddef>",
        "",
        "struct RvvViotaVidCase {",
        "  const char* name;",
        "  uint8_t is_vid;       // 0=viota.m, 1=vid.v",
        "  uint8_t sew_enc;      // 0=8b, 1=16b, 2=32b, 3=64b",
        "  uint8_t lmul_enc;     // raw vtype[2:0]",
        "  uint8_t nregs;        // 1, 2, 4, or 8",
        "  uint8_t vd;",
        "  uint8_t vs2;",
        "  uint8_t vl;",
        "  uint8_t vstart;",
        "  uint8_t vm;           // 1=unmasked, 0=masked (v0.t)",
        "  uint8_t vma;",
        "  uint8_t vta;",
        "  uint8_t v0[16];",
        "  uint8_t vs2_data[16];",
        "  uint8_t vd_init[128];",
        "  uint8_t expected[128];",
        "  uint8_t agnostic[128];",
        "};",
        "",
        "struct RvvViotaVidTrapCase {",
        "  const char* name;",
        "  uint8_t is_vid;",
        "  uint8_t sew_enc;",
        "  uint8_t lmul_enc;",
        "  uint8_t vd;",
        "  uint8_t vs2;",
        "  uint8_t vl;",
        "  uint8_t vstart;",
        "  uint8_t vm;",
        "  uint8_t nregs_check;",
        "  uint8_t force_vill;",
        "};",
        "",
        "static const RvvViotaVidCase kRvvViotaVidCases[] = {",
    ]

    for c in func_cases:
        lmul_enc, _, _, nregs = LMUL_SPECS[c.lmul_name]
        lines.append(
            f'  {{"{c.name}", {c.is_vid}u, {SEW_TO_ENC[c.sew]}u, {lmul_enc}u, {nregs}u, '
            f"{c.vd}u, {c.vs2}u, {c.vl}u, {c.vstart}u, {c.vm}u, {c.vma}u, {c.vta}u,"
        )
        lines.append(f"   {fmt_arr(c.v0_bytes, 16)},")
        lines.append(f"   {fmt_arr(c.vs2_bytes, 16)},")
        lines.append(f"   {fmt_arr(c.vd_init_bytes, 128)},")
        lines.append(f"   {fmt_arr(c.expected_bytes, 128)},")
        lines.append(f"   {fmt_arr(c.agnostic_bytes, 128)}}},")

    lines.append("};")
    lines.append(
        "static constexpr size_t kNumRvvViotaVidCases = "
        "sizeof(kRvvViotaVidCases) / sizeof(kRvvViotaVidCases[0]);"
    )
    lines.append("")
    lines.append("static const RvvViotaVidTrapCase kRvvViotaVidTrapCases[] = {")
    for t in trap_cases:
        lines.append(
            f'  {{"{t.name}", {t.is_vid}u, {t.sew_enc}u, {t.lmul_enc}u, '
            f"{t.vd}u, {t.vs2}u, {t.vl}u, {t.vstart}u, {t.vm}u, {t.nregs_check}u, {t.force_vill}u}},"
        )
    lines.append("};")
    lines.append(
        "static constexpr size_t kNumRvvViotaVidTrapCases = "
        "sizeof(kRvvViotaVidTrapCases) / sizeof(kRvvViotaVidTrapCases[0]);"
    )
    lines.append("#endif  // RVV_VIOTA_VID_VECTORS_H_")
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--emit-header", required=True, help="Output C++ header path")
    args = ap.parse_args()
    func_cases = build_functional_suite()
    trap_cases = build_trap_suite()
    out_path = pathlib.Path(args.emit_header)
    emit_cpp_header(func_cases, trap_cases, out_path)
    print(
        f"Generated {len(func_cases)} functional + {len(trap_cases)} illegal-trap "
        f"RVV 1.0 viota.m/vid.v oracle vectors -> {out_path}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
