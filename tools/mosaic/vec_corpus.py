"""The 64 vector consumer program definitions for the recorded corpus.

Each definition is a declarative op list over the declared input regions.
tools/mosaic/vec_oracle.py executes it to produce the golden; the emitter
(vec_emit.py) turns the same definition into a self-checking .S program under
the --record flow.  Nothing here is derived from DUT output.

Conventions
  * config default: vta = vma = 0 (undisturbed), so unwritten elements keep
    their seeded old value and are checked exactly.  Agnostic policies
    (vta=1 / vma=1) are exercised by the definitions that name them; their
    stored elements carry legal-choice constraints -- retained-old or
    all-ones, whole element (per-bit for mask bytes) -- which the generated
    programs verify, never skip and never hash.  Destinations under any
    policy are always seeded first: power-on bytes are refused at record
    time because they carry no verifiable constraint.
  * `avl` defaults to "vlmax" (vsetvli with rs1 = x0).
  * mask registers are loaded under SEW = 8 into v0 before the vsetvli that
    selects the working SEW (the delivered LSU refuses EEW != SEW).
  * regions are byte lists, little-endian element packing via _le().
  * x scalar operands are declared in `x` and materialised by the emitter
    as `li t1, <value>` immediately before the consuming instruction.
"""

from __future__ import annotations

