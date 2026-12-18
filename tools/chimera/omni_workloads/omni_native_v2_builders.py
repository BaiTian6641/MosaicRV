#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Wave 25 / Wave 27 Chimera-Omni Native v2 Pack Builders (`x86_64_omni_v2` & `aarch64_omni_v2`).

Closes real Clang `-O2 -msse4.2 -mavx2` x86-64 (324/324 insns = 100.0%) + full freestanding
x86-64 CoreMark 1.0 & Dhrystone 2.2 execution (`<=1024` ParseVM insns, `<=512` templates,
`<=128` worst-case ParseVM steps), and real Clang `-O2` AArch64 (276/276 insns = 100.0%) +
full freestanding AArch64 CoreMark 1.0 & Dhrystone 2.2 execution, WITHOUT modifying any of
the 6 frozen W24 packs!

Both packs are strictly R01-clean (generic ParseVM + SRAM LUT + Emitter tables only).
"""
from __future__ import annotations

import json
import pathlib
import sys
from typing import Any, Callable, Dict, List, Optional, Tuple

_THIS_DIR = pathlib.Path(__file__).resolve().parent
_CHIMERA_DIR = _THIS_DIR.parent
_REPO_ROOT = _CHIMERA_DIR.parent.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))
if str(_CHIMERA_DIR) not in sys.path:
    sys.path.insert(0, str(_CHIMERA_DIR))

from tools.chimera.omni_workloads import omni_pack_validator as ov  # noqa: E402
from tools.chimera.omni_workloads.pack_builders import _base_pack, _tpl  # noqa: E402


def _x64_v26(
    dst: int = 7,
    rs1: int = 7,
    rs2: int = 7,
    imm_mode: int = 0,
    fixed_r: int = 0,
    imm13: int = 0,
) -> int:
    # alt_tmp=0 -> tmp5=x29 (sel=5), tmp6=x30 (sel=6); guest rax..r15 -> x8..x23 (disjoint!)
    return (
        0x80000000
        | (dst & 0x7)
        | ((rs1 & 0x7) << 3)
        | ((rs2 & 0x7) << 6)
        | ((imm_mode & 0x7) << 9)
        | ((fixed_r & 0x1F) << 12)
        | ((imm13 & 0x1FFF) << 17)
    )


X86_CC_TO_CMOV_COND4: Dict[int, int] = {
    0x0: 15,  # O:  OF == 1
    0x1: 7,   # NO: OF == 0
    0x2: 2,   # B:  CF == 1
    0x3: 3,   # AE: CF == 0
    0x4: 0,   # E:  ZF == 1
    0x5: 1,   # NE: ZF == 0
    0x6: 9,   # BE: CF == 1 || ZF == 1
    0x7: 10,  # A:  CF == 0 && ZF == 0
    0x8: 13,  # S:  SF == 1
    0x9: 14,  # NS: SF == 0
    0xC: 4,   # L:  SF != OF
    0xD: 5,   # GE: SF == OF
    0xE: 6,   # LE: ZF == 1 || SF != OF
    0xF: 8,   # G:  ZF == 0 && SF == OF
}

X86_CC_INV: Dict[int, int] = {k: (k ^ 1) for k in X86_CC_TO_CMOV_COND4}


def _x86_br_cond_fields(cc: int) -> Tuple[int, bool, bool]:
    if cc == 0x0:
        return 7, True, False
    if cc == 0x1:
        return 7, True, True
    c4 = X86_CC_TO_CMOV_COND4[cc]
    return (c4 & 0x7), bool((c4 >> 3) & 1), False


def build_x86_64_omni_v2_pack() -> Dict[str, Any]:
    tpls: Dict[str, Dict[str, Any]] = {}

    def add_tpl(name: str, d: Dict[str, Any]) -> int:
        assert name not in tpls, f"Duplicate template name {name}"
        tid = d["id"]
        for k, v in tpls.items():
            assert v["id"] != tid, f"Duplicate tid {tid} between {name} and {k}"
        tpls[name] = d
        return tid

    def alu_tpl(
        tid: int,
        name: str,
        rop: str,
        desc: int,
        *,
        use_imm: bool = False,
        amode: Optional[int] = None,
        wr_aux6: bool = False,
        rd_aux6: bool = False,
        push_arity: int = 1,
        native_op: Optional[int] = None,
        cat: str = "x64_alu",
    ) -> int:
        ex: Dict[str, Any] = {"imm32": f"0x{desc:08X}", "use_imm": use_imm}
        if amode is not None:
            ex["amode"] = amode
        if native_op is not None:
            ex["native_op"] = native_op
        d = _tpl(tid, cat, rop, push_arity=push_arity, op0_extra=ex, gmin=1, gmax=15)
        if wr_aux6:
            d["wr_aux6"] = True
        if rd_aux6:
            d["rd_aux6"] = True
        return add_tpl(name, d)

    def mem_ld_tpl(tid: int, name: str, rop: str, width: str, desc: int) -> int:
        d = _tpl(
            tid, "x64_mem", rop, uop_class="UOP_LOAD", width=width, push_arity=1,
            op0_extra={"imm32": f"0x{desc:08X}"}, req_ztso=True, ztso_ord=True, gmin=1, gmax=15,
        )
        return add_tpl(name, d)

    def mem_st_tpl(tid: int, name: str, rop: str, width: str, desc: int) -> int:
        d = _tpl(
            tid, "x64_mem", rop, uop_class="UOP_STORE", width=width, push_arity=0,
            op0_extra={"imm32": f"0x{desc:08X}"}, req_ztso=True, ztso_ord=True, gmin=1, gmax=15,
        )
        return add_tpl(name, d)

    def md_tpl(tid: int, name: str, rop: str, width: str, desc: int, *, zext32: bool = False) -> int:
        ex: Dict[str, Any] = {"imm32": f"0x{desc:08X}"}
        if zext32:
            ex["zext32"] = True
        d = _tpl(tid, "x64_mul", rop, uop_class="UOP_MULDIV", width=width, push_arity=1, op0_extra=ex, gmin=1, gmax=15)
        if zext32:
            d["zext32"] = True
        return add_tpl(name, d)

    # =========================================================================
    # IDs 0..44: Preserve ALL 45 Wave 25 canonical names (wired to real v2.6 ops!)
    # =========================================================================
    add_tpl("T_X64_NOP", _tpl(0, "x64_ctrl", "BR_NOP", uop_class="UOP_BRANCH", gmin=1, gmax=15))
    alu_tpl(1,  "T_X64_TEST",     "ALU_AND",   _x64_v26(7, 0, 2, 0), amode=4, wr_aux6=True, push_arity=0)
    alu_tpl(2,  "T_X64_MOV",      "ALU_PASSB", _x64_v26(0, 7, 2, 0), amode=4, cat="x64_mov")
    alu_tpl(3,  "T_X64_MOV_IMM",  "ALU_PASSB", _x64_v26(0, 7, 7, 0), use_imm=True, amode=4, cat="x64_mov")
    alu_tpl(4,  "T_X64_MOVZX",    "ALU_AND",   _x64_v26(2, 0, 7, 2, imm13=0xFF), use_imm=True, amode=4, cat="x64_mov")
    alu_tpl(5,  "T_X64_LEA",      "ALU_ADDW",  _x64_v26(2, 1, 7, 0), use_imm=True, amode=4, cat="x64_mov")
    md_tpl(6,   "T_X64_IMUL",     "MD_MULW",   "32b", _x64_v26(2, 2, 0, 0), zext32=True)
    alu_tpl(7,  "T_X64_ALU_GRP1", "ALU_ADDW",  _x64_v26(0, 0, 7, 0), use_imm=True, amode=4, wr_aux6=True)
    alu_tpl(8,  "T_X64_ADD",      "ALU_ADDW",  _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True)
    alu_tpl(9,  "T_X64_OR",       "ALU_OR",    _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True)
    alu_tpl(10, "T_X64_ADC",      "ALU_ADDW",  _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True, rd_aux6=True)
    alu_tpl(11, "T_X64_SBB",      "ALU_SUBW",  _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True, rd_aux6=True)
    alu_tpl(12, "T_X64_AND",      "ALU_AND",   _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True)
    alu_tpl(13, "T_X64_SUB",      "ALU_SUBW",  _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True)
    alu_tpl(14, "T_X64_XOR",      "ALU_XOR",   _x64_v26(0, 0, 2, 0), amode=4, wr_aux6=True)
    alu_tpl(15, "T_X64_CMP",      "ALU_SUBW",  _x64_v26(7, 0, 2, 0), amode=4, wr_aux6=True, push_arity=0)
    add_tpl("T_X64_PUSH", _tpl(16, "x64_stack", "MEM_SD", uop_class="UOP_STORE", width="64b", req_ztso=True, ztso_ord=True, gmin=1, gmax=2))
    add_tpl("T_X64_POP",  _tpl(17, "x64_stack", "MEM_LD", uop_class="UOP_LOAD",  width="64b", req_ztso=True, ztso_ord=True, gmin=1, gmax=2))
    alu_tpl(18, "T_X64_SHIFT",    "ALU_SLLW",  _x64_v26(0, 0, 7, 0), use_imm=True, amode=4, wr_aux6=True, cat="x64_shift")
    alu_tpl(19, "T_X64_ROT",      "ALU_ROLW",  _x64_v26(0, 0, 7, 0), use_imm=True, amode=4, cat="x64_zbb")
    alu_tpl(20, "T_X64_NOT_NEG",  "ALU_SUBW",  _x64_v26(0, 7, 0, 0), amode=4, wr_aux6=True)
    alu_tpl(21, "T_X64_INC_DEC",  "ALU_ADDW",  _x64_v26(0, 0, 7, 2, imm13=1), use_imm=True, amode=4, wr_aux6=True)
    alu_tpl(22, "T_X64_CMOVCC",   "ALU_CMOV_AUX6", _x64_v26(2, 2, 0, 0), amode=7, rd_aux6=True, native_op=0, cat="x64_zicond")
    alu_tpl(23, "T_X64_SETCC",    "ALU_CMOV_AUX6", _x64_v26(0, 7, 7, 0), amode=7, rd_aux6=True, native_op=16)
    alu_tpl(24, "T_X64_POPCNT",   "ALU_CPOPW", _x64_v26(2, 0, 7, 0), amode=4, wr_aux6=True, cat="x64_zbb")
    add_tpl("T_X64_JCC8",  {**_tpl(25, "x64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", op0_extra={"aux": 0, "flag1": False, "br_op1": False, "imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"}, gmin=2, gmax=3), "rd_aux6": True})
    add_tpl("T_X64_JCC32", {**_tpl(26, "x64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", op0_extra={"aux": 0, "flag1": False, "br_op1": False, "imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"}, gmin=6, gmax=7), "rd_aux6": True})
    add_tpl("T_X64_JMP8",  _tpl(27, "x64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"}, gmin=2, gmax=3))
    add_tpl("T_X64_JMP32", _tpl(28, "x64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"}, gmin=5, gmax=6))
    add_tpl("T_X64_CALL",  _tpl(29, "x64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"flag1": True, "imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"}, gmin=5, gmax=5))
    add_tpl("T_X64_RET",   _tpl(30, "x64_br", "BR_RET", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"aux": 1, "imm32": f"0x{_x64_v26(7, 5, 7, 2, imm13=0):08X}"}, gmin=1, gmax=1))
    add_tpl("T_X64_VMOVD",        _tpl(31, "x64_avx2", "RVV_VMV_V_X",     uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11))
    add_tpl("T_X64_VMOVDQ_LD",    _tpl(32, "x64_avx2", "RVV_VLE32",       uop_class="UOP_VEC", width="v128_i32", req_ztso=True, ztso_ord=True, gmin=4, gmax=11))
    add_tpl("T_X64_VMOVDQ_ST",    _tpl(33, "x64_avx2", "RVV_VSE32",       uop_class="UOP_VEC", width="v128_i32", req_ztso=True, ztso_ord=True, gmin=4, gmax=11))
    add_tpl("T_X64_VPADDD",       _tpl(34, "x64_avx2", "RVV_VADD_VV",     uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11))
    add_tpl("T_X64_VPAND",        _tpl(35, "x64_avx2", "RVV_VAND_VV",     uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11))
    add_tpl("T_X64_VPXOR",        _tpl(36, "x64_avx2", "RVV_VXOR_VV",     uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=11))
    add_tpl("T_X64_VPSHUFD",      _tpl(37, "x64_avx2", "RVV_VRGATHER_VV", uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12))
    add_tpl("T_X64_VPSHIFT_IMM",  _tpl(38, "x64_avx2", "RVV_VSRL_VX",     uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12))
    add_tpl("T_X64_VZEROUPPER",   _tpl(39, "x64_avx2", "BR_NOP",          uop_class="UOP_VEC", width="void",     gmin=3, gmax=3))
    add_tpl("T_X64_VPMULLD",      _tpl(40, "x64_avx2", "RVV_VMUL_VV",     uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12))
    add_tpl("T_X64_VPSLLVD",      _tpl(41, "x64_avx2", "RVV_VSLL_VX",     uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12))
    add_tpl("T_X64_VPBROADCASTD", _tpl(42, "x64_avx2", "RVV_VMV_V_X",     uop_class="UOP_VEC", width="v128_i32", gmin=5, gmax=12))
    add_tpl("T_X64_VPERM_BLEND",  _tpl(43, "x64_avx2", "RVV_VMERGE_VVM",  uop_class="UOP_VEC", width="v128_i32", gmin=6, gmax=13))
    add_tpl("T_X64_VPEXT_INS",    _tpl(44, "x64_avx2", "RVV_VSLIDEDOWN",  uop_class="UOP_VEC", width="v128_i32", gmin=6, gmax=13))

    cur_id = 45
    def alloc_id() -> int:
        nonlocal cur_id
        t = cur_id
        cur_id += 1
        return t

    def add_merge_8_or_16(prefix_name: str, sz: int, dst_sel: int) -> None:
        alu_tpl(alloc_id(), f"{prefix_name}_M1", "ALU_XOR", _x64_v26(5, dst_sel, 5, 0))
        if sz == 1:
            alu_tpl(alloc_id(), f"{prefix_name}_M2", "ALU_AND", _x64_v26(5, 5, 7, 2, imm13=0xFF), use_imm=True)
        else:
            alu_tpl(alloc_id(), f"{prefix_name}_M2", "ALU_ZEXT_H", _x64_v26(5, 5, 7, 0))
        alu_tpl(alloc_id(), f"{prefix_name}_M3", "ALU_XOR", _x64_v26(dst_sel, dst_sel, 5, 0))

    # =========================================================================
    # System, Stack, Control Flow (`aux: 1` on BR_RET/BR_JALR preserves byte-aligned LSB!)
    # =========================================================================
    t_syscall = add_tpl(
        "T_X64_SYSCALL",
        {**_tpl(alloc_id(), "x64_ctrl", "SYS_INTERCEPT", uop_class="UOP_SYSTEM", gmin=2, gmax=2), "is_sys_intercept": True},
    )

    t_push_r = alu_tpl(alloc_id(), "T_X64_PUSH_R0", "ALU_ADD", _x64_v26(4, 4, 7, 2, fixed_r=12, imm13=(-8 & 0x1FFF)), use_imm=True, cat="x64_stack")
    mem_st_tpl(alloc_id(), "T_X64_PUSH_R1", "MEM_SD", "64b", _x64_v26(7, 4, 0, 2, fixed_r=12, imm13=0))

    t_pop_r = mem_ld_tpl(alloc_id(), "T_X64_POP_R0", "MEM_LD", "64b", _x64_v26(5, 4, 7, 2, fixed_r=12, imm13=0))
    alu_tpl(alloc_id(), "T_X64_POP_R1", "ALU_ADD", _x64_v26(4, 4, 7, 2, fixed_r=12, imm13=8), use_imm=True, cat="x64_stack")
    alu_tpl(alloc_id(), "T_X64_POP_R2", "ALU_PASSB", _x64_v26(0, 7, 5, 0), cat="x64_stack")
    t_pop_r_fast = mem_ld_tpl(alloc_id(), "T_X64_POP_RF0", "MEM_LD", "64b", _x64_v26(0, 4, 7, 2, fixed_r=12, imm13=0))
    alu_tpl(alloc_id(), "T_X64_POP_RF1", "ALU_ADD", _x64_v26(4, 4, 7, 2, fixed_r=12, imm13=8), use_imm=True, cat="x64_stack")

    t_call_rel32 = alu_tpl(alloc_id(), "T_X64_CALL0", "ALU_ADD", _x64_v26(4, 4, 7, 2, fixed_r=12, imm13=(-8 & 0x1FFF)), use_imm=True, cat="x64_br")
    alu_tpl(alloc_id(), "T_X64_CALL1", "ALU_ADD", _x64_v26(5, 7, 7, 4, imm13=1), use_imm=True, cat="x64_br")
    mem_st_tpl(alloc_id(), "T_X64_CALL2", "MEM_SD", "64b", _x64_v26(7, 4, 5, 2, fixed_r=12, imm13=0))
    add_tpl("T_X64_CALL3", _tpl(alloc_id(), "x64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"flag1": True, "imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"}, gmin=5, gmax=6))

    t_call_rm_reg = alu_tpl(alloc_id(), "T_X64_CALLR0", "ALU_ADD", _x64_v26(4, 4, 7, 2, fixed_r=12, imm13=(-8 & 0x1FFF)), use_imm=True, cat="x64_br")
    alu_tpl(alloc_id(), "T_X64_CALLR1", "ALU_ADD", _x64_v26(5, 7, 7, 4, imm13=1), use_imm=True, cat="x64_br")
    mem_st_tpl(alloc_id(), "T_X64_CALLR2", "MEM_SD", "64b", _x64_v26(7, 4, 5, 2, fixed_r=12, imm13=0))
    add_tpl("T_X64_CALLR3", _tpl(alloc_id(), "x64_br", "BR_JALR", uop_class="UOP_BRANCH", push_arity=1, op0_extra={"aux": 1, "imm32": f"0x{_x64_v26(5, 0, 7, 2, imm13=0):08X}"}, gmin=2, gmax=4))

    t_ret = mem_ld_tpl(alloc_id(), "T_X64_RET0", "MEM_LD", "64b", _x64_v26(5, 4, 7, 2, fixed_r=12, imm13=0))
    alu_tpl(alloc_id(), "T_X64_RET1", "ALU_ADD", _x64_v26(4, 4, 7, 2, fixed_r=12, imm13=8), use_imm=True, cat="x64_br")
    add_tpl("T_X64_RET2", _tpl(alloc_id(), "x64_br", "BR_RET", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"aux": 1, "imm32": f"0x{_x64_v26(7, 5, 7, 2, imm13=0):08X}"}, gmin=1, gmax=2))

    # Dense Jcc runs: cc in 0..9 and cc in 12..15
    jcc_base_0_9 = cur_id
    for cc in range(10):
        aux_c, fl1, bop1 = _x86_br_cond_fields(cc)
        add_tpl(
            f"T_X64_JCC_{cc:X}",
            {**_tpl(alloc_id(), "x64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH",
                    op0_extra={"aux": aux_c, "flag1": fl1, "br_op1": bop1, "imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"},
                    gmin=2, gmax=7), "rd_aux6": True},
        )
    jcc_base_12_15 = cur_id
    for cc in range(12, 16):
        aux_c, fl1, bop1 = _x86_br_cond_fields(cc)
        add_tpl(
            f"T_X64_JCC_{cc:X}",
            {**_tpl(alloc_id(), "x64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH",
                    op0_extra={"aux": aux_c, "flag1": fl1, "br_op1": bop1, "imm32": f"0x{_x64_v26(7, 7, 7, 4):08X}"},
                    gmin=2, gmax=7), "rd_aux6": True},
        )

    # Dense CMOVcc runs for cc in 2..15
    cmov64_base_2_15 = cur_id
    for cc in range(2, 16):
        c4 = X86_CC_TO_CMOV_COND4.get(cc, 0)
        alu_tpl(alloc_id(), f"T_X64_CMOV64_{cc:X}", "ALU_CMOV_AUX6", _x64_v26(2, 2, 0, 0), amode=7, rd_aux6=True, native_op=c4, cat="x64_zicond")

    cmov32_base_2_15 = cur_id
    for cc in range(2, 16):
        c4 = X86_CC_TO_CMOV_COND4.get(cc, 0)
        alu_tpl(alloc_id(), f"T_X64_CMOV32_{cc:X}_0", "ALU_CMOV_AUX6", _x64_v26(2, 2, 0, 0), amode=7, rd_aux6=True, native_op=c4, cat="x64_zicond")
        alu_tpl(alloc_id(), f"T_X64_CMOV32_{cc:X}_1", "ALU_ADD_UW",    _x64_v26(2, 2, 7, 0), amode=4, cat="x64_zicond")

    # Non-interleaved SETcc
    setcc_reg_2_5_base = cur_id
    for cc in (0x2, 0x3, 0x4, 0x5):
        inv_c4 = X86_CC_TO_CMOV_COND4[X86_CC_INV[cc]]
        alu_tpl(alloc_id(), f"T_X64_SET_{cc:X}_R0", "ALU_CMOV_AUX6", _x64_v26(5, 7, 7, 0), amode=7, rd_aux6=True, native_op=(16 | inv_c4))
        add_merge_8_or_16(f"T_X64_SET_{cc:X}_R", 1, 0)
    setcc_mem_2_5_base = cur_id
    for cc in (0x2, 0x3, 0x4, 0x5):
        inv_c4 = X86_CC_TO_CMOV_COND4[X86_CC_INV[cc]]
        alu_tpl(alloc_id(), f"T_X64_SET_{cc:X}_M0", "ALU_CMOV_AUX6", _x64_v26(5, 7, 7, 0), amode=7, rd_aux6=True, native_op=(16 | inv_c4))
        mem_st_tpl(alloc_id(), f"T_X64_SET_{cc:X}_M1", "MEM_SB", "8b", _x64_v26(7, 1, 5, 0))
    inv_f = X86_CC_TO_CMOV_COND4[X86_CC_INV[0xF]]
    setcc_reg_f = alu_tpl(alloc_id(), "T_X64_SET_F_R0", "ALU_CMOV_AUX6", _x64_v26(5, 7, 7, 0), amode=7, rd_aux6=True, native_op=(16 | inv_f))
    add_merge_8_or_16("T_X64_SET_F_R", 1, 0)
    setcc_mem_f = alu_tpl(alloc_id(), "T_X64_SET_F_M0", "ALU_CMOV_AUX6", _x64_v26(5, 7, 7, 0), amode=7, rd_aux6=True, native_op=(16 | inv_f))
    mem_st_tpl(alloc_id(), "T_X64_SET_F_M1", "MEM_SB", "8b", _x64_v26(7, 1, 5, 0))

    # =========================================================================
    # Standard 8 ALU ops
    # =========================================================================
    ALU32_ROPS = {0: "ALU_ADDW", 1: "ALU_OR", 2: "ALU_ADDW", 3: "ALU_SUBW", 4: "ALU_AND", 5: "ALU_SUBW", 6: "ALU_XOR", 7: "ALU_SUBW"}
    ALU64_ROPS = {0: "ALU_ADD",  1: "ALU_OR", 2: "ALU_ADD",  3: "ALU_SUB",  4: "ALU_AND", 5: "ALU_SUB",  6: "ALU_XOR", 7: "ALU_SUB"}

    alu64_rmr_base = cur_id
    for aop in range(8):
        rd_c = aop in (2, 3)
        is_cmp = (aop == 7)
        alu_tpl(alloc_id(), f"T_X64_ALU64_RMR_{aop}", ALU64_ROPS[aop], _x64_v26(7 if is_cmp else 0, 0, 2, 0), amode=0, wr_aux6=True, rd_aux6=rd_c, push_arity=0 if is_cmp else 1)

    alu32_imm_1_base = cur_id
    for aop in range(1, 8):
        rd_c = aop in (2, 3)
        is_cmp = (aop == 7)
        alu_tpl(alloc_id(), f"T_X64_ALU32_IMM_{aop}", ALU32_ROPS[aop], _x64_v26(7 if is_cmp else 0, 0, 7, 0), use_imm=True, amode=4, wr_aux6=True, rd_aux6=rd_c, push_arity=0 if is_cmp else 1)

    alu64_imm_base = cur_id
    for aop in range(8):
        rd_c = aop in (2, 3)
        is_cmp = (aop == 7)
        alu_tpl(alloc_id(), f"T_X64_ALU64_IMM_{aop}", ALU64_ROPS[aop], _x64_v26(7 if is_cmp else 0, 0, 7, 0), use_imm=True, amode=0, wr_aux6=True, rd_aux6=rd_c, push_arity=0 if is_cmp else 1)

    alu16_rmr_0_2_base = cur_id
    alu_rm_r_16: Dict[int, int] = {}
    for aop in (0, 1, 2, 5):
        t16 = alu_tpl(alloc_id(), f"T_X64_ALU16_RMR_{aop}_0", ALU64_ROPS[aop], _x64_v26(5, 0, 2, 0), amode=2, wr_aux6=True, rd_aux6=(aop in (2, 3)))
        add_merge_8_or_16(f"T_X64_ALU16_RMR_{aop}", 2, 0)
        alu_rm_r_16[aop] = t16
    alu_rm_r_16[7]  = alu_tpl(alloc_id(), "T_X64_CMP16_RMR", "ALU_SUB", _x64_v26(7, 0, 2, 0), amode=2, wr_aux6=True, push_arity=0)
    alu_rm_imm_16_7 = alu_tpl(alloc_id(), "T_X64_CMP16_IMM", "ALU_SUB", _x64_v26(7, 0, 7, 0), use_imm=True, amode=2, wr_aux6=True, push_arity=0)

    alu8_rmr_0_1_base = cur_id
    alu_rm_r_8: Dict[int, int] = {}
    for aop in (0, 1, 4, 6):
        t8 = alu_tpl(alloc_id(), f"T_X64_ALU8_RMR_{aop}_0", ALU64_ROPS[aop], _x64_v26(5, 0, 2, 0), amode=1, wr_aux6=True)
        add_merge_8_or_16(f"T_X64_ALU8_RMR_{aop}", 1, 0)
        alu_rm_r_8[aop] = t8
    alu8_rmr_4_6_base = alu_rm_r_8[4]
    alu_rm_r_8[7] = alu_tpl(alloc_id(), "T_X64_CMP8_RMR", "ALU_SUB", _x64_v26(7, 0, 2, 0), amode=1, wr_aux6=True, push_arity=0)

    alu8_imm_0_4_base = cur_id
    alu_rm_imm_8: Dict[int, int] = {}
    for aop in (0, 4):
        ti8 = alu_tpl(alloc_id(), f"T_X64_ALU8_IMM_{aop}_0", ALU64_ROPS[aop], _x64_v26(5, 0, 7, 0), use_imm=True, amode=1, wr_aux6=True)
        add_merge_8_or_16(f"T_X64_ALU8_IMM_{aop}", 1, 0)
        alu_rm_imm_8[aop] = ti8
    alu_rm_imm_8[7] = alu_tpl(alloc_id(), "T_X64_CMP8_IMM", "ALU_SUB", _x64_v26(7, 0, 7, 0), use_imm=True, amode=1, wr_aux6=True, push_arity=0)

    # Consecutive TEST16 ({REX.W,pfx66}==01) & TEST64 ({REX.W,pfx66}==10)!
    t_test8_rmr  = alu_tpl(alloc_id(), "T_X64_TEST8_RMR",  "ALU_AND", _x64_v26(7, 0, 2, 0), amode=1, wr_aux6=True, push_arity=0)
    t_test16_rmr = alu_tpl(alloc_id(), "T_X64_TEST16_RMR", "ALU_AND", _x64_v26(7, 0, 2, 0), amode=2, wr_aux6=True, push_arity=0)
    t_test64_rmr = alu_tpl(alloc_id(), "T_X64_TEST64_RMR", "ALU_AND", _x64_v26(7, 0, 2, 0), amode=0, wr_aux6=True, push_arity=0)
    assert t_test64_rmr == t_test16_rmr + 1
    test_rm_imm1 = alu_tpl(alloc_id(), "T_X64_TEST8_IMM",  "ALU_AND", _x64_v26(7, 0, 7, 0), use_imm=True, amode=1, wr_aux6=True, push_arity=0)
    test_rm_imm4 = alu_tpl(alloc_id(), "T_X64_TEST32_IMM", "ALU_AND", _x64_v26(7, 0, 7, 0), use_imm=True, amode=4, wr_aux6=True, push_arity=0)

    mov_rm_r_64 = alu_tpl(alloc_id(), "T_X64_MOV64_RMR", "ALU_PASSB", _x64_v26(0, 7, 2, 0), cat="x64_mov")
    mov_rm_r_8  = alu_tpl(alloc_id(), "T_X64_MOV8_RMR_0", "ALU_PASSB", _x64_v26(5, 7, 2, 0), cat="x64_mov")
    add_merge_8_or_16("T_X64_MOV8_RMR", 1, 0)
    mov_r_rm_32 = alu_tpl(alloc_id(), "T_X64_MOV32_RRM", "ALU_PASSB", _x64_v26(2, 7, 0, 0), amode=4, cat="x64_mov")
    mov_r_rm_64 = alu_tpl(alloc_id(), "T_X64_MOV64_RRM", "ALU_PASSB", _x64_v26(2, 7, 0, 0), cat="x64_mov")
    assert mov_r_rm_64 == mov_r_rm_32 + 1

    mov_r_imm_64 = alu_tpl(alloc_id(), "T_X64_MOV64_IMM", "ALU_PASSB", _x64_v26(0, 7, 7, 0), use_imm=True, cat="x64_mov")
    mov_r_imm_64_abs = alu_tpl(alloc_id(), "T_X64_MOV64_ABS0", "ALU_PASSB", _x64_v26(5, 7, 7, 6, imm13=3), use_imm=True, cat="x64_mov")
    alu_tpl(alloc_id(), "T_X64_MOV64_ABS1", "ALU_SLL",    _x64_v26(5, 5, 7, 2, imm13=32), use_imm=True, cat="x64_mov")
    alu_tpl(alloc_id(), "T_X64_MOV64_ABS2", "ALU_PASSB",  _x64_v26(0, 7, 7, 7, imm13=3), use_imm=True, cat="x64_mov")
    alu_tpl(alloc_id(), "T_X64_MOV64_ABS3", "ALU_ADD_UW", _x64_v26(0, 0, 5, 0), cat="x64_mov")
    mov_r_imm_16 = alu_tpl(alloc_id(), "T_X64_MOV16_IMM_0", "ALU_PASSB", _x64_v26(5, 7, 7, 0), use_imm=True, cat="x64_mov")
    add_merge_8_or_16("T_X64_MOV16_IMM", 2, 0)
    mov_r_imm_8  = alu_tpl(alloc_id(), "T_X64_MOV8_IMM_0", "ALU_PASSB", _x64_v26(5, 7, 7, 0), use_imm=True, cat="x64_mov")
    add_merge_8_or_16("T_X64_MOV8_IMM", 1, 0)

    t_movzb_32 = 4
    t_movzb_ah = alu_tpl(alloc_id(), "T_X64_MOVZB_AH0", "ALU_SRL", _x64_v26(5, 0, 7, 2, imm13=8), use_imm=True, cat="x64_mov")
    alu_tpl(alloc_id(), "T_X64_MOVZB_AH1", "ALU_AND", _x64_v26(2, 5, 7, 2, imm13=0xFF), use_imm=True, amode=4, cat="x64_mov")
    t_movzw_32 = alu_tpl(alloc_id(), "T_X64_MOVZW32_R", "ALU_ZEXT_H", _x64_v26(2, 0, 7, 0), amode=4, cat="x64_mov")
    t_movsb_32 = alu_tpl(alloc_id(), "T_X64_MOVSB32_R", "ALU_SEXT_B", _x64_v26(2, 0, 7, 0), amode=4, cat="x64_mov")
    t_movsw_32 = alu_tpl(alloc_id(), "T_X64_MOVSW32_R", "ALU_SEXT_H", _x64_v26(2, 0, 7, 0), amode=4, cat="x64_mov")
    assert t_movsb_32 == t_movzw_32 + 1 and t_movsw_32 == t_movzw_32 + 2
    t_movsw_64 = alu_tpl(alloc_id(), "T_X64_MOVSW64_R", "ALU_SEXT_H", _x64_v26(2, 0, 7, 0), cat="x64_mov")
    t_movsxd_r = alu_tpl(alloc_id(), "T_X64_MOVSXD_R",  "ALU_ADDW",   _x64_v26(2, 0, 7, 0), cat="x64_mov")

    # Dense shifts
    t_ror32_i = alu_tpl(alloc_id(), "T_X64_ROR32_I", "ALU_RORW", _x64_v26(0, 0, 7, 0), use_imm=True, amode=4, cat="x64_zbb")
    sh_imm_32_4_7_base = cur_id
    for sub, rop in [(4, "ALU_SLLW"), (5, "ALU_SRLW"), (6, "ALU_SLLW"), (7, "ALU_SRAW")]:
        alu_tpl(alloc_id(), f"T_X64_SH32_I_{sub}", rop, _x64_v26(0, 0, 7, 0), use_imm=True, amode=4, wr_aux6=True, cat="x64_shift")

    sh_imm_64_base = cur_id
    for sub, rop in [(4, "ALU_SLL"), (5, "ALU_SRL"), (6, "ALU_SLL"), (7, "ALU_SRA")]:
        alu_tpl(alloc_id(), f"T_X64_SH64_I_{sub}", rop, _x64_v26(0, 0, 7, 0), use_imm=True, amode=0, wr_aux6=True, cat="x64_shift")

    sh_cl_32_base = cur_id
    for sub, rop, wrf, cat_s in [
        (0, "ALU_ROLW", False, "x64_zbb"),
        (1, "ALU_RORW", False, "x64_zbb"),
        (2, "ALU_ROLW", False, "x64_zbb"),
        (3, "ALU_RORW", False, "x64_zbb"),
        (4, "ALU_SLLW", True,  "x64_shift"),
        (5, "ALU_SRLW", True,  "x64_shift"),
        (6, "ALU_SLLW", True,  "x64_shift"),
        (7, "ALU_SRAW", True,  "x64_shift"),
    ]:
        alu_tpl(alloc_id(), f"T_X64_SH32_C_{sub}", rop, _x64_v26(0, 0, 4, 0, fixed_r=9), amode=4, wr_aux6=wrf, cat=cat_s)

    sh_cl_64_base = cur_id
    alu_tpl(alloc_id(), "T_X64_SHL64_C", "ALU_SLL", _x64_v26(0, 0, 4, 0, fixed_r=9), amode=0, wr_aux6=True, cat="x64_shift")
    alu_tpl(alloc_id(), "T_X64_SHR64_C", "ALU_SRL", _x64_v26(0, 0, 4, 0, fixed_r=9), amode=0, wr_aux6=True, cat="x64_shift")

    t_shr8_i = alu_tpl(alloc_id(), "T_X64_SHR8_I0", "ALU_AND", _x64_v26(5, 0, 7, 2, imm13=0xFF), use_imm=True, cat="x64_shift")
    alu_tpl(alloc_id(), "T_X64_SHR8_I1", "ALU_SRL", _x64_v26(5, 5, 7, 0), use_imm=True, amode=1, wr_aux6=True, cat="x64_shift")
    alu_tpl(alloc_id(), "T_X64_SHR8_I2", "ALU_AND", _x64_v26(0, 0, 7, 2, imm13=(-256 & 0x1FFF)), use_imm=True, cat="x64_shift")
    alu_tpl(alloc_id(), "T_X64_SHR8_I3", "ALU_OR",  _x64_v26(0, 0, 5, 0), cat="x64_shift")

    t_rol8_m_base = mem_ld_tpl(alloc_id(), "T_X64_ROL8_M0", "MEM_LBU", "8b", _x64_v26(5, 1, 7, 7, imm13=1))
    alu_tpl(alloc_id(), "T_X64_ROL8_M1", "ALU_SLL", _x64_v26(5, 5, 7, 6, imm13=1), use_imm=True, cat="x64_shift")
    mem_st_tpl(alloc_id(), "T_X64_ROL8_M2", "MEM_SB", "8b", _x64_v26(7, 1, 5, 7, imm13=1))

    t_not32 = alu_tpl(alloc_id(), "T_X64_NOT32", "ALU_XNOR", _x64_v26(0, 0, 7, 0), amode=4)
    t_neg32 = 20
    t_inc32 = 21
    t_dec32 = alu_tpl(alloc_id(), "T_X64_DEC32", "ALU_SUBW", _x64_v26(0, 0, 7, 2, imm13=1), use_imm=True, amode=4, wr_aux6=True)
    t_inc64 = alu_tpl(alloc_id(), "T_X64_INC64", "ALU_ADD",  _x64_v26(0, 0, 7, 2, imm13=1), use_imm=True, amode=0, wr_aux6=True)
    t_dec64 = alu_tpl(alloc_id(), "T_X64_DEC64", "ALU_SUB",  _x64_v26(0, 0, 7, 2, imm13=1), use_imm=True, amode=0, wr_aux6=True)
    assert t_dec64 == t_inc64 + 1
    t_inc8  = alu_tpl(alloc_id(), "T_X64_INC8_0", "ALU_ADD", _x64_v26(5, 0, 7, 2, imm13=1), use_imm=True, amode=1, wr_aux6=True)
    add_merge_8_or_16("T_X64_INC8", 1, 0)

    t_imul32_rr = 6
    t_imul64_rr = md_tpl(alloc_id(), "T_X64_IMUL64_RR", "MD_MUL", "64b", _x64_v26(2, 2, 0, 0))
    t_imul32_imm = alu_tpl(alloc_id(), "T_X64_IMUL32_I0", "ALU_PASSB", _x64_v26(5, 7, 7, 0), use_imm=True, cat="x64_mul")
    md_tpl(alloc_id(), "T_X64_IMUL32_I1", "MD_MULW", "32b", _x64_v26(2, 0, 5, 0), zext32=True)
    t_imul64_imm = alu_tpl(alloc_id(), "T_X64_IMUL64_I0", "ALU_PASSB", _x64_v26(5, 7, 7, 0), use_imm=True, cat="x64_mul")
    md_tpl(alloc_id(), "T_X64_IMUL64_I1", "MD_MUL",  "64b", _x64_v26(2, 0, 5, 0))
    assert t_imul64_imm == t_imul32_imm + 2

    t_popcnt32 = 24
    t_bt_imm = alu_tpl(alloc_id(), "T_X64_BT_I0", "ALU_BEXT", _x64_v26(5, 0, 7, 0), use_imm=True, cat="x64_zbb")
    alu_tpl(alloc_id(), "T_X64_BT_I1", "ALU_SUB", _x64_v26(7, 7, 5, 0), amode=0, wr_aux6=True, push_arity=0)

    t_cdq = alu_tpl(alloc_id(), "T_X64_CDQ", "ALU_SRAW", _x64_v26(4, 0, 7, 2, fixed_r=10, imm13=31), use_imm=True, amode=4)
    t_cqo = alu_tpl(alloc_id(), "T_X64_CQO", "ALU_SRA",  _x64_v26(4, 0, 7, 2, fixed_r=10, imm13=63), use_imm=True)
    assert t_cqo == t_cdq + 1

    t_div16 = alu_tpl(alloc_id(), "T_X64_DIV16_0", "ALU_ZEXT_H", _x64_v26(5, 4, 7, 0, fixed_r=8))
    alu_tpl(alloc_id(), "T_X64_DIV16_1", "ALU_ZEXT_H", _x64_v26(6, 0, 7, 0))
    md_tpl(alloc_id(),  "T_X64_DIV16_2", "MD_DIVUW", "32b", _x64_v26(4, 5, 6, 0, fixed_r=8),  zext32=True)
    md_tpl(alloc_id(),  "T_X64_DIV16_3", "MD_REMUW", "32b", _x64_v26(4, 5, 6, 0, fixed_r=10), zext32=True)

    t_div32 = md_tpl(alloc_id(), "T_X64_DIV32_0", "MD_DIVUW", "32b", _x64_v26(5, 4, 0, 0, fixed_r=8),  zext32=False)
    md_tpl(alloc_id(),  "T_X64_DIV32_1", "MD_REMUW", "32b", _x64_v26(6, 4, 0, 0, fixed_r=8),  zext32=False)
    alu_tpl(alloc_id(), "T_X64_DIV32_2", "ALU_ADD_UW", _x64_v26(4, 5, 7, 0, fixed_r=8),  amode=4)
    alu_tpl(alloc_id(), "T_X64_DIV32_3", "ALU_ADD_UW", _x64_v26(4, 6, 7, 0, fixed_r=10), amode=4)

    t_idiv32 = md_tpl(alloc_id(), "T_X64_IDIV32_0", "MD_DIVW", "32b", _x64_v26(5, 4, 0, 0, fixed_r=8),  zext32=False)
    md_tpl(alloc_id(),  "T_X64_IDIV32_1", "MD_REMW", "32b", _x64_v26(6, 4, 0, 0, fixed_r=8),  zext32=False)
    alu_tpl(alloc_id(), "T_X64_IDIV32_2", "ALU_ADD_UW", _x64_v26(4, 5, 7, 0, fixed_r=8),  amode=4)
    alu_tpl(alloc_id(), "T_X64_IDIV32_3", "ALU_ADD_UW", _x64_v26(4, 6, 7, 0, fixed_r=10), amode=4)

    t_idiv64 = alu_tpl(alloc_id(), "T_X64_IDIV64_0", "ALU_PASSB", _x64_v26(5, 7, 4, 0, fixed_r=8))
    md_tpl(alloc_id(), "T_X64_IDIV64_1", "MD_DIV", "64b", _x64_v26(4, 5, 0, 0, fixed_r=8))
    md_tpl(alloc_id(), "T_X64_IDIV64_2", "MD_REM", "64b", _x64_v26(4, 5, 0, 0, fixed_r=10))

    # =========================================================================
    # Memory Templates (`addr_kind`: 0=reg, 1=base, 2=rip, 4..7=sib sc=0..3!)
    # Aligned 2D contiguous blocks so `(REX.W << 1) | ak[1]` and `(REX.W << 3) | (sc << 1)` index in 3 insns!
    # =========================================================================
    SIB_ADD_OP = {0: "ALU_ADD", 1: "ALU_SH1ADD", 2: "ALU_SH2ADD", 3: "ALU_SH3ADD"}

    t_lea32_rip  = alu_tpl(alloc_id(), "T_X64_LEA32_RIP",  "ALU_SH1ADD", _x64_v26(2, 7, 7, 4), use_imm=True, amode=4, cat="x64_mov")
    t_lea64_base = alu_tpl(alloc_id(), "T_X64_LEA64_BASE", "ALU_ADD",  _x64_v26(2, 1, 7, 0), use_imm=True, cat="x64_mov")
    t_lea64_rip  = alu_tpl(alloc_id(), "T_X64_LEA64_RIP",  "ALU_ADD",  _x64_v26(2, 7, 7, 4), use_imm=True, cat="x64_mov")
    assert t_lea64_rip == t_lea64_base + 1

    # Contiguous 16-template 2D SIB table: [LEA32_S0..S3 (8), LEA64_S0..S3 (8)] -> `(REX.W << 3) | (sc << 1)`!
    lea_sib_2d_base = cur_id
    for sc in range(4):
        alu_tpl(alloc_id(), f"T_X64_LEA32_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mov")
        alu_tpl(alloc_id(), f"T_X64_LEA32_S{sc}_1", "ALU_ADDW", _x64_v26(2, 6, 7, 0), use_imm=True, amode=4, cat="x64_mov")
    for sc in range(4):
        alu_tpl(alloc_id(), f"T_X64_LEA64_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mov")
        alu_tpl(alloc_id(), f"T_X64_LEA64_S{sc}_1", "ALU_ADD",  _x64_v26(2, 6, 7, 0), use_imm=True, cat="x64_mov")

    # Contiguous 2D Load tables:
    # 1) [U8_B, U8_R, U16_B, U16_R] (4 tpls, ce=0) -> `(word << 1) | ak[1]`!
    ld_u8_u16_br_base = cur_id
    mem_ld_tpl(alloc_id(), "T_X64_LD_U8_B0",  "MEM_LBU", "8b",  _x64_v26(2, 1, 7, 0))
    mem_ld_tpl(alloc_id(), "T_X64_LD_U8_R0",  "MEM_LBU", "8b",  _x64_v26(2, 7, 7, 4))
    mem_ld_tpl(alloc_id(), "T_X64_LD_U16_B0", "MEM_LHU", "16b", _x64_v26(2, 1, 7, 0))
    mem_ld_tpl(alloc_id(), "T_X64_LD_U16_R0", "MEM_LHU", "16b", _x64_v26(2, 7, 7, 4))

    # 2) [S8_B(2), S8_R(2), S16_B(2), S16_R(2)] (8 tpls, ce=1) -> `(word << 2) | (ak[1] << 1)`!
    ld_s8_s16_br_base = cur_id
    for sname, mrop, mw in [("S8_32", "MEM_LB", "8b"), ("S16_32", "MEM_LH", "16b")]:
        mem_ld_tpl(alloc_id(), f"T_X64_LD_{sname}_B0", mrop, mw, _x64_v26(2, 1, 7, 0))
        alu_tpl(alloc_id(),    f"T_X64_LD_{sname}_B1", "ALU_ADD_UW", _x64_v26(2, 2, 7, 0), amode=4, cat="x64_mov")
        mem_ld_tpl(alloc_id(), f"T_X64_LD_{sname}_R0", mrop, mw, _x64_v26(2, 7, 7, 4))
        alu_tpl(alloc_id(),    f"T_X64_LD_{sname}_R1", "ALU_ADD_UW", _x64_v26(2, 2, 7, 0), amode=4, cat="x64_mov")

    # 3) MOVX SIB templates: U8 sc=0 (ce=1), U16 sc=0..1 (stride 2, ce=1), S16_32 sc=1 (ce=2)
    ld_u8_s0 = alu_tpl(alloc_id(), "T_X64_LD_U8_S0_0", SIB_ADD_OP[0], _x64_v26(6, 3, 1, 0), cat="x64_mem")
    mem_ld_tpl(alloc_id(), "T_X64_LD_U8_S0_1", "MEM_LBU", "8b", _x64_v26(2, 6, 7, 0))
    ld_u16_sib0 = cur_id
    for sc in (0, 1):
        alu_tpl(alloc_id(), f"T_X64_LD_U16_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mem")
        mem_ld_tpl(alloc_id(), f"T_X64_LD_U16_S{sc}_1", "MEM_LHU", "16b", _x64_v26(2, 6, 7, 0))
    ld_s16_s1 = alu_tpl(alloc_id(), "T_X64_LD_S16_32_S1_0", SIB_ADD_OP[1], _x64_v26(6, 3, 1, 0), cat="x64_mem")
    mem_ld_tpl(alloc_id(), "T_X64_LD_S16_32_S1_1", "MEM_LH", "16b", _x64_v26(2, 6, 7, 0))
    alu_tpl(alloc_id(),    "T_X64_LD_S16_32_S1_2", "ALU_ADD_UW", _x64_v26(2, 2, 7, 0), amode=4, cat="x64_mov")

    # 4) [U32_B, U32_R, U64_B, U64_R] (4 tpls, ce=0) + [U32_S0..S3 (8), U64_S0..S3 (8)] (16 tpls, ce=1)
    ld_32_64_br_base = cur_id
    mem_ld_tpl(alloc_id(), "T_X64_LD_U32_B0", "MEM_LWU", "32b", _x64_v26(2, 1, 7, 0))
    mem_ld_tpl(alloc_id(), "T_X64_LD_U32_R0", "MEM_LWU", "32b", _x64_v26(2, 7, 7, 4))
    mem_ld_tpl(alloc_id(), "T_X64_LD_U64_B0", "MEM_LD",  "64b", _x64_v26(2, 1, 7, 0))
    mem_ld_tpl(alloc_id(), "T_X64_LD_U64_R0", "MEM_LD",  "64b", _x64_v26(2, 7, 7, 4))
    ld_32_64_sib_base = cur_id
    for lname, mrop, mw in [("U32", "MEM_LWU", "32b"), ("U64", "MEM_LD", "64b")]:
        for sc in range(4):
            alu_tpl(alloc_id(), f"T_X64_LD_{lname}_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mem")
            mem_ld_tpl(alloc_id(), f"T_X64_LD_{lname}_S{sc}_1", mrop, mw, _x64_v26(2, 6, 7, 0))

    # Contiguous 2D Store tables:
    st1_br_base = mem_st_tpl(alloc_id(), "T_X64_ST1_B", "MEM_SB", "8b", _x64_v26(7, 1, 2, 0))
    mem_st_tpl(alloc_id(), "T_X64_ST1_R", "MEM_SB", "8b", _x64_v26(7, 7, 2, 4))
    st1_s0 = alu_tpl(alloc_id(), "T_X64_ST1_S0_0", SIB_ADD_OP[0], _x64_v26(6, 3, 1, 0), cat="x64_mem")
    mem_st_tpl(alloc_id(), "T_X64_ST1_S0_1", "MEM_SB", "8b", _x64_v26(7, 6, 2, 0))

    st2_br_base = mem_st_tpl(alloc_id(), "T_X64_ST2_B", "MEM_SH", "16b", _x64_v26(7, 1, 2, 0))
    mem_st_tpl(alloc_id(), "T_X64_ST2_R", "MEM_SH", "16b", _x64_v26(7, 7, 2, 4))
    st2_s1 = alu_tpl(alloc_id(), "T_X64_ST2_S1_0", SIB_ADD_OP[1], _x64_v26(6, 3, 1, 0), cat="x64_mem")
    mem_st_tpl(alloc_id(), "T_X64_ST2_S1_1", "MEM_SH", "16b", _x64_v26(7, 6, 2, 0))

    st_32_64_br_base = cur_id
    mem_st_tpl(alloc_id(), "T_X64_ST4_B", "MEM_SW", "32b", _x64_v26(7, 1, 2, 0))
    mem_st_tpl(alloc_id(), "T_X64_ST4_R", "MEM_SW", "32b", _x64_v26(7, 7, 2, 4))
    mem_st_tpl(alloc_id(), "T_X64_ST8_B", "MEM_SD", "64b", _x64_v26(7, 1, 2, 0))
    mem_st_tpl(alloc_id(), "T_X64_ST8_R", "MEM_SD", "64b", _x64_v26(7, 7, 2, 4))
    st_32_64_sib_base = cur_id
    for sz_b, mrop, mw in [(4, "MEM_SW", "32b"), (8, "MEM_SD", "64b")]:
        for sc in range(4):
            alu_tpl(alloc_id(), f"T_X64_ST{sz_b}_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mem")
            mem_st_tpl(alloc_id(), f"T_X64_ST{sz_b}_S{sc}_1", mrop, mw, _x64_v26(7, 6, 2, 0))

    # MOV [mem], imm (`ak in {1, 2, 4}` -> B=2u (+0,ce=1), R=2u (+2,ce=1), S0=3u (+4,ce=2); 100% 32b-imm UOC-cacheable!)
    mov_mem_imm_base: Dict[int, int] = {}
    for sz_b, mrop, mw, sc_tup in [
        (1, "MEM_SB", "8b",  (0,)),
        (2, "MEM_SH", "16b", (0,)),
        (4, "MEM_SW", "32b", (0,)),
        (8, "MEM_SD", "64b", ()),
    ]:
        mov_mem_imm_base[sz_b] = cur_id
        alu_tpl(alloc_id(), f"T_X64_MMI{sz_b}_B0", "ALU_PASSB", _x64_v26(5, 7, 7, 6, imm13=3), use_imm=True, cat="x64_mem")
        mem_st_tpl(alloc_id(), f"T_X64_MMI{sz_b}_B1", mrop, mw, _x64_v26(7, 1, 5, 7, imm13=3))

        alu_tpl(alloc_id(), f"T_X64_MMI{sz_b}_R0", "ALU_PASSB", _x64_v26(5, 7, 7, 6, imm13=3), use_imm=True, cat="x64_mem")
        mem_st_tpl(alloc_id(), f"T_X64_MMI{sz_b}_R1", mrop, mw, _x64_v26(7, 7, 5, 4, imm13=2))

        for sc in sc_tup:
            alu_tpl(alloc_id(), f"T_X64_MMI{sz_b}_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mem")
            alu_tpl(alloc_id(), f"T_X64_MMI{sz_b}_S{sc}_1", "ALU_PASSB",    _x64_v26(5, 7, 7, 6, imm13=3), use_imm=True, cat="x64_mem")
            mem_st_tpl(alloc_id(), f"T_X64_MMI{sz_b}_S{sc}_2", mrop, mw,    _x64_v26(7, 6, 5, 7, imm13=3))

    # CMP [mem], imm8: order [base] for w=1 as (4=32b: 00, 2=16b: 01, 8=64b: 10) for 3-insn `{REX.W,pfx66}` lookup!
    cmi1_b = mem_ld_tpl(alloc_id(), "T_X64_CMI1_B0", "MEM_LBU", "8b", _x64_v26(5, 1, 7, 7, imm13=1))
    alu_tpl(alloc_id(), "T_X64_CMI1_B1", "ALU_SUB", _x64_v26(7, 5, 7, 6, imm13=1), use_imm=True, amode=1, wr_aux6=True, push_arity=0)
    cmi_w1_b_base = cur_id  # idx 0=32b, 1=16b, 2=64b (stride 2, ce=1)
    for sz_b, mrop, mw, arop, am in [
        (4, "MEM_LWU", "32b", "ALU_SUBW", 4),
        (2, "MEM_LHU", "16b", "ALU_SUB",  2),
        (8, "MEM_LD",  "64b", "ALU_SUB",  0),
    ]:
        mem_ld_tpl(alloc_id(), f"T_X64_CMI{sz_b}_B0", mrop, mw, _x64_v26(5, 1, 7, 7, imm13=1))
        alu_tpl(alloc_id(), f"T_X64_CMI{sz_b}_B1", arop, _x64_v26(7, 5, 7, 6, imm13=1), use_imm=True, amode=am, wr_aux6=True, push_arity=0)
    cmi1_r = alu_tpl(alloc_id(), "T_X64_CMI1_R0", "ALU_ADD", _x64_v26(6, 7, 7, 4, imm13=1), use_imm=True, cat="x64_mem")
    mem_ld_tpl(alloc_id(), "T_X64_CMI1_R1", "MEM_LBU", "8b", _x64_v26(5, 6, 7, 7, imm13=1))
    alu_tpl(alloc_id(), "T_X64_CMI1_R2", "ALU_SUB", _x64_v26(7, 5, 7, 6, imm13=1), use_imm=True, amode=1, wr_aux6=True, push_arity=0)
    cmi4_r = alu_tpl(alloc_id(), "T_X64_CMI4_R0", "ALU_ADD", _x64_v26(6, 7, 7, 4, imm13=1), use_imm=True, cat="x64_mem")
    mem_ld_tpl(alloc_id(), "T_X64_CMI4_R1", "MEM_LWU", "32b", _x64_v26(5, 6, 7, 7, imm13=1))
    alu_tpl(alloc_id(), "T_X64_CMI4_R2", "ALU_SUBW", _x64_v26(7, 5, 7, 6, imm13=1), use_imm=True, amode=4, wr_aux6=True, push_arity=0)

    add_mem_imm8_64_b = mem_ld_tpl(alloc_id(), "T_X64_AMI8_B0", "MEM_LD", "64b", _x64_v26(5, 1, 7, 7, imm13=1))
    alu_tpl(alloc_id(), "T_X64_AMI8_B1", "ALU_ADD", _x64_v26(5, 5, 7, 6, imm13=1), use_imm=True, amode=0, wr_aux6=True)
    mem_st_tpl(alloc_id(), "T_X64_AMI8_B2", "MEM_SD", "64b", _x64_v26(7, 1, 5, 7, imm13=1))

    alu_r_mem: Dict[Tuple[int, int], int] = {}
    for aop, sz_b, lrop, mw, arop, am in [
        (0, 8, "MEM_LD",  "64b", "ALU_ADD",  0),
        (5, 4, "MEM_LWU", "32b", "ALU_SUBW", 4),
        (5, 8, "MEM_LD",  "64b", "ALU_SUB",  0),
        (7, 1, "MEM_LBU", "8b",  "ALU_SUB",  1),
        (7, 2, "MEM_LHU", "16b", "ALU_SUB",  2),
        (7, 4, "MEM_LWU", "32b", "ALU_SUBW", 4),
    ]:
        is_cmp = (aop == 7)
        dsel = 7 if is_cmp else 2
        pa = 0 if is_cmp else 1
        tb = mem_ld_tpl(alloc_id(), f"T_X64_ARM_{aop}_{sz_b}_B0", lrop, mw, _x64_v26(5, 1, 7, 0))
        alu_tpl(alloc_id(), f"T_X64_ARM_{aop}_{sz_b}_B1", arop, _x64_v26(dsel, 2, 5, 0), amode=am, wr_aux6=True, push_arity=pa)
        mem_ld_tpl(alloc_id(), f"T_X64_ARM_{aop}_{sz_b}_R0", lrop, mw, _x64_v26(5, 7, 7, 4))
        alu_tpl(alloc_id(), f"T_X64_ARM_{aop}_{sz_b}_R1", arop, _x64_v26(dsel, 2, 5, 0), amode=am, wr_aux6=True, push_arity=pa)
        alu_r_mem[(aop, sz_b)] = tb

    cmp_mem_r: Dict[int, int] = {}
    for sz_b, lrop, mw, arop, am, has_r in [
        (2, "MEM_LHU", "16b", "ALU_SUB",  2, False),
        (4, "MEM_LWU", "32b", "ALU_SUBW", 4, True),
        (8, "MEM_LD",  "64b", "ALU_SUB",  0, False),
    ]:
        tb = mem_ld_tpl(alloc_id(), f"T_X64_CMR_{sz_b}_B0", lrop, mw, _x64_v26(5, 1, 7, 0))
        alu_tpl(alloc_id(), f"T_X64_CMR_{sz_b}_B1", arop, _x64_v26(7, 5, 2, 0), amode=am, wr_aux6=True, push_arity=0)
        cmp_mem_r[sz_b] = tb
        if has_r:
            mem_ld_tpl(alloc_id(), f"T_X64_CMR_{sz_b}_R0", lrop, mw, _x64_v26(5, 7, 7, 4))
            alu_tpl(alloc_id(), f"T_X64_CMR_{sz_b}_R1", arop, _x64_v26(7, 5, 2, 0), amode=am, wr_aux6=True, push_arity=0)

    alu_mem_r: Dict[Tuple[int, int], Tuple[int, int]] = {}
    for aop, sz_b, lrop, srop, mw, arop, am, ak in [
        (0, 1, "MEM_LBU", "MEM_SB", "8b",  "ALU_ADD",  1, 1),
        (0, 2, "MEM_LHU", "MEM_SH", "16b", "ALU_ADD",  2, 5),  # SIB sc=1 -> ak=4+1=5
        (0, 4, "MEM_LWU", "MEM_SW", "32b", "ALU_ADDW", 4, 1),
        (1, 4, "MEM_LWU", "MEM_SW", "32b", "ALU_OR",   4, 2),
        (5, 2, "MEM_LHU", "MEM_SH", "16b", "ALU_SUB",  2, 5),  # SIB sc=1 -> ak=4+1=5
    ]:
        if ak == 1:
            t0 = mem_ld_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_B0", lrop, mw, _x64_v26(5, 1, 7, 0))
            alu_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_B1", arop, _x64_v26(5, 5, 2, 0), amode=am, wr_aux6=True)
            mem_st_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_B2", srop, mw, _x64_v26(7, 1, 5, 0))
            alu_mem_r[(aop, sz_b)] = (t0, 2)
        elif ak == 2:
            t0 = mem_ld_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_R0", lrop, mw, _x64_v26(5, 7, 7, 4))
            alu_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_R1", arop, _x64_v26(5, 5, 2, 0), amode=am, wr_aux6=True)
            mem_st_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_R2", srop, mw, _x64_v26(7, 7, 5, 4))
            alu_mem_r[(aop, sz_b)] = (t0, 2)
        else:
            sc = ak - 4
            t0 = alu_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_S{sc}_0", SIB_ADD_OP[sc], _x64_v26(6, 3, 1, 0), cat="x64_mem")
            mem_ld_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_S{sc}_1", lrop, mw, _x64_v26(5, 6, 7, 0))
            alu_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_S{sc}_2", arop, _x64_v26(5, 5, 2, 0), amode=am, wr_aux6=True)
            mem_st_tpl(alloc_id(), f"T_X64_AMR_{aop}_{sz_b}_S{sc}_3", srop, mw, _x64_v26(7, 6, 5, 0))
            alu_mem_r[(aop, sz_b)] = (t0, 3)

    t_imul32_m_base = mem_ld_tpl(alloc_id(), "T_X64_IMUL32_B0", "MEM_LW", "32b", _x64_v26(5, 1, 7, 0))
    md_tpl(alloc_id(), "T_X64_IMUL32_B1", "MD_MULW", "32b", _x64_v26(2, 2, 5, 0), zext32=True)
    mem_ld_tpl(alloc_id(), "T_X64_IMUL32_R0", "MEM_LW", "32b", _x64_v26(5, 7, 7, 4))
    md_tpl(alloc_id(), "T_X64_IMUL32_R1", "MD_MULW", "32b", _x64_v26(2, 2, 5, 0), zext32=True)

    t_inc32_b = mem_ld_tpl(alloc_id(), "T_X64_INC32_B0", "MEM_LWU", "32b", _x64_v26(5, 1, 7, 0))
    alu_tpl(alloc_id(), "T_X64_INC32_B1", "ALU_ADDW", _x64_v26(5, 5, 7, 2, imm13=1), use_imm=True, amode=4, wr_aux6=True)
    mem_st_tpl(alloc_id(), "T_X64_INC32_B2", "MEM_SW", "32b", _x64_v26(7, 1, 5, 0))
    t_inc32_r = mem_ld_tpl(alloc_id(), "T_X64_INC32_R0", "MEM_LWU", "32b", _x64_v26(5, 7, 7, 4))
    alu_tpl(alloc_id(), "T_X64_INC32_R1", "ALU_ADDW", _x64_v26(5, 5, 7, 2, imm13=1), use_imm=True, amode=4, wr_aux6=True)
    mem_st_tpl(alloc_id(), "T_X64_INC32_R2", "MEM_SW", "32b", _x64_v26(7, 7, 5, 4))
    t_inc32_s2 = alu_tpl(alloc_id(), "T_X64_INC32_S2_0", SIB_ADD_OP[2], _x64_v26(6, 3, 1, 0), cat="x64_mem")
    mem_ld_tpl(alloc_id(), "T_X64_INC32_S2_1", "MEM_LWU", "32b", _x64_v26(5, 6, 7, 0))
    alu_tpl(alloc_id(), "T_X64_INC32_S2_2", "ALU_ADDW", _x64_v26(5, 5, 7, 2, imm13=1), use_imm=True, amode=4, wr_aux6=True)
    mem_st_tpl(alloc_id(), "T_X64_INC32_S2_3", "MEM_SW", "32b", _x64_v26(7, 6, 5, 0))

    assert len(tpls) <= 512, f"Template count {len(tpls)} exceeds 512!"

    # =========================================================================
    # Build Ultra-Compact ParseVM Program (< 1024 insns, <= 128 steps!)
    # At `_mrm_pack_flags`, `acc[0][15:0]` holds:
    #   acc[0][2:0]   = ak (0=reg, 1=base, 2=rip, 4..7=sib sc=0..3 -> ak[2]==1 iff SIB, ak[1:0]==sc!)
    #   acc[0][5:3]   = subop (ModR/M.reg[2:0])
    #   acc[0][9:6]   = rm_reg4 (when ak==0; 0000 when ak!=0!)
    #   acc[0][10]    = pfx66 (0x0400)
    #   acc[0][11]    = REX.W (0x0800)
    #   acc[0][12]    = 1 iff ak in {1, 2} (0x1000, with ak[1] == ak - 1 in {0, 1}!)
    #   acc[0][14]    = w = opcode[0] (0x4000)
    #   acc[0][15]    = opcode[1] (0x8000)
    # =========================================================================
    pvm: List[Dict[str, Any]] = []
    label_aliases: Dict[str, str] = {}
    pending_lbls: List[str] = []

    def mark_lbl(lbl: str) -> None:
        pending_lbls.append(lbl)

    def emit(ins: Dict[str, Any]) -> None:
        d = dict(ins)
        if "label" in d:
            pending_lbls.append(d.pop("label"))
        if pending_lbls:
            canon = pending_lbls[0]
            d["label"] = canon
            for al in pending_lbls[1:]:
                label_aliases[al] = canon
            pending_lbls.clear()
        pvm.append(d)

    def emit_many(lst: List[Dict[str, Any]]) -> None:
        for x in lst:
            emit(x)

    def f3_const(tid: int, ce: int = 0) -> int:
        return 0x1000 | (tid & 0x1FF) | ((ce & 0x3) << 20)

    def emit_f3_jump(tid: int, ce: int = 0) -> None:
        emit({"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_const(tid, ce)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    tag_emitters: List[Tuple[str, Callable[[], None]]] = []
    tag_by_name: Dict[str, int] = {}

    def def_tag(tname: str, fn: Callable[[], None]) -> int:
        assert tname not in tag_by_name
        tid_idx = len(tag_emitters)
        tag_emitters.append((tname, fn))
        tag_by_name[tname] = tid_idx
        return tid_idx

    def emit_imm_for_leaf(ik: int, is_mem: bool) -> None:
        if ik == 0:
            return
        if not is_mem:
            if ik == 1:
                emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10})
            elif ik in (3, 6):
                emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
            elif ik in (4, 8):
                emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8})
            elif ik == 9:
                emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 2, "cond_mode": 8})
            else:
                raise RuntimeError(f"Unhandled reg imm_kind {ik}")
        else:
            if ik in (1, 4):
                cm_p = 2 if ik == 1 else 0
                emit({"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 15, "lo": 0, "shift": 0})
                emit({"op": "PEEK_LE", "dst": 2, "offset": 0, "width": 1, "cond_mode": cm_p})
                emit({"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 15, "lo": 0, "shift": 16, "or_acc": True, "to_field": True})
            elif ik in (3, 8, 9):
                w_b = 1 if ik == 8 else (2 if ik == 9 else 4)
                cm_p = 2 if ik == 3 else 0
                emit({"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 31, "lo": 0, "shift": 0})
                emit({"op": "PEEK_LE", "dst": 2, "offset": 0, "width": w_b, "cond_mode": cm_p})
                emit({"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 31, "lo": 0, "shift": 32, "or_acc": True, "to_field": True})
            else:
                raise RuntimeError(f"Unhandled mem imm_kind {ik}")

    uid_box = [0]
    def fresh_lbl(p: str) -> str:
        uid_box[0] += 1
        return f"_{p}_{uid_box[0]}"

    def emit_sz_split(
        fn32: Callable[[], None],
        fn64: Optional[Callable[[], None]] = None,
        fn16: Optional[Callable[[], None]] = None,
        fn8: Optional[Callable[[], None]] = None,
    ) -> None:
        if fn8 is not None:
            l_w1 = fresh_lbl("szw1")
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
            emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_w1})
            fn8()
            mark_lbl(l_w1)
        l64 = fresh_lbl("sz64") if fn64 is not None else "p_x64_rej"
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l64})
        if fn16 is not None:
            l16 = fresh_lbl("sz16")
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0400})
            emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l16})
            fn32()
            mark_lbl(l16)
            fn16()
        else:
            fn32()
        if fn64 is not None:
            mark_lbl(l64)
            fn64()

    # =========================================================================
    # Ultra-Compact 21 ModR/M Tags (2D Contiguous Linear Indexing!)
    # =========================================================================
    def _tag_mov_st() -> None:
        l_w1 = fresh_lbl("mst_w1")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_w1})
        # 8-bit MOV r/m8, r8
        l_8m = fresh_lbl("mst8m")
        l_8s = fresh_lbl("mst8s")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_8m})
        emit_f3_jump(mov_rm_r_8, 3)
        mark_lbl(l_8m)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_8s})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(st1_br_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_8s)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (4 << 16) | 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(st1_s0, 1)

        mark_lbl(l_w1)
        l_16 = fresh_lbl("mst16")
        l_3264m = fresh_lbl("mst3264m")
        l_3264s = fresh_lbl("mst3264s")
        l_r64 = fresh_lbl("mstr64")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0400 << 16) | 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_16})
        # Unified 32b & 64b MOV r/m, r!
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_3264m})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r64})
        emit_f3_jump(2, 0)
        mark_lbl(l_r64)
        emit_f3_jump(mov_rm_r_64, 0)
        mark_lbl(l_3264m)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_3264s})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 0})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 1, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(st_32_64_br_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_3264s)
        # ak is guaranteed in 4..7 (since ak!=0 and !ak12)!
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 0, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 3, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(st_32_64_sib_base, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        mark_lbl(l_16)
        l_16s = fresh_lbl("mst16s")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_16s})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(st2_br_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_16s)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (5 << 16) | 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(st2_s1, 1)

    def _tag_mov_ld() -> None:
        # Entire 32b & 64b MOV_LD (14 cases) in 16 instructions!
        l_mem = fresh_lbl("mld_m")
        l_sib = fresh_lbl("mld_s")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mem})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(mov_r_rm_32, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_mem)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_sib})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 0})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 1, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(ld_32_64_br_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_sib)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 0, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 3, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(ld_32_64_sib_base, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def _tag_lea() -> None:
        l_sib = fresh_lbl("lea_s")
        l_br64 = fresh_lbl("lea_br64")
        l_r32 = fresh_lbl("lea_r32")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_sib})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_br64})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x02})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r32})
        emit_f3_jump(5, 0)
        mark_lbl(l_r32)
        emit_f3_jump(t_lea32_rip, 0)
        mark_lbl(l_br64)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_lea64_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_sib)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x04})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 0, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 3, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(lea_sib_2d_base, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def_tag("MOV_ST", _tag_mov_st)
    def_tag("MOV_LD", _tag_mov_ld)
    def_tag("LEA",    _tag_lea)

    def _tag_movx() -> None:
        l_mem = fresh_lbl("mvx_m")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mem})
        l_not_b6 = fresh_lbl("mvx_nb6")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_not_b6})
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_not_b6})
        l_b6_norm = fresh_lbl("b6_n")
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00100000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_b6_norm})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0100 << 16) | 0x0300})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_b6_norm})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 19, "lo": 16, "shift": 16})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 7, "lo": 6, "shift": 0, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x08080808})
        emit_f3_jump(t_movzb_ah, 1)
        mark_lbl(l_b6_norm)
        emit_f3_jump(t_movzb_32, 0)

        mark_lbl(l_not_b6)
        l_mvx32 = fresh_lbl("mvx32")
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x1200 << 16) | 0x1200})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mvx32})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mvx32})
        emit_f3_jump(t_movsw_64, 0)
        mark_lbl(l_mvx32)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 12, "lo": 12, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 9, "lo": 9, "shift": 0, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_movzw_32 - 1, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        # Memory path: pack signed=acc[3][12] into acc[0][6] (acc[0][9:6]==0 when ak!=0!)
        mark_lbl(l_mem)
        emit({"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 12, "lo": 12, "shift": 6, "or_acc": True})
        # Reject 0F BF + REX.W memory form (`signed=1, word=1, REXW=1`: 0x4840)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4840 << 16) | 0x4840})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        l_mvx_sib = fresh_lbl("mvx_sib")
        l_br_s = fresh_lbl("mvx_brs")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mvx_sib})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0040})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_br_s})
        # Unsigned [B, R]: `(word << 1) | ak[1]`!
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 0})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 14, "lo": 14, "shift": 1, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(ld_u8_u16_br_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_br_s)
        # Signed [B, R]: `(word << 2) | (ak[1] << 1)`!
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 14, "lo": 14, "shift": 2, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(ld_s8_s16_br_base, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        mark_lbl(l_mvx_sib)
        # SIB forms: U16 sc=0..1 (signed=0, word=1, ak in 4..5: mask 0x4046 == 0x4004!), U8 sc=0, S16 sc=1
        l_sib_rest = fresh_lbl("mvxs_r")
        l_sib_s16 = fresh_lbl("mvxs_s16")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4004 << 16) | 0x4046})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_sib_rest})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 0, "lo": 0, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(ld_u16_sib0, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_sib_rest)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0004 << 16) | 0x4047})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_sib_s16})
        emit_f3_jump(ld_u8_s0, 1)
        mark_lbl(l_sib_s16)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4045 << 16) | 0x4047})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(ld_s16_s1, 2)

    def_tag("MOVX", _tag_movx)

    def _tag_mov_rm_imm() -> None:
        l_mem = fresh_lbl("mmi_m")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mem})
        # ak == 0
        l_rw1 = fresh_lbl("mmi_rw1")
        l_r16 = fresh_lbl("mmi_r16")
        l_r64 = fresh_lbl("mmi_r64")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_rw1})
        emit_imm_for_leaf(8, False)
        emit_f3_jump(mov_r_imm_8, 3)
        mark_lbl(l_rw1)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0400 << 16) | 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r16})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r64})
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 8})
        emit_f3_jump(3, 0)
        mark_lbl(l_r64)
        emit_imm_for_leaf(3, False)
        emit_f3_jump(mov_r_imm_64, 0)
        mark_lbl(l_r16)
        emit_imm_for_leaf(9, False)
        emit_f3_jump(mov_r_imm_16, 3)

        # ak != 0: valid ak in {1, 2, 4} (reject 5,6,7 -> ak & 4 != 0 && ak & 3 != 0; on 64b reject ak==4 too!)
        mark_lbl(l_mem)
        l_ak_ok = fresh_lbl("mmi_akok")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_ak_ok})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0004 << 16) | 0x0807})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        mark_lbl(l_ak_ok)
        # Hoist low-32 disp capture ONCE; ak[2:1] << 1 gives {0, 2, 4} and ak[2] << 20 gives ce delta {0, 0, 1}!
        emit({"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 31, "lo": 0, "shift": 0})
        l_mw1 = fresh_lbl("mmi_mw1")
        l_m16 = fresh_lbl("mmi_m16")
        l_m64 = fresh_lbl("mmi_m64")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_mw1})
        emit({"op": "PEEK_LE", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0})
        emit({"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 31, "lo": 0, "shift": 32, "or_acc": True, "to_field": True})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 2, "lo": 1, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 2, "lo": 2, "shift": 20, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(mov_mem_imm_base[1], 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_mw1)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0400 << 16) | 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_m16})
        emit({"op": "PEEK_LE", "dst": 2, "offset": 0, "width": 4, "cond_mode": 2})
        emit({"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 31, "lo": 0, "shift": 32, "or_acc": True, "to_field": True})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 2, "lo": 1, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 2, "lo": 2, "shift": 20, "or_acc": True})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_m64})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(mov_mem_imm_base[4], 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_m64)
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(mov_mem_imm_base[8], 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_m16)
        emit({"op": "PEEK_LE", "dst": 2, "offset": 0, "width": 2, "cond_mode": 0})
        emit({"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 31, "lo": 0, "shift": 32, "or_acc": True, "to_field": True})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 2, "lo": 1, "shift": 1})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 2, "lo": 2, "shift": 20, "or_acc": True})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(mov_mem_imm_base[2], 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def_tag("MOV_RM_IMM", _tag_mov_rm_imm)

    def _tag_test_rmr() -> None:
        l_w1 = fresh_lbl("tst_w1")
        l_1664 = fresh_lbl("tst_1664")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_w1})
        emit_f3_jump(t_test8_rmr, 0)
        mark_lbl(l_w1)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_1664})
        emit_f3_jump(1, 0)
        mark_lbl(l_1664)
        # {REX.W, pfx66}: 01 -> t_test16_rmr, 10/11 -> t_test64_rmr (`REX.W` = bit 11)!
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_test16_rmr, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def_tag("TEST_RMR", _tag_test_rmr)

    def _tag_alu_rmr() -> None:
        l_mem = fresh_lbl("armr_m")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mem})

        def _r8() -> None:
            l_n7 = fresh_lbl("r8_n7")
            l_hi8 = fresh_lbl("r8_hi")
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((7 << 12) << 16) | 0x7000})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_n7})
            emit_f3_jump(alu_rm_r_8[7], 0)
            mark_lbl(l_n7)
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0 << 12) << 16) | 0x6000})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_hi8})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 12, "lo": 12, "shift": 2})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu8_rmr_0_1_base, 3)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
            mark_lbl(l_hi8)
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((4 << 12) << 16) | 0x5000})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 13, "lo": 13, "shift": 2})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu8_rmr_4_6_base, 3)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        def _r32() -> None:
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 12, "shift": 0})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(8, 0)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        def _r64() -> None:
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 12, "shift": 0})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu64_rmr_base, 0)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        def _r16() -> None:
            l_n7 = fresh_lbl("r16_n7")
            l_02 = fresh_lbl("r16_02")
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((7 << 12) << 16) | 0x7000})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_n7})
            emit_f3_jump(alu_rm_r_16[7], 0)
            mark_lbl(l_n7)
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((5 << 12) << 16) | 0x7000})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_02})
            emit_f3_jump(alu_rm_r_16[5], 3)
            mark_lbl(l_02)
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x4000})
            emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
            emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((3 << 12) << 16) | 0x3000})
            emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 13, "lo": 12, "shift": 2})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu16_rmr_0_2_base, 3)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        emit_sz_split(fn8=_r8, fn32=_r32, fn64=_r64, fn16=_r16)

        mark_lbl(l_mem)
        emit({"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 14, "lo": 12, "shift": 6, "or_acc": True})
        l_m_rest = fresh_lbl("armr_mr")
        l_m_1664 = fresh_lbl("armr_m1664")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x51C0 << 16) | 0x5DC0})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_m_rest})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(cmp_mem_r[4], 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_m_rest)
        # Split 8b/32b (`0x0C00 == 0`, 3 items) vs 16b/64b (`0x0C00 != 0`, 4 items) to keep max steps <= 120!
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_m_1664})
        for idx_m, (msk, pat, (tid_m, ce_m)) in enumerate([
            (0x41C7, 0x0001, alu_mem_r[(0, 1)]),
            (0x4DC7, 0x4001, alu_mem_r[(0, 4)]),
            (0x4DC7, 0x4042, alu_mem_r[(1, 4)]),
        ]):
            nxt = fresh_lbl("armrm0") if idx_m < 2 else "p_x64_rej"
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (pat << 16) | msk})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt})
            emit_f3_jump(tid_m, ce_m)
            if idx_m < 2:
                mark_lbl(nxt)
        mark_lbl(l_m_1664)
        for idx_m, (msk, pat, (tid_m, ce_m)) in enumerate([
            (0x49C7, 0x49C1, (cmp_mem_r[8], 1)),
            (0x4DC7, 0x45C1, (cmp_mem_r[2], 1)),
            (0x4DC7, 0x4405, alu_mem_r[(0, 2)]),
            (0x4DC7, 0x4545, alu_mem_r[(5, 2)]),
        ]):
            nxt = fresh_lbl("armrm1") if idx_m < 3 else "p_x64_rej"
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (pat << 16) | msk})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt})
            emit_f3_jump(tid_m, ce_m)
            if idx_m < 3:
                mark_lbl(nxt)

    def_tag("ALU_RMR", _tag_alu_rmr)

    def _tag_alu_rmem() -> None:
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 14, "lo": 12, "shift": 6, "or_acc": True})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 1})
        rmem_cases = [
            (0x41C0, 0x01C0, alu_r_mem[(7, 1)]),
            (0x4DC0, 0x4140, alu_r_mem[(5, 4)]),
            (0x4DC0, 0x41C0, alu_r_mem[(7, 4)]),
            (0x49C0, 0x4800, alu_r_mem[(0, 8)]),
            (0x49C0, 0x4940, alu_r_mem[(5, 8)]),
            (0x4DC0, 0x45C0, alu_r_mem[(7, 2)]),
        ]
        for idx_r, (msk, pat, tb) in enumerate(rmem_cases):
            nxt = fresh_lbl("armem") if idx_r + 1 < len(rmem_cases) else "p_x64_rej"
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (pat << 16) | msk})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(tb, 1)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
            if idx_r + 1 < len(rmem_cases):
                mark_lbl(nxt)

    def_tag("ALU_RMEM", _tag_alu_rmem)

    def _tag_imul_rr() -> None:
        l_64 = fresh_lbl("imr64")
        l_32m = fresh_lbl("imr32m")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_64})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_32m})
        emit_f3_jump(t_imul32_rr, 0)
        mark_lbl(l_32m)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 1, "lo": 1, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_imul32_m_base, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_64)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(t_imul64_rr, 0)

    def_tag("IMUL_RR", _tag_imul_rr)

    def _tag_imul_imm() -> None:
        l_i8 = fresh_lbl("imul_i8")
        l_fin = fresh_lbl("imul_fin")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x8000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_i8})
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": l_fin})
        mark_lbl(l_i8)
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10})
        mark_lbl(l_fin)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_imul32_imm, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def_tag("IMUL_IMM", _tag_imul_imm)

    def _tag_cmov_all() -> None:
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0x0 << 9) << 16) | (0xE << 9)})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0xA << 9) << 16) | (0xE << 9)})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0x8 << 9) << 16) | (0xF << 9)})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        l_64 = fresh_lbl("cm64")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_64})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 12, "lo": 9, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(cmov32_base_2_15 - 4, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_64)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 12, "lo": 9, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(cmov64_base_2_15 - 2, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def _tag_setcc_all() -> None:
        l_nf = fresh_lbl("scc_nf")
        l_f_m = fresh_lbl("scc_fm")
        l_25_ok = fresh_lbl("scc_25")
        l_m25 = fresh_lbl("scc_m25")
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0xF << 9) << 16) | (0xF << 9)})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_nf})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_f_m})
        emit_f3_jump(setcc_reg_f, 3)
        mark_lbl(l_f_m)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (1 << 16) | 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(setcc_mem_f, 1)
        mark_lbl(l_nf)
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0x2 << 9) << 16) | (0xE << 9)})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_25_ok})
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": ((0x4 << 9) << 16) | (0xE << 9)})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        mark_lbl(l_25_ok)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_m25})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 9, "shift": 2})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(setcc_reg_2_5_base - 8, 3)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_m25)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (1 << 16) | 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 9, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(setcc_mem_2_5_base - 4, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    def_tag("CMOV_ALL",  _tag_cmov_all)
    def_tag("SETCC_ALL", _tag_setcc_all)

    def _tag_grp1_all() -> None:
        l_mem = fresh_lbl("g1_mem")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_mem})

        l_r_w1 = fresh_lbl("g1_rw1")
        l_80_n7 = fresh_lbl("g80_n7")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r_w1})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": ((7 << 3) << 16) | 0x38})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_80_n7})
        emit_imm_for_leaf(1, False)
        mark_lbl("_ax8_7_shared")
        emit_f3_jump(alu_rm_imm_8[7], 0)
        mark_lbl(l_80_n7)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x18})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_imm_for_leaf(8, False)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 5, "lo": 5, "shift": 2})
        mark_lbl("_ax8_04_shared")
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu8_imm_0_4_base, 3)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        mark_lbl(l_r_w1)
        l_r16 = fresh_lbl("g1_r16")
        l_ri8 = fresh_lbl("g1_ri8")
        l_rdp = fresh_lbl("g1_rdp")
        l_r64 = fresh_lbl("g1_r64")
        l_r32_nz = fresh_lbl("g1_r32nz")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0400 << 16) | 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r16})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x8000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_ri8})
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": l_rdp})
        mark_lbl(l_ri8)
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10})
        mark_lbl(l_rdp)
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 5, "lo": 3, "shift": 0})
        # Shared 32b/64b immediate ALU tail (`acc[2] = aop`, `acc[0][11] = REX.W`)!
        mark_lbl("_ax_32_64_shared")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_r64})
        emit({"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_r32_nz})
        emit_f3_jump(7, 0)
        mark_lbl(l_r32_nz)
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu32_imm_1_base - 1, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_r64)
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(alu64_imm_base, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_r16)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x8038 << 16) | 0x8038})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_imm_for_leaf(1, False)
        emit_f3_jump(alu_rm_imm_16_7, 0)

        mark_lbl(l_mem)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4000 << 16) | 0xC000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        emit_imm_for_leaf(1, True)
        l_g1_cmp = fresh_lbl("g1_mcmp")
        l_g1_w1 = fresh_lbl("g1_mw1")
        l_g1_8r = fresh_lbl("g1_m8r")
        l_g1_32r = fresh_lbl("g1_m32r")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4801 << 16) | 0x483F})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_g1_cmp})
        emit_f3_jump(add_mem_imm8_64_b, 2)
        mark_lbl(l_g1_cmp)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x1038 << 16) | 0x1038})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_g1_w1})
        # 8b CMP [base / rip], imm8
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x02})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_g1_8r})
        emit_f3_jump(cmi1_b, 1)
        mark_lbl(l_g1_8r)
        emit_f3_jump(cmi1_r, 2)
        mark_lbl(l_g1_w1)
        # w==1 CMP: if ak==2 (RIP-rel), must be 32b (`0x0C00 == 0`)! If ak==1, `{REX.W, pfx66}` << 1 indexes [32b, 16b, 64b]!
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x02})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_g1_32r})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 10, "shift": 1})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(cmi_w1_b_base, 1)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_g1_32r)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        emit_f3_jump(cmi4_r, 2)

    def_tag("GRP1_ALL", _tag_grp1_all)

    def _tag_sh_imm() -> None:
        # Handle the ONLY memory shift (`0xC0 /0 [base], imm8`) up front, then hoist ak==0 + imm8/1 for ALL 8b/32b/64b!
        l_reg = fresh_lbl("shi_reg")
        l_d1 = fresh_lbl("shi_d1")
        l_disp = fresh_lbl("shi_dp")
        l_w1 = fresh_lbl("shi_w1")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_reg})
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x2000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0001 << 16) | 0x403F})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_imm_for_leaf(4, True)
        emit_f3_jump(t_rol8_m_base, 2)

        mark_lbl(l_reg)
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x2000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_d1})
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": l_disp})
        mark_lbl(l_d1)
        emit({"op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": 1})
        mark_lbl(l_disp)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_w1})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x28 << 16) | 0x38})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(t_shr8_i, 3)

        mark_lbl(l_w1)
        def _sh32() -> None:
            l_rot = fresh_lbl("sh32_rot")
            l_ror = fresh_lbl("sh32_ror")
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x20})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_rot})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 4, "lo": 3, "shift": 0})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(sh_imm_32_4_7_base, 0)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
            mark_lbl(l_rot)
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x38})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_ror})
            emit_f3_jump(19, 0)
            mark_lbl(l_ror)
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x08 << 16) | 0x38})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
            emit_f3_jump(t_ror32_i, 0)

        def _sh64() -> None:
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x20})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 4, "lo": 3, "shift": 0})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(sh_imm_64_base, 0)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        emit_sz_split(fn32=_sh32, fn64=_sh64)

    def _tag_sh_cl() -> None:
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})

        def _cl32() -> None:
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": ((2 << 3) << 16) | (6 << 3)})
            emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 5, "lo": 3, "shift": 0})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(sh_cl_32_base, 0)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        def _cl64() -> None:
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": ((4 << 3) << 16) | (6 << 3)})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
            emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 3, "lo": 3, "shift": 0})
            emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(sh_cl_64_base, 0)})
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

        emit_sz_split(fn32=_cl32, fn64=_cl64)

    def_tag("SH_IMM", _tag_sh_imm)
    def_tag("SH_CL",  _tag_sh_cl)

    def _tag_grp3() -> None:
        l_w1 = fresh_lbl("g3_w1")
        l_32 = fresh_lbl("g3_32")
        l_32_hi = fresh_lbl("g3_32hi")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x4000})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_w1})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x38})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_imm_for_leaf(4, False)
        emit_f3_jump(test_rm_imm1, 0)
        mark_lbl(l_w1)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_32})
        l_16 = fresh_lbl("g3_16")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0838 << 16) | 0x0838})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_16})
        emit_f3_jump(t_idiv64, 2)
        mark_lbl(l_16)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0430 << 16) | 0x0C38})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(t_div16, 3)

        mark_lbl(l_32)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x20})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_32_hi})
        for idx_s, (sub, ik_v, tid_v, ce_v) in enumerate([(0, 6, test_rm_imm4, 0), (2, 0, t_not32, 0), (3, 0, t_neg32, 0)]):
            nxt = fresh_lbl("g332l") if idx_s < 2 else "p_x64_rej"
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": ((sub << 3) << 16) | 0x38})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt})
            emit_imm_for_leaf(ik_v, False)
            emit_f3_jump(tid_v, ce_v)
            if idx_s < 2:
                mark_lbl(nxt)
        mark_lbl(l_32_hi)
        for idx_s, (sub, tid_v) in enumerate([(6, t_div32), (7, t_idiv32)]):
            nxt = fresh_lbl("g332h") if idx_s < 1 else "p_x64_rej"
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": ((sub << 3) << 16) | 0x38})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt})
            emit_f3_jump(tid_v, 3)
            if idx_s < 1:
                mark_lbl(nxt)

    def _tag_grp5() -> None:
        l_n8 = fresh_lbl("g5_n8")
        l_32 = fresh_lbl("g5_32")
        l_32m = fresh_lbl("g5_32m")
        l_32s = fresh_lbl("g5_32s")
        l_32r = fresh_lbl("g5_32r")
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x0000 << 16) | 0x403F})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_n8})
        emit_f3_jump(t_inc8, 3)
        mark_lbl(l_n8)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4800 << 16) | 0x4837})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_32})
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 3, "lo": 3, "shift": 0})
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_inc64, 0)})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
        mark_lbl(l_32)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (0x4000 << 16) | 0x4C00})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_32m})
        for idx_s, (sub, tid_v, ce_v) in enumerate([(0, t_inc32, 0), (1, t_dec32, 0), (2, t_call_rm_reg, 3)]):
            nxt = fresh_lbl("g532r") if idx_s < 2 else "p_x64_rej"
            emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": ((sub << 3) << 16) | 0x38})
            emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": nxt})
            emit_f3_jump(tid_v, ce_v)
            if idx_s < 2:
                mark_lbl(nxt)
        mark_lbl(l_32m)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x38})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x1000})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": l_32s})
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x02})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": l_32r})
        emit_f3_jump(t_inc32_b, 2)
        mark_lbl(l_32r)
        emit_f3_jump(t_inc32_r, 2)
        mark_lbl(l_32s)
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": (6 << 16) | 0x07})
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
        emit_f3_jump(t_inc32_s2, 3)

    def_tag("GRP3", _tag_grp3)
    def_tag("GRP5", _tag_grp5)

    def_tag("TAG_AK0_IMM0", lambda: (
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07}),
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"}),
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"}),
    )[-1])
    def_tag("TAG_AK0_IMM8U", lambda: (
        emit({"op": "TEST_MASK", "src": 0, "cond_mode": 1, "imm32": 0x07}),
        emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"}),
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8}),
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"}),
    )[-1])
    def_tag("TAG_ANY_IMM8U", lambda: (
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8}),
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"}),
    )[-1])
    def_tag("TAG_ANY_IMM0", lambda: None)

    assert len(tag_emitters) <= 32

    # =========================================================================
    # Emit ParseVM Front-End (ALL Tier-1 `sram_lut` entry PCs < 36!)
    # =========================================================================
    emit({"label": "p_root_reject", "op": "REJECT", "aux_imm8": 2})
    emit({"label": "p_lut_vex2", "op": "BRANCH_FWD", "cond_mode": 0, "target": "p_vex2"})
    emit({"label": "p_lut_vex3", "op": "BRANCH_FWD", "cond_mode": 0, "target": "p_vex3"})

    emit_many([
        {"label": "p_b0_66", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 1},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 1, "lo": 1, "shift": 0},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x66, "flags": 0x0001},
        {"label": "p_b0_2e", "op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFF, "pattern": 0x2E, "flags": 0x0000},
        {"op": "PREFIX_ACC", "cond_mode": 0, "mask": 0xFE, "pattern": 0xF2, "flags": 0x0004},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_pfx_rex_tail"},

        {"label": "p_b0_f2", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 1},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 1, "lo": 1, "shift": 1},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_pfx_rex_tail"},

        {"label": "p_b0_f3", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 1},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 0, "lo": 0, "shift": 2},

        {"label": "_pfx_rex_tail", "op": "PREFIX_ACC", "cond_mode": 1, "mask": 0xF0, "pattern": 0x40, "flags": 0x0010},
        {"op": "PREFIX_ACC", "cond_mode": 4, "dst": 3},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 15, "lo": 0, "shift": 0, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_op_after_pfx"},

        {"label": "p_b0_rex", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 1},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 3, "lo": 0, "shift": 8},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 6, "lo": 6, "shift": 4, "or_acc": True},

        {"label": "_op_after_pfx", "op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_op_dispatch"},

        {"label": "p_b0_unprefixed", "op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 1},
    ])

    def emit_rule_list(rules: List[Tuple[int, int, str]], *, inline_last_fn: Optional[Callable[[], None]] = None) -> None:
        n = len(rules)
        for idx_rl, (msk, pat, tgt) in enumerate(rules):
            if msk == 0xFF:
                emit({"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": pat})
            else:
                emit({"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (pat << 16) | msk})
            if idx_rl + 1 == n and inline_last_fn is not None:
                emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
                mark_lbl(tgt)
                inline_last_fn()
                return
            emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": tgt})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_x64_rej"})

    def _inline_tag(tag_nm: str) -> Callable[[], None]:
        return lambda: (
            emit({"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name[tag_nm]}),
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"}),
        )[-1]

    mark_lbl("_op_dispatch")
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x80})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_qd_hi"})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x40})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_qd_01"})
    emit_rule_list([
        (0xC6, 0x04, "p_alu_ax_all"),
        (0xFF, 0x0F, "p_esc_0f"),
        (0xC6, 0x02, "p_alu_rmem"),
        (0xC6, 0x00, "p_alu_rmr"),
    ], inline_last_fn=_inline_tag("ALU_RMR"))

    mark_lbl("_qd_01")
    emit_rule_list([
        (0xF0, 0x50, "p_push_pop"),
        (0xF0, 0x70, "p_jcc8"),
        (0xFF, 0x63, "p_movsxd"),
        (0xFD, 0x69, "p_imul_imm"),
    ], inline_last_fn=_inline_tag("IMUL_IMM"))

    mark_lbl("_qd_hi")
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x40})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_qd_11"})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x20})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_oc_101"})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x10})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_oc_90"})
    emit_rule_list([
        (0xFC, 0x80, "p_grp1"),
        (0xFE, 0x84, "p_test_rmr"),
        (0xFE, 0x88, "p_mov_st"),
        (0xFF, 0x8B, "p_mov_8b"),
        (0xFF, 0x8D, "p_lea_8d"),
    ], inline_last_fn=_inline_tag("LEA"))

    mark_lbl("_oc_90")
    emit_rule_list([
        (0xFF, 0x90, "p_nop_90"),
        (0xFF, 0x99, "p_cdq_99"),
    ], inline_last_fn=lambda: (
        emit({"op": "SET_FIELD", "dst": 0, "cond_mode": 1, "imm32": 0x08080808}),
        emit({"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 11, "lo": 11, "shift": 0}),
        emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(t_cdq, 0)}),
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"}),
    )[-1])

    mark_lbl("_oc_101")
    emit_rule_list([
        (0xF0, 0xB0, "p_mov_r_all_imm"),
        (0xFF, 0xA8, "p_test_a8"),
    ], inline_last_fn=lambda: (
        emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8}),
        emit({"op": "SET_FIELD", "dst": 0, "cond_mode": 1, "imm32": 0x08080808}),
        emit_f3_jump(test_rm_imm1, 0),
    )[-1])

    mark_lbl("_qd_11")
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x20})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_oc_111"})
    emit_rule_list([
        (0xEE, 0xC0, "p_sh_imm"),
        (0xFF, 0xC3, "p_ret_c3"),
        (0xFE, 0xC6, "p_mov_rm_imm"),
        (0xFF, 0xD3, "p_sh_d3"),
    ], inline_last_fn=_inline_tag("SH_CL"))

    mark_lbl("_oc_111")
    emit_rule_list([
        (0xFF, 0xE8, "p_call_e8"),
        (0xFD, 0xE9, "p_jmp_rel"),
        (0xFE, 0xF6, "p_grp3"),
        (0xFE, 0xFE, "p_grp5"),
    ], inline_last_fn=_inline_tag("GRP5"))

    def emit_tag_fixed(lbl: str, tag_nm: str) -> None:
        emit({"label": lbl, "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name[tag_nm]})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"})

    def emit_preset_f3_tag(lbl: str, tid: int, ce: int, tag_nm: str) -> None:
        emit({"label": lbl, "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_const(tid, ce)})
        emit({"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name[tag_nm]})
        emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"})

    emit_tag_fixed("p_alu_rmem",   "ALU_RMEM")
    emit_tag_fixed("p_test_rmr",   "TEST_RMR")
    emit_tag_fixed("p_mov_st",     "MOV_ST")
    emit_tag_fixed("p_mov_8b",     "MOV_LD")
    emit_preset_f3_tag("p_movsxd", t_movsxd_r, 0, "TAG_AK0_IMM0")
    emit_tag_fixed("p_mov_rm_imm", "MOV_RM_IMM")
    emit({"label": "p_grp1", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x82})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
    emit({"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name["GRP1_ALL"]})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"})
    emit_tag_fixed("p_sh_imm", "SH_IMM")
    emit_tag_fixed("p_grp3",   "GRP3")

    # AL / EAX / RAX immediate forms jump directly into GRP1_ALL's shared register tails!
    emit({"label": "p_alu_ax_all", "op": "SET_FIELD", "dst": 0, "cond_mode": 1, "imm32": 0x08080808})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x01})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_alu_ax_w1"})
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": ((7 << 3) << 16) | 0x38})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ax8_7_shared"})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": 0x18})
    emit({"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"})
    emit({"op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 5, "lo": 5, "shift": 2})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_ax8_04_shared"})

    mark_lbl("_alu_ax_w1")
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
    emit({"op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 5, "lo": 3, "shift": 0})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_ax_32_64_shared"})

    emit({"label": "p_push_pop", "op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 2, "lo": 0, "shift": 0})
    emit({"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 8, "lo": 8, "shift": 3, "or_acc": True})
    emit({"op": "SET_FIELD", "dst": 0, "src": 1, "cond_mode": 4, "imm32": 0x08080808})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x08})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_is_pop"})
    emit_f3_jump(t_push_r, 1)
    mark_lbl("_is_pop")
    emit({"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 4})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_pop_rsp"})
    emit_f3_jump(t_pop_r_fast, 1)
    mark_lbl("_pop_rsp")
    emit_f3_jump(t_pop_r, 2)

    emit({"label": "p_mov_r_all_imm", "op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 2, "lo": 0, "shift": 0})
    emit({"op": "BITFIELD_ASM", "dst": 1, "src": 0, "hi": 8, "lo": 8, "shift": 3, "or_acc": True})
    emit({"op": "SET_FIELD", "dst": 0, "src": 1, "cond_mode": 4, "imm32": 0x08080808})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x08})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mri_w1"})
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 8})
    emit_f3_jump(mov_r_imm_8, 3)
    mark_lbl("_mri_w1")
    emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0800})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mri_64"})
    emit({"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x0001})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mri_16"})
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 8})
    emit_f3_jump(3, 0)
    emit({"label": "_mri_16", "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 2, "cond_mode": 8})
    emit_f3_jump(mov_r_imm_16, 3)
    emit({"label": "_mri_64", "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 8, "cond_mode": 8})
    emit_f3_jump(mov_r_imm_64_abs, 3)

    mark_lbl("p_nop_90")
    emit_f3_jump(0, 0)
    mark_lbl("p_ret_c3")
    emit_f3_jump(t_ret, 2)
    emit({"label": "p_call_e8", "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
    emit_f3_jump(t_call_rel32, 3)

    emit({"label": "p_jmp_rel", "op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x02})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_jmp_eb"})
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
    emit_f3_jump(28, 0)
    emit({"label": "_jmp_eb", "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10})
    emit_f3_jump(27, 0)

    mark_lbl("p_jcc8")
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x0A << 16) | 0x0E})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_jcc_common_tail"})

    # =========================================================================
    # 0x0F 2-byte Escape Dispatcher (split on op2[7] so max depth <= 12 steps!)
    # =========================================================================
    emit({"label": "p_esc_0f", "op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0})
    emit({"op": "CONSUME", "aux_imm8": 1})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x80})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_0f_hi"})
    emit_rule_list([
        (0xFF, 0x05, "_0f_syscall"),
        (0xFF, 0x1F, "_0f_nop"),
        (0xF0, 0x40, "_0f_cmov"),
    ], inline_last_fn=_inline_tag("CMOV_ALL"))

    mark_lbl("_0f_hi")
    emit_rule_list([
        (0xF0, 0x80, "_0f_jcc32"),
        (0xF0, 0x90, "_0f_setcc"),
        (0xFF, 0xAF, "_0f_imul"),
        (0xFF, 0xB8, "_0f_popcnt"),
        (0xFF, 0xBA, "_0f_bt"),
        (0xF6, 0xB6, "_0f_movx"),
    ], inline_last_fn=_inline_tag("MOVX"))

    mark_lbl("_0f_syscall")
    emit_f3_jump(t_syscall, 0)
    emit_preset_f3_tag("_0f_nop",    0,          0, "TAG_ANY_IMM0")
    emit_tag_fixed("_0f_imul",   "IMUL_RR")
    emit_preset_f3_tag("_0f_popcnt", t_popcnt32, 0, "TAG_AK0_IMM0")
    emit_preset_f3_tag("_0f_bt",     t_bt_imm,   1, "TAG_AK0_IMM8U")
    emit_tag_fixed("_0f_setcc",  "SETCC_ALL")

    mark_lbl("_0f_jcc32")
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x0A << 16) | 0x0E})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "p_x64_rej"})
    emit({"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10})
    mark_lbl("_jcc_common_tail")
    emit({"op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 3, "lo": 0, "shift": 0})
    emit({"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x0C << 16) | 0x0C})
    emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": "_jcc_hi"})
    emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(jcc_base_0_9, 0)})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})
    mark_lbl("_jcc_hi")
    emit({"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(jcc_base_12_15 - 12, 0)})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "_common_accept"})

    # =========================================================================
    # Ultra-Compact VEX2 (0xC5) & VEX3 (0xC4) AVX2 Decode Support
    # =========================================================================
    emit_many([
        {"label": "p_vex2", "op": "CONSUME", "aux_imm8": 1},
        {"op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x77},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v_m1"},
    ])
    emit_f3_jump(39, 0)

    emit_many([
        {"label": "p_vex3", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 2},
        {"op": "PEEK", "dst": 2, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x01 << 16) | 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v_m1"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x02 << 16) | 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_m2"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x03 << 16) | 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x22},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_44"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x39},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_44"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x00 << 16) | 0xFD},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v3_43"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x46},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_x64_rej"},
        {"label": "_v3_43", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_const(43, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_vex_go_imm8"},
        {"label": "_v3_44", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_const(44, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_vex_go_imm8"},

        {"label": "_v_m1", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x70 << 16) | 0xFD},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v_m1_imm0"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 1, "lo": 1, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(37, 0)},
        {"label": "_vex_go_imm8", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name["TAG_ANY_IMM8U"]},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"},

        {"label": "_v_m1_imm0", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name["TAG_ANY_IMM0"]},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x6F << 16) | 0xEF},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_v_m1_r"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 4, "lo": 4, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_const(32, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"},

        {"label": "_v_m1_r", "op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x6E << 16) | 0xEF},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v_31"},
    ])
    for op_v, lbl_v in [(0xFE, "_v_34"), (0xDB, "_v_35"), (0xEF, "_v_36")]:
        emit({"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": op_v})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": lbl_v})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_x64_rej"})

    emit({"label": "_v3_m2", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x80 | tag_by_name["TAG_ANY_IMM0"]})
    for op_v, lbl_v in [(0x40, "_v_40"), (0x47, "_v_41"), (0x58, "_v_42")]:
        emit({"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": op_v})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": lbl_v})
    emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_x64_rej"})

    for idx_v, (lbl_v, tid_v) in enumerate([
        ("_v_31", 31), ("_v_34", 34), ("_v_35", 35), ("_v_36", 36),
        ("_v_40", 40), ("_v_41", 41), ("_v_42", 42),
    ]):
        emit({"label": lbl_v, "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_const(tid_v, 0)})
        if idx_v < 6:
            emit({"op": "BRANCH_FWD", "cond_mode": 0, "target": "p_decode_modrm"})

    # =========================================================================
    # Shared ModR/M + SIB + Displacement Decoder (`p_decode_modrm`, 2-insn SIB `ak = 4 | sc`!)
    # =========================================================================
    emit_many([
        {"label": "p_decode_modrm", "op": "BITFIELD_ASM", "dst": 3, "src": 0, "hi": 11, "lo": 0, "shift": 16, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 5, "lo": 0, "shift": 9, "or_acc": True},
        {"op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 8, "lo": 8, "shift": 3, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 16, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 10, "lo": 10, "shift": 19, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 7, "lo": 0, "shift": 16, "or_acc": True},

        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0xC0 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_mrm_mem"},

        # mod == 3 (addr_kind = 0)
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x08080808},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 8, "lo": 8, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 21, "lo": 19, "shift": 3},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 3, "lo": 0, "shift": 6, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_pack_flags"},

        # mod != 3
        {"label": "_mrm_mem", "op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x04 << 16) | 0x07},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mrm_sib"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x05 << 16) | 0xC7},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_mrm_base_nosib"},

        # RIP-rel (addr_kind = 2, acc[0][12] = 1, base = x0 via 0x08080008!)
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x08080008},
        {"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 7, "lo": 7, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 7, "lo": 7, "shift": 12, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 18, "lo": 16, "shift": 3, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_pack_flags"},

        # Base without SIB (addr_kind = 1, acc[0][12] = 1)
        {"label": "_mrm_base_nosib", "op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 3, "lo": 0, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x08080808},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x00 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mrm_base_d0"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x40 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mrm_base_d8"},
        {"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_base_fin"},
        {"label": "_mrm_base_d8", "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_base_fin"},
        {"label": "_mrm_base_d0", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 8, "lo": 8, "shift": 0},
        {"label": "_mrm_base_fin", "op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 7, "lo": 7, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 7, "lo": 7, "shift": 12, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 18, "lo": 16, "shift": 3, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_pack_flags"},

        # SIB (rm_low == 4): `ak = 4 | sc` (`acc[0][2] = 1, acc[0][1:0] = sc`) in 2 insns!
        {"label": "_mrm_sib", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 7, "lo": 0, "shift": 24, "or_acc": True},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x00C00000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_sib_has_base"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x05 << 16) | 0x07},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_sib_has_base"},

        # no_base (base = x0 via 0x08080008!)
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 24, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 9, "lo": 9, "shift": 27, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x08080008},
        {"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_sib_classify_idx"},

        # has_base
        {"label": "_sib_has_base", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 8, "lo": 8, "shift": 11, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 24, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 0, "hi": 9, "lo": 9, "shift": 27, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x08080808},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x00C00000},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_sib_d0"},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x00400000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_sib_d8"},
        {"op": "PEEK_LE", "dst": 1, "offset": 0, "width": 4, "cond_mode": 10},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_sib_classify_idx"},
        {"label": "_sib_d8", "op": "PEEK_LE", "dst": 1, "offset": 0, "width": 1, "cond_mode": 10},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_sib_classify_idx"},
        {"label": "_sib_d0", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 8, "lo": 8, "shift": 0},

        {"label": "_sib_classify_idx", "op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x00000200},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_sib_has_idx"},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x20000000},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_sib_has_idx"},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x18000000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_sib_has_idx"},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_mrm_base_fin"},

        {"label": "_sib_has_idx", "op": "BITFIELD_ASM", "dst": 0, "src": 0, "hi": 31, "lo": 30, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 7, "lo": 7, "shift": 2, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 2, "hi": 18, "lo": 16, "shift": 3, "or_acc": True},

        {"label": "_mrm_pack_flags", "op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 16, "lo": 16, "shift": 10, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 27, "lo": 27, "shift": 11, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 3, "hi": 10, "lo": 9, "shift": 14, "or_acc": True},
    ])

    def emit_inline_tag_tree(indices: List[int]) -> None:
        if len(indices) == 1:
            tag_emitters[indices[0]][1]()
            return
        split_bit = 0
        for b in range(4, -1, -1):
            lo = [i for i in indices if not ((i >> b) & 1)]
            hi = [i for i in indices if ((i >> b) & 1)]
            if lo and hi:
                split_bit = b
                break
        lo = [i for i in indices if not ((i >> split_bit) & 1)]
        hi = [i for i in indices if ((i >> split_bit) & 1)]
        hi_lbl = fresh_lbl("tt")
        emit({"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": (1 << split_bit)})
        emit({"op": "BRANCH_FWD", "cond_mode": 1, "target": hi_lbl})
        emit_inline_tag_tree(lo)
        mark_lbl(hi_lbl)
        emit_inline_tag_tree(hi)

    emit_inline_tag_tree(list(range(len(tag_emitters))))

    emit({"label": "_common_accept", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0})
    emit({"op": "ACCEPT"})
    emit({"label": "p_x64_rej", "op": "REJECT", "aux_imm8": 2})

    for ins in pvm:
        tgt = ins.get("target")
        if tgt in label_aliases:
            ins["target"] = label_aliases[tgt]

    assert len(pvm) <= 1024, f"ParseVM count {len(pvm)} exceeds 1024!"

    valid_b0_ops: set[int] = set()
    for aop in range(8):
        base = aop * 8
        if aop in alu_rm_r_8:
            valid_b0_ops.add(base + 0)
        valid_b0_ops.add(base + 1)
        if (aop, 1) in alu_r_mem:
            valid_b0_ops.add(base + 2)
        if (aop, 2) in alu_r_mem or (aop, 4) in alu_r_mem or (aop, 8) in alu_r_mem:
            valid_b0_ops.add(base + 3)
        if aop in alu_rm_imm_8:
            valid_b0_ops.add(base + 4)
        valid_b0_ops.add(base + 5)
    valid_b0_ops.add(0x0F)
    for r in range(8):
        valid_b0_ops.update((0x50 + r, 0x58 + r, 0xB0 + r, 0xB8 + r))
    for cc in X86_CC_TO_CMOV_COND4:
        valid_b0_ops.add(0x70 + cc)
    valid_b0_ops.update((
        0x63, 0x69, 0x6B, 0x80, 0x81, 0x83, 0x84, 0x85, 0x88, 0x89, 0x8B, 0x8D,
        0x90, 0x99, 0xA8, 0xC0, 0xC1, 0xC3, 0xC6, 0xC7, 0xD0, 0xD1, 0xD3,
        0xE8, 0xE9, 0xEB, 0xF6, 0xF7, 0xFE, 0xFF,
    ))

    lut: List[Dict[str, Any]] = [
        {"opcode": "0x66", "name": "pfx_66", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": label_aliases.get("p_b0_66", "p_b0_66"), "template": "T_X64_NOP", "category": "x64_pfx"},
        {"opcode": "0x2E", "name": "pfx_2e", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": label_aliases.get("p_b0_2e", "p_b0_2e"), "template": "T_X64_NOP", "category": "x64_pfx"},
        {"opcode": "0xF2", "name": "pfx_f2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": label_aliases.get("p_b0_f2", "p_b0_f2"), "template": "T_X64_NOP", "category": "x64_pfx"},
        {"opcode": "0xF3", "name": "pfx_f3", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": label_aliases.get("p_b0_f3", "p_b0_f3"), "template": "T_X64_NOP", "category": "x64_pfx"},
    ]
    for rex in range(0x40, 0x50):
        lut.append({"opcode": f"0x{rex:02X}", "name": f"rex_{rex:02x}", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": label_aliases.get("p_b0_rex", "p_b0_rex"), "template": "T_X64_NOP", "category": "x64_pfx"})
    lut.append({"opcode": "0xC5", "name": "vex2_avx2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_lut_vex2", "template": "T_X64_NOP", "category": "x64_avx2"})
    lut.append({"opcode": "0xC4", "name": "vex3_avx2", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_lut_vex3", "template": "T_X64_NOP", "category": "x64_avx2"})
    lut.append({"opcode": "0x62", "name": "evex_trap_neg_ctrl", "delegate_tier": "trap", "insn_len": 1, "template": "T_X64_NOP", "category": "x64_trap"})

    unpfx_lbl = label_aliases.get("p_b0_unprefixed", "p_b0_unprefixed")
    for opb in sorted(valid_b0_ops):
        lut.append({"opcode": f"0x{opb:02X}", "name": f"op_{opb:02x}", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": unpfx_lbl, "template": "T_X64_NOP", "category": "x64_alu"})

    return _base_pack(
        pack_name="x86_64_omni_v2",
        isa_family="x86_64_avx2_omni_v2",
        mode_val="0x1A",
        provenance_note="Wave 25 Chimera-Omni x86-64 + AVX2 VEX2/VEX3 + full scalar CoreMark/Dhrystone execution pack (EVEX 0x62 trap)",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "vreg_win": False, "vreg_acc": False, "vec_vlen256": True, "ustate_mode": 3},
        hw_caps_req=["CAP_ZTSO", "CAP_ZBB", "CAP_ZICOND", "CAP_RVV128", "CAP_AUX6_RENAME", "CAP_PARSEVM_PREFIX", "CAP_SYS_INTERCEPT"],
        op_shift=0,
        op_mask=0xFF,
        lut_entries=lut,
        templates=tpls,
        parse_vm=pvm,
        pack_req_ztso=1,
        gmin=1,
        gmax=15,
        parse_prog_entries=1024,
        emitter_template_entries=512,
    )


def _a64_v26(
    dst: int = 7,
    rs1: int = 7,
    rs2: int = 7,
    imm_mode: int = 0,
    fixed_r: int = 0,
    imm13: int = 0,
) -> int:
    # alt_tmp=1 -> tmp5=x27, tmp6=x28 (disjoint from guest X0..X30 -> x1..x31 & SP -> x24)
    return (
        0x80000000
        | (1 << 30)
        | (dst & 0x7)
        | ((rs1 & 0x7) << 3)
        | ((rs2 & 0x7) << 6)
        | ((imm_mode & 0x7) << 9)
        | ((fixed_r & 0x1F) << 12)
        | ((imm13 & 0x1FFF) << 17)
    )


def build_aarch64_omni_v2_pack() -> Dict[str, Any]:
    tpls: Dict[str, Dict[str, Any]] = {}

    def add_tpl(name: str, d: Dict[str, Any]) -> int:
        assert name not in tpls, f"Duplicate template name {name}"
        tid = d["id"]
        for k, v in tpls.items():
            assert v["id"] != tid, f"Duplicate tid {tid} between {name} and {k}"
        tpls[name] = d
        return tid

    def alu_tpl(
        tid: int,
        name: str,
        rop: str,
        desc: int,
        *,
        use_imm: bool = False,
        amode: Optional[int] = None,
        wr_aux6: bool = False,
        rd_aux6: bool = False,
        push_arity: int = 1,
        native_op: Optional[int] = None,
        cat: str = "a64_alu",
    ) -> int:
        ex: Dict[str, Any] = {"imm32": f"0x{desc:08X}", "use_imm": use_imm}
        if amode is not None:
            ex["amode"] = amode
        if native_op is not None:
            ex["native_op"] = native_op
        d = _tpl(tid, cat, rop, push_arity=push_arity, op0_extra=ex, gmin=4, gmax=4)
        if wr_aux6:
            d["wr_aux6"] = True
        if rd_aux6:
            d["rd_aux6"] = True
        return add_tpl(name, d)

    def mem_ld_tpl(tid: int, name: str, rop: str, width: str, desc: int) -> int:
        d = _tpl(
            tid, "a64_mem", rop, uop_class="UOP_LOAD", width=width, push_arity=1,
            op0_extra={"imm32": f"0x{desc:08X}"}, gmin=4, gmax=4,
        )
        return add_tpl(name, d)

    def mem_st_tpl(tid: int, name: str, rop: str, width: str, desc: int) -> int:
        d = _tpl(
            tid, "a64_mem", rop, uop_class="UOP_STORE", width=width, push_arity=0,
            op0_extra={"imm32": f"0x{desc:08X}"}, gmin=4, gmax=4,
        )
        return add_tpl(name, d)

    # -------------------------------------------------------------------------
    # IDs 0..60: Preserve Wave 25 canonical names & AdvSIMD/FP templates
    # -------------------------------------------------------------------------
    add_tpl("T_A64_NOP", _tpl(0, "a64_ctrl", "BR_NOP", uop_class="UOP_BRANCH", gmin=4, gmax=4))
    alu_tpl(1,  "T_A64_AND_W",      "ALU_AND",  _a64_v26(0, 1, 2, 0), amode=5)
    alu_tpl(2,  "T_A64_ADD_W",      "ALU_ADDW", _a64_v26(0, 1, 2, 0), amode=5)
    alu_tpl(3,  "T_A64_ADD_IMM_W",  "ALU_ADDW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(4,  "T_A64_AND_IMM_W",  "ALU_AND",  _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(5,  "T_A64_EOR_W",      "ALU_XOR",  _a64_v26(0, 1, 2, 0), amode=5)
    alu_tpl(6,  "T_A64_SUB_W",      "ALU_SUBW", _a64_v26(0, 1, 2, 0), amode=5)
    alu_tpl(7,  "T_A64_SUB_IMM_W",  "ALU_SUBW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(8,  "T_A64_ORR_W",      "ALU_OR",   _a64_v26(0, 1, 2, 0), amode=5)
    alu_tpl(9,  "T_A64_ORN_W",      "ALU_ORN",  _a64_v26(0, 1, 2, 0), amode=5, cat="a64_zbb")
    alu_tpl(10, "T_A64_ORR_IMM_W",  "ALU_OR",   _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(11, "T_A64_ORR_X",      "ALU_OR",   _a64_v26(0, 1, 2, 0))
    alu_tpl(12, "T_A64_ADD_IMM_X",  "ALU_ADD",  _a64_v26(0, 1, 7, 0), use_imm=True, cat="a64_imm")
    alu_tpl(13, "T_A64_MOVZ_W",     "ALU_OR",   _a64_v26(0, 7, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(14, "T_A64_MOVK_W",     "ALU_OR",   _a64_v26(0, 5, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(15, "T_A64_ADRP",       "ALU_ADD",  _a64_v26(0, 7, 7, imm_mode=5), use_imm=True, cat="a64_imm")
    add_tpl("T_A64_MUL_W", {**_tpl(16, "a64_mul", "MD_MULW", uop_class="UOP_MULDIV", width="32b", push_arity=1, op0_extra={"zext32": True, "imm32": f"0x{_a64_v26(0, 1, 2, 0):08X}"}, gmin=4, gmax=4), "zext32": True})
    alu_tpl(17, "T_A64_LSL_W",      "ALU_SLLW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_shift")
    alu_tpl(18, "T_A64_LSR_W",      "ALU_SRLW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_shift")
    alu_tpl(19, "T_A64_LSR_X",      "ALU_SRL",  _a64_v26(0, 1, 7, 0), use_imm=True, cat="a64_shift")
    alu_tpl(20, "T_A64_ROR_W",      "ALU_RORW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_zbb")
    alu_tpl(21, "T_A64_SBFX_W",     "ALU_SRAW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, cat="a64_shift")
    alu_tpl(22, "T_A64_SUBS_W",     "ALU_SUBW", _a64_v26(0, 1, 2, 0), amode=5, wr_aux6=True, cat="a64_flags")
    alu_tpl(23, "T_A64_CMP_IMM_W",  "ALU_SUBW", _a64_v26(7, 1, 7, 0), use_imm=True, amode=5, wr_aux6=True, push_arity=0, cat="a64_flags")
    alu_tpl(24, "T_A64_SUBS_IMM_W", "ALU_SUBW", _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, wr_aux6=True, cat="a64_flags")
    alu_tpl(25, "T_A64_SUBS_IMM_X", "ALU_SUB",  _a64_v26(0, 1, 7, 0), use_imm=True, amode=3, wr_aux6=True, cat="a64_flags")
    alu_tpl(26, "T_A64_TST_IMM_W",  "ALU_AND",  _a64_v26(0, 1, 7, 0), use_imm=True, amode=5, wr_aux6=True, cat="a64_flags")
    alu_tpl(27, "T_A64_CSEL_W",     "ALU_CMOV_AUX6", _a64_v26(0, 2, 1, 0), amode=7, rd_aux6=True, native_op=0, cat="a64_zicond")
    alu_tpl(28, "T_A64_CINC_W",     "ALU_CMOV_AUX6", _a64_v26(0, 1, 2, 0), amode=7, rd_aux6=True, native_op=16, cat="a64_zicond")
    add_tpl("T_A64_B",   _tpl(29, "a64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_a64_v26(7, 7, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))
    add_tpl("T_A64_BL",  _tpl(30, "a64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(4, 7, 7, imm_mode=3, imm13=0, fixed_r=31):08X}"}, gmin=4, gmax=4))
    add_tpl("T_A64_B_COND", {**_tpl(31, "a64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", op0_extra={"aux": 0, "imm32": f"0x{_a64_v26(7, 7, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4), "rd_aux6": True})
    add_tpl("T_A64_CBZ",  _tpl(32, "a64_br", "BR_EQ", uop_class="UOP_BRANCH", op0_extra={"aux": 0, "imm32": f"0x{_a64_v26(7, 0, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))
    add_tpl("T_A64_CBNZ", _tpl(33, "a64_br", "BR_NE", uop_class="UOP_BRANCH", op0_extra={"aux": 1, "imm32": f"0x{_a64_v26(7, 0, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))
    add_tpl("T_A64_RET",  _tpl(34, "a64_br", "BR_RET", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_a64_v26(7, 1, 7, imm_mode=2, imm13=0):08X}"}, gmin=4, gmax=4))
    mem_ld_tpl(35, "T_A64_LDR_X", "MEM_LD", "64b", _a64_v26(0, 1, 7, 0))
    mem_st_tpl(36, "T_A64_STR_X", "MEM_SD", "64b", _a64_v26(7, 1, 0, 0))
    alu_tpl(37, "T_A64_LDP_X", "ALU_ADD", _a64_v26(5, 1, 7, 0), use_imm=True, cat="a64_mem")
    alu_tpl(38, "T_A64_STP_X", "ALU_ADD", _a64_v26(5, 1, 7, 0), use_imm=True, cat="a64_mem")
    add_tpl("T_A64_LDR_D",  _tpl(39, "a64_mem",  "MEM_FLD",        uop_class="UOP_LOAD",  width="f64",      idx31_is_zero=False, gmin=4, gmax=4))
    add_tpl("T_A64_STR_S",  _tpl(40, "a64_mem",  "MEM_FSW",        uop_class="UOP_STORE", width="f32",      idx31_is_zero=False, gmin=4, gmax=4))
    add_tpl("T_A64_LDR_Q",  _tpl(41, "a64_simd", "RVV_VLE32",      uop_class="UOP_VEC",   width="v128_i32", idx31_is_zero=False, gmin=4, gmax=4))
    add_tpl("T_A64_LDP_Q",  _tpl(42, "a64_simd", "RVV_VLE32",      uop_class="UOP_VEC",   width="v128_i32", idx31_is_zero=False, gmin=4, gmax=4))
    add_tpl("T_A64_STP_Q",  _tpl(43, "a64_simd", "RVV_VSE32",      uop_class="UOP_VEC",   width="v128_i32", idx31_is_zero=False, gmin=4, gmax=4))
    add_tpl("T_A64_FMOV_S", _tpl(44, "a64_fp",   "FP_MV_W",        uop_class="UOP_FP",    width="f32",      idx31_is_zero=True,  gmin=4, gmax=4))
    add_tpl("T_A64_FMOV_D", _tpl(45, "a64_fp",   "FP_MV_X",        uop_class="UOP_FP",    width="f64",      idx31_is_zero=True,  gmin=4, gmax=4))
    add_tpl("T_A64_VADD",   _tpl(46, "a64_simd", "RVV_VADD_VV",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VADDV",  _tpl(47, "a64_simd", "RVV_VRED_SUM",   uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VCNT",   _tpl(48, "a64_simd", "ALU_CPOP",       uop_class="UOP_VEC",   width="v128_i8",  gmin=4, gmax=4))
    add_tpl("T_A64_VAND",   _tpl(49, "a64_simd", "RVV_VAND_VV",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VBIC",   _tpl(50, "a64_simd", "RVV_VAND_VV",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VEOR",   _tpl(51, "a64_simd", "RVV_VXOR_VV",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VCMEQ",  _tpl(52, "a64_simd", "RVV_VMSEQ_VV",   uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VDUP",   _tpl(53, "a64_simd", "RVV_VMV_V_X",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VMLA",   _tpl(54, "a64_simd", "RVV_VFMACC_VV",  uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VMUL",   _tpl(55, "a64_simd", "RVV_VMUL_VV",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VMOV",   _tpl(56, "a64_simd", "RVV_VMV_V_X",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VEXT",   _tpl(57, "a64_simd", "RVV_VSLIDEDOWN", uop_class="UOP_VEC",   width="v128_i8",  gmin=4, gmax=4))
    add_tpl("T_A64_VMOVI",  _tpl(58, "a64_simd", "RVV_VCONST_128", uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VMVNI",  _tpl(59, "a64_simd", "RVV_VNOT_V",     uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))
    add_tpl("T_A64_VUSHR",  _tpl(60, "a64_simd", "RVV_VSRL_VX",    uop_class="UOP_VEC",   width="v128_i32", gmin=4, gmax=4))

    cur_id = 61
    def next_tid() -> int:
        nonlocal cur_id
        t = cur_id
        cur_id += 1
        return t

    # System / Branch / ADR
    t_svc = add_tpl("T_A64_SVC", {**_tpl(next_tid(), "a64_ctrl", "SYS_INTERCEPT", uop_class="UOP_SYSTEM", gmin=4, gmax=4), "is_sys_intercept": True})
    t_adr = alu_tpl(next_tid(), "T_A64_ADR", "ALU_ADD", _a64_v26(0, 7, 7, imm_mode=3, imm13=0), use_imm=True, cat="a64_imm")
    t_br_reg  = add_tpl("T_A64_BR_REG",  _tpl(next_tid(), "a64_br", "BR_JALR", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_a64_v26(7, 1, 7, imm_mode=2, imm13=0):08X}"}, gmin=4, gmax=4))
    t_blr_reg = add_tpl("T_A64_BLR_REG", _tpl(next_tid(), "a64_br", "BR_JALR", uop_class="UOP_BRANCH", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(4, 1, 7, imm_mode=2, imm13=0, fixed_r=31):08X}"}, gmin=4, gmax=4))

    # 2-beat 32-bit CBZ_W / CBNZ_W
    t_cbz_w0 = alu_tpl(next_tid(), "T_A64_CBZ_W_0", "ALU_ADD_UW", _a64_v26(5, 0, 7, 0), cat="a64_br")
    add_tpl("T_A64_CBZ_W_1", _tpl(next_tid(), "a64_br", "BR_EQ", uop_class="UOP_BRANCH", op0_extra={"aux": 0, "imm32": f"0x{_a64_v26(7, 5, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))
    t_cbnz_w0 = alu_tpl(next_tid(), "T_A64_CBNZ_W_0", "ALU_ADD_UW", _a64_v26(5, 0, 7, 0), cat="a64_br")
    add_tpl("T_A64_CBNZ_W_1", _tpl(next_tid(), "a64_br", "BR_NE", uop_class="UOP_BRANCH", op0_extra={"aux": 1, "imm32": f"0x{_a64_v26(7, 5, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))

    # 16 B.cond templates (SET_FIELD cm=4 direct index)
    bcond_specs = [
        (0, False, False), (1, False, False), (2, False, False), (3, False, False),
        (5, True,  False), (6, True,  False), (7, True,  False), (7, True,  True),
        (3, True,  False), (4, True,  False), (5, False, False), (4, False, False),
        (0, True,  False), (6, False, False),
    ]
    t_bcond_base = cur_id
    for c_idx in range(16):
        tid = next_tid()
        if c_idx < 14:
            aux_c, fl1, bop1 = bcond_specs[c_idx]
            add_tpl(f"T_A64_BCOND_{c_idx}", {
                **_tpl(tid, "a64_br", "BR_AUX6_CC", uop_class="UOP_BRANCH", op0_extra={
                    "aux": aux_c, "flag1": fl1, "br_op1": bop1,
                    "imm32": f"0x{_a64_v26(7, 7, 7, imm_mode=3, imm13=0):08X}",
                }, gmin=4, gmax=4),
                "rd_aux6": True,
            })
        else:
            add_tpl(f"T_A64_BCOND_{c_idx}", _tpl(tid, "a64_br", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_a64_v26(7, 7, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))

    # TBZ / TBNZ for common bit positions [0, 1, 2, 7, 15, 31] (24 templates)
    tbz_bits = [0, 1, 2, 7, 15, 31]
    t_tbz_map: Dict[int, int] = {}
    t_tbnz_map: Dict[int, int] = {}
    for b in tbz_bits:
        t_tbz_map[b] = alu_tpl(next_tid(), f"T_A64_TBZ_{b}_0", "ALU_BEXT", _a64_v26(5, 0, 7, imm_mode=2, imm13=b), use_imm=True, cat="a64_br")
        add_tpl(f"T_A64_TBZ_{b}_1", _tpl(next_tid(), "a64_br", "BR_EQ", uop_class="UOP_BRANCH", op0_extra={"aux": 0, "imm32": f"0x{_a64_v26(7, 5, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))
    for b in tbz_bits:
        t_tbnz_map[b] = alu_tpl(next_tid(), f"T_A64_TBNZ_{b}_0", "ALU_BEXT", _a64_v26(5, 0, 7, imm_mode=2, imm13=b), use_imm=True, cat="a64_br")
        add_tpl(f"T_A64_TBNZ_{b}_1", _tpl(next_tid(), "a64_br", "BR_NE", uop_class="UOP_BRANCH", op0_extra={"aux": 1, "imm32": f"0x{_a64_v26(7, 5, 7, imm_mode=3, imm13=0):08X}"}, gmin=4, gmax=4))

    # Immediate ADD/ADDS/SUB/SUBS: 8 consecutive 1-beat templates (sf<<2 | op_i) for SET_FIELD cm=4!
    t_asi_base = cur_id
    for sf in (0, 1):
        for op_i, (rw, rx, wrf) in enumerate([
            ("ALU_ADDW", "ALU_ADD", False),
            ("ALU_ADDW", "ALU_ADD", True),
            ("ALU_SUBW", "ALU_SUB", False),
            ("ALU_SUBW", "ALU_SUB", True),
        ]):
            am_m = 5 if sf == 0 else (3 if wrf else None)
            alu_tpl(next_tid(), f"T_A64_ASI_{sf}_{op_i}", rw if sf == 0 else rx, _a64_v26(0, 1, 7, 0), use_imm=True, amode=am_m, wr_aux6=wrf, cat="a64_flags" if wrf else "a64_imm")

    # Universal 4-beat Logical Immediate (sf=0: opc 0..3; sf=1: opc 0..1 -> 24 templates)
    # Uses ~ROR(-2 << imms, immr) == ROR((1 << (imms + 1)) - 1, immr) == mask (zero SUB_LUT!)
    t_logi_chains: Dict[Tuple[int, int], int] = {}
    for sf, opc_list in [(0, (0, 1, 2, 3)), (1, (0, 1))]:
        sll_op = "ALU_SLLW" if sf == 0 else "ALU_SLL"
        ror_op = "ALU_RORW" if sf == 0 else "ALU_ROR"
        am_m   = 5 if sf == 0 else None
        spec_l = [("ALU_ANDN", False), ("ALU_ORN", False), ("ALU_XNOR", False), ("ALU_ANDN", True)]
        for opc_i in opc_list:
            rop, wrf = spec_l[opc_i]
            b0 = alu_tpl(next_tid(), f"T_A64_LOGI_{sf}_{opc_i}_0", "ALU_ADD", _a64_v26(5, 7, 7, imm_mode=2, imm13=0x1FFE), use_imm=True, amode=am_m)
            alu_tpl(next_tid(), f"T_A64_LOGI_{sf}_{opc_i}_1", sll_op, _a64_v26(5, 5, 7, imm_mode=7), use_imm=True, amode=am_m)
            alu_tpl(next_tid(), f"T_A64_LOGI_{sf}_{opc_i}_2", ror_op, _a64_v26(5, 5, 7, imm_mode=6), use_imm=True, amode=am_m)
            alu_tpl(next_tid(), f"T_A64_LOGI_{sf}_{opc_i}_3", rop,    _a64_v26(0, 1, 5, 0), amode=(5 if sf == 0 else (3 if wrf else None)), wr_aux6=wrf)
            t_logi_chains[(sf, opc_i)] = b0

    # Move Wide (raw unshifted imm16 in f1 -> 100% signed-32b UOC-cacheable for all hw=0..3!)
    t_movz_x = alu_tpl(next_tid(), "T_A64_MOVZ_X", "ALU_OR",  _a64_v26(0, 7, 7, 0), use_imm=True, cat="a64_imm")
    t_movn_w = alu_tpl(next_tid(), "T_A64_MOVN_W", "ALU_ORN", _a64_v26(0, 7, 7, 0), use_imm=True, amode=5, cat="a64_imm")
    t_movn_x = alu_tpl(next_tid(), "T_A64_MOVN_X", "ALU_ORN", _a64_v26(0, 7, 7, 0), use_imm=True, cat="a64_imm")

    t_movz_w_hw1 = alu_tpl(next_tid(), "T_A64_MOVZ_W1_0", "ALU_OR",   _a64_v26(5, 7, 7, 0), use_imm=True, cat="a64_imm")
    alu_tpl(next_tid(), "T_A64_MOVZ_W1_1", "ALU_SLLW", _a64_v26(0, 5, 7, imm_mode=2, imm13=16), use_imm=True, amode=5, cat="a64_imm")
    t_movz_x_hw1 = cur_id  # Contiguous stride-2 block for hw in {1, 2, 3}
    for hw_z in (1, 2, 3):
        alu_tpl(next_tid(), f"T_A64_MOVZ_X{hw_z}_0", "ALU_OR",  _a64_v26(5, 7, 7, 0), use_imm=True, cat="a64_imm")
        alu_tpl(next_tid(), f"T_A64_MOVZ_X{hw_z}_1", "ALU_SLL", _a64_v26(0, 5, 7, imm_mode=2, imm13=16 * hw_z), use_imm=True, cat="a64_imm")

    t_movn_w_hw1 = alu_tpl(next_tid(), "T_A64_MOVN_W1_0", "ALU_OR",   _a64_v26(5, 7, 7, 0), use_imm=True, cat="a64_imm")
    alu_tpl(next_tid(), "T_A64_MOVN_W1_1", "ALU_SLLW", _a64_v26(5, 5, 7, imm_mode=2, imm13=16), use_imm=True, amode=5, cat="a64_imm")
    alu_tpl(next_tid(), "T_A64_MOVN_W1_2", "ALU_ORN",  _a64_v26(0, 7, 5, 0), amode=5, cat="a64_imm")
    t_movn_x_hi: Dict[int, int] = {}
    for hw_n in (1, 2, 3):
        t_movn_x_hi[hw_n] = alu_tpl(next_tid(), f"T_A64_MOVN_X{hw_n}_0", "ALU_OR",  _a64_v26(5, 7, 7, 0), use_imm=True, cat="a64_imm")
        alu_tpl(next_tid(), f"T_A64_MOVN_X{hw_n}_1", "ALU_SLL", _a64_v26(5, 5, 7, imm_mode=2, imm13=16 * hw_n), use_imm=True, cat="a64_imm")
        alu_tpl(next_tid(), f"T_A64_MOVN_X{hw_n}_2", "ALU_ORN", _a64_v26(0, 7, 5, 0), cat="a64_imm")

    t_movk_w_hw0 = alu_tpl(next_tid(), "T_A64_MOVK_W0_0", "ALU_SRLW", _a64_v26(5, 0, 7, imm_mode=2, imm13=16), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_MOVK_W0_1", "ALU_SLLW", _a64_v26(5, 5, 7, imm_mode=2, imm13=16), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_MOVK_W0_2", "ALU_OR",   _a64_v26(0, 5, 7, 0), use_imm=True, amode=5)
    t_movk_w_hw1 = alu_tpl(next_tid(), "T_A64_MOVK_W1_0", "ALU_SLLW", _a64_v26(5, 0, 7, imm_mode=2, imm13=16), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_MOVK_W1_1", "ALU_OR",   _a64_v26(5, 5, 7, 0), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_MOVK_W1_2", "ALU_RORW", _a64_v26(0, 5, 7, imm_mode=2, imm13=16), use_imm=True, amode=5)

    t_movk_x_hw0 = alu_tpl(next_tid(), "T_A64_MOVK_X0_0", "ALU_SRL", _a64_v26(5, 0, 7, imm_mode=2, imm13=16), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X0_1", "ALU_SLL", _a64_v26(5, 5, 7, imm_mode=2, imm13=16), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X0_2", "ALU_OR",  _a64_v26(0, 5, 7, 0), use_imm=True)
    t_movk_x_hw1 = alu_tpl(next_tid(), "T_A64_MOVK_X1_0", "ALU_ROR", _a64_v26(5, 0, 7, imm_mode=2, imm13=32), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X1_1", "ALU_SLL", _a64_v26(5, 5, 7, imm_mode=2, imm13=16), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X1_2", "ALU_OR",  _a64_v26(5, 5, 7, 0), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X1_3", "ALU_ROR", _a64_v26(0, 5, 7, imm_mode=2, imm13=48), use_imm=True)
    t_movk_x_hw2 = alu_tpl(next_tid(), "T_A64_MOVK_X2_0", "ALU_ROR", _a64_v26(5, 0, 7, imm_mode=2, imm13=48), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X2_1", "ALU_SLL", _a64_v26(5, 5, 7, imm_mode=2, imm13=16), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X2_2", "ALU_OR",  _a64_v26(5, 5, 7, 0), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X2_3", "ALU_ROR", _a64_v26(0, 5, 7, imm_mode=2, imm13=32), use_imm=True)
    t_movk_x_hw3 = alu_tpl(next_tid(), "T_A64_MOVK_X3_0", "ALU_SLL", _a64_v26(5, 0, 7, imm_mode=2, imm13=16), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X3_1", "ALU_OR",  _a64_v26(5, 5, 7, 0), use_imm=True)
    alu_tpl(next_tid(), "T_A64_MOVK_X3_2", "ALU_ROR", _a64_v26(0, 5, 7, imm_mode=2, imm13=16), use_imm=True)

    # Universal 4-beat SBFM / UBFM (sf=0,1) + BFI/BFXIL + EXTR (zero SUB_LUT: ~imms == (W-1 - imms) mod W!)
    t_bfm_chains: Dict[Tuple[int, bool], int] = {}
    for sf in (0, 1):
        sll_op = "ALU_SLLW" if sf == 0 else "ALU_SLL"
        am_m = 5 if sf == 0 else None
        for is_signed in (False, True):
            sr_op = ("ALU_SRAW" if is_signed else "ALU_SRLW") if sf == 0 else ("ALU_SRA" if is_signed else "ALU_SRL")
            b0 = alu_tpl(next_tid(), f"T_A64_BFM_{sf}_{int(is_signed)}_0", "ALU_XNOR", _a64_v26(6, 7, 7, imm_mode=7), use_imm=True)
            alu_tpl(next_tid(), f"T_A64_BFM_{sf}_{int(is_signed)}_1", sll_op, _a64_v26(5, 1, 6, 0), amode=am_m)
            alu_tpl(next_tid(), f"T_A64_BFM_{sf}_{int(is_signed)}_2", "ALU_ADD", _a64_v26(6, 6, 7, imm_mode=6), use_imm=True)
            alu_tpl(next_tid(), f"T_A64_BFM_{sf}_{int(is_signed)}_3", sr_op,  _a64_v26(0, 5, 6, 0), amode=am_m)
            t_bfm_chains[(sf, is_signed)] = b0

    t_bfi_w = alu_tpl(next_tid(), "T_A64_BFI_W_0", "ALU_SLLW", _a64_v26(5, 1, 7, imm_mode=7), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_BFI_W_1", "ALU_XOR", _a64_v26(5, 5, 0, 0), amode=5)
    alu_tpl(next_tid(), "T_A64_BFI_W_2", "ALU_AND", _a64_v26(5, 5, 7, imm_mode=6), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_BFI_W_3", "ALU_XOR", _a64_v26(0, 0, 5, 0), amode=5)

    t_bfxil_w = alu_tpl(next_tid(), "T_A64_BFXIL_W_0", "ALU_SRLW", _a64_v26(5, 1, 7, imm_mode=7), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_BFXIL_W_1", "ALU_XOR", _a64_v26(5, 5, 0, 0), amode=5)
    alu_tpl(next_tid(), "T_A64_BFXIL_W_2", "ALU_AND", _a64_v26(5, 5, 7, imm_mode=6), use_imm=True, amode=5)
    alu_tpl(next_tid(), "T_A64_BFXIL_W_3", "ALU_XOR", _a64_v26(0, 0, 5, 0), amode=5)

    t_extr_w = alu_tpl(next_tid(), "T_A64_EXTR_W_0", "ALU_SLL", _a64_v26(5, 1, 7, imm_mode=2, imm13=32), use_imm=True)
    alu_tpl(next_tid(), "T_A64_EXTR_W_1", "ALU_ADD_UW", _a64_v26(5, 2, 5, 0))
    alu_tpl(next_tid(), "T_A64_EXTR_W_2", "ALU_SRL",    _a64_v26(5, 5, 7, 0), use_imm=True)
    alu_tpl(next_tid(), "T_A64_EXTR_W_3", "ALU_ADD_UW", _a64_v26(0, 5, 7, 0))
    t_ror_x = alu_tpl(next_tid(), "T_A64_ROR_X", "ALU_ROR", _a64_v26(0, 2, 7, 0), use_imm=True, cat="a64_zbb")
    t_extr_x = alu_tpl(next_tid(), "T_A64_EXTR_X_0", "ALU_SRL", _a64_v26(5, 2, 7, imm_mode=7), use_imm=True)
    alu_tpl(next_tid(), "T_A64_EXTR_X_1", "ALU_SUB", _a64_v26(6, 7, 7, imm_mode=7), use_imm=True)
    alu_tpl(next_tid(), "T_A64_EXTR_X_2", "ALU_SLL", _a64_v26(6, 1, 6, 0))
    alu_tpl(next_tid(), "T_A64_EXTR_X_3", "ALU_OR",  _a64_v26(0, 5, 6, 0))

    # Logical Register: 16 consecutive 1-beat unshifted (SET_FIELD cm=4!) + 2-beat shifted
    log_ops_map = {
        (0, 0): ("ALU_AND", False), (0, 1): ("ALU_ANDN", False),
        (1, 0): ("ALU_OR",  False), (1, 1): ("ALU_ORN",  False),
        (2, 0): ("ALU_XOR", False), (2, 1): ("ALU_XNOR", False),
        (3, 0): ("ALU_AND", True),  (3, 1): ("ALU_ANDN", True),
    }
    t_log_unsh_base = cur_id
    for sf in (0, 1):
        for opc_i in range(4):
            for inv in (0, 1):
                rop, wrf = log_ops_map[(opc_i, inv)]
                am_m = 5 if sf == 0 else (3 if wrf else None)
                alu_tpl(next_tid(), f"T_A64_LOGR_{sf}_{opc_i}_{inv}", rop, _a64_v26(0, 1, 2, 0), amode=am_m, wr_aux6=wrf)

    sh_ops_w = ["ALU_SLLW", "ALU_SRLW", "ALU_SRAW", "ALU_RORW"]
    sh_ops_x = ["ALU_SLL",  "ALU_SRL",  "ALU_SRA",  "ALU_ROR"]
    t_log_sh: Dict[Tuple[int, int, int], int] = {}
    log_sh_forms = [
        (0, 0, 1), (0, 1, 0), (0, 1, 2), (0, 2, 0), (0, 3, 2),
        (1, 0, 1), (1, 1, 2),
    ]
    for sf, st, opc_i in log_sh_forms:
        s_ops = sh_ops_w if sf == 0 else sh_ops_x
        rop, wrf = log_ops_map[(opc_i, 0)]
        b0 = alu_tpl(next_tid(), f"T_A64_LOGSH_{sf}_{st}_{opc_i}_0", s_ops[st], _a64_v26(5, 2, 7, 0), use_imm=True, amode=(5 if sf == 0 else None))
        alu_tpl(next_tid(), f"T_A64_LOGSH_{sf}_{st}_{opc_i}_1", rop, _a64_v26(0, 1, 5, 0), amode=(5 if sf == 0 else None), wr_aux6=wrf)
        t_log_sh[(sf, st, opc_i)] = b0

    # Add/Sub Register: 8 consecutive 1-beat unshifted (SET_FIELD cm=4!) + shifted + extended
    addsub_spec = [
        ("ALU_ADDW", "ALU_ADD", False),
        ("ALU_ADDW", "ALU_ADD", True),
        ("ALU_SUBW", "ALU_SUB", False),
        ("ALU_SUBW", "ALU_SUB", True),
    ]
    t_addsub_unsh_base = cur_id
    for sf in (0, 1):
        for op_i in range(4):
            rw, rx, wrf = addsub_spec[op_i]
            am_m = 5 if sf == 0 else (3 if wrf else None)
            alu_tpl(next_tid(), f"T_A64_ASR_{sf}_{op_i}", rw if sf == 0 else rx, _a64_v26(0, 1, 2, 0), amode=am_m, wr_aux6=wrf)

    t_addsub_sh: Dict[Tuple[int, int, int], int] = {}
    assh_forms = [
        (0, 0, 0), (0, 1, 0), (0, 1, 3),
        (1, 0, 0), (1, 0, 2),
    ]
    for sf, st, op_i in assh_forms:
        s_ops = sh_ops_w if sf == 0 else sh_ops_x
        rw, rx, wrf = addsub_spec[op_i]
        am_m = 5 if sf == 0 else (3 if wrf else None)
        b0 = alu_tpl(next_tid(), f"T_A64_ASSH_{sf}_{st}_{op_i}_0", s_ops[st], _a64_v26(5, 2, 7, 0), use_imm=True, amode=(5 if sf == 0 else None))
        alu_tpl(next_tid(), f"T_A64_ASSH_{sf}_{st}_{op_i}_1", rw if sf == 0 else rx, _a64_v26(0, 1, 5, 0), amode=am_m, wr_aux6=wrf)
        t_addsub_sh[(sf, st, op_i)] = b0

    ext_b0_spec = {
        0: ("ALU_AND",    _a64_v26(5, 2, 7, imm_mode=2, imm13=0xFF), True),
        1: ("ALU_ZEXT_H", _a64_v26(5, 2, 7, 0), False),
        5: ("ALU_SEXT_H", _a64_v26(5, 2, 7, 0), False),
    }
    t_addsub_ext: Dict[Tuple[int, int, int], Tuple[int, int]] = {
        (0, 0, 2): (t_addsub_sh[(0, 0, 0)], 1),
        (0, 0, 3): (t_addsub_sh[(0, 0, 0)], 1),
        (1, 0, 3): (t_addsub_sh[(1, 0, 0)], 1),
    }
    for sf, op_i, opt in [
        (0, 0, 0),
        (0, 3, 0), (0, 3, 1), (0, 3, 5),
    ]:
        rw, rx, wrf = addsub_spec[op_i]
        erop, edesc, euimm = ext_b0_spec[opt]
        b0 = alu_tpl(next_tid(), f"T_A64_ASEXT_{sf}_{op_i}_{opt}_0", erop, edesc, use_imm=euimm)
        alu_tpl(next_tid(), f"T_A64_ASEXT_{sf}_{op_i}_{opt}_1", rw, _a64_v26(0, 1, 5, 0), amode=5, wr_aux6=wrf)
        t_addsub_ext[(sf, op_i, opt)] = (b0, 1)
    b0_u = alu_tpl(next_tid(), "T_A64_ASEXT_1_0_2_0", "ALU_ADD_UW", _a64_v26(5, 2, 7, 0), use_imm=True, native_op=22)
    alu_tpl(next_tid(), "T_A64_ASEXT_1_0_2_1", "ALU_ADD", _a64_v26(0, 1, 5, 0))
    t_addsub_ext[(1, 0, 2)] = (b0_u, 1)

    # Conditional Select: mode 0 & mode 1 all 16 conds (SET_FIELD cm=4!); mode 3 (CSNEG) conds [0,1,4,5]
    arm_to_cond4 = [0, 1, 2, 3, 13, 14, 15, 7, 11, 12, 5, 4, 8, 6]
    t_csel_base: Dict[int, int] = {}
    for mode2 in (0, 1):
        t_csel_base[mode2] = cur_id
        for ac in range(16):
            if ac < 14:
                c4 = arm_to_cond4[ac]
                desc = _a64_v26(0, 2, 1, 0) if mode2 == 0 else _a64_v26(0, 1, 2, 0)
                alu_tpl(next_tid(), f"T_A64_CS_{mode2}_{ac}_0", "ALU_CMOV_AUX6", desc, amode=7, rd_aux6=True, native_op=(mode2 << 4) | c4, cat="a64_zicond")
            else:
                alu_tpl(next_tid(), f"T_A64_CS_{mode2}_{ac}_0", "ALU_OR", _a64_v26(0, 1, 7, 0), cat="a64_zicond")
            alu_tpl(next_tid(), f"T_A64_CS_{mode2}_{ac}_1", "ALU_ADD_UW", _a64_v26(0, 0, 7, 0), cat="a64_zicond")

    t_csinv_map: Dict[Tuple[int, int], int] = {}
    for mode2, ac_list in [(3, (4,))]:
        for ac in ac_list:
            c4 = arm_to_cond4[ac]
            b0 = alu_tpl(next_tid(), f"T_A64_CS_{mode2}_{ac}_0", "ALU_CMOV_AUX6", _a64_v26(0, 1, 2, 0), amode=7, rd_aux6=True, native_op=(mode2 << 4) | c4, cat="a64_zicond")
            alu_tpl(next_tid(), f"T_A64_CS_{mode2}_{ac}_1", "ALU_ADD_UW", _a64_v26(0, 0, 7, 0), cat="a64_zicond")
            t_csinv_map[(mode2, ac)] = b0

    # DP2: UDIV, SDIV, LSLV, LSRV, ASRV, RORV
    t_udiv_w = add_tpl("T_A64_UDIV_W_0", _tpl(next_tid(), "a64_mul", "MD_DIVUW", uop_class="UOP_MULDIV", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_UDIV_W_1", "ALU_CZERO_EQZ", _a64_v26(5, 5, 2, 0))
    alu_tpl(next_tid(), "T_A64_UDIV_W_2", "ALU_ADD_UW",    _a64_v26(0, 5, 7, 0))

    t_sdiv_w = add_tpl("T_A64_SDIV_W_0", _tpl(next_tid(), "a64_mul", "MD_DIVW", uop_class="UOP_MULDIV", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_SDIV_W_1", "ALU_CZERO_EQZ", _a64_v26(5, 5, 2, 0))
    alu_tpl(next_tid(), "T_A64_SDIV_W_2", "ALU_ADD_UW",    _a64_v26(0, 5, 7, 0))

    t_udiv_x = add_tpl("T_A64_UDIV_X_0", _tpl(next_tid(), "a64_mul", "MD_DIVU", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_UDIV_X_1", "ALU_CZERO_EQZ", _a64_v26(0, 5, 2, 0))

    t_sdiv_x = add_tpl("T_A64_SDIV_X_0", _tpl(next_tid(), "a64_mul", "MD_DIV", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_SDIV_X_1", "ALU_CZERO_EQZ", _a64_v26(0, 5, 2, 0))

    t_shv_base = cur_id
    t_shv: Dict[Tuple[int, int], int] = {}
    for sf in (0, 1):
        s_ops = sh_ops_w if sf == 0 else sh_ops_x
        for st in range(4):
            t_shv[(sf, st)] = alu_tpl(next_tid(), f"T_A64_SHV_{sf}_{st}", s_ops[st], _a64_v26(0, 1, 2, 0), amode=(5 if sf == 0 else None), cat="a64_shift")

    # DP3: MADD/MSUB (W & X), SMADDL, UMADDL, SMULH, UMULH
    t_madd_w = add_tpl("T_A64_MADD_W_0", _tpl(next_tid(), "a64_mul", "MD_MULW", uop_class="UOP_MULDIV", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_MADD_W_1", "ALU_ADDW", _a64_v26(0, 3, 5, 0), amode=5)
    t_msub_w = add_tpl("T_A64_MSUB_W_0", _tpl(next_tid(), "a64_mul", "MD_MULW", uop_class="UOP_MULDIV", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_MSUB_W_1", "ALU_SUBW", _a64_v26(0, 3, 5, 0), amode=5)

    t_mul_x  = add_tpl("T_A64_MUL_X", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(0, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    t_madd_x = add_tpl("T_A64_MADD_X_0", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_MADD_X_1", "ALU_ADD", _a64_v26(0, 3, 5, 0))
    t_msub_x = add_tpl("T_A64_MSUB_X_0", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_MSUB_X_1", "ALU_SUB", _a64_v26(0, 3, 5, 0))

    t_smaddl = alu_tpl(next_tid(), "T_A64_SMADDL_0", "ALU_ADDW", _a64_v26(5, 1, 7, 0))
    alu_tpl(next_tid(), "T_A64_SMADDL_1", "ALU_ADDW", _a64_v26(6, 2, 7, 0))
    add_tpl("T_A64_SMADDL_2", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 5, 6, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_SMADDL_3", "ALU_ADD", _a64_v26(0, 3, 5, 0))

    t_umaddl = alu_tpl(next_tid(), "T_A64_UMADDL_0", "ALU_ADD_UW", _a64_v26(5, 1, 7, 0))
    alu_tpl(next_tid(), "T_A64_UMADDL_1", "ALU_ADD_UW", _a64_v26(6, 2, 7, 0))
    add_tpl("T_A64_UMADDL_2", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"imm32": f"0x{_a64_v26(5, 5, 6, 0):08X}"}, gmin=4, gmax=4))
    alu_tpl(next_tid(), "T_A64_UMADDL_3", "ALU_ADD", _a64_v26(0, 3, 5, 0))

    t_smulh = add_tpl("T_A64_SMULH", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"native_op": 1, "imm32": f"0x{_a64_v26(0, 1, 2, 0):08X}"}, gmin=4, gmax=4))
    t_umulh = add_tpl("T_A64_UMULH", _tpl(next_tid(), "a64_mul", "MD_MUL", uop_class="UOP_MULDIV", width="64b", push_arity=1, op0_extra={"native_op": 3, "flag0": True, "imm32": f"0x{_a64_v26(0, 1, 2, 0):08X}"}, gmin=4, gmax=4))

    # Memory: Literal, Pair (LDP/STP), Unsigned/Unscaled Imm, Pre/Post, Reg-Offset
    t_ldr_lit_w  = mem_ld_tpl(next_tid(), "T_A64_LDR_LIT_W",  "MEM_LWU", "32b", _a64_v26(0, 7, 7, imm_mode=3, imm13=0))
    t_ldr_lit_x  = mem_ld_tpl(next_tid(), "T_A64_LDR_LIT_X",  "MEM_LD",  "64b", _a64_v26(0, 7, 7, imm_mode=3, imm13=0))
    t_ldr_lit_sw = mem_ld_tpl(next_tid(), "T_A64_LDR_LIT_SW", "MEM_LW",  "32b", _a64_v26(0, 7, 7, imm_mode=3, imm13=0))

    t_pair: Dict[Tuple[int, int, int], Tuple[int, int]] = {}
    for pk, (ld_op, st_op, w_str, esz), modes_pk in [
        (0, ("MEM_LWU", "MEM_SW", "32b", 4), (2,)),
        (1, ("MEM_LW",  "MEM_SW", "32b", 4), (2,)),
        (2, ("MEM_LD",  "MEM_SD", "64b", 8), (1, 2, 3)),
    ]:
        for mode_m in modes_pk:
            for is_ld in (0, 1):
                if pk == 1 and is_ld == 0:
                    continue
                nm = f"T_A64_PAIR_{pk}_M{mode_m}_L{is_ld}"
                if mode_m == 2:
                    if is_ld:
                        b0 = alu_tpl(next_tid(), f"{nm}_0", "ALU_ADD", _a64_v26(5, 1, 7, 0), use_imm=True, cat="a64_mem")
                        mem_ld_tpl(next_tid(), f"{nm}_1", ld_op, w_str, _a64_v26(0, 5, 7, imm_mode=2, imm13=0))
                        mem_ld_tpl(next_tid(), f"{nm}_2", ld_op, w_str, _a64_v26(3, 5, 7, imm_mode=2, imm13=esz))
                    else:
                        b0 = mem_st_tpl(next_tid(), f"{nm}_0", st_op, w_str, _a64_v26(7, 1, 0, imm_mode=0))
                        mem_st_tpl(next_tid(), f"{nm}_1", st_op, w_str, _a64_v26(7, 1, 3, imm_mode=1, imm13=esz))
                elif mode_m == 3:
                    b0 = alu_tpl(next_tid(), f"{nm}_0", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
                    if is_ld:
                        mem_ld_tpl(next_tid(), f"{nm}_1", ld_op, w_str, _a64_v26(0, 1, 7, imm_mode=2, imm13=0))
                        mem_ld_tpl(next_tid(), f"{nm}_2", ld_op, w_str, _a64_v26(3, 1, 7, imm_mode=2, imm13=esz))
                    else:
                        mem_st_tpl(next_tid(), f"{nm}_1", st_op, w_str, _a64_v26(7, 1, 0, imm_mode=2, imm13=0))
                        mem_st_tpl(next_tid(), f"{nm}_2", st_op, w_str, _a64_v26(7, 1, 3, imm_mode=2, imm13=esz))
                else:
                    if is_ld:
                        b0 = mem_ld_tpl(next_tid(), f"{nm}_0", ld_op, w_str, _a64_v26(0, 1, 7, imm_mode=2, imm13=0))
                        mem_ld_tpl(next_tid(), f"{nm}_1", ld_op, w_str, _a64_v26(3, 1, 7, imm_mode=2, imm13=esz))
                    else:
                        b0 = mem_st_tpl(next_tid(), f"{nm}_0", st_op, w_str, _a64_v26(7, 1, 0, imm_mode=2, imm13=0))
                        mem_st_tpl(next_tid(), f"{nm}_1", st_op, w_str, _a64_v26(7, 1, 3, imm_mode=2, imm13=esz))
                    alu_tpl(next_tid(), f"{nm}_2", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
                t_pair[(pk, mode_m, is_ld)] = (b0, 1 if (mode_m == 2 and is_ld == 0) else 2)

    sz_wstr = ["8b", "16b", "32b", "64b"]
    st_rops = ["MEM_SB", "MEM_SH", "MEM_SW", "MEM_SD"]
    ldu_rops = ["MEM_LBU", "MEM_LHU", "MEM_LWU", "MEM_LD"]
    lds_rops = ["MEM_LB", "MEM_LH", "MEM_LW", "MEM_LD"]

    # 8 consecutive 1-beat templates (sz<<1 | opc) for unsigned Store/Load SET_FIELD cm=4!
    t_uimm01_base = cur_id
    t_mem_imm: Dict[Tuple[int, int], Tuple[int, int]] = {}
    for sz in range(4):
        t_mem_imm[(sz, 0)] = (mem_st_tpl(next_tid(), f"T_A64_STR_SZ{sz}", st_rops[sz], sz_wstr[sz], _a64_v26(7, 1, 0, 0)), 0)
        t_mem_imm[(sz, 1)] = (mem_ld_tpl(next_tid(), f"T_A64_LDRU_SZ{sz}", ldu_rops[sz], sz_wstr[sz], _a64_v26(0, 1, 7, 0)), 0)
    for sz in range(3):
        t_mem_imm[(sz, 2)] = (mem_ld_tpl(next_tid(), f"T_A64_LDRS64_SZ{sz}", lds_rops[sz], sz_wstr[sz], _a64_v26(0, 1, 7, 0)), 0)
    for sz in range(2):
        b0 = mem_ld_tpl(next_tid(), f"T_A64_LDRS32_SZ{sz}_0", lds_rops[sz], sz_wstr[sz], _a64_v26(0, 1, 7, 0))
        alu_tpl(next_tid(), f"T_A64_LDRS32_SZ{sz}_1", "ALU_ADD_UW", _a64_v26(0, 0, 7, 0), cat="a64_mem")
        t_mem_imm[(sz, 3)] = (b0, 1)

    t_mem_idx: Dict[Tuple[int, int, int], Tuple[int, int]] = {}
    midx_forms = [
        (1, 0, 0), (1, 0, 1), (1, 1, 3), (1, 2, 0), (1, 3, 1),
        (3, 2, 0), (3, 3, 0),
    ]
    for m2, sz, opc_m in midx_forms:
        nm = f"T_A64_MIDX_M{m2}_SZ{sz}_O{opc_m}"
        if opc_m == 0:
            if m2 == 1:
                b0 = mem_st_tpl(next_tid(), f"{nm}_0", st_rops[sz], sz_wstr[sz], _a64_v26(7, 1, 0, imm_mode=2, imm13=0))
                alu_tpl(next_tid(), f"{nm}_1", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
            else:
                b0 = alu_tpl(next_tid(), f"{nm}_0", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
                mem_st_tpl(next_tid(), f"{nm}_1", st_rops[sz], sz_wstr[sz], _a64_v26(7, 1, 0, imm_mode=2, imm13=0))
            t_mem_idx[(m2, sz, 0)] = (b0, 1)
        else:
            lrop = ldu_rops[sz] if opc_m == 1 else lds_rops[sz]
            if m2 == 1:
                b0 = mem_ld_tpl(next_tid(), f"{nm}_0", lrop, sz_wstr[sz], _a64_v26(0, 1, 7, imm_mode=2, imm13=0))
                if opc_m == 3:
                    alu_tpl(next_tid(), f"{nm}_1", "ALU_ADD_UW", _a64_v26(0, 0, 7, 0), cat="a64_mem")
                    alu_tpl(next_tid(), f"{nm}_2", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
                    t_mem_idx[(m2, sz, opc_m)] = (b0, 2)
                else:
                    alu_tpl(next_tid(), f"{nm}_1", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
                    t_mem_idx[(m2, sz, opc_m)] = (b0, 1)
            else:
                b0 = alu_tpl(next_tid(), f"{nm}_0", "ALU_ADD", _a64_v26(1, 1, 7, 0), use_imm=True, cat="a64_mem")
                mem_ld_tpl(next_tid(), f"{nm}_1", lrop, sz_wstr[sz], _a64_v26(0, 1, 7, imm_mode=2, imm13=0))
                t_mem_idx[(m2, sz, opc_m)] = (b0, 1)

    uxtw_ea_ops = [("ALU_ADD_UW", None), ("ALU_ADD_UW", 56), ("ALU_ADD_UW", 57), ("ALU_ADD_UW", 58)]
    lsl_ea_ops  = [("ALU_ADD", None),    ("ALU_SH1ADD", None), ("ALU_SH2ADD", None), ("ALU_SH3ADD", None)]
    t_mem_reg: Dict[Tuple[int, int, int, int], Tuple[int, int]] = {}
    mreg_forms = [
        (0, 0, 2, 0), (0, 0, 3, 0), (0, 1, 3, 0),
        (1, 0, 2, 1), (1, 1, 2, 1), (1, 1, 3, 1), (1, 3, 2, 1),
        (2, 0, 2, 1), (2, 0, 3, 0), (2, 0, 3, 1), (2, 1, 2, 1), (2, 1, 3, 0),
        (3, 1, 2, 1),
    ]
    for sz, opc_m, opt_r, s_bit in mreg_forms:
        sh = sz if s_bit == 1 else 0
        ea_rop, ea_nop = uxtw_ea_ops[sh] if opt_r == 2 else lsl_ea_ops[sh]
        nm = f"T_A64_MREG_SZ{sz}_O{opc_m}_OPT{opt_r}_S{s_bit}"
        b0 = alu_tpl(next_tid(), f"{nm}_0", ea_rop, _a64_v26(5, 2, 1, 0), native_op=ea_nop, cat="a64_mem")
        if opc_m == 0:
            mem_st_tpl(next_tid(), f"{nm}_1", st_rops[sz], sz_wstr[sz], _a64_v26(7, 5, 0, imm_mode=2, imm13=0))
            t_mem_reg[(sz, opc_m, opt_r, s_bit)] = (b0, 1)
        else:
            lrop = ldu_rops[sz] if opc_m == 1 else lds_rops[sz]
            mem_ld_tpl(next_tid(), f"{nm}_1", lrop, sz_wstr[sz], _a64_v26(0, 5, 7, imm_mode=2, imm13=0))
            if opc_m == 3:
                alu_tpl(next_tid(), f"{nm}_2", "ALU_ADD_UW", _a64_v26(0, 0, 7, 0), cat="a64_mem")
                t_mem_reg[(sz, opc_m, opt_r, s_bit)] = (b0, 2)
            else:
                t_mem_reg[(sz, opc_m, opt_r, s_bit)] = (b0, 1)

    assert cur_id <= 512, f"Template count {cur_id} exceeds 512!"

    # =========================================================================
    # Compact ParseVM Program (< 1024 entries, ALL sram_lut entry PCs < 256!)
    # =========================================================================
    def f3_val(tid: int, chain_extra: int = 0) -> int:
        return ((chain_extra & 0x3) << 20) | 0x1000 | (tid & 0x1FF)

    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 2},
    ]

    entry_names = [
        "p_0e", "p_4e", "p_6e", "p_6f", "p_ad",
        "p_adr", "p_adrp",
        "p_addsub_imm",
        "p_log_movw",
        "p_13", "p_33", "p_53", "p_93", "p_d3",
        "p_b", "p_bl", "p_bcond",
        "p_cbz_w", "p_cbnz_w", "p_cbz_x", "p_cbnz_x",
        "p_tbz_all",
        "p_d4_sys", "p_d5_nop", "p_d6_br",
        "p_logr_all",
        "p_asr_all",
        "p_1a_da",
        "p_1b", "p_9b",
        "p_lit_18", "p_lit_58", "p_lit_98",
        "p_pair_all",
        "p_uimm_all",
        "p_mem_all",
    ]
    for en in entry_names:
        pvm.append({"label": en, "op": "BRANCH_FWD", "cond_mode": 0, "target": f"_{en}_body"})
    assert len(pvm) < 256, f"Entry table len {len(pvm)} >= 256!"

    def _emit_table_dispatch(lbl_prefix: str, cases: List[Tuple[int, int, str]]) -> None:
        # cases: [(key_val, f3_imm, ep_target), ...] matching against src=2
        for idx, (kv, f3_i, ep_t) in enumerate(cases):
            pvm.extend([
                {"label": f"{lbl_prefix}_{idx}", "op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": kv},
                {"op": "BRANCH_FWD", "cond_mode": 2, "target": f"{lbl_prefix}_{idx + 1}"},
                {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_i},
                {"op": "BRANCH_FWD", "cond_mode": 0, "target": ep_t},
            ])
        pvm.append({"label": f"{lbl_prefix}_{len(cases)}", "op": "REJECT", "aux_imm8": 2})

    # 1. AdvSIMD Wave 25 bodies
    def _add_simd_subop(body_lbl: str, checks: List[Tuple[int, int, str]]) -> None:
        pvm.append({"label": body_lbl, "op": "PEEK_LE", "dst": 1, "offset": 1, "nbytes": 2, "cond_mode": 5})
        for idx, (m16, e16, tname) in enumerate(checks):
            pvm.extend([
                {"label": f"{body_lbl}_n{idx}", "op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": ((e16 & 0xFFFF) << 16) | (m16 & 0xFFFF)},
                {"op": "BRANCH_FWD", "cond_mode": 2, "target": f"{body_lbl}_n{idx + 1}"},
                {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls[tname]["id"], 0)},
                {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
            ])
        pvm.append({"label": f"{body_lbl}_n{len(checks)}", "op": "REJECT", "aux_imm8": 2})

    _add_simd_subop("_p_0e_body", [(0x20FC, 0x2084, "T_A64_VADD"), (0x00FC, 0x00B8, "T_A64_VADDV"), (0x00FC, 0x0058, "T_A64_VCNT")])
    _add_simd_subop("_p_4e_body", [
        (0xE0FC, 0x000C, "T_A64_VDUP"), (0xE0FC, 0x001C, "T_A64_VMOV"), (0xE0FC, 0x201C, "T_A64_VAND"),
        (0xE0FC, 0x601C, "T_A64_VBIC"), (0x20FC, 0x2084, "T_A64_VADD"), (0x20FC, 0x2098, "T_A64_VCMEQ"),
        (0x20FC, 0x2094, "T_A64_VMLA"), (0x20FC, 0x209C, "T_A64_VMUL"), (0x20FC, 0x20B8, "T_A64_VADDV"),
    ])
    _add_simd_subop("_p_6e_body", [(0x20FC, 0x201C, "T_A64_VEOR"), (0x20FC, 0x0004, "T_A64_VMOV"), (0x2084, 0x0000, "T_A64_VEXT")])
    _add_simd_subop("_p_6f_body", [(0x78F4, 0x00E4, "T_A64_VMOVI"), (0x7804, 0x0004, "T_A64_VMVNI"), (0x00FC, 0x0004, "T_A64_VUSHR")])
    _add_simd_subop("_p_ad_body", [(0x4000, 0x4000, "T_A64_LDP_Q"), (0x4000, 0x0000, "T_A64_STP_Q")])

    # 2. ADR & ADRP
    pvm.extend([
        {"label": "_p_adr_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 30, "lo": 29, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_adr, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_adrp_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 30, "lo": 29, "shift": 12},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 5, "shift": 14, "sign_ext": True, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_ADRP"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
    ])

    # 3. Unified ADD/ADDS/SUB/SUBS (immediate) (0x11..0xF1) via SET_FIELD cm=4!
    pvm.extend([
        {"label": "_p_addsub_imm_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00400000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_asi_sh12"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 10, "shift": 0, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_asi_disp"},
        {"label": "_asi_sh12", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 10, "shift": 12, "to_field": True},
        {"label": "_asi_disp", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_asi_base, 0)},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x20000000},  # S==1 -> xsxx, S==0 -> ssxx
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_f0_xsxx"},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_ssxx"},
    ])

    # 4. Unified Logical Immediate (w[23]==0) & Move Wide (w[23]==1) (0x12..0xF2)
    pvm.extend([
        {"label": "_p_log_movw_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_movwide_disp"},
        # Logical Immediate:
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x80000000},  # sf==1?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_logi_sf1"},
        # sf == 0: N (w[22]) must be 0
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00400000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        # Check sub-32b esize=8 pattern (w[30:29]==1 ORR_W & w[21:10]==0x030 -> 0x01010101)
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 21, "lo": 10, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 30, "lo": 29, "shift": 12, "or_acc": True},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": (1 << 12) | 0x030},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_logi_sf0_gen"},
        {"op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": 0x01010101},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_ORR_IMM_W"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_sxxx"},

        {"label": "_logi_sf0_gen", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x20},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x1F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 30, "lo": 29, "shift": 0},
    ])
    _emit_table_dispatch("_logi0_c", [
        (0, f3_val(t_logi_chains[(0, 0)], 3), "_a64_f0_sxxx"),
        (1, f3_val(t_logi_chains[(0, 1)], 3), "_a64_f0_sxxx"),
        (2, f3_val(t_logi_chains[(0, 2)], 3), "_a64_f0_sxxx"),
        (3, f3_val(t_logi_chains[(0, 3)], 3), "_a64_f0_xxxx"),
    ])

    pvm.extend([
        {"label": "_logi_sf1", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00400000},  # N==1
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x3F},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 21, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 30, "lo": 29, "shift": 0},
    ])
    _emit_table_dispatch("_logi1_c", [
        (0, f3_val(t_logi_chains[(1, 0)], 3), "_a64_f0_sxxx"),
        (1, f3_val(t_logi_chains[(1, 1)], 3), "_a64_f0_sxxx"),
    ])

    # Move Wide (pass raw unshifted imm16 in f1 -> 100% signed-32b UOC-cacheable!)
    pvm.extend([
        {"label": "_movwide_disp", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 20, "lo": 5, "shift": 0, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 22, "lo": 21, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00400000},  # hw >= 2?
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_mw_hwok"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x80000000},  # sf == 1 required for hw >= 2!
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"label": "_mw_hwok", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 30, "lo": 29, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 3},  # MOVK?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mw_movk"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0},  # hw == 0?
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_mw_nz_hi"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 0},
    ])
    _emit_table_dispatch("_mw_nz", [
        (0, f3_val(t_movn_w, 0),                   "_a64_f0_xxxx"),
        (2, f3_val(tpls["T_A64_MOVZ_W"]["id"], 0), "_a64_f0_xxxx"),
        (4, f3_val(t_movn_x, 0),                   "_a64_f0_xxxx"),
        (6, f3_val(t_movz_x, 0),                   "_a64_f0_xxxx"),
    ])
    pvm.extend([
        {"label": "_mw_nz_hi", "op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0},  # MOVN?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mw_n_hi"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 2},  # MOVZ?
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x80000000},  # sf == 1?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mw_zx_hi"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_movz_w_hw1, 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_mw_zx_hi", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 22, "lo": 21, "shift": 1},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_movz_x_hw1 - 2, 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_mw_n_hi", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 31, "shift": 2, "or_acc": True},
    ])
    _emit_table_dispatch("_mw_nhi", [
        (1, f3_val(t_movn_w_hw1, 2),   "_a64_f0_xxxx"),
        (5, f3_val(t_movn_x_hi[1], 2), "_a64_f0_xxxx"),
        (6, f3_val(t_movn_x_hi[2], 2), "_a64_f0_xxxx"),
        (7, f3_val(t_movn_x_hi[3], 2), "_a64_f0_xxxx"),
    ])
    pvm.append({"label": "_mw_movk", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 31, "shift": 2, "or_acc": True})
    _emit_table_dispatch("_mw_k", [
        (0, f3_val(t_movk_w_hw0, 2), "_a64_f0_xxxx"),
        (1, f3_val(t_movk_w_hw1, 2), "_a64_f0_xxxx"),
        (4, f3_val(t_movk_x_hw0, 2), "_a64_f0_xxxx"),
        (5, f3_val(t_movk_x_hw1, 3), "_a64_f0_xxxx"),
        (6, f3_val(t_movk_x_hw2, 3), "_a64_f0_xxxx"),
        (7, f3_val(t_movk_x_hw3, 2), "_a64_f0_xxxx"),
    ])

    # 5. Bitfield & EXTR (0x13, 0x33, 0x53, 0x93, 0xD3)
    pvm.extend([
        {"label": "_p_13_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00608000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_extr_w"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 10, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_bfm_chains[(0, True)], 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_extr_w", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 14, "lo": 10, "shift": 0, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_extr_w, 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_33_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00E08000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 21, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": (29 << 6) | 3},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_bfm_29_3"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 6},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": (0x007F << 16) | 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_bfxil_w, 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_bfm_29_3", "op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": (0x0078 << 16) | 3},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_bfi_w, 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_53_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00E08000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 31},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ubfm_w_lsr"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_bfm_chains[(0, False)], 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_ubfm_w_lsr", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 20, "lo": 16, "shift": 0, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_LSR_W"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_93_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00400000},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_extr_x"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 10, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 21, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_bfm_chains[(1, True)], 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_extr_x", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_extr_x_z"},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_extr_x, 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_extr_x_z", "op": "SET_FIELD", "dst": 1, "cond_mode": 1, "imm32": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_ror_x, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_d3_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00400000},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 63},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ubfm_x_lsr"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 21, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_bfm_chains[(1, False)], 3)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_ubfm_x_lsr", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 16, "shift": 0, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_LSR_X"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
    ])

    # 6. Branches, SVC, NOP
    pvm.extend([
        {"label": "_p_b_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 25, "lo": 0, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_B"]["id"], 0)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},

        {"label": "_p_bl_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 25, "lo": 0, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_BL"]["id"], 0)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},

        {"label": "_p_bcond_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x0010},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 3, "lo": 0, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_bcond_base, 0)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},

        {"label": "_p_cbz_w_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_cbz_w0, 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_cbnz_w_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_cbnz_w0, 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_cbz_x_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_CBZ"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_cbnz_x_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_CBNZ"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        # Unified TBZ / TBNZ (0x36, 0x37, 0xB6, 0xB7): key = (nz << 6) | (b5 << 5) | b40
        {"label": "_p_tbz_all_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 18, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 19, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 31, "shift": 5, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 24, "lo": 24, "shift": 6, "or_acc": True},
    ])
    tb_cases = [(b, f3_val(t_tbz_map[b], 1), "_a64_f0_xxxx") for b in tbz_bits] + [((1 << 6) | b, f3_val(t_tbnz_map[b], 1), "_a64_f0_xxxx") for b in tbz_bits]
    _emit_table_dispatch("_tb_c", tb_cases)

    pvm.extend([
        {"label": "_p_d4_sys_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0xD4000001},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_svc, 0)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},

        {"label": "_p_d5_nop_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0xD503201F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_NOP"]["id"], 0)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},

        {"label": "_p_d6_br_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 24, "lo": 10, "shift": 0},
    ])
    _emit_table_dispatch("_d6_c", [
        ((0x2 << 11) | 0x7C0, f3_val(tpls["T_A64_RET"]["id"], 0), "_a64_f0_xxxx"),
        ((0x1 << 11) | 0x7C0, f3_val(t_blr_reg, 0),               "_a64_f0_xxxx"),
        ((0x0 << 11) | 0x7C0, f3_val(t_br_reg, 0),                "_a64_f0_xxxx"),
    ])

    # 7. Unified Logical Shifted Register (0x0A..0xEA)
    pvm.extend([
        {"label": "_p_logr_all_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 15, "lo": 10, "shift": 0, "to_field": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": 0xFC00},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_logr_sh"},
        # Unshifted: SET_FIELD cm=4 on key4 = (w[31:29] << 1) | w[21]!
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 21, "lo": 21, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 1, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_log_unsh_base, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_logr_sh", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00200000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 2, "or_acc": True},
    ])
    _emit_table_dispatch("_logr_s", [
        ((((sf << 2) | opc_i) << 2) | st, f3_val(tid_s, 1), "_a64_f0_xxxx")
        for (sf, st, opc_i), tid_s in sorted(t_log_sh.items())
    ])

    # 8. Unified Add/Sub Shifted & Extended Register (0x0B..0xEB)
    pvm.extend([
        {"label": "_p_asr_all_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00200000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_asr_ext"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 15, "lo": 10, "shift": 0, "to_field": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": 0xFC00},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_asr_sh_nz"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 22, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 3},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_addsub_unsh_base, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_asr_sh_nz", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 2, "or_acc": True},
    ])
    _emit_table_dispatch("_asr_s", [
        ((((sf << 2) | op_i) << 2) | st, f3_val(tid_s, 1), "_a64_f0_xxxx")
        for (sf, st, op_i), tid_s in sorted(t_addsub_sh.items())
    ])
    pvm.extend([
        {"label": "_asr_ext", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00C00000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 12, "lo": 10, "shift": 0, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 13, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 29, "shift": 3, "or_acc": True},
    ])
    _emit_table_dispatch("_asr_e", [
        ((((sf << 2) | op_i) << 3) | opt, f3_val(tid_e, ce_e), "_a64_f0_xsxx" if (op_i & 1) else "_a64_f0_ssxx")
        for (sf, op_i, opt), (tid_e, ce_e) in sorted(t_addsub_ext.items())
    ])

    # 9. Unified 0x1A / 0x5A / 0x9A / 0xDA (CSEL & DP2)
    pvm.extend([
        {"label": "_p_1a_da_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 21, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 4},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_1a_csel"},
        # DP2: w[30] must be 0, w[23:21] must be 6
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x40000000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 6},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        # Check variable shifts w[15:12]==2 via SET_FIELD cm=4!
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 12, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 2},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_dp2_div"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 10, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 31, "shift": 2, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_shv_base, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_dp2_div", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 10, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 31, "shift": 6, "or_acc": True},
    ])
    _emit_table_dispatch("_dp2_c", [
        (2,      f3_val(t_udiv_w, 2), "_a64_f0_xxxx"),
        (3,      f3_val(t_sdiv_w, 2), "_a64_f0_xxxx"),
        (64 | 2, f3_val(t_udiv_x, 1), "_a64_f0_xxxx"),
        (64 | 3, f3_val(t_sdiv_x, 1), "_a64_f0_xxxx"),
    ])

    pvm.extend([
        {"label": "_1a_csel", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x0800},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x40000000},  # inv==1?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_1a_csinv"},
        # mode 0 / mode 1 via SET_FIELD cm=4!
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 12, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 10, "lo": 10, "shift": 5, "or_acc": True},  # +32 if mode1!
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x80000000},  # sf==1?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_1a_cs_sf1"},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_csel_base[0], 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_1a_cs_sf1", "op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_csel_base[0], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        # inv == 1 (CSINV / CSNEG)
        {"label": "_1a_csinv", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 12, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 10, "lo": 10, "shift": 4, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 31, "shift": 5, "or_acc": True},
    ])
    _emit_table_dispatch("_csinv_c", [
        (((sf << 5) | ((m2 & 1) << 4) | ac), f3_val(tid_c, 1 if sf == 0 else 0), "_a64_f0_xxxx")
        for sf in (0, 1) for (m2, ac), tid_c in sorted(t_csinv_map.items())
    ])

    # 10. DP3: 0x1B & 0x9B
    pvm.extend([
        {"label": "_p_1b_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00E00000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_a64_rej"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x8000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_1b_msub"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x7C00 << 16) | 0x7C00},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_1b_mulw"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_madd_w, 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_1b_mulw", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tpls["T_A64_MUL_W"]["id"], 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        {"label": "_1b_msub", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(t_msub_w, 1)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},

        {"label": "_p_9b_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 21, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 15, "shift": 0, "or_acc": True},
    ])
    _emit_table_dispatch("_9b_c", [
        (0,  f3_val(t_madd_x, 1), "_a64_f0_xxxx"),
        (1,  f3_val(t_msub_x, 1), "_a64_f0_xxxx"),
        (2,  f3_val(t_smaddl, 3), "_a64_f0_xxxx"),
        (4,  f3_val(t_smulh,  0), "_a64_f0_xxxx"),
        (10, f3_val(t_umaddl, 3), "_a64_f0_xxxx"),
        (12, f3_val(t_umulh,  0), "_a64_f0_xxxx"),
    ])

    # 11. Literal Loads (0x18, 0x58, 0x98)
    for lbl, tid_l in [("_p_lit_18_body", t_ldr_lit_w), ("_p_lit_58_body", t_ldr_lit_x), ("_p_lit_98_body", t_ldr_lit_sw)]:
        pvm.extend([
            {"label": lbl, "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
            {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 23, "lo": 5, "shift": 2, "sign_ext": True, "to_field": True},
            {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": f3_val(tid_l, 0)},
            {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xxxx"},
        ])

    # 12. Unified Pair Loads & Stores (0x28, 0x29, 0x68, 0x69, 0xA8, 0xA9)
    pvm.extend([
        {"label": "_p_pair_all_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x80000000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_pair_sc3"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 15, "shift": 2, "sign_ext": True, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_pair_tbl"},
        {"label": "_pair_sc3", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 15, "shift": 3, "sign_ext": True, "to_field": True},
        {"label": "_pair_tbl", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_pair_wb"},
        # w[23]==0 -> mode 0 (no-alloc) or mode 2 (signed-offset), identical semantics!
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 22, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 1, "or_acc": True},
    ])
    _emit_table_dispatch("_pair_m2", [
        ((pk << 1) | l_b, f3_val(t_pair[(pk, 2, l_b)][0], t_pair[(pk, 2, l_b)][1]), "_a64_f0_xsxx")
        for pk in (0, 1, 2) for l_b in (0, 1) if (pk, 2, l_b) in t_pair
    ])
    pvm.extend([
        {"label": "_pair_wb", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 24, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 3, "or_acc": True},
    ])
    _emit_table_dispatch("_pair_wb_c", [
        ((2 << 3) | (1 << 1) | 0, f3_val(t_pair[(2, 1, 0)][0], 2), "_a64_f0_xsxx"),
        ((2 << 3) | (1 << 1) | 1, f3_val(t_pair[(2, 1, 1)][0], 2), "_a64_f0_xsxx"),
        ((2 << 3) | (3 << 1) | 0, f3_val(t_pair[(2, 3, 0)][0], 2), "_a64_f0_xsxx"),
        ((2 << 3) | (3 << 1) | 1, f3_val(t_pair[(2, 3, 1)][0], 2), "_a64_f0_xsxx"),
    ])

    # 13. Unified Unsigned Immediate Single Load/Store (0x39, 0x79, 0xB9, 0xF9)
    pvm.extend([
        {"label": "_p_uimm_all_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 3},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ui_s3"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 2},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ui_s2"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 1},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ui_s1"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 10, "shift": 0, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_ui_tbl"},
        {"label": "_ui_s1", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 10, "shift": 1, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_ui_tbl"},
        {"label": "_ui_s2", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 10, "shift": 2, "to_field": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_ui_tbl"},
        {"label": "_ui_s3", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 21, "lo": 10, "shift": 3, "to_field": True},
        {"label": "_ui_tbl", "op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00800000},  # opc >= 2?
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_ui_signed"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 22, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 1, "or_acc": True},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": f3_val(t_uimm01_base, 0)},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_a64_f0_xsxx"},
        {"label": "_ui_signed", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 2, "or_acc": True},
    ])
    _emit_table_dispatch("_ui_sc", [
        ((sz << 2) | opc_m, f3_val(tm, cm), "_a64_f0_xsxx")
        for (sz, opc_m), (tm, cm) in sorted(t_mem_imm.items()) if opc_m >= 2
    ])

    # 14. Unified Unscaled imm9 / Pre / Post / Reg-Offset Load/Store (0x38, 0x78, 0xB8, 0xF8)
    pvm.extend([
        {"label": "_p_mem_all_body", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x00200000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_mem_reg_all"},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 20, "lo": 12, "shift": 0, "sign_ext": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 22, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 11, "lo": 10, "shift": 2, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 4, "or_acc": True},
    ])
    imm9_all_cases: List[Tuple[int, int, str]] = []
    for (sz, opc_m), (tm, cm) in sorted(t_mem_imm.items()):
        imm9_all_cases.append(((sz << 4) | opc_m, f3_val(tm, cm), "_a64_f0_xsxx"))
    for (m2, sz, opc_m), (tm, cm) in sorted(t_mem_idx.items()):
        imm9_all_cases.append(((sz << 4) | (m2 << 2) | opc_m, f3_val(tm, cm), "_a64_f0_xsxx"))
    _emit_table_dispatch("_mi9_c", imm9_all_cases)

    pvm.extend([
        {"label": "_mem_reg_all", "op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x0800 << 16) | 0x0C00},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_rej"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 15, "lo": 12, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 23, "lo": 22, "shift": 4, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 31, "lo": 30, "shift": 6, "or_acc": True},
    ])
    mreg_all_cases: List[Tuple[int, int, str]] = []
    for (sz, opc_m, opt_r, s_bit), (tm, cm) in sorted(t_mem_reg.items()):
        if sz == 0:
            mreg_all_cases.append(((opc_m << 4) | (opt_r << 1) | 0, f3_val(tm, cm), "_a64_f0_xsxx"))
            mreg_all_cases.append(((opc_m << 4) | (opt_r << 1) | 1, f3_val(tm, cm), "_a64_f0_xsxx"))
        else:
            mreg_all_cases.append(((sz << 6) | (opc_m << 4) | (opt_r << 1) | s_bit, f3_val(tm, cm), "_a64_f0_xsxx"))
    _emit_table_dispatch("_mrg_c", mreg_all_cases)

    # 15. Shared 4 Register-Mapping Epilogues
    pvm.extend([
        {"label": "_a64_f0_ssxx", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 4, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 9, "lo": 5, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 10, "shift": 24, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_xxxx_chk_rm"},

        {"label": "_a64_f0_xsxx", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 4, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 9, "lo": 5, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 10, "shift": 24, "or_acc": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x001F << 16) | 0x001F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_xxxx_chk_rm"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 0, "lo": 0, "shift": 5, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_xxxx_chk_rm"},

        {"label": "_a64_f0_sxxx", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 4, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 9, "lo": 5, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 10, "shift": 24, "or_acc": True},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_xxxx_chk_rn"},

        {"label": "_a64_f0_xxxx", "op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 4, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 9, "lo": 5, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 20, "lo": 16, "shift": 16, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 14, "lo": 10, "shift": 24, "or_acc": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x001F << 16) | 0x001F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_xxxx_chk_rn"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 0, "lo": 0, "shift": 5, "or_acc": True},

        {"label": "_xxxx_chk_rn", "op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x03E0 << 16) | 0x03E0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_xxxx_chk_rm"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 5, "lo": 5, "shift": 13, "or_acc": True},

        {"label": "_xxxx_chk_rm", "op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 20, "lo": 16, "shift": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 31},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_xxxx_chk_ra"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 16, "lo": 16, "shift": 21, "or_acc": True},

        {"label": "_xxxx_chk_ra", "op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x7C00 << 16) | 0x7C00},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_a64_set_f0_acc"},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 10, "lo": 10, "shift": 29, "or_acc": True},

        {"label": "_a64_set_f0_acc", "op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x01010101},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"op": "ACCEPT"},
        {"label": "_a64_rej", "op": "REJECT", "aux_imm8": 2},
    ])

    assert len(pvm) <= 1024, f"ParseVM count {len(pvm)} exceeds 1024!"

    # =========================================================================
    # SRAM LUT (`op_shift=24, op_mask=0xFF`)
    # =========================================================================
    lut: List[Dict[str, Any]] = []
    for opb, nm, tn, cat in [
        (0x1E, "fmov_s",    "T_A64_FMOV_S", "a64_fp"),
        (0x2E, "veor_8b",   "T_A64_VEOR",   "a64_simd"),
        (0x3D, "ldr_q",     "T_A64_LDR_Q",  "a64_simd"),
        (0x4F, "vmovi_4s",  "T_A64_VMOVI",  "a64_simd"),
        (0x9E, "fmov_d",    "T_A64_FMOV_D", "a64_fp"),
        (0xBC, "str_s_reg", "T_A64_STR_S",  "a64_mem"),
        (0xFD, "ldr_d",     "T_A64_LDR_D",  "a64_mem"),
    ]:
        lut.append({"opcode": f"0x{opb:02X}", "name": nm, "delegate_tier": "emit", "insn_len": 4, "template": tn, "category": cat})

    pvm_lut = [
        (0x0E, "simd64_0e",  "p_0e",  "T_A64_VADD",  "a64_simd"),
        (0x4E, "simd128_4e", "p_4e",  "T_A64_VADD",  "a64_simd"),
        (0x6E, "simd128_6e", "p_6e",  "T_A64_VEOR",  "a64_simd"),
        (0x6F, "simd128_6f", "p_6f",  "T_A64_VMOVI", "a64_simd"),
        (0xAD, "ldp_stp_ad", "p_ad",  "T_A64_LDP_Q", "a64_simd"),
        (0x10, "adr_0",  "p_adr",  "T_A64_ADR",  "a64_imm"),
        (0x30, "adr_1",  "p_adr",  "T_A64_ADR",  "a64_imm"),
        (0x50, "adr_2",  "p_adr",  "T_A64_ADR",  "a64_imm"),
        (0x70, "adr_3",  "p_adr",  "T_A64_ADR",  "a64_imm"),
        (0x90, "adrp_0", "p_adrp", "T_A64_ADRP", "a64_imm"),
        (0xB0, "adrp_1", "p_adrp", "T_A64_ADRP", "a64_imm"),
        (0xD0, "adrp_2", "p_adrp", "T_A64_ADRP", "a64_imm"),
        (0xF0, "adrp_3", "p_adrp", "T_A64_ADRP", "a64_imm"),
        (0x11, "add_imm_w",  "p_addsub_imm", "T_A64_ADD_IMM_W",  "a64_imm"),
        (0x31, "adds_imm_w", "p_addsub_imm", "T_A64_ASI_0_1",    "a64_flags"),
        (0x51, "sub_imm_w",  "p_addsub_imm", "T_A64_SUB_IMM_W",  "a64_imm"),
        (0x71, "subs_imm_w", "p_addsub_imm", "T_A64_CMP_IMM_W",  "a64_flags"),
        (0x91, "add_imm_x",  "p_addsub_imm", "T_A64_ADD_IMM_X",  "a64_imm"),
        (0xB1, "adds_imm_x", "p_addsub_imm", "T_A64_ASI_1_1",    "a64_flags"),
        (0xD1, "sub_imm_x",  "p_addsub_imm", "T_A64_ASI_1_2",    "a64_imm"),
        (0xF1, "subs_imm_x", "p_addsub_imm", "T_A64_SUBS_IMM_X", "a64_flags"),
        (0x12, "log_movn_12", "p_log_movw", "T_A64_AND_IMM_W", "a64_imm"),
        (0x32, "orr_imm_32",  "p_log_movw", "T_A64_ORR_IMM_W", "a64_imm"),
        (0x52, "eor_movz_52", "p_log_movw", "T_A64_MOVZ_W",    "a64_imm"),
        (0x72, "tst_movk_72", "p_log_movw", "T_A64_MOVK_W",    "a64_imm"),
        (0x92, "log_movn_92", "p_log_movw", "T_A64_MOVN_X",    "a64_imm"),
        (0xB2, "orr_imm_b2",  "p_log_movw", "T_A64_ORR_X",     "a64_imm"),
        (0xD2, "eor_movz_d2", "p_log_movw", "T_A64_MOVZ_X",    "a64_imm"),
        (0xF2, "tst_movk_f2", "p_log_movw", "T_A64_MOVZ_X",    "a64_imm"),
        (0x13, "sbfm_extr_13", "p_13", "T_A64_ROR_W", "a64_zbb"),
        (0x33, "bfm_33",       "p_33", "T_A64_LSL_W", "a64_shift"),
        (0x53, "ubfm_53",      "p_53", "T_A64_LSL_W", "a64_shift"),
        (0x93, "sbfm_extr_93", "p_93", "T_A64_ROR_X", "a64_zbb"),
        (0xD3, "ubfm_d3",      "p_d3", "T_A64_LSR_X", "a64_shift"),
        (0x14, "b_0",  "p_b",  "T_A64_B",  "a64_br"),
        (0x15, "b_1",  "p_b",  "T_A64_B",  "a64_br"),
        (0x16, "b_2",  "p_b",  "T_A64_B",  "a64_br"),
        (0x17, "b_3",  "p_b",  "T_A64_B",  "a64_br"),
        (0x94, "bl_0", "p_bl", "T_A64_BL", "a64_br"),
        (0x95, "bl_1", "p_bl", "T_A64_BL", "a64_br"),
        (0x96, "bl_2", "p_bl", "T_A64_BL", "a64_br"),
        (0x97, "bl_3", "p_bl", "T_A64_BL", "a64_br"),
        (0x54, "b_cond",  "p_bcond",   "T_A64_B_COND", "a64_br"),
        (0x34, "cbz_w",   "p_cbz_w",   "T_A64_CBZ",    "a64_br"),
        (0x35, "cbnz_w",  "p_cbnz_w",  "T_A64_CBNZ",   "a64_br"),
        (0xB4, "cbz_x",   "p_cbz_x",   "T_A64_CBZ",    "a64_br"),
        (0xB5, "cbnz_x",  "p_cbnz_x",  "T_A64_CBNZ",   "a64_br"),
        (0x36, "tbz_lo",  "p_tbz_all", "T_A64_CBZ",    "a64_br"),
        (0x37, "tbnz_lo", "p_tbz_all", "T_A64_CBNZ",   "a64_br"),
        (0xB6, "tbz_hi",  "p_tbz_all", "T_A64_CBZ",    "a64_br"),
        (0xB7, "tbnz_hi", "p_tbz_all", "T_A64_CBNZ",   "a64_br"),
        (0xD4, "svc_d4",  "p_d4_sys",  "T_A64_SVC",    "a64_ctrl"),
        (0xD5, "nop_d5",  "p_d5_nop",  "T_A64_NOP",    "a64_ctrl"),
        (0xD6, "br_d6",   "p_d6_br",   "T_A64_RET",    "a64_br"),
        (0x0A, "logr_0a", "p_logr_all", "T_A64_AND_W", "a64_alu"),
        (0x2A, "logr_2a", "p_logr_all", "T_A64_ORR_W", "a64_alu"),
        (0x4A, "logr_4a", "p_logr_all", "T_A64_EOR_W", "a64_alu"),
        (0x6A, "logr_6a", "p_logr_all", "T_A64_AND_W", "a64_flags"),
        (0x8A, "logr_8a", "p_logr_all", "T_A64_ORR_X", "a64_alu"),
        (0xAA, "logr_aa", "p_logr_all", "T_A64_ORR_X", "a64_alu"),
        (0xCA, "logr_ca", "p_logr_all", "T_A64_ORR_X", "a64_alu"),
        (0xEA, "logr_ea", "p_logr_all", "T_A64_ORR_X", "a64_flags"),
        (0x0B, "asr_0b", "p_asr_all", "T_A64_ADD_W",  "a64_alu"),
        (0x2B, "asr_2b", "p_asr_all", "T_A64_ADD_W",  "a64_flags"),
        (0x4B, "asr_4b", "p_asr_all", "T_A64_SUB_W",  "a64_alu"),
        (0x6B, "asr_6b", "p_asr_all", "T_A64_SUBS_W", "a64_flags"),
        (0x8B, "asr_8b", "p_asr_all", "T_A64_ORR_X",  "a64_alu"),
        (0xAB, "asr_ab", "p_asr_all", "T_A64_ORR_X",  "a64_flags"),
        (0xCB, "asr_cb", "p_asr_all", "T_A64_ORR_X",  "a64_alu"),
        (0xEB, "asr_eb", "p_asr_all", "T_A64_ORR_X",  "a64_flags"),
        (0x1A, "csel_dp2_1a", "p_1a_da", "T_A64_CSEL_W", "a64_zicond"),
        (0x5A, "csinv_5a",    "p_1a_da", "T_A64_CSEL_W", "a64_zicond"),
        (0x9A, "csel_dp2_9a", "p_1a_da", "T_A64_CSEL_W", "a64_zicond"),
        (0xDA, "csinv_da",    "p_1a_da", "T_A64_CSEL_W", "a64_zicond"),
        (0x1B, "dp3_1b",      "p_1b",    "T_A64_MUL_W",  "a64_mul"),
        (0x9B, "dp3_9b",      "p_9b",    "T_A64_MUL_X",  "a64_mul"),
        (0x18, "ldr_lit_18", "p_lit_18", "T_A64_LDR_LIT_W",  "a64_mem"),
        (0x58, "ldr_lit_58", "p_lit_58", "T_A64_LDR_LIT_X",  "a64_mem"),
        (0x98, "ldr_lit_98", "p_lit_98", "T_A64_LDR_LIT_SW", "a64_mem"),
        (0x28, "pair_28", "p_pair_all", "T_A64_LDP_X", "a64_mem"),
        (0x29, "pair_29", "p_pair_all", "T_A64_LDP_X", "a64_mem"),
        (0x68, "pair_68", "p_pair_all", "T_A64_LDP_X", "a64_mem"),
        (0x69, "pair_69", "p_pair_all", "T_A64_LDP_X", "a64_mem"),
        (0xA8, "pair_a8", "p_pair_all", "T_A64_LDP_X", "a64_mem"),
        (0xA9, "pair_a9", "p_pair_all", "T_A64_LDP_X", "a64_mem"),
        (0x39, "uimm_39", "p_uimm_all", "T_A64_LDR_X", "a64_mem"),
        (0x79, "uimm_79", "p_uimm_all", "T_A64_LDR_X", "a64_mem"),
        (0xB9, "uimm_b9", "p_uimm_all", "T_A64_LDR_X", "a64_mem"),
        (0xF9, "uimm_f9", "p_uimm_all", "T_A64_LDR_X", "a64_mem"),
        (0x38, "mem_38",  "p_mem_all",  "T_A64_LDR_X", "a64_mem"),
        (0x78, "mem_78",  "p_mem_all",  "T_A64_LDR_X", "a64_mem"),
        (0xB8, "mem_b8",  "p_mem_all",  "T_A64_LDR_X", "a64_mem"),
        (0xF8, "mem_f8",  "p_mem_all",  "T_A64_LDR_X", "a64_mem"),
    ]
    for opb, nm, pe, tn, cat in pvm_lut:
        lut.append({"opcode": f"0x{opb:02X}", "name": nm, "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": pe, "template": tn, "category": cat})

    return _base_pack(
        pack_name="aarch64_omni_v2",
        isa_family="aarch64_v82a_omni_v2",
        mode_val="0x1B",
        provenance_note="Wave 25 Chimera-Omni AArch64 ARMv8.2-A + AdvSIMD + full scalar CoreMark/Dhrystone execution pack",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False, "ustate_mode": 0},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_RVV128", "CAP_AUX6_RENAME", "CAP_SYS_INTERCEPT"],
        op_shift=24,
        op_mask=0xFF,
        lut_entries=lut,
        templates=tpls,
        parse_vm=pvm,
        pack_req_ztso=0,
        gmin=4,
        gmax=4,
        parse_prog_entries=1024,
        emitter_template_entries=512,
    )


def emit_and_validate_native_v2_packs(write_files: bool = True) -> Dict[str, Any]:
    spec = json.loads((_REPO_ROOT / "spec" / "chimera_idl.json").read_text(encoding="utf-8"))
    builders = {
        "x86_64_omni_v2": build_x86_64_omni_v2_pack,
        "aarch64_omni_v2": build_aarch64_omni_v2_pack,
    }
    packs_dir = _CHIMERA_DIR / "packs"
    out: Dict[str, Any] = {}
    for pname, fn in builders.items():
        raw = ov.sign_omni_pack(fn(), spec)
        cp = ov.validate_and_compile_omni_pack(raw, spec, verify_signature=True)
        assert cp.signature_verified, f"Signature verification failed for {pname}"
        if write_files:
            (packs_dir / f"{pname}.json").write_text(json.dumps(raw, indent=2) + "\n", encoding="utf-8")
        out[pname] = {"raw": raw, "compiled": cp}
    return out


if __name__ == "__main__":
    res = emit_and_validate_native_v2_packs(write_files=True)
    for k, v in res.items():
        cp = v["compiled"]
        u = cp.utilization
        print(
            f"PACK_PASS {k:<18} mode=0x{cp.sram_lut_mode_val:02x} hash=0x{cp.pack_hash:08x} "
            f"lut={u['sram_lut_used']} pvm={u['parsevm_used']} tpls={u['templates_used']} "
            f"worst={u['parsevm_worst_steps']} caps=0x{cp.req_caps:08x} sig={cp.signature_verified}"
        )