def _le(values, sew):
    """Pack element values little-endian into a flat byte list."""
    out = []
    for v in values:
        out.extend((v & ((1 << sew) - 1)).to_bytes(sew // 8, "little"))
    return out


def P(name, family, title, covers, *, sew, lmul, ops, regions, res_bytes,
      x=None, vta=0, vma=0, vxrm=None, res_fill=0):
    cfg = {"sew": sew, "lmul": lmul, "vta": vta, "vma": vma}
    inputs = {"regions": regions, "x": x or {}}
    if vxrm is not None:
        inputs["vxrm"] = vxrm
    return {"name": name, "family": family, "title": title,
            "covers": covers, "config": cfg, "inputs": inputs,
            "ops": ops, "res_bytes": res_bytes, "res_fill": res_fill}


def _cfg(sew, lmul, **kw):
    return {"op": "vsetvli", "sew": sew, "lmul": lmul, **kw}


# element pools (edge-heavy: signed/unsigned extremes, +/-1, sign patterns)
E8 = [0x7F, 0x80, 0x01, 0xFF, 0x40, 0x81, 0x02, 0xFE,
      0x00, 0x7E, 0x82, 0x03, 0xFD, 0x55, 0xAA, 0x7F]
E8B = [0x01, 0xFF, 0x7F, 0x80, 0x02, 0xFE, 0x40, 0x81,
       0xFF, 0x01, 0x7F, 0x80, 0x02, 0xAA, 0x55, 0x0F]
E16 = [0x7FFF, 0x8000, 0x0001, 0xFFFF, 0x4000, 0x8001, 0x0002, 0xFFFE]
E16B = [0x0001, 0xFFFF, 0x7FFF, 0x8000, 0x0002, 0xFFFE, 0x4000, 0x8001]
E32 = [0x7FFFFFFF, 0x80000000, 0x00000001, 0xFFFFFFFF,
       0x40000000, 0x80000001, 0x00000002, 0xFFFFFFFE]
E32B = [0x00000001, 0xFFFFFFFF, 0x7FFFFFFF, 0x80000000,
        0x00000002, 0xFFFFFFFE, 0x40000000, 0x80000001]
E64 = [0x7FFFFFFFFFFFFFFF, 0x8000000000000000]
E64B = [0x0000000000000001, 0xFFFFFFFFFFFFFFFF]
E64C = [0xFFFFFFFFFFFFFFFF, 0x0000000000000001]


def PROGRAMS():
    """All 64 definitions, in corpus order."""
    programs = []

    # ------------------------------------------------------ ADDSUB (6)
    programs.append(P(
        "g01_addsub_e8_wrap", "ADDSUB",
        "vadd/vsub .vv and .vi at SEW=8: wrap at 0x7F/0x80 both directions",
        ["vadd.vv", "vsub.vv", "vadd.vi", "vrsub.vi"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vsub.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vadd.vi", "vd": 6, "vs2": 2, "imm": 1},
            {"op": "vrsub.vi", "vd": 7, "vs2": 2, "imm": 1},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
            {"op": "vse8.v", "vs3": 6, "region": "res", "offset": 32},
            {"op": "vse8.v", "vs3": 7, "region": "res", "offset": 48},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=64))

    programs.append(P(
        "g02_addsub_e16_m2_group", "ADDSUB",
        "vadd/vsub .vv at SEW=16 LMUL=m2: a 16-element group spanning two "
        "registers, distinct data per register half",
        ["vadd.vv", "vsub.vv"],
        sew=16, lmul=1,
        ops=[
            _cfg(16, 1),
            {"op": "vle16.v", "vd": 4, "region": "a"},
            {"op": "vle16.v", "vd": 6, "region": "b"},
            {"op": "vadd.vv", "vd": 8, "vs2": 4, "vs1": 6},
            {"op": "vsub.vv", "vd": 10, "vs2": 4, "vs1": 6},
            {"op": "vse16.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": _le(E16 + E16B, 16), "b": _le(E16B + E16, 16)},
        res_bytes=64))

    programs.append(P(
        "g03_addsub_e32_masked_keep", "ADDSUB",
        "masked vadd/vsub .vv (v0.t, vma=0) at SEW=32: masked-off lanes keep "
        "the seeded destination value",
        ["vadd.vv", "vsub.vv", "vle8.v", "vse32.v"],
        sew=32, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 1, "mask": True},
            {"op": "vle32.v", "vd": 6, "region": "seed"},
            {"op": "vsub.vv", "vd": 6, "vs2": 2, "vs1": 1, "mask": True},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 6, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32), "b": _le(E32B[:4], 32),
                 "seed": _le([0x11111111, 0x22222222, 0x33333333,
                              0x44444444], 32),
                 "m": [0b00001101, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=32))

    programs.append(P(
        "g04_addsub_e64_wrap_vx", "ADDSUB",
        "vadd .vv and vrsub/vsub .vx at SEW=64: 2**64-1 + 1 wrap and "
        "all-ones scalar operands",
        ["vadd.vv", "vrsub.vx", "vsub.vx"],
        sew=64, lmul=0,
        ops=[
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 2, "region": "a"},
            {"op": "vle64.v", "vd": 1, "region": "b"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vrsub.vx", "vd": 5, "vs2": 2, "x": "t1"},
            {"op": "vsub.vx", "vd": 6, "vs2": 2, "x": "t2"},
            {"op": "vse64.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse64.v", "vs3": 5, "region": "res", "offset": 16},
            {"op": "vse64.v", "vs3": 6, "region": "res", "offset": 32},
        ],
        regions={"a": _le(E64 + E64C, 64), "b": _le(E64B + E64, 64)},
        x={"t1": 1, "t2": 0xFFFFFFFFFFFFFFFF}, res_bytes=48))

    programs.append(P(
        "g05_addsub_e32_masked_agnostic", "ADDSUB",
        "masked vadd .vv (v0.t, vma=1): masked-off lanes are agnostic and "
        "excluded from the check; active lanes are exact",
        ["vadd.vv", "vle8.v"],
        sew=32, lmul=0, vma=1,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 1, "mask": True},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le(E32[:4], 32), "b": _le(E32B[:4], 32),
                 "seed": _le([0x80000000, 0x7FFFFFFF, 0x80000000,
                              0x7FFFFFFF], 32),
                 "m": [0b00001010, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    programs.append(P(
        "g06_addsub_e16_rsub_neg", "ADDSUB",
        "vrsub .vi with immediate -1 (all-ones addend) and vadd .vx with a "
        "negative scalar at SEW=16",
        ["vrsub.vi", "vadd.vx"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vrsub.vi", "vd": 4, "vs2": 2, "imm": -1},
            {"op": "vadd.vx", "vd": 5, "vs2": 2, "x": "t1"},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E16, 16)}, x={"t1": 0xFFFFFFF9}, res_bytes=32))

    # ------------------------------------------------------ WIDE (5)
    programs.append(P(
        "g07_wide_e8_vv", "WIDE",
        "vwaddu/vwsub .vv at SEW=8: unsigned and signed widening across the "
        "0x80/0x7F boundary, results at SEW=16",
        ["vwaddu.vv", "vwsub.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vwaddu.vv", "vd": 8, "vs2": 2, "vs1": 1},
            {"op": "vwsub.vv", "vd": 10, "vs2": 2, "vs1": 1},
            _cfg(16, 0),
            {"op": "vse16.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=64))

    programs.append(P(
        "g08_wide_e16_vv", "WIDE",
        "vwadd/vwsubu .vv at SEW=16: INT16_MIN operands, results at SEW=32",
        ["vwadd.vv", "vwsubu.vv"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vle16.v", "vd": 1, "region": "b"},
            {"op": "vwadd.vv", "vd": 8, "vs2": 2, "vs1": 1},
            {"op": "vwsubu.vv", "vd": 10, "vs2": 2, "vs1": 1},
            _cfg(32, 0),
            {"op": "vse32.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": _le(E16, 16), "b": _le(E16B, 16)}, res_bytes=64))

    programs.append(P(
        "g09_wide_e32_vv", "WIDE",
        "vwaddu/vwsub .vv at SEW=32: INT32_MIN and -1, results at SEW=64",
        ["vwaddu.vv", "vwsub.vv"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vwaddu.vv", "vd": 8, "vs2": 2, "vs1": 1},
            {"op": "vwsub.vv", "vd": 10, "vs2": 2, "vs1": 1},
            _cfg(64, 0),
            {"op": "vse64.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse64.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": _le(E32[:2] + E32[4:6], 32),
                 "b": _le(E32B[:2] + E32B[4:6], 32)}, res_bytes=64))

    programs.append(P(
        "g10_wide_e16_vx", "WIDE",
        "vwadd/vwsubu .vx at SEW=16 with a negative scalar, results at "
        "SEW=32",
        ["vwadd.vx", "vwsubu.vx"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vwadd.vx", "vd": 8, "vs2": 2, "x": "t1"},
            {"op": "vwsubu.vx", "vd": 10, "vs2": 2, "x": "t1"},
            _cfg(32, 0),
            {"op": "vse32.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": _le(E16, 16)}, x={"t1": 0xFFFFFFFFFFFFFFF8},
        res_bytes=64))

    programs.append(P(
        "g11_wide_e8_m2_group", "WIDE",
        "vwsub .vv at SEW=8 LMUL=m2: source group spans v4-v5, destination "
        "EMUL=4 spans v8-v11, stored under SEW=16 LMUL=m4",
        ["vwsub.vv"],
        sew=8, lmul=1,
        ops=[
            _cfg(8, 1),
            {"op": "vle8.v", "vd": 4, "region": "a"},
            {"op": "vle8.v", "vd": 6, "region": "b"},
            {"op": "vwsub.vv", "vd": 8, "vs2": 4, "vs1": 6},
            _cfg(16, 2),
            {"op": "vse16.v", "vs3": 8, "region": "res", "offset": 0},
        ],
        regions={"a": list(E8) + list(E8B), "b": list(E8B) + list(E8)},
        res_bytes=64))

    # ------------------------------------------------------ MUL (4)
    programs.append(P(
        "g12_mul_e16_vv", "MUL",
        "vmul/vmulh .vv at SEW=16: low and high halves with -1 * INT16_MIN",
        ["vmul.vv", "vmulh.vv"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vle16.v", "vd": 1, "region": "b"},
            {"op": "vmul.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmulh.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E16, 16), "b": _le(E16B, 16)}, res_bytes=32))

    programs.append(P(
        "g13_mul_e32_high_vv", "MUL",
        "vmulhu/vmulhsu .vv at SEW=32: all-ones * all-ones under both "
        "high-half signedness rules",
        ["vmulhu.vv", "vmulhsu.vv"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vmulhu.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmulhsu.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32), "b": _le(E32B[:4], 32)},
        res_bytes=32))

    programs.append(P(
        "g14_mul_e64_vv", "MUL",
        "vmul/vmulh .vv at SEW=64: low-half wrap and INT64_MIN * INT64_MIN",
        ["vmul.vv", "vmulh.vv"],
        sew=64, lmul=0,
        ops=[
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 2, "region": "a"},
            {"op": "vle64.v", "vd": 1, "region": "b"},
            {"op": "vmul.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmulh.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse64.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse64.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E64 + E64C, 64), "b": _le(E64B + E64, 64)},
        res_bytes=32))

    programs.append(P(
        "g15_mul_e32_vx", "MUL",
        "vmul/vmulh .vx at SEW=32 with scalar -1 (sign extension of the "
        "scalar operand)",
        ["vmul.vx", "vmulh.vx"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vmul.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vmulh.vx", "vd": 5, "vs2": 2, "x": "t1"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32)}, x={"t1": 0xFFFFFFFFFFFFFFFF},
        res_bytes=32))

    # ------------------------------------------------------ MULW (3)
    programs.append(P(
        "g16_mulw_e8_vv", "MULW",
        "vwmulu/vwmul .vv at SEW=8: 0xFF * 0xFF = 0xFE01, widening to "
        "SEW=16",
        ["vwmulu.vv", "vwmul.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vwmulu.vv", "vd": 8, "vs2": 2, "vs1": 1},
            {"op": "vwmul.vv", "vd": 10, "vs2": 2, "vs1": 1},
            _cfg(16, 0),
            {"op": "vse16.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=64))

    programs.append(P(
        "g17_mulw_e16_vv", "MULW",
        "vwmulsu/vwmul .vv at SEW=16: signed*unsigned asymmetry, widening "
        "to SEW=32",
        ["vwmulsu.vv", "vwmul.vv"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vle16.v", "vd": 1, "region": "b"},
            {"op": "vwmulsu.vv", "vd": 8, "vs2": 2, "vs1": 1},
            {"op": "vwmul.vv", "vd": 10, "vs2": 2, "vs1": 1},
            _cfg(32, 0),
            {"op": "vse32.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 10, "region": "res", "offset": 32},
        ],
        regions={"a": _le(E16, 16), "b": _le(E16B, 16)}, res_bytes=64))

    programs.append(P(
        "g18_mulw_e32_vv", "MULW",
        "vwmul .vv at SEW=32: INT32_MIN * -1 = 2**31 fits exactly at "
        "SEW=64",
        ["vwmul.vv"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vwmul.vv", "vd": 8, "vs2": 2, "vs1": 1},
            _cfg(64, 0),
            {"op": "vse64.v", "vs3": 8, "region": "res", "offset": 0},
        ],
        regions={"a": _le(E32[:2] + E32[4:6], 32),
                 "b": _le(E32B[:2] + E32B[4:6], 32)}, res_bytes=32))

    # ------------------------------------------------------ SHIFT (4)
    programs.append(P(
        "g19_shift_e8_vv", "SHIFT",
        "vsll/vsrl .vv at SEW=8: shift amount equal to SEW yields zero",
        ["vsll.vv", "vsrl.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "s"},
            {"op": "vsll.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vsrl.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": list(E8),
                 "s": [8, 7, 1, 3, 0, 4, 2, 5,
                       8, 6, 1, 7, 0, 2, 3, 4]}, res_bytes=32))

    programs.append(P(
        "g20_shift_e16_vi", "SHIFT",
        "vsll/vsra .vi at SEW=16: arithmetic right shift sign-fills "
        "negatives",
        ["vsll.vi", "vsra.vi"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vsll.vi", "vd": 4, "vs2": 2, "imm": 3},
            {"op": "vsra.vi", "vd": 5, "vs2": 2, "imm": 3},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E16, 16)}, res_bytes=32))

    programs.append(P(
        "g21_shift_e32_vx", "SHIFT",
        "vsra/vsrl .vx at SEW=32 with scalar amounts 31 and 1",
        ["vsra.vx", "vsrl.vx"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vsra.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vsrl.vx", "vd": 5, "vs2": 2, "x": "t2"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32)}, x={"t1": 31, "t2": 1},
        res_bytes=32))

    programs.append(P(
        "g22_shift_e64_vv", "SHIFT",
        "vsll/vsra .vv at SEW=64: sign fill from INT64_MIN",
        ["vsll.vv", "vsra.vv"],
        sew=64, lmul=0,
        ops=[
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 2, "region": "a"},
            {"op": "vle64.v", "vd": 1, "region": "s"},
            {"op": "vsll.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vsra.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse64.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse64.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E64 + E64C, 64),
                 "s": _le([1, 63], 64)},
        res_bytes=32))

    # ------------------------------------------------------ LOGIC (3)
    programs.append(P(
        "g23_logic_e8_vv_vi", "LOGIC",
        "vand/vxor .vv and .vi at SEW=8: alternating mask patterns",
        ["vand.vv", "vxor.vv", "vand.vi", "vxor.vi"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vand.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vxor.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vand.vi", "vd": 6, "vs2": 2, "imm": 0x0F},
            {"op": "vxor.vi", "vd": 7, "vs2": 2, "imm": -1},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
            {"op": "vse8.v", "vs3": 6, "region": "res", "offset": 32},
            {"op": "vse8.v", "vs3": 7, "region": "res", "offset": 48},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=64))

    programs.append(P(
        "g24_logic_e32_vx", "LOGIC",
        "vor/vand .vx at SEW=32 with a lane-select scalar",
        ["vor.vx", "vand.vx"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vor.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vand.vx", "vd": 5, "vs2": 2, "x": "t1"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32)}, x={"t1": 0x0000FFFF},
        res_bytes=32))

    programs.append(P(
        "g25_logic_e16_masked_keep", "LOGIC",
        "masked vxor .vv (v0.t, vma=0) at SEW=16: inactive lanes keep the "
        "seeded value",
        ["vxor.vv", "vle8.v"],
        sew=16, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vle16.v", "vd": 1, "region": "b"},
            {"op": "vle16.v", "vd": 4, "region": "seed"},
            {"op": "vxor.vv", "vd": 4, "vs2": 2, "vs1": 1, "mask": True},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le(E16, 16), "b": _le(E16B, 16),
                 "seed": _le([0xA5A5] * 8, 16),
                 "m": [0b10101010, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    # ------------------------------------------------------ MINMAX (3)
    programs.append(P(
        "g26_minmax_e8_vv", "MINMAX",
        "vminu/vmax .vv at SEW=8 across the 0x80/0x7F signedness boundary",
        ["vminu.vv", "vmax.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vminu.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmax.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=32))

    programs.append(P(
        "g27_minmax_e32_vv", "MINMAX",
        "vmin/vmaxu .vv at SEW=32: INT32_MIN/INT32_MAX signedness split",
        ["vmin.vv", "vmaxu.vv"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vmin.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmaxu.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32), "b": _le(E32B[:4], 32)},
        res_bytes=32))

    programs.append(P(
        "g28_minmax_e16_vx", "MINMAX",
        "vmax/vminu .vx at SEW=16 with scalar 0",
        ["vmax.vx", "vminu.vx"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vmax.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vminu.vx", "vd": 5, "vs2": 2, "x": "t1"},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E16, 16)}, x={"t1": 0}, res_bytes=32))

    # ------------------------------------------------------ CMP (3)
    programs.append(P(
        "g29_cmp_e8_mask_out", "CMP",
        "vmseq/vmsne/vmsltu/vmsgt .vv at SEW=8: four mask results stored "
        "byte-exact under SEW=8",
        ["vmseq.vv", "vmsne.vv", "vmsltu.vv", "vmsgt.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vmseq.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmsne.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vmsltu.vv", "vd": 6, "vs2": 2, "vs1": 1},
            {"op": "vmsgt.vv", "vd": 7, "vs2": 2, "vs1": 1},
            {"op": "vsetvli", "avl": 2, "sew": 8, "lmul": 0},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 2},
            {"op": "vse8.v", "vs3": 6, "region": "res", "offset": 4},
            {"op": "vse8.v", "vs3": 7, "region": "res", "offset": 6},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=8))

    programs.append(P(
        "g30_cmp_e32_signed", "CMP",
        "vmslt/vmsle .vv at SEW=32: signed comparisons at INT32_MIN",
        ["vmslt.vv", "vmsle.vv"],
        sew=32, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 4, "region": "ms"},
            {"op": "vle8.v", "vd": 5, "region": "ms2"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vmslt.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vmsle.vv", "vd": 5, "vs2": 2, "vs1": 1},
            _cfg(8, 0),
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32), "b": _le(E32B[:4], 32),
                 "ms": [0b11110000] + [0] * 15,
                 "ms2": [0b01010101] + [0] * 15},
        res_bytes=32))

    programs.append(P(
        "g31_cmp_e64_vx", "CMP",
        "vmseq/vmsne .vx at SEW=64 with scalar INT64_MIN",
        ["vmseq.vx", "vmsne.vx"],
        sew=64, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 4, "region": "ms"},
            {"op": "vle8.v", "vd": 5, "region": "ms2"},
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 2, "region": "a"},
            {"op": "vmseq.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vmsne.vx", "vd": 5, "vs2": 2, "x": "t1"},
            _cfg(8, 0),
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E64 + [0x8000000000000000,
                                 0x7FFFFFFFFFFFFFFF], 64),
                 "ms": [0b11110000] + [0] * 15,
                 "ms2": [0b01010101] + [0] * 15},
        x={"t1": 0x8000000000000000}, res_bytes=32))

    # ------------------------------------------------------ SAT (4)
    programs.append(P(
        "g32_sat_e8_add", "SAT",
        "vsaddu/vsadd .vv at SEW=8: saturation at 0xFF and 0x7F in both "
        "directions",
        ["vsaddu.vv", "vsadd.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 1, "region": "b"},
            {"op": "vsaddu.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vsadd.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": list(E8), "b": list(E8B)}, res_bytes=32))

    programs.append(P(
        "g33_sat_e16_sub", "SAT",
        "vssubu/vssub .vv at SEW=16: unsigned clamp to 0 and signed clamp "
        "to INT16_MIN",
        ["vssubu.vv", "vssub.vv"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vle16.v", "vd": 1, "region": "b"},
            {"op": "vssubu.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vssub.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E16, 16), "b": _le(E16B, 16)}, res_bytes=32))

    programs.append(P(
        "g34_sat_e32_vx", "SAT",
        "vsadd/vssub .vx at SEW=32 with scalar 1: INT32_MAX + 1 and "
        "INT32_MIN - 1",
        ["vsadd.vx", "vssub.vx"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vsadd.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vssub.vx", "vd": 5, "vs2": 2, "x": "t1"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32)}, x={"t1": 1}, res_bytes=32))

    programs.append(P(
        "g35_avg_e32_rdn", "SAT",
        "vaaddu/vasub .vv at SEW=32 with vxrm = rdn: odd sums truncate, "
        "signed underflow wraps through the average",
        ["vaaddu.vv", "vasub.vv"],
        sew=32, lmul=0, vxrm=2,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "csrw", "csr": "vcsr", "value": 4},
            {"op": "vaaddu.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vasub.vv", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"a": _le([3, 4, 0x80000000, 5], 32),
                 "b": _le([4, 5, 0x00000001, 2], 32)}, res_bytes=32))

    # ------------------------------------------------------ MASKLOG (2)
    programs.append(P(
        "g36_masklog_e8_all8", "MASKLOG",
        "all eight mask-logic ops .mm over two source pairs at vl = 16",
        ["vmand.mm", "vmnand.mm", "vmor.mm", "vmnor.mm", "vmxor.mm",
         "vmxnor.mm", "vmandn.mm", "vmorn.mm"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 4, "region": "a"},
            {"op": "vle8.v", "vd": 5, "region": "b"},
            {"op": "vle8.v", "vd": 6, "region": "c"},
            {"op": "vle8.v", "vd": 7, "region": "d"},
            {"op": "vmand.mm", "vd": 8, "vs2": 4, "vs1": 5},
            {"op": "vmnand.mm", "vd": 9, "vs2": 4, "vs1": 5},
            {"op": "vmor.mm", "vd": 10, "vs2": 6, "vs1": 7},
            {"op": "vmnor.mm", "vd": 11, "vs2": 6, "vs1": 7},
            {"op": "vmxor.mm", "vd": 12, "vs2": 4, "vs1": 6},
            {"op": "vmxnor.mm", "vd": 13, "vs2": 5, "vs1": 7},
            {"op": "vmandn.mm", "vd": 14, "vs2": 4, "vs1": 7},
            {"op": "vmorn.mm", "vd": 15, "vs2": 5, "vs1": 6},
            {"op": "vsetvli", "avl": 2, "sew": 8, "lmul": 0},
            {"op": "vse8.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 9, "region": "res", "offset": 2},
            {"op": "vse8.v", "vs3": 10, "region": "res", "offset": 4},
            {"op": "vse8.v", "vs3": 11, "region": "res", "offset": 6},
            {"op": "vse8.v", "vs3": 12, "region": "res", "offset": 8},
            {"op": "vse8.v", "vs3": 13, "region": "res", "offset": 10},
            {"op": "vse8.v", "vs3": 14, "region": "res", "offset": 12},
            {"op": "vse8.v", "vs3": 15, "region": "res", "offset": 14},
        ],
        regions={"a": [0b10110001, 0b01001111, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "b": [0b01101110, 0b10010011, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "c": [0b11001100, 0b00110011, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "d": [0b00111100, 0b11000011, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    programs.append(P(
        "g37_masklog_e8_vl8", "MASKLOG",
        "vmnand/vmxnor/vmandn .mm at vl = 8 (single mask byte): under "
        "vta=agnostic the 15 tail bytes must be retained-old-or-set per bit",
        ["vmnand.mm", "vmxnor.mm", "vmandn.mm"],
        sew=8, lmul=0, vta=1,
        ops=[
            {"op": "vsetvli", "avl": 8, "sew": 8, "lmul": 0},
            {"op": "vle8.v", "vd": 4, "region": "a"},
            {"op": "vle8.v", "vd": 5, "region": "b"},
            {"op": "vle8.v", "vd": 6, "region": "seed"},
            {"op": "vle8.v", "vd": 7, "region": "seed"},
            {"op": "vle8.v", "vd": 8, "region": "seed"},
            {"op": "vmnand.mm", "vd": 6, "vs2": 4, "vs1": 5},
            {"op": "vmxnor.mm", "vd": 7, "vs2": 4, "vs1": 5},
            {"op": "vmandn.mm", "vd": 8, "vs2": 4, "vs1": 5},
            {"op": "vse8.v", "vs3": 6, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 7, "region": "res", "offset": 16},
            {"op": "vse8.v", "vs3": 8, "region": "res", "offset": 32},
        ],
        regions={"a": [0b10101010, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "b": [0b11001100, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "seed": [0b10110000, 0b11110000, 0b00001111, 0xFF,
                          0x81, 0x3C, 0xC3, 0xAA] + [0] * 8},
        res_bytes=48))

    # ------------------------------------------------------ MASKPFX (2)
    programs.append(P(
        "g38_maskpfx_e8_patterns", "MASKPFX",
        "vmsbf/vmsif/vmsof .m over patterns with first set bit at 0, 7, 8 "
        "and 15, plus all-zero and all-one rows",
        ["vmsbf.m", "vmsif.m", "vmsof.m"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 4, "region": "p0"},
            {"op": "vle8.v", "vd": 5, "region": "p7"},
            {"op": "vle8.v", "vd": 6, "region": "p8"},
            {"op": "vle8.v", "vd": 7, "region": "z"},
            {"op": "vmsbf.m", "vd": 8, "vs2": 4},
            {"op": "vmsif.m", "vd": 9, "vs2": 4},
            {"op": "vmsof.m", "vd": 10, "vs2": 4},
            {"op": "vmsbf.m", "vd": 11, "vs2": 5},
            {"op": "vmsif.m", "vd": 12, "vs2": 5},
            {"op": "vmsof.m", "vd": 13, "vs2": 5},
            {"op": "vmsbf.m", "vd": 14, "vs2": 6},
            {"op": "vmsif.m", "vd": 15, "vs2": 6},
            {"op": "vmsbf.m", "vd": 16, "vs2": 7},
            {"op": "vmsof.m", "vd": 17, "vs2": 7},
            {"op": "vsetvli", "avl": 2, "sew": 8, "lmul": 0},
            {"op": "vse8.v", "vs3": 8, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 9, "region": "res", "offset": 2},
            {"op": "vse8.v", "vs3": 10, "region": "res", "offset": 4},
            {"op": "vse8.v", "vs3": 11, "region": "res", "offset": 6},
            {"op": "vse8.v", "vs3": 12, "region": "res", "offset": 8},
            {"op": "vse8.v", "vs3": 13, "region": "res", "offset": 10},
            {"op": "vse8.v", "vs3": 14, "region": "res", "offset": 12},
            {"op": "vse8.v", "vs3": 15, "region": "res", "offset": 14},
            {"op": "vse8.v", "vs3": 16, "region": "res", "offset": 16},
            {"op": "vse8.v", "vs3": 17, "region": "res", "offset": 18},
        ],
        regions={"p0": [0b00000001, 0b00000000, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0],
                 "p7": [0b10000000, 0b00000000, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0],
                 "p8": [0b00000000, 0b00000001, 0, 0, 0, 0, 0, 0,
                        0, 0, 0, 0, 0, 0, 0, 0],
                 "z": [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=20))

    programs.append(P(
        "g39_maskpfx_e8_masked_keep", "MASKPFX",
        "masked vmsbf .m (v0.t): inactive lanes keep their seeded old bits, "
        "active lanes follow the prefix rule",
        ["vmsbf.m", "vle8.v"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            {"op": "vle8.v", "vd": 4, "region": "src"},
            {"op": "vle8.v", "vd": 6, "region": "seed"},
            {"op": "vmsbf.m", "vd": 6, "vs2": 4, "mask": True},
            {"op": "vse8.v", "vs3": 6, "region": "res", "offset": 0},
        ],
        regions={"src": [0b00010000, 0b00000000, 0, 0, 0, 0, 0, 0,
                         0, 0, 0, 0, 0, 0, 0, 0],
                 "seed": [0b11110000, 0b10101010, 0, 0, 0, 0, 0, 0,
                          0, 0, 0, 0, 0, 0, 0, 0],
                 "m": [0b00001111, 0b00000000, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    # ------------------------------------------------------ SLIDE (3)
    programs.append(P(
        "g40_slide_e32_up", "SLIDE",
        "vslideup .vx at offset 1, SEW=32: the seeded prefix element is "
        "untouched, sources shift up",
        ["vslideup.vx"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "li", "x": "t1", "value": 1},
            {"op": "vslideup.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([0xAAAAAAA1, 0xAAAAAAA2, 0xAAAAAAA3,
                           0xAAAAAAA4], 32),
                 "seed": _le([0xDEADBEEF, 0, 0, 0], 32)}, res_bytes=16))

    programs.append(P(
        "g41_slide_e32_down", "SLIDE",
        "vslidedown .vx at offset 3, SEW=32: elements past the source "
        "zero-fill",
        ["vslidedown.vx"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "li", "x": "t1", "value": 3},
            {"op": "vslidedown.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([1, 2, 3, 4], 32)}, res_bytes=16))

    programs.append(P(
        "g42_slide_e8_vi", "SLIDE",
        "vslideup/vslidedown .vi at SEW=8, vl = 16: offsets 5 and 7 inside "
        "one register",
        ["vslideup.vi", "vslidedown.vi"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 4, "region": "seed"},
            {"op": "vslideup.vi", "vd": 4, "vs2": 2, "imm": 5},
            {"op": "vslidedown.vi", "vd": 6, "vs2": 2, "imm": 7},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse8.v", "vs3": 6, "region": "res", "offset": 16},
        ],
        regions={"a": list(range(0x10, 0x20)),
                 "seed": [0xEE] * 8 + [0xDD] * 8}, res_bytes=32))

    # ------------------------------------------------------ GATHER (3)
    programs.append(P(
        "g43_gather_e32_vv", "GATHER",
        "vrgather .vv at SEW=32: an in-range permutation and an index at "
        "VLMAX that must read 0",
        ["vrgather.vv"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "idx"},
            {"op": "vrgather.vv", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([0x0CA0, 0x0CA1, 0x0CA2, 0x0CA3], 32),
                 "idx": _le([3, 0, 4, 1], 32)}, res_bytes=16))

    programs.append(P(
        "g44_gather_e16_vx", "GATHER",
        "vrgather .vx at SEW=16: scalar index 0 broadcasts vs2[0] to every "
        "lane",
        ["vrgather.vx"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "li", "x": "t1", "value": 0},
            {"op": "vrgather.vx", "vd": 4, "vs2": 2, "x": "t1"},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le(E16, 16)}, res_bytes=16))

    programs.append(P(
        "g45_gather_e8_vi", "GATHER",
        "vrgather .vi at SEW=8: immediate indices including an out-of-range "
        "index 31",
        ["vrgather.vi"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vrgather.vi", "vd": 4, "vs2": 2, "imm": 15},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": list(range(0x10, 0x20))}, res_bytes=16))

    # ------------------------------------------------------ COMPRESS (2)
    programs.append(P(
        "g46_compress_e8_span", "COMPRESS",
        "vcompress .vm at SEW=8 with a mask spanning two mask bytes: packed "
        "prefix exact, tail elements [pc, vl) policy {old, all-ones}",
        ["vcompress.vm"],
        sew=8, lmul=0, vta=1,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 4, "region": "seed"},
            {"op": "vcompress.vm", "vd": 4, "vs2": 2},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": list(range(0x20, 0x30)),
                 "seed": [0x77] * 16,
                 "m": [0b10110100, 0b00101000, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    programs.append(P(
        "g47_compress_e32_single", "COMPRESS",
        "vcompress .vm at SEW=32 with exactly one active lane; tail "
        "elements [1, vl) policy {old, all-ones}",
        ["vcompress.vm"],
        sew=32, lmul=0, vta=1,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vcompress.vm", "vd": 4, "vs2": 2},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([11, 22, 33, 44], 32),
                 "seed": _le([0x99999999] * 4, 32),
                 "m": [0b00000010, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    # ------------------------------------------------------ REDUCE (4)
    programs.append(P(
        "g48_reduce_e8_sum", "REDUCE",
        "vredsum .vs at SEW=8 from a nonzero accumulator: wraps through "
        "2**8",
        ["vredsum.vs"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 1, "region": "acc"},
            {"op": "vle8.v", "vd": 2, "region": "a"},
            {"op": "vle8.v", "vd": 4, "region": "seed"},
            {"op": "vredsum.vs", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vse8.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"acc": [200] + [0] * 15,
                 "a": [100, 100, 100, 1, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "seed": [0x5C] + [0xA3] * 15}, res_bytes=16))

    programs.append(P(
        "g49_reduce_e16_logic", "REDUCE",
        "vredand/vredor/vredxor .vs at SEW=16",
        ["vredand.vs", "vredor.vs", "vredxor.vs"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 1, "region": "acc"},
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vle16.v", "vd": 4, "region": "seed"},
            {"op": "vle16.v", "vd": 5, "region": "seed"},
            {"op": "vle16.v", "vd": 6, "region": "seed"},
            {"op": "vredand.vs", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vredor.vs", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vredxor.vs", "vd": 6, "vs2": 2, "vs1": 1},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse16.v", "vs3": 5, "region": "res", "offset": 16},
            {"op": "vse16.v", "vs3": 6, "region": "res", "offset": 32},
        ],
        regions={"acc": _le([0xFFFF, 0, 0, 0, 0, 0, 0, 0], 16),
                 "a": _le([0x00FF, 0x0F0F, 0x3033, 0x4001,
                           0x0080, 0x1000, 0x0200, 0x8400], 16),
                 "seed": _le([0x3C3C] * 8, 16)},
        res_bytes=48))

    programs.append(P(
        "g50_reduce_e32_minmax", "REDUCE",
        "vredminu/vredmax .vs at SEW=32: unsigned and signed extrema "
        "disagree on 0x80000000",
        ["vredminu.vs", "vredmax.vs"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 1, "region": "acc"},
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vle32.v", "vd": 5, "region": "seed"},
            {"op": "vredminu.vs", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vredmax.vs", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse32.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"acc": _le([0x00000005] + [0] * 3, 32),
                 "a": _le([0x00000003, 0x00000007, 0x80000001,
                           0x00000001], 32),
                 "seed": _le([0x87654321] * 4, 32)}, res_bytes=32))

    programs.append(P(
        "g51_reduce_e64_sum_xor", "REDUCE",
        "vredsum/vredxor .vs at SEW=64: two-element folds",
        ["vredsum.vs", "vredxor.vs"],
        sew=64, lmul=0,
        ops=[
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 1, "region": "acc"},
            {"op": "vle64.v", "vd": 2, "region": "a"},
            {"op": "vle64.v", "vd": 4, "region": "seed"},
            {"op": "vle64.v", "vd": 5, "region": "seed"},
            {"op": "vredsum.vs", "vd": 4, "vs2": 2, "vs1": 1},
            {"op": "vredxor.vs", "vd": 5, "vs2": 2, "vs1": 1},
            {"op": "vse64.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vse64.v", "vs3": 5, "region": "res", "offset": 16},
        ],
        regions={"acc": _le([2], 64) + _le([0], 64),
                 "a": _le([0x7FFFFFFFFFFFFFFF, 1], 64),
                 "seed": _le([0x0F0F0F0F0F0F0F0F], 64) * 2}, res_bytes=32))

    # ------------------------------------------------------ REDWIDE (2)
    programs.append(P(
        "g52_redwide_e8_sumu", "REDWIDE",
        "vwredsumu .vs at SEW=8: widening fold with a nonzero SEW=16 "
        "accumulator",
        ["vwredsumu.vs"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 2, "region": "a"},
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 1, "region": "acc"},
            {"op": "vle16.v", "vd": 4, "region": "seed"},
            _cfg(8, 0),
            {"op": "vwredsumu.vs", "vd": 4, "vs2": 2, "vs1": 1},
            _cfg(16, 0),
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": [255, 255, 255, 2, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0],
                 "acc": _le([700], 16) + _le([0] * 7, 16),
                 "seed": _le([0x1234] * 8, 16)}, res_bytes=16))

    programs.append(P(
        "g53_redwide_e32_sum", "REDWIDE",
        "vwredsum .vs at SEW=32: signed widening fold from INT32_MIN into a "
        "negative SEW=64 accumulator; the destination tail element is "
        "policy at 2*SEW granularity",
        ["vwredsum.vs"],
        sew=32, lmul=0, vta=1,
        ops=[
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 1, "region": "acc"},
            {"op": "vle64.v", "vd": 4, "region": "seed"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vwredsum.vs", "vd": 4, "vs2": 2, "vs1": 1},
            _cfg(64, 0),
            {"op": "vse64.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([0x80000000, 0xFFFFFFFF, 0x00000001,
                           0x00000002], 32),
                 "acc": _le([0xFFFFFFFFFFFFFFFF], 64) + _le([0], 64),
                 "seed": _le([0xCAFEBABEDEADBEEF], 64) + _le([0], 64)},
        res_bytes=16))

    # ------------------------------------------------------ LSU (8)
    programs.append(P(
        "g54_lsu_e8_m8_group", "LSU",
        "vle8/vse8 .v at SEW=8 LMUL=m8: a full 128-byte register group "
        "round-trip with distinct data per register",
        ["vle8.v", "vse8.v"],
        sew=8, lmul=3,
        ops=[
            _cfg(8, 3),
            {"op": "vle8.v", "vd": 8, "region": "img"},
            {"op": "vse8.v", "vs3": 8, "region": "res", "offset": 0},
        ],
        regions={"img": [((addr * 7 + 0x13) & 0xFF) for addr in range(128)]},
        res_bytes=128))

    programs.append(P(
        "g55_lsu_e16_m4_group", "LSU",
        "vle16/vse16 .v at SEW=16 LMUL=m4: a 64-element group round-trip",
        ["vle16.v", "vse16.v"],
        sew=16, lmul=2,
        ops=[
            _cfg(16, 2),
            {"op": "vle16.v", "vd": 8, "region": "img"},
            {"op": "vse16.v", "vs3": 8, "region": "res", "offset": 0},
        ],
        regions={"img": _le([(i * 0x2357 + 0x9) & 0xFFFF for i in
                             range(64)], 16)},
        res_bytes=128))

    programs.append(P(
        "g56_lsu_e32_m2_group", "LSU",
        "vle32/vse32 .v at SEW=32 LMUL=m2: an eight-element group round-trip",
        ["vle32.v", "vse32.v"],
        sew=32, lmul=1,
        ops=[
            _cfg(32, 1),
            {"op": "vle32.v", "vd": 6, "region": "img"},
            {"op": "vadd.vv", "vd": 8, "vs2": 6, "vs1": 6},
            {"op": "vse32.v", "vs3": 8, "region": "res", "offset": 0},
        ],
        regions={"img": _le(E32 + E32B, 32)}, res_bytes=64))

    programs.append(P(
        "g57_lsu_e64_masked_load", "LSU",
        "masked vle64 .v (v0.t, vma=0) at SEW=64: masked-off elements keep "
        "the seeded destination",
        ["vle64.v", "vse64.v"],
        sew=64, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(64, 0),
            {"op": "vle64.v", "vd": 4, "region": "seed"},
            {"op": "vle64.v", "vd": 4, "region": "img", "mask": True},
            {"op": "vse64.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"img": _le([0x1122334455667788,
                             0x99AABBCCDDEEFF00], 64),
                 "seed": _le([0xDEAD0000BEEF0000,
                              0xFEED0000FACE0000], 64),
                 "m": [0b00000010, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    programs.append(P(
        "g58_lsu_e32_store_load_overlap", "LSU",
        "vse32 then vle32 from a byte-offset-overlapping address: the load "
        "must observe the stored bytes, reading a rotated window",
        ["vse32.v", "vle32.v"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vse32.v", "vs3": 2, "region": "scratch", "offset": 0},
            {"op": "vle32.v", "vd": 4, "region": "scratch", "offset": 4},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([0x04030201, 0x08070605,
                           0x0C0B0A09, 0x100F0E0D], 32),
                 "scratch": [0xCC] * 32},
        res_bytes=16))

    programs.append(P(
        "g59_lsu_e32_masked_store", "LSU",
        "masked vse32 .v (v0.t) at SEW=32: masked-off lanes leave the "
        "seeded memory bytes untouched",
        ["vse32.v", "vle8.v"],
        sew=32, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vse32.v", "vs3": 2, "region": "scratch", "offset": 0,
             "mask": True},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vle32.v", "vd": 4, "region": "scratch", "offset": 0,
             "mask": True},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([0x11111111, 0x22222222, 0x33333333,
                           0x44444444], 32),
                 "scratch": _le([0xAAAAAAAA] * 4, 32),
                 "seed": _le([0xDDDDDDDD] * 4, 32),
                 "m": [0b00000110, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    programs.append(P(
        "g60_lsu_sew_transition", "LSU",
        "SEW transition flow: load a mask at SEW=8, switch to SEW=32, run a "
        "masked vadd and store the mask result back at SEW=8",
        ["vle8.v", "vse8.v", "vle32.v", "vse32.v", "vadd.vv"],
        sew=8, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vle32.v", "vd": 1, "region": "b"},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 1, "mask": True},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
            _cfg(8, 0),
            {"op": "vse8.v", "vs3": 0, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E32[:4], 32), "b": _le(E32B[:4], 32),
                 "seed": _le([0x0F0F0F0F] * 4, 32),
                 "m": [0b00000101, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=32))

    programs.append(P(
        "g61_lsu_e16_masked_keep_mem", "LSU",
        "masked vle16 .v (v0.t, vma=0) at SEW=16: inactive lanes keep their "
        "seeded values while active lanes load",
        ["vle16.v", "vse16.v"],
        sew=16, lmul=0,
        ops=[
            _cfg(8, 0),
            {"op": "vle8.v", "vd": 0, "region": "m"},
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 4, "region": "seed"},
            {"op": "vle16.v", "vd": 4, "region": "img", "mask": True},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"img": _le([0x0102, 0x0304, 0x0506, 0x0708,
                             0x090A, 0x0B0C, 0x0D0E, 0x0FFF], 16),
                 "seed": _le([0x4000 + i for i in range(8)], 16),
                 "m": [0b10000001, 0, 0, 0, 0, 0, 0, 0,
                       0, 0, 0, 0, 0, 0, 0, 0]},
        res_bytes=16))

    # ------------------------------------------------------ state (3)
    programs.append(P(
        "g62_state_e16_vl0", "STATE",
        "avl = 0 gives vl = 0: vadd executes no elements, the seeded "
        "register is stored unchanged, and csrr vl observes 0",
        ["vsetvli", "vadd.vv", "csrr vl"],
        sew=16, lmul=0,
        ops=[
            _cfg(16, 0),
            {"op": "vle16.v", "vd": 4, "region": "seed"},
            {"op": "vle16.v", "vd": 2, "region": "a"},
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 0},
            {"op": "vsetvli", "avl": 0, "sew": 16, "lmul": 0},
            {"op": "csrr", "csr": "vl", "to": "vl"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 2},
            {"op": "csrr", "csr": "vtype", "to": "vtype"},
            _cfg(16, 0),
            {"op": "vse16.v", "vs3": 4, "region": "res", "offset": 16},
        ],
        regions={"a": _le(E16, 16),
                 "seed": _le([0x5A5A + i for i in range(8)], 16)},
        res_bytes=32))

    programs.append(P(
        "g63_state_e32_m2_avl_trim", "STATE",
        "avl below VLMAX trims vl: an m2 group seeded across two registers "
        "keeps its tail as policy {old, all-ones}, and csrr vl observes the "
        "trim",
        ["vsetvli", "vadd.vv", "csrr vl"],
        sew=32, lmul=1, vta=1,
        ops=[
            {"op": "vsetvli", "avl": "vlmax", "sew": 32, "lmul": 1},
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "vsetvli", "avl": 5, "sew": 32, "lmul": 1},
            {"op": "csrr", "csr": "vl", "to": "vl"},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 2},
            {"op": "vsetvli", "avl": "vlmax", "sew": 32, "lmul": 1},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([1, 2, 3, 4, 5, 0, 0, 0], 32),
                 "seed": _le([0x100, 0x101, 0x102, 0x103, 0x104,
                              0, 0, 0], 32)},
        res_bytes=32))

    programs.append(P(
        "g64_state_e32_vstart_prestart", "STATE",
        "vstart = 2: elements 0-1 are not executed (seeded old values), "
        "elements 2-3 compute, and vstart reads back 0 afterwards",
        ["csrw vstart", "vadd.vv", "csrr vstart"],
        sew=32, lmul=0,
        ops=[
            _cfg(32, 0),
            {"op": "vle32.v", "vd": 4, "region": "seed"},
            {"op": "vle32.v", "vd": 2, "region": "a"},
            {"op": "csrw", "csr": "vstart", "value": 2},
            {"op": "vadd.vv", "vd": 4, "vs2": 2, "vs1": 2},
            {"op": "csrr", "csr": "vstart", "to": "vstart_after"},
            {"op": "vse32.v", "vs3": 4, "region": "res", "offset": 0},
        ],
        regions={"a": _le([0xA1, 0xA2, 0xA3, 0xA4], 32),
                 "seed": _le([0xB1, 0xB2, 0xB3, 0xB4], 32)},
        res_bytes=16))

    return programs


def validate(programs):
    """Record-time structural checks with named failures."""
    errors = []
    if len(programs) != 64:
        errors.append("expected 64 definitions, found %d" % len(programs))
    names = set()
    keys = {}
    seen_sig = {}
    import mosaic.vec_oracle as vec_oracle
    results = []
    for defn in programs:
        name = defn["name"]
        if name in names:
            errors.append("duplicate program name %r" % name)
        names.add(name)
        try:
            run = vec_oracle.run_program(defn)
        except vec_oracle.OracleError as exc:
            errors.append("%s: %s" % (name, exc))
            continue
        if run.traps:
            errors.append("%s: would trap %s; the recorded corpus must be "
                          "trap-free" % (name, run.traps))
        sig = vec_oracle.signature_words(defn, run)
        if len(set(sig)) < 2:
            errors.append("%s: all four signature words are equal" % name)
        key = vec_oracle.semantic_key(defn)
        if key in keys:
            errors.append("%s duplicates the op path of %s"
                          % (name, keys[key]))
        keys[key] = name
        if tuple(sig) in seen_sig:
            errors.append("%s and %s have identical signatures; one of them "
                          "tests nothing new" % (name, seen_sig[tuple(sig)]))
        seen_sig[tuple(sig)] = name
        blocks = run.defined_blocks()
        if not blocks:
            errors.append("%s: no defined result bytes" % name)
        results.append({"defn": defn, "run": run, "sig": sig})
    return results, errors
