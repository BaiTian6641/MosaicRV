#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Builders for all Wave 25 Chimera-Omni Packs (R01-clean, schema_version=2).

Builds and cryptographically signs the 10 hardened W25-3A Omni packs (0x10..0x19)
plus the 2 new Wave 25 Omni native packs (0x1A..0x1B) closing real Clang coverage to 100%:
  1.  loongarch64_v1  (0x10) - LoongArch64 + LASX 256-bit + BITFIELD_ASM (exact sub-op dispatch)
  2.  mips64_v1       (0x11) - MIPS64 BE + ustate_mode=2 DEFER_BR_1 branch delay slots (exact funct dispatch)
  3.  thumb2_v1       (0x12) - ARMv7/Thumb-2 16b/32b + ustate_mode=1 IT pred + loop_bitmask PUSH/POP
  4.  jvm_se21_v1     (0x13) - Java SE 21 BE + wide ustate + Stack-RAT + 0 tag guards + getfield IC
  5.  dalvik_dex_v1   (0x14) - Dalvik/ART DEX 16b-unit + VReg-Window + 0 tag guards + iget IC
  6.  python_pep659_v1(0x15) - CPython 3.14 PEP 659 Stack-RAT + 2-chunk 20B LOAD_ATTR + tag/shape IC guards
  7.  lua54_v1        (0x16) - Lua 5.4 iABC/iABx/isJ VReg-Window + tag/metatable IC guards (incl. GETTABLE)
  8.  js_v8_v1        (0x17) - V8 Ignition 1B + Wide/ExtraWide ustate + VReg-Acc + Smi/Map* guards
  9.  spirv_ml_v1     (0x18) - Khronos SPIR-V shader (16B multi-chunk ParseVM) + ML/TOSA VLEN=256 loop_tile_mac
  10. p4_ebpf_v1      (0x19) - P4_16 pkt_buf_mode/ustate_mode=3 header graph + fold_csum + RFC 9669 eBPF
  11. x86_64_omni_v2  (0x1A) - Wave 25 x86-64 AVX2/VEX/ModR/M/SIB/cmovcc/setcc (100% real Clang -O2 -mavx2)
  12. aarch64_omni_v2 (0x1B) - Wave 25 AArch64 idx31_is_zero/ADRP/MOVK/CSEL/LDP/STP/AdvSIMD (100% real Clang -O2)
"""
from __future__ import annotations

import json
import pathlib
import sys
from typing import Any, Dict, List, Optional

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
CHIMERA_DIR = SCRIPT_DIR.parent
REPO_ROOT = CHIMERA_DIR.parent.parent
PACKS_DIR = CHIMERA_DIR / "packs"
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.chimera.omni_workloads import omni_pack_validator as ov


# =============================================================================
# Shared Pack Construction Helpers (Clean, Non-Duplicated, Zero Duplicate Ops)
# =============================================================================

BASE_CAPS = [
    "PARSEVM_HYBRID_CAM",
    "MICROVM_ATOMIC_MACRO",
    "AUX6_BIT_PERMUTE_PACK",
    "FAST_DONE_FOLD",
    "CAP_SRAM_LUT_256",
    "CAP_VM_FETCH_16B",
]


def _tpl(
    tid: int,
    cat: str,
    rva23_op: str,
    *,
    kind: str = "native_uop",
    uop_class: str = "UOP_ALU",
    width: str = "64b",
    foldable: bool = False,
    reg_direct: bool = True,
    idx31_is_zero: bool = False,
    bounds_guard: bool = False,
    pop_arity: int = 0,
    push_arity: int = 0,
    extra_ops: Optional[List[Dict[str, Any]]] = None,
    op0_extra: Optional[Dict[str, Any]] = None,
    req_caps: Optional[List[str]] = None,
    req_ztso: bool = False,
    ztso_ord: bool = False,
    gmin: int = 1,
    gmax: int = 16,
) -> Dict[str, Any]:
    ops: List[Dict[str, Any]] = []
    if extra_ops:
        ops.extend(extra_ops)
    op0: Dict[str, Any] = {
        "kind": kind,
        "uop_class": uop_class,
        "rva23_op": rva23_op,
        "width": width,
        "bounds_guard": bounds_guard,
    }
    if ztso_ord:
        op0["ztso_ord"] = True
    if op0_extra:
        op0.update(op0_extra)
    ops.append(op0)
    out: Dict[str, Any] = {
        "id": tid,
        "category": cat,
        "foldable": foldable,
        "atomic_macro": True,
        "reg_direct": reg_direct,
        "pop_arity": pop_arity,
        "push_arity": push_arity,
        "guest_len_min": gmin,
        "guest_len_max": gmax,
        "linmem_guard": bounds_guard,
        "req_ztso": req_ztso,
        "ops": ops,
    }
    if idx31_is_zero:
        out["idx31_is_zero"] = True
    if req_caps:
        out["req_caps"] = list(req_caps)
    return out


def _base_pack(
    *,
    pack_name: str,
    isa_family: str,
    mode_val: str,
    provenance_note: str,
    omni_config: Dict[str, Any],
    hw_caps_req: List[str],
    op_shift: int,
    op_mask: int,
    lut_entries: List[Dict[str, Any]],
    templates: Dict[str, Dict[str, Any]],
    parse_vm: List[Dict[str, Any]],
    cam_rules: Optional[List[Dict[str, Any]]] = None,
    stack_rat: Optional[Dict[str, Any]] = None,
    linmem_guard: Optional[Dict[str, Any]] = None,
    prefix_spec: Optional[Dict[str, Any]] = None,
    bitfield_profiles: Optional[Dict[str, Any]] = None,
    pack_req_ztso: int = 0,
    gmin: int = 1,
    gmax: int = 16,
    parse_prog_entries: Optional[int] = None,
    emitter_template_entries: Optional[int] = None,
) -> Dict[str, Any]:
    caps: List[str] = []
    for c in BASE_CAPS + hw_caps_req:
        if c not in caps:
            caps.append(c)
    budgets: Dict[str, Any] = {
        "ParseStepBudget": 128,
        "ShortExpansionMax": 8,
        "OverflowCamEntries": 32,
    }
    if parse_prog_entries is not None:
        budgets["ParseProgEntries"] = int(parse_prog_entries)
    if emitter_template_entries is not None:
        budgets["EmitterTemplateEntries"] = int(emitter_template_entries)
    raw: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": pack_name,
        "isa_family": isa_family,
        "version": "2.5.1",
        "manifest_magic": "0x43484d34",
        "target_core": "MosaicRV W4-Chimera-Omni",
        "r01_compliance": "zero_hardcoded_external_isa_generic_dynamic_pack_only",
        "pack_req_ztso": pack_req_ztso,
        "spec_provenance": {"summary": provenance_note, "mode_val": mode_val},
        "omni_config": omni_config,
        "hw_caps_req": caps,
        "budgets": budgets,
        "stack_rat": stack_rat or {"enabled": False, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": False},
        "linmem_guard": linmem_guard or {"enabled": False, "addr_bits": 48, "guard_width_bits": 66, "page_bytes": 4096},
        "macro_boundary": {
            "min_bytes": gmin,
            "max_bytes": gmax,
            "atomic_rollback": True,
            "sys_intercept_cause": 22,
            "aux6_rename": "CAP_AUX6_RENAME" in caps,
            "pmlen16": "CAP_PMLEN16" in caps,
        },
        "sram_lut": {
            "op_shift": op_shift,
            "op_mask": f"0x{op_mask:02X}",
            "mode_val": mode_val,
            "mode_mask": "0xFF",
            "entries": lut_entries,
        },
        "cam_rules": cam_rules or [],
        "parsevm_program": parse_vm,
        "emitter_templates": templates,
    }
    if prefix_spec:
        raw["prefix_spec"] = prefix_spec
    if bitfield_profiles:
        raw["bitfield_profiles"] = bitfield_profiles
    return raw


def _tag_guard(mask_imm: str = "0x7", expect_imm: str = "0x1", deopt_id: int = 1) -> Dict[str, Any]:
    return {
        "kind": "tag_guard_eq",
        "mask_imm": mask_imm,
        "expect_imm": expect_imm,
        "deopt_id": deopt_id,
        "uop_class": "UOP_ALU",
        "rva23_op": "ALU_SNE",
        "width": "64b",
    }


def _shape_guard(shape_off: int = 8, expect_shape: str = "0x1", deopt_id: int = 2) -> Dict[str, Any]:
    return {
        "kind": "shape_ic_guard",
        "shape_off": shape_off,
        "expect_shape": expect_shape,
        "deopt_id": deopt_id,
        "uop_class": "UOP_LOAD",
        "rva23_op": "MEM_LD",
        "width": "64b",
    }


# =============================================================================
# 1. T03: loongarch64_v1 (0x10) - Exact LA64 + LASX 256-bit Dispatch
# =============================================================================

def build_loongarch64_pack() -> Dict[str, Any]:
    tpls = {
        "T_LA_NOP": _tpl(0, "la_ctrl", "BR_NOP", gmin=4, gmax=4),
        "T_LA_ADD_W": _tpl(1, "la_alu", "ALU_ADDW", gmin=4, gmax=4),
        "T_LA_ADD_D": _tpl(2, "la_alu", "ALU_ADD", gmin=4, gmax=4),
        "T_LA_SUB_W": _tpl(3, "la_alu", "ALU_SUBW", gmin=4, gmax=4),
        "T_LA_AND": _tpl(4, "la_alu", "ALU_AND", gmin=4, gmax=4),
        "T_LA_OR": _tpl(5, "la_alu", "ALU_OR", gmin=4, gmax=4),
        "T_LA_XOR": _tpl(6, "la_alu", "ALU_XOR", gmin=4, gmax=4),
        "T_LA_ALSL_D": _tpl(7, "la_alu", "ALU_ADD", gmin=4, gmax=4),
        "T_LA_SLL_W": _tpl(8, "la_shift", "ALU_SLLW", gmin=4, gmax=4),
        "T_LA_SRL_W": _tpl(9, "la_shift", "ALU_SRLW", gmin=4, gmax=4),
        "T_LA_MUL_W": _tpl(10, "la_mul", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_LA_SLTU": _tpl(11, "la_alu", "ALU_SLTU", gmin=4, gmax=4),
        "T_LA_MASKEQZ": _tpl(12, "la_zicond", "ALU_CZERO_EQZ", gmin=4, gmax=4),
        "T_LA_MASKNEZ": _tpl(13, "la_zicond", "ALU_CZERO_NEZ", gmin=4, gmax=4),
        "T_LA_CLZ_W": _tpl(14, "la_zbb", "ALU_CLZW", gmin=4, gmax=4),
        "T_LA_CTZ_W": _tpl(15, "la_zbb", "ALU_CTZW", gmin=4, gmax=4),
        "T_LA_REVB_2W": _tpl(16, "la_zbb", "ALU_REV8", gmin=4, gmax=4),
        "T_LA_BSTRINS_D": _tpl(17, "la_bitfield", "ALU_OR", gmin=4, gmax=4),
        "T_LA_BSTRPICK_D": _tpl(18, "la_bitfield", "ALU_SRL", gmin=4, gmax=4),
        "T_LA_ADDI_W": _tpl(19, "la_imm", "ALU_ADDW", gmin=4, gmax=4),
        "T_LA_ADDI_D": _tpl(20, "la_imm", "ALU_ADD", gmin=4, gmax=4),
        "T_LA_ANDI": _tpl(21, "la_imm", "ALU_AND", gmin=4, gmax=4),
        "T_LA_ORI": _tpl(22, "la_imm", "ALU_OR", gmin=4, gmax=4),
        "T_LA_XORI": _tpl(23, "la_imm", "ALU_XOR", gmin=4, gmax=4),
        "T_LA_LU12I_W": _tpl(24, "la_imm", "ALU_PASSB", gmin=4, gmax=4),
        "T_LA_PCADDU12I": _tpl(25, "la_imm", "ALU_ADD", gmin=4, gmax=4),
        "T_LA_LD_W": _tpl(26, "la_mem", "MEM_LW", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_LA_LD_WU": _tpl(27, "la_mem", "MEM_LWU", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_LA_LD_D": _tpl(28, "la_mem", "MEM_LD", uop_class="UOP_LOAD", width="64b", gmin=4, gmax=4),
        "T_LA_ST_W": _tpl(29, "la_mem", "MEM_SW", uop_class="UOP_STORE", width="32b", gmin=4, gmax=4),
        "T_LA_ST_D": _tpl(30, "la_mem", "MEM_SD", uop_class="UOP_STORE", width="64b", gmin=4, gmax=4),
        "T_LA_JIRL": _tpl(31, "la_br", "BR_JALR", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_B": _tpl(32, "la_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BEQ": _tpl(33, "la_br", "BR_EQ", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BNE": _tpl(34, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BLT": _tpl(35, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4, extra_ops=[{"kind": "native_uop", "uop_class": "UOP_ALU", "rva23_op": "ALU_SLT", "width": "64b"}]),
        "T_LA_BGE": _tpl(36, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4, extra_ops=[{"kind": "native_uop", "uop_class": "UOP_ALU", "rva23_op": "ALU_SGE", "width": "64b"}]),
        "T_LA_BLTU": _tpl(37, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4, extra_ops=[{"kind": "native_uop", "uop_class": "UOP_ALU", "rva23_op": "ALU_SLTU", "width": "64b"}]),
        "T_LA_BGEU": _tpl(38, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4, extra_ops=[{"kind": "native_uop", "uop_class": "UOP_ALU", "rva23_op": "ALU_SGEU", "width": "64b"}]),
        "T_LA_XVLD": _tpl(39, "la_lasx", "RVV_VLE32", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVST": _tpl(40, "la_lasx", "RVV_VSE32", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVADD_W": _tpl(41, "la_lasx", "RVV_VADD_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVSUB_W": _tpl(42, "la_lasx", "RVV_VSUB_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVMUL_W": _tpl(43, "la_lasx", "RVV_VMUL_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVMADD_W": _tpl(44, "la_lasx", "RVV_VFMACC_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVXOR_V": _tpl(45, "la_lasx", "RVV_VXOR_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_SLLI_W": _tpl(46, "la_shift", "ALU_SLLW", gmin=4, gmax=4),
        "T_LA_SRLI_W": _tpl(47, "la_shift", "ALU_SRLW", gmin=4, gmax=4),
        "T_LA_ZERO_SINK_CMP": _tpl(48, "la_zero", "ALU_SLT", idx31_is_zero=True, gmin=4, gmax=4),
    }

    def _emit_acc(lbl: str, tname: str) -> List[Dict[str, Any]]:
        return [
            {"label": lbl, "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls[tname]["id"] | 0x100},
            {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
            {"op": "ACCEPT", "template": tname},
        ]

    # Top-8 byte = w[31:24] (`op_shift=24, op_mask=0xFF`).
    # pc=0 rejects unmapped opcodes strictly (zero silent fallback).
    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},

        # 0x00: exact op10 / op22 / op17 dispatch (no catch-all misdecode!)
        {"label": "p_la_00", "op": "PEEK_LE", "dst": 2, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 4, "lo": 0, "shift": 0, "to_field": True},      # f1 = rd
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 22, "shift": 0},                      # op10
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_bstrins"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x003}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_bstrpick"},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 15, "shift": 0},                      # op17
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0000}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_op22"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0020}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_addw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0021}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_addd"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0022}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_subw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0025}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_sltu"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0026}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_maskeqz"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0027}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_masknez"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0029}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_and"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002A}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_or"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002B}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xor"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002E}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_sllw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002F}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_srlw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0038}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_mulw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 1, "imm32": (0x0058 << 16) | 0xFFFC}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_alsld"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0081}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_slliw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0089}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_srliw"},
        {"op": "REJECT", "aux_imm8": 1},

        {"label": "_la_op22", "op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 10, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00005}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_clzw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00007}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_ctzw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0000E}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_revb2w"},
        {"op": "REJECT", "aux_imm8": 1},

        # 0x02: addi.w (0x00A) vs addi.d (0x00B)
        {"label": "p_la_02", "op": "PEEK_LE", "dst": 2, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 21, "lo": 10, "shift": 0, "sign_ext": True, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 22, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00A}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_addiw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00B}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_addid"},
        {"op": "REJECT", "aux_imm8": 1},

        # 0x03: andi (0x00D), ori (0x00E), xori (0x00F)
        {"label": "p_la_03", "op": "PEEK_LE", "dst": 2, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 2, "hi": 21, "lo": 10, "shift": 0, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 22, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00D}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_andi"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00E}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_ori"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x00F}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xori"},
        {"op": "REJECT", "aux_imm8": 1},

        # 0x2C: xvld (0x0B2) vs xvst (0x0B3)
        {"label": "p_la_2c", "op": "PEEK_LE", "dst": 2, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 22, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0B2}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xvld"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0B3}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xvst"},
        {"op": "REJECT", "aux_imm8": 1},

        # 0x74: Official LoongArch64 LASX 256-bit ALU (LSX | 0x04000000, .w = +2<<15):
        #   xvadd.w=0x740B0000 (0x0E816), xvsub.w=0x740D0000 (0x0E81A),
        #   xvmul.w=0x74850000 (0x0E90A), xvmadd.w=0x74A90000 (0x0E952)
        {"label": "p_la_74", "op": "PEEK_LE", "dst": 2, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 15, "shift": 0},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0E816}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xvaddw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0E81A}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xvsubw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0E90A}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xvmulw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0E952}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xvmaddw"},
        {"op": "REJECT", "aux_imm8": 1},
    ]

    for lbl, tname in [
        ("_la_bstrins", "T_LA_BSTRINS_D"), ("_la_bstrpick", "T_LA_BSTRPICK_D"),
        ("_la_addw", "T_LA_ADD_W"), ("_la_addd", "T_LA_ADD_D"), ("_la_subw", "T_LA_SUB_W"),
        ("_la_sltu", "T_LA_SLTU"), ("_la_maskeqz", "T_LA_MASKEQZ"), ("_la_masknez", "T_LA_MASKNEZ"),
        ("_la_and", "T_LA_AND"), ("_la_or", "T_LA_OR"), ("_la_xor", "T_LA_XOR"),
        ("_la_sllw", "T_LA_SLL_W"), ("_la_srlw", "T_LA_SRL_W"), ("_la_mulw", "T_LA_MUL_W"),
        ("_la_alsld", "T_LA_ALSL_D"), ("_la_slliw", "T_LA_SLLI_W"), ("_la_srliw", "T_LA_SRLI_W"),
        ("_la_clzw", "T_LA_CLZ_W"), ("_la_ctzw", "T_LA_CTZ_W"), ("_la_revb2w", "T_LA_REVB_2W"),
        ("_la_addiw", "T_LA_ADDI_W"), ("_la_addid", "T_LA_ADDI_D"),
        ("_la_andi", "T_LA_ANDI"), ("_la_ori", "T_LA_ORI"), ("_la_xori", "T_LA_XORI"),
        ("_la_xvld", "T_LA_XVLD"), ("_la_xvst", "T_LA_XVST"),
        ("_la_xvaddw", "T_LA_XVADD_W"), ("_la_xvsubw", "T_LA_XVSUB_W"),
        ("_la_xvmulw", "T_LA_XVMUL_W"), ("_la_xvmaddw", "T_LA_XVMADD_W"),
    ]:
        pvm.extend(_emit_acc(lbl, tname))

    lut: List[Dict[str, Any]] = [
        {"opcode": "0x00", "name": "la_top00", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_00", "template": "T_LA_ADD_W", "category": "la_alu"},
        {"opcode": "0x02", "name": "la_addi", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_02", "template": "T_LA_ADDI_W", "category": "la_imm"},
        {"opcode": "0x03", "name": "la_imm12_bit", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_03", "template": "T_LA_ORI", "category": "la_imm"},
        {"opcode": "0x14", "name": "la_lu12i_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LU12I_W", "category": "la_imm"},
        {"opcode": "0x15", "name": "la_lu12i_w_hi", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LU12I_W", "category": "la_imm"},
        {"opcode": "0x1C", "name": "la_pcaddu12i", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_PCADDU12I", "category": "la_imm"},
        {"opcode": "0x28", "name": "la_ld_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LD_W", "category": "la_mem"},
        {"opcode": "0x29", "name": "la_st_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_ST_W", "category": "la_mem"},
        {"opcode": "0x2A", "name": "la_ld_wu", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LD_WU", "category": "la_mem"},
        {"opcode": "0x2C", "name": "la_xvld_xvst", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_2c", "template": "T_LA_XVLD", "category": "la_lasx"},
        {"opcode": "0x4C", "name": "la_jirl", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_JIRL", "category": "la_br"},
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_b_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_B", "category": "la_br"}
            for op in range(0x50, 0x54)
        ],
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_beq_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BEQ", "category": "la_br"}
            for op in range(0x58, 0x5C)
        ],
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_bne_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BNE", "category": "la_br"}
            for op in range(0x5C, 0x60)
        ],
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_blt_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BLT", "category": "la_br"}
            for op in range(0x60, 0x64)
        ],
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_bge_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BGE", "category": "la_br"}
            for op in range(0x64, 0x68)
        ],
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_bltu_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BLTU", "category": "la_br"}
            for op in range(0x68, 0x6C)
        ],
        *[
            {"opcode": f"0x{op:02X}", "name": f"la_bgeu_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BGEU", "category": "la_br"}
            for op in range(0x6C, 0x70)
        ],
        {"opcode": "0x74", "name": "la_lasx_alu", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_74", "template": "T_LA_XVADD_W", "category": "la_lasx"},
        {"opcode": "0x75", "name": "la_lasx_xor", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_XVXOR_V", "category": "la_lasx"},
    ]
    return _base_pack(
        pack_name="loongarch64_v1",
        isa_family="loongarch64_lasx_v1",
        mode_val="0x10",
        provenance_note="LoongArch64 + LASX 256-bit SIMD + exact op10/op17/op22 BITFIELD_ASM dispatch",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 0, "vreg_win": False, "vreg_acc": False, "vec_vlen256": True},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_RVV128", "CAP_AUX6_RENAME"],
        op_shift=24, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=4,
    )


# =============================================================================
# 2. T04: mips64_v1 (0x11) - Exact SPECIAL/SPECIAL2 Funct + Delay Slot ustate
# =============================================================================

def build_mips64_pack() -> Dict[str, Any]:
    tpls = {
        "T_MIPS_NOP": _tpl(0, "mips_ctrl", "BR_NOP", gmin=4, gmax=4),
        "T_MIPS_ADDU": _tpl(1, "mips_alu", "ALU_ADDW", gmin=4, gmax=4),
        "T_MIPS_DADDU": _tpl(2, "mips_alu", "ALU_ADD", gmin=4, gmax=4),
        "T_MIPS_SUBU": _tpl(3, "mips_alu", "ALU_SUBW", gmin=4, gmax=4),
        "T_MIPS_AND": _tpl(4, "mips_alu", "ALU_AND", gmin=4, gmax=4),
        "T_MIPS_OR": _tpl(5, "mips_alu", "ALU_OR", gmin=4, gmax=4),
        "T_MIPS_XOR": _tpl(6, "mips_alu", "ALU_XOR", gmin=4, gmax=4),
        "T_MIPS_SLL": _tpl(7, "mips_shift", "ALU_SLLW", gmin=4, gmax=4),
        "T_MIPS_SRL": _tpl(8, "mips_shift", "ALU_SRLW", gmin=4, gmax=4),
        "T_MIPS_SRA": _tpl(9, "mips_shift", "ALU_SRAW", gmin=4, gmax=4),
        # MIPS64 R6 SELEQZ (rt==0 ? rs : 0) == RV Zicond czero.nez (rs2!=0 ? 0 : rs1)
        # MIPS64 R6 SELNEZ (rt!=0 ? rs : 0) == RV Zicond czero.eqz (rs2==0 ? 0 : rs1)
        "T_MIPS_SELEQZ": _tpl(10, "mips_r6", "ALU_CZERO_NEZ", gmin=4, gmax=4),
        "T_MIPS_SELNEZ": _tpl(11, "mips_r6", "ALU_CZERO_EQZ", gmin=4, gmax=4),
        "T_MIPS_MUL": _tpl(12, "mips_mul", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_MIPS_CLZ": _tpl(13, "mips_zbb", "ALU_CLZW", gmin=4, gmax=4),
        "T_MIPS_ADDIU": _tpl(14, "mips_imm", "ALU_ADDW", gmin=4, gmax=4),
        "T_MIPS_DADDIU": _tpl(15, "mips_imm", "ALU_ADD", gmin=4, gmax=4),
        "T_MIPS_ANDI": _tpl(16, "mips_imm", "ALU_AND", gmin=4, gmax=4),
        "T_MIPS_ORI": _tpl(17, "mips_imm", "ALU_OR", gmin=4, gmax=4),
        "T_MIPS_LUI": _tpl(18, "mips_imm", "ALU_PASSB", gmin=4, gmax=4),
        "T_MIPS_LW": _tpl(19, "mips_mem", "MEM_LW", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_MIPS_SW": _tpl(20, "mips_mem", "MEM_SW", uop_class="UOP_STORE", width="32b", gmin=4, gmax=4),
        "T_MIPS_J_DEFER": _tpl(21, "mips_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_MIPS_JR_DEFER": _tpl(22, "mips_br", "BR_JALR", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_MIPS_BEQ_DEFER": _tpl(23, "mips_br", "BR_EQ", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_MIPS_BNE_DEFER": _tpl(24, "mips_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_MIPS_DMULT": _tpl(25, "mips_mul", "MD_MUL", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_MIPS_MFLO": _tpl(26, "mips_mul", "ALU_PASSB", gmin=4, gmax=4),
        "T_MIPS_SLOT_COMMIT": _tpl(27, "mips_slot", "ALU_ADD", idx31_is_zero=True, gmin=4, gmax=4),
    }

    # In big-endian MIPS64 words [b0,b1,b2,b3], (b0 >> 2) & 0x3F IS opcode[31:26].
    # PEEK width=4 with be_extract=True loads architectural BE word into acc[1].
    # acc[0] holds LUT template ID; we preserve acc[0] for LUT-template paths or set field[3]=(tid|0x100)!
    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},

        # SPECIAL (op=0x00): exact funct[5:0] dispatch + delay-slot consumption
        {"label": "p_mips_special", "op": "PEEK", "dst": 1, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 0, "width": 6, "cond_mode": 0},   # funct
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x08},                      # JR -> defer branch!
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_jr"},
        # Non-branch SPECIAL: consume delay slot if ustate==1
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_m_sp_disp"},
        {"op": "USTATE_SHIFT", "dst": 3},
        {"label": "_m_sp_disp", "op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x00000000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_nop"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x00}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_sll"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x02}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_srl"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x03}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_sra"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x12}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_mflo"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x1C}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_dmult"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x21}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_addu"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x23}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_subu"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x24}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_and"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x25}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_or"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x26}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_xor"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x2D}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_daddu"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x35}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_seleqz"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x37}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_selnez"},
        {"op": "REJECT", "aux_imm8": 1},

        # JR inside delay slot is architecturally illegal -> reject if ustate==1
        {"label": "_m_jr", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_bad_slot"},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_MIPS_JR_DEFER"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_MIPS_JR_DEFER"},

        # SPECIAL2 (op=0x1C): mul (fn=0x02) vs clz (fn=0x20)
        {"label": "p_mips_special2", "op": "PEEK", "dst": 1, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_m_sp2_disp"},
        {"op": "USTATE_SHIFT", "dst": 3},
        {"label": "_m_sp2_disp", "op": "EXTRACT", "dst": 2, "src": 1, "offset": 0, "width": 6, "cond_mode": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x02}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_mul"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x20}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_clz"},
        {"op": "REJECT", "aux_imm8": 1},

        # Deferred branches (J/BEQ/BNE): reject if already in delay slot, else set ustate=1 & accept LUT tpl in acc[0]!
        {"label": "p_mips_defer_br", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_bad_slot"},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # Standard I-type / load / store: clear delay slot if active, accept exact LUT template from acc[0]!
        {"label": "p_mips_slot_clear", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_m_nc"},
        {"op": "USTATE_SHIFT", "dst": 3},
        {"label": "_m_nc", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        {"label": "_m_bad_slot", "op": "REJECT", "aux_imm8": 1},
    ]

    for lbl, tname in [
        ("_m_nop", "T_MIPS_NOP"), ("_m_sll", "T_MIPS_SLL"), ("_m_srl", "T_MIPS_SRL"),
        ("_m_sra", "T_MIPS_SRA"), ("_m_mflo", "T_MIPS_MFLO"), ("_m_dmult", "T_MIPS_DMULT"),
        ("_m_addu", "T_MIPS_ADDU"), ("_m_subu", "T_MIPS_SUBU"), ("_m_and", "T_MIPS_AND"),
        ("_m_or", "T_MIPS_OR"), ("_m_xor", "T_MIPS_XOR"), ("_m_daddu", "T_MIPS_DADDU"),
        ("_m_seleqz", "T_MIPS_SELEQZ"), ("_m_selnez", "T_MIPS_SELNEZ"),
        ("_m_mul", "T_MIPS_MUL"), ("_m_clz", "T_MIPS_CLZ"),
    ]:
        pvm.extend([
            {"label": lbl, "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls[tname]["id"] | 0x100},
            {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
            {"op": "ACCEPT", "template": tname},
        ])

    lut = [
        {"opcode": "0x00", "name": "mips_special", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_special", "template": "T_MIPS_ADDU", "category": "mips_alu"},
        {"opcode": "0x02", "name": "mips_j", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_defer_br", "template": "T_MIPS_J_DEFER", "category": "mips_br"},
        {"opcode": "0x04", "name": "mips_beq", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_defer_br", "template": "T_MIPS_BEQ_DEFER", "category": "mips_br"},
        {"opcode": "0x05", "name": "mips_bne", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_defer_br", "template": "T_MIPS_BNE_DEFER", "category": "mips_br"},
        {"opcode": "0x09", "name": "mips_addiu", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_ADDIU", "category": "mips_imm"},
        {"opcode": "0x0C", "name": "mips_andi", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_ANDI", "category": "mips_imm"},
        {"opcode": "0x0D", "name": "mips_ori", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_ORI", "category": "mips_imm"},
        {"opcode": "0x0F", "name": "mips_lui", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_LUI", "category": "mips_imm"},
        {"opcode": "0x19", "name": "mips_daddiu", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_DADDIU", "category": "mips_imm"},
        {"opcode": "0x1C", "name": "mips_special2", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_special2", "template": "T_MIPS_MUL", "category": "mips_mul"},
        {"opcode": "0x23", "name": "mips_lw", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_LW", "category": "mips_mem"},
        {"opcode": "0x2B", "name": "mips_sw", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_SW", "category": "mips_mem"},
    ]
    return _base_pack(
        pack_name="mips64_v1",
        isa_family="mips64_r2_r6_be_v1",
        mode_val="0x11",
        provenance_note="MIPS64 Big-Endian (be_extract=True, endian_be=False byte-sequential fetch) + ustate_mode=2 DEFER_BR_1 branch delay slots + exact SPECIAL/SPECIAL2 funct dispatch",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": True, "ustate_mode": 2, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_AUX6_RENAME"],
        op_shift=2, op_mask=0x3F, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=4,
    )


# =============================================================================
# 3. T05: thumb2_v1 (0x12) - Exact 16b/32b + hw1[15] Branch vs ALU + IT Pred
# =============================================================================

def _v26_desc(
    dst: int = 7,
    rs1: int = 7,
    rs2: int = 7,
    imm_mode: int = 0,
    fixed_r: int = 0,
    imm13: int = 0,
    alt_tmp: int = 0,
) -> int:
    return (
        0x80000000
        | (dst & 0x7)
        | ((rs1 & 0x7) << 3)
        | ((rs2 & 0x7) << 6)
        | ((imm_mode & 0x7) << 9)
        | ((fixed_r & 0x1F) << 12)
        | ((imm13 & 0x1FFF) << 17)
        | ((alt_tmp & 0x1) << 30)
    )


def build_thumb2_pack() -> Dict[str, Any]:
    def _t2_alu(
        tid: int,
        cat: str,
        rop: str,
        imm32: int,
        *,
        use_imm: bool = False,
        wr_aux6: bool = True,
        rd_aux6: bool = False,
        push_arity: int = 1,
        amode: int = 5,
        gmin: int = 2,
        gmax: int = 2,
    ) -> Dict[str, Any]:
        d = _tpl(
            tid,
            cat,
            rop,
            width="32b",
            push_arity=push_arity,
            op0_extra={"imm32": f"0x{imm32:08X}", "use_imm": use_imm, "amode": amode},
            gmin=gmin,
            gmax=gmax,
        )
        if wr_aux6:
            d["wr_aux6"] = True
        if rd_aux6:
            d["rd_aux6"] = True
        return d

    def _t2_bcc(tid: int, aux: int, flag1: bool = False, br_op1: bool = False) -> Dict[str, Any]:
        d = _tpl(
            tid,
            "t2_br16",
            "BR_AUX6_CC",
            uop_class="UOP_BRANCH",
            op0_extra={
                "aux": aux,
                "flag1": flag1,
                "br_op1": br_op1,
                "imm32": f"0x{_v26_desc(7, 7, 7, imm_mode=3, imm13=2):08X}",
            },
            gmin=2,
            gmax=2,
        )
        d["rd_aux6"] = True
        return d

    push16_imm = 0x80000000 | (1 << 17) | (14 << 12) | (1 << 9) | (1 << 8) | 16
    pop16_imm  = 0x80000000 | (1 << 17) | (14 << 12) | (1 << 11) | (1 << 10) | (1 << 9) | 16
    stmia_imm  = 0x80000000 | (1 << 9) | 16
    ldmia_imm  = 0x80000000 | (1 << 11) | (1 << 9) | 16

    tpls: Dict[str, Dict[str, Any]] = {
        # IDs 0..56: LUT-seeded acc[0] & 32b templates (all <= 63!)
        "T_T2_NOP":        _tpl(0, "t2_ctrl", "BR_NOP", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_T2_LSL_IMM":    _t2_alu(1, "t2_alu16", "ALU_SLLW", _v26_desc(0, 1, 7, 0), use_imm=True),
        "T_T2_LSR_IMM":    _t2_alu(2, "t2_alu16", "ALU_SRLW", _v26_desc(0, 1, 7, 0), use_imm=True),
        "T_T2_ASR_IMM":    _t2_alu(3, "t2_alu16", "ALU_SRAW", _v26_desc(0, 1, 7, 0), use_imm=True),
        "T_T2_ADD_REG3":   _t2_alu(4, "t2_alu16", "ALU_ADDW", _v26_desc(0, 1, 2, 0), use_imm=False),
        "T_T2_SUB_REG3":   _t2_alu(5, "t2_alu16", "ALU_SUBW", _v26_desc(0, 1, 2, 0), use_imm=False),
        "T_T2_ADD_IMM":    _t2_alu(6, "t2_alu16", "ALU_ADDW", _v26_desc(0, 1, 7, 0), use_imm=True),
        "T_T2_SUB_IMM":    _t2_alu(7, "t2_alu16", "ALU_SUBW", _v26_desc(0, 1, 7, 0), use_imm=True),
        "T_T2_MOV_IMM8":   _t2_alu(8, "t2_alu16", "ALU_ADDW", _v26_desc(0, 7, 7, 0), use_imm=True),
        "T_T2_CMP_IMM8":   _t2_alu(9, "t2_alu16", "ALU_SUBW", _v26_desc(7, 0, 7, 0), use_imm=True, push_arity=0),
        # 14 ARM B<cc> condition templates (IDs 10..23 -> 0xD0..0xDD)
        "T_T2_BCC_EQ":     _t2_bcc(10, 0, False),
        "T_T2_BCC_NE":     _t2_bcc(11, 1, False),
        "T_T2_BCC_CS":     _t2_bcc(12, 2, False),
        "T_T2_BCC_CC":     _t2_bcc(13, 3, False),
        "T_T2_BCC_MI":     _t2_bcc(14, 5, True),
        "T_T2_BCC_PL":     _t2_bcc(15, 6, True),
        "T_T2_BCC_VS":     _t2_bcc(16, 7, True, False),
        "T_T2_BCC_VC":     _t2_bcc(17, 7, True, True),
        "T_T2_BCC_HI":     _t2_bcc(18, 3, True),
        "T_T2_BCC_LS":     _t2_bcc(19, 4, True),
        "T_T2_BCC_GE":     _t2_bcc(20, 5, False),
        "T_T2_BCC_LT":     _t2_bcc(21, 4, False),
        "T_T2_BCC_GT":     _t2_bcc(22, 0, True),
        "T_T2_BCC_LE":     _t2_bcc(23, 6, False),
        # HI16 & PC/SP-rel & Memory (IDs 24..56, all <= 63!)
        "T_T2_HI_ADD":     _t2_alu(24, "t2_alu16", "ALU_ADDW", _v26_desc(0, 0, 1, 0), use_imm=False, wr_aux6=False),
        "T_T2_HI_CMP":     _t2_alu(25, "t2_alu16", "ALU_SUBW", _v26_desc(7, 0, 1, 0), use_imm=False, push_arity=0),
        "T_T2_HI_MOV":     _t2_alu(26, "t2_alu16", "ALU_ADDW", _v26_desc(0, 1, 7, 0), use_imm=True, wr_aux6=False),
        "T_T2_BX16":       _tpl(27, "t2_br16", "BR_JALR", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_v26_desc(7, 1, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_BLX16":      _tpl(28, "t2_br16", "BR_JALR", uop_class="UOP_BRANCH", push_arity=1, op0_extra={"aux": 2, "imm32": f"0x{_v26_desc(4, 1, 7, 0, fixed_r=15):08X}"}, gmin=2, gmax=2),
        "T_T2_LDR_LIT":    _tpl(29, "t2_mem16", "MEM_LWU", uop_class="UOP_LOAD", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 7, 7, imm_mode=3, imm13=1):08X}"}, gmin=2, gmax=2),
        "T_T2_STR_R":      _tpl(30, "t2_mem16", "MEM_SW", uop_class="UOP_STORE", width="32b", op0_extra={"imm32": f"0x{_v26_desc(7, 5, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STRH_R":     _tpl(31, "t2_mem16", "MEM_SH", uop_class="UOP_STORE", width="16b", op0_extra={"imm32": f"0x{_v26_desc(7, 5, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STRB_R":     _tpl(32, "t2_mem16", "MEM_SB", uop_class="UOP_STORE", width="8b", op0_extra={"imm32": f"0x{_v26_desc(7, 5, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRSB_R":    _tpl(33, "t2_mem16", "MEM_LB", uop_class="UOP_LOAD", width="8b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDR_R":      _tpl(34, "t2_mem16", "MEM_LWU", uop_class="UOP_LOAD", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRH_R":     _tpl(35, "t2_mem16", "MEM_LHU", uop_class="UOP_LOAD", width="16b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRB_R":     _tpl(36, "t2_mem16", "MEM_LBU", uop_class="UOP_LOAD", width="8b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRSH_R":    _tpl(37, "t2_mem16", "MEM_LH", uop_class="UOP_LOAD", width="16b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STR_IMM":    _tpl(38, "t2_mem16", "MEM_SW", uop_class="UOP_STORE", width="32b", op0_extra={"imm32": f"0x{_v26_desc(7, 1, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDR_IMM":    _tpl(39, "t2_mem16", "MEM_LWU", uop_class="UOP_LOAD", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 1, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STRB_IMM":   _tpl(40, "t2_mem16", "MEM_SB", uop_class="UOP_STORE", width="8b", op0_extra={"imm32": f"0x{_v26_desc(7, 1, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRB_IMM":   _tpl(41, "t2_mem16", "MEM_LBU", uop_class="UOP_LOAD", width="8b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 1, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STRH_IMM":   _tpl(42, "t2_mem16", "MEM_SH", uop_class="UOP_STORE", width="16b", op0_extra={"imm32": f"0x{_v26_desc(7, 1, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRH_IMM":   _tpl(43, "t2_mem16", "MEM_LHU", uop_class="UOP_LOAD", width="16b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 1, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_SP_REL_ST":  _tpl(44, "t2_mem16", "MEM_SW", uop_class="UOP_STORE", width="32b", op0_extra={"imm32": f"0x{_v26_desc(7, 4, 0, 0, fixed_r=14):08X}"}, gmin=2, gmax=2),
        "T_T2_SP_REL_LD":  _tpl(45, "t2_mem16", "MEM_LWU", uop_class="UOP_LOAD", width="32b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 4, 7, 0, fixed_r=14):08X}"}, gmin=2, gmax=2),
        "T_T2_ADR":        _t2_alu(46, "t2_alu16", "ALU_ADDW", _v26_desc(0, 7, 7, imm_mode=3, imm13=1), use_imm=True, wr_aux6=False),
        "T_T2_ADD_SP":     _t2_alu(47, "t2_alu16", "ALU_ADDW", _v26_desc(0, 4, 7, 0, fixed_r=14), use_imm=True, wr_aux6=False),
        "T_T2_SUB_SP":     _t2_alu(48, "t2_alu16", "ALU_SUBW", _v26_desc(0, 4, 7, 0, fixed_r=14), use_imm=True, wr_aux6=False),
        "T_T2_CBZ":        _tpl(49, "t2_br16", "BR_EQ", uop_class="UOP_BRANCH", width="32b", op0_extra={"aux": 0, "imm32": f"0x{_v26_desc(7, 0, 7, imm_mode=3, imm13=2):08X}"}, gmin=2, gmax=2),
        "T_T2_CBNZ":       _tpl(50, "t2_br16", "BR_NE", uop_class="UOP_BRANCH", width="32b", op0_extra={"aux": 1, "imm32": f"0x{_v26_desc(7, 0, 7, imm_mode=3, imm13=2):08X}"}, gmin=2, gmax=2),
        "T_T2_PUSH16":     _tpl(51, "t2_bitmask", "MEM_SW", kind="loop_bitmask", uop_class="UOP_STORE", width="32b", op0_extra={"max_iters": 16, "v26_mode": True, "imm32": f"0x{push16_imm:08X}"}, gmin=2, gmax=2),
        "T_T2_POP16":      _tpl(52, "t2_bitmask", "MEM_LW", kind="loop_bitmask", uop_class="UOP_LOAD", width="32b", op0_extra={"max_iters": 16, "v26_mode": True, "imm32": f"0x{pop16_imm:08X}"}, gmin=2, gmax=2),
        "T_T2_STMIA16":    _tpl(53, "t2_bitmask", "MEM_SW", kind="loop_bitmask", uop_class="UOP_STORE", width="32b", op0_extra={"max_iters": 16, "v26_mode": True, "imm32": f"0x{stmia_imm:08X}"}, gmin=2, gmax=2),
        "T_T2_LDMIA16":    _tpl(54, "t2_bitmask", "MEM_LW", kind="loop_bitmask", uop_class="UOP_LOAD", width="32b", op0_extra={"max_iters": 16, "v26_mode": True, "imm32": f"0x{ldmia_imm:08X}"}, gmin=2, gmax=2),
        "T_T2_B16":        _tpl(55, "t2_br16", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_v26_desc(7, 7, 7, imm_mode=3, imm13=2):08X}"}, gmin=2, gmax=2),
        "T_T2_SVC":        {**_tpl(56, "t2_ctrl", "SYS_INTERCEPT", uop_class="UOP_SYSTEM", gmin=2, gmax=2), "is_sys_intercept": True},
        "T_T2_IT_PRED":    _tpl(57, "t2_it", "ALU_PASSB", gmin=2, gmax=2),
        "T_T2_ALU32_SH":   _tpl(58, "t2_alu32", "ALU_XOR", gmin=4, gmax=4),
        "T_T2_ALU32_IMM":  _tpl(59, "t2_alu32", "ALU_ADDW", gmin=4, gmax=4),
        "T_T2_MOVW_MOVT":  _tpl(60, "t2_alu32", "ALU_PASSB", gmin=4, gmax=4),
        "T_T2_POP_W":      _tpl(61, "t2_bitmask32", "MEM_LW", kind="loop_bitmask", uop_class="UOP_LOAD", width="32b", op0_extra={"max_iters": 16}, gmin=4, gmax=4),
        "T_T2_BR32_BL":    _tpl(62, "t2_br32", "BR_JAL", uop_class="UOP_BRANCH", push_arity=1, op0_extra={"aux": 1, "imm32": f"0x{_v26_desc(4, 7, 7, imm_mode=3, imm13=2, fixed_r=15):08X}"}, gmin=4, gmax=4),
        "T_T2_BR32_B":     _tpl(63, "t2_br32", "BR_JAL", uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_v26_desc(7, 7, 7, imm_mode=3, imm13=2):08X}"}, gmin=4, gmax=4),
        # IDs 64..79: 16 DP16 sub-opcodes (dispatched in O(1) via f3 = 0x100 | (64 + op4)!)
        "T_T2_ANDS":       _t2_alu(64, "t2_alu16", "ALU_AND",  _v26_desc(0, 0, 1, 0)),
        "T_T2_EORS":       _t2_alu(65, "t2_alu16", "ALU_XOR",  _v26_desc(0, 0, 1, 0)),
        "T_T2_LSLS_R":     _t2_alu(66, "t2_alu16", "ALU_SLLW", _v26_desc(0, 0, 1, 0)),
        "T_T2_LSRS_R":     _t2_alu(67, "t2_alu16", "ALU_SRLW", _v26_desc(0, 0, 1, 0)),
        "T_T2_ASRS_R":     _t2_alu(68, "t2_alu16", "ALU_SRAW", _v26_desc(0, 0, 1, 0)),
        "T_T2_ADCS":       _t2_alu(69, "t2_alu16", "ALU_ADDW", _v26_desc(0, 0, 1, 0), rd_aux6=True),
        "T_T2_SBCS":       _t2_alu(70, "t2_alu16", "ALU_SUBW", _v26_desc(0, 0, 1, 0), rd_aux6=True),
        "T_T2_RORS_R":     _t2_alu(71, "t2_alu16", "ALU_RORW", _v26_desc(0, 0, 1, 0)),
        "T_T2_TST":        _t2_alu(72, "t2_alu16", "ALU_AND",  _v26_desc(7, 0, 1, 0), push_arity=0),
        "T_T2_RSBS":       _t2_alu(73, "t2_alu16", "ALU_SUBW", _v26_desc(0, 7, 1, 0)),
        "T_T2_CMP_R":      _t2_alu(74, "t2_alu16", "ALU_SUBW", _v26_desc(7, 0, 1, 0), push_arity=0),
        "T_T2_CMN_R":      _t2_alu(75, "t2_alu16", "ALU_ADDW", _v26_desc(7, 0, 1, 0), push_arity=0),
        "T_T2_ORRS":       _t2_alu(76, "t2_alu16", "ALU_OR",   _v26_desc(0, 0, 1, 0)),
        "T_T2_MULS":       {**_tpl(77, "t2_alu16", "MD_MULW", uop_class="UOP_MULDIV", width="32b", push_arity=1, op0_extra={"zext32": True, "imm32": f"0x{_v26_desc(0, 0, 1, 0):08X}"}, gmin=2, gmax=2), "zext32": True},
        "T_T2_BICS":       _t2_alu(78, "t2_alu16", "ALU_ANDN", _v26_desc(0, 0, 1, 0)),
        "T_T2_MVNS":       _t2_alu(79, "t2_alu16", "ALU_XOR",  _v26_desc(0, 1, 7, imm_mode=2, imm13=0x1FFF), use_imm=True),
        # IDs 80..83: 4 EXT16 sub-opcodes (0xB2: SXTH, SXTB, UXTH, UXTB via f3 = 0x100 | (80 + sub2)!)
        "T_T2_SXTH":       _t2_alu(80, "t2_zbb", "ALU_SEXT_H", _v26_desc(0, 1, 7, 0), wr_aux6=False),
        "T_T2_SXTB":       _t2_alu(81, "t2_zbb", "ALU_SEXT_B", _v26_desc(0, 1, 7, 0), wr_aux6=False),
        "T_T2_UXTH":       _t2_alu(82, "t2_zbb", "ALU_ZEXT_H", _v26_desc(0, 1, 7, 0), wr_aux6=False),
        "T_T2_UXTB":       _t2_alu(83, "t2_zbb", "ALU_AND",    _v26_desc(0, 1, 7, imm_mode=2, imm13=0x00FF), use_imm=True, wr_aux6=False),
        # IDs 84..92: Remaining 32-bit Thumb-2 templates (via f3 = 0x100 | tid)
        "T_T2_PUSH_W":     _tpl(84, "t2_bitmask32", "MEM_SW", kind="loop_bitmask", uop_class="UOP_STORE", width="32b", op0_extra={"max_iters": 16}, gmin=4, gmax=4),
        "T_T2_LDRD_W":     _tpl(85, "t2_mem32", "MEM_LDP", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_T2_STRD_W":     _tpl(86, "t2_mem32", "MEM_STP", uop_class="UOP_STORE", width="32b", gmin=4, gmax=4),
        "T_T2_LDR32":      _tpl(87, "t2_mem32", "MEM_LW", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_T2_STR32":      _tpl(88, "t2_mem32", "MEM_SW", uop_class="UOP_STORE", width="32b", gmin=4, gmax=4),
        "T_T2_MUL32":      _tpl(89, "t2_mul32", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_T2_MLA32":      _tpl(90, "t2_mul32", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_T2_UXTB32":     _tpl(91, "t2_zbb32", "ALU_AND", gmin=4, gmax=4),
        "T_T2_ROR32":      _tpl(92, "t2_zbb32", "ALU_RORW", gmin=4, gmax=4),
        # IDs 93..108: 8 x 2-beat [rn, rm] register-offset load/store pairs (Beat 0: tmp5 = (rn + rm) & 0xFFFFFFFF; Beat 1: MEM_* [tmp5])
        "T_T2_STR_R_EA":   _t2_alu(93,  "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_STR_R_M":    _tpl(94,     "t2_mem16", "MEM_SW",  uop_class="UOP_STORE", width="32b", op0_extra={"imm32": f"0x{_v26_desc(7, 5, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STRH_R_EA":  _t2_alu(95,  "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_STRH_R_M":   _tpl(96,     "t2_mem16", "MEM_SH",  uop_class="UOP_STORE", width="16b", op0_extra={"imm32": f"0x{_v26_desc(7, 5, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_STRB_R_EA":  _t2_alu(97,  "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_STRB_R_M":   _tpl(98,     "t2_mem16", "MEM_SB",  uop_class="UOP_STORE", width="8b",  op0_extra={"imm32": f"0x{_v26_desc(7, 5, 0, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRSB_R_EA": _t2_alu(99,  "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_LDRSB_R_M":  _tpl(100,    "t2_mem16", "MEM_LB",  uop_class="UOP_LOAD",  width="8b",  push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDR_R_EA":   _t2_alu(101, "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_LDR_R_M":    _tpl(102,    "t2_mem16", "MEM_LWU", uop_class="UOP_LOAD",  width="32b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRH_R_EA":  _t2_alu(103, "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_LDRH_R_M":   _tpl(104,    "t2_mem16", "MEM_LHU", uop_class="UOP_LOAD",  width="16b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRB_R_EA":  _t2_alu(105, "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_LDRB_R_M":   _tpl(106,    "t2_mem16", "MEM_LBU", uop_class="UOP_LOAD",  width="8b",  push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_LDRSH_R_EA": _t2_alu(107, "t2_mem16", "ALU_ADDW", _v26_desc(5, 1, 2, 0), use_imm=False, wr_aux6=False),
        "T_T2_LDRSH_R_M":  _tpl(108,    "t2_mem16", "MEM_LH",  uop_class="UOP_LOAD",  width="16b", push_arity=1, op0_extra={"imm32": f"0x{_v26_desc(0, 5, 7, 0):08X}"}, gmin=2, gmax=2),
        "T_T2_BX_LR":      _tpl(109,    "t2_br16",  "BR_RET",  uop_class="UOP_BRANCH", push_arity=0, op0_extra={"imm32": f"0x{_v26_desc(7, 1, 7, 0):08X}"}, gmin=2, gmax=2),
    }

    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},

        # 0x00..0x17: LSLS/LSRS/ASRS rd, rm, #imm5 (Note: LSR/ASR imm5==0 -> 32; LSL imm5==0 -> 0)
        {"label": "p_t2_shift16", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 10, "lo": 6, "shift": 0, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x18..0x1B: ADDS/SUBS rd, rn, rm
        {"label": "p_t2_reg3", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 8, "lo": 6, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x010101},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x1C..0x1F: ADDS/SUBS rd, rn, #imm3
        {"label": "p_t2_imm3", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 8, "lo": 6, "shift": 0, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x20..0x3F: MOVS/CMP/ADDS/SUBS rdn, #imm8
        {"label": "p_t2_imm8", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 10, "lo": 8, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 10, "lo": 8, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 7, "lo": 0, "shift": 0, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x40..0x43: 16 DP16 ops -> template ID = 64 + hw0[9:6]
        {"label": "p_t2_dp16", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 9, "lo": 6, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": 0x100 + 64},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_NOP"},

        # 0x44..0x46: HI16 ADD/CMP/MOV rdn4 ({hw0[7], hw0[2:0]}), rm4 (hw0[6:3])
        {"label": "p_t2_hi_alu", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 7, "lo": 7, "shift": 3, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 6, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x47: BX rm4 (hw0[7]==0) vs BLX rm4 (hw0[7]==1); BX LR (rm4==14) emits BR_RET hint
        {"label": "p_t2_bx", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 6, "lo": 3, "shift": 8},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0100},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x0080},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_blx"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x0E00},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_bx_lr"},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_BX16"},
        {"label": "_t2_bx_lr", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": 0x100 + 109},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_NOP"},
        {"label": "_t2_blx", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_BLX16"},

        # 0x48..0x4F (LDR lit), 0x90..0x9F (STR/LDR SP), 0xA0..0xAF (ADR / ADD rd, SP, #imm8*4)
        {"label": "p_t2_rd_imm8x4", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 10, "lo": 8, "shift": 0},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0001},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 7, "lo": 0, "shift": 2, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x50..0x5F: STR/LDR rd, [rn, rm] -> 2-beat chain (93 + 2 * hw0[11:9], chain_extra = 1)
        {"label": "p_t2_mem_reg", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 8, "lo": 6, "shift": 16, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x00010101},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 11, "lo": 9, "shift": 1},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": (1 << 20) | 0x100 | 93},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x60..0x6F: STR/LDR rd, [rn, #imm5*4]
        {"label": "p_t2_mem_imm5x4", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 10, "lo": 6, "shift": 2, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x70..0x7F: STRB/LDRB rd, [rn, #imm5]
        {"label": "p_t2_mem_imm5x1", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 10, "lo": 6, "shift": 0, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0x80..0x8F: STRH/LDRH rd, [rn, #imm5*2]
        {"label": "p_t2_mem_imm5x2", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 10, "lo": 6, "shift": 1, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0xB0: ADD SP, #imm7*4 (hw0[7]==0) vs SUB SP, #imm7*4 (hw0[7]==1)
        {"label": "p_t2_adj_sp", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "SET_FIELD", "dst": 0, "cond_mode": 1, "imm32": 14},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 6, "lo": 0, "shift": 2, "to_field": True},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 0, "imm32": 0x0080},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_sub_sp"},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_ADD_SP"},
        {"label": "_t2_sub_sp", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_SUB_SP"},

        # 0xB1/0xB3/0xB9/0xBB: CBZ/CBNZ rn, #imm
        {"label": "p_t2_cbz", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 3, "hi": 2, "lo": 0, "shift": 0},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 1},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 7, "lo": 3, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 9, "lo": 9, "shift": 6, "or_acc": True, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0xB2: SXTH/SXTB/UXTH/UXTB rd, rm -> template ID = 80 + hw0[7:6]
        {"label": "p_t2_ext16", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 2, "lo": 0, "shift": 0},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 5, "lo": 3, "shift": 8, "or_acc": True},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0101},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 7, "lo": 6, "shift": 0},
        {"op": "SET_FIELD", "dst": 3, "src": 2, "cond_mode": 4, "imm32": 0x100 + 80},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_NOP"},

        # 0xB4/0xB5 (PUSH) & 0xBC/0xBD (POP): f1 = (reglist8 << 1) | (M_or_P << 15)
        {"label": "p_t2_pushpop", "op": "PEEK_LE", "dst": 3, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 7, "lo": 0, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 3, "hi": 8, "lo": 8, "shift": 15, "or_acc": True, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0xC0..0xCF: STMIA / LDMIA rn!, {reglist8} -> f0[13:8] = rn + 1, f1 = reglist8 << 1
        {"label": "p_t2_ldmstm", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 10, "lo": 8, "shift": 8},
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 4, "imm32": 0x0100},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 7, "lo": 0, "shift": 1, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0xBF: IT (lo4 != 0) vs NOP/hint (lo4 == 0)
        {"label": "p_t2_bf", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 7, "lo": 0, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 0, "imm32": 0x0F},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_t2_nop"},
        {"op": "USTATE_SET", "dst": 3, "src": 2, "cond_mode": 0},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_IT_PRED"},
        {"label": "_t2_nop", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_NOP"},

        # 0xD0..0xDD: B<cc> sext(imm8) << 1
        {"label": "p_t2_bcc", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 7, "lo": 0, "shift": 1, "sign_ext": True, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        # 0xE0..0xE7: B sext(imm11) << 1
        {"label": "p_t2_b16", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 1, "src": 1, "hi": 10, "lo": 0, "shift": 1, "sign_ext": True, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_B16"},

        # 0xE9: push.w (hw0[6]==0) vs ldrd (hw0[6]==1 & hw0[4]==1) vs strd (hw0[6]==1 & hw0[4]==0)
        {"label": "p_t2_e9", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x0040},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_t2_push_w"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x0010},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_ldrd_w"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_STRD_W"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},
        {"label": "_t2_push_w", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_PUSH_W"]["id"] | 0x50100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},
        {"label": "_t2_ldrd_w", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_LDRD_W"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},

        # 0xF0..0xF7: hw1[15] (bit 31 of 32b LE {hw1,hw0}) == 1 -> 32b Branch/BL; == 0 -> ALU32/MOVW/MOVT (from acc[0]!)
        {"label": "p_t2_f0_f7", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x80000000},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_br32"},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_t2_br32", "op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 26, "lo": 16, "shift": 1},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 9, "lo": 0, "shift": 12, "or_acc": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 10, "lo": 10, "shift": 22, "sign_ext": True, "or_acc": True},
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x40000000},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_t2_b32_nolink"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_BR32_BL"]["id"] | 0x50100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_BR32_BL"},
        {"label": "_t2_b32_nolink", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_BR32_B"]["id"] | 0x50100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_BR32_B"},

        # 0xF8/0xF9: hw0[4]==1 -> LDR32, hw0[4]==0 -> STR32
        {"label": "p_t2_f8", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x0010},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_ldr32"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_STR32"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},
        {"label": "_t2_ldr32", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_LDR32"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},

        # 0xFA: UXTB.W (hw0[7:4]==5) vs ROR.W
        {"label": "p_t2_fa", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 7, "lo": 4, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 5},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_uxtb32"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_ROR32"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},
        {"label": "_t2_uxtb32", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_UXTB32"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},

        # 0xFB: MUL (hw1[15:12]==0xF) vs MLA (hw1[15:12]!=0xF)
        {"label": "p_t2_fb", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 31, "lo": 28, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0xF},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_mul32"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_MLA32"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},
        {"label": "_t2_mul32", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_T2_MUL32"]["id"] | 0x10100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_T2_NOP"},
    ]

    lut: List[Dict[str, Any]] = []
    for opc in range(0x00, 0x08):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_lsl16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_shift16", "template": "T_T2_LSL_IMM", "category": "t2_alu16"})
    for opc in range(0x08, 0x10):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_lsr16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_shift16", "template": "T_T2_LSR_IMM", "category": "t2_alu16"})
    for opc in range(0x10, 0x18):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_asr16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_shift16", "template": "T_T2_ASR_IMM", "category": "t2_alu16"})
    for opc in (0x18, 0x19):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_add_r3_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_reg3", "template": "T_T2_ADD_REG3", "category": "t2_alu16"})
    for opc in (0x1A, 0x1B):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_sub_r3_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_reg3", "template": "T_T2_SUB_REG3", "category": "t2_alu16"})
    for opc in (0x1C, 0x1D):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_add_i3_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_imm3", "template": "T_T2_ADD_IMM", "category": "t2_alu16"})
    for opc in (0x1E, 0x1F):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_sub_i3_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_imm3", "template": "T_T2_SUB_IMM", "category": "t2_alu16"})
    for opc in range(0x20, 0x28):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_movi16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_imm8", "template": "T_T2_MOV_IMM8", "category": "t2_alu16"})
    for opc in range(0x28, 0x30):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_cmpi16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_imm8", "template": "T_T2_CMP_IMM8", "category": "t2_alu16"})
    for opc in range(0x30, 0x38):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_addi16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_imm8", "template": "T_T2_ADD_IMM", "category": "t2_alu16"})
    for opc in range(0x38, 0x40):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_subi16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_imm8", "template": "T_T2_SUB_IMM", "category": "t2_alu16"})
    for opc in range(0x40, 0x44):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_dp16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_dp16", "template": "T_T2_NOP", "category": "t2_alu16"})
    lut.append({"opcode": "0x44", "name": "t2_hi_add", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_hi_alu", "template": "T_T2_HI_ADD", "category": "t2_alu16"})
    lut.append({"opcode": "0x45", "name": "t2_hi_cmp", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_hi_alu", "template": "T_T2_HI_CMP", "category": "t2_alu16"})
    lut.append({"opcode": "0x46", "name": "t2_hi_mov", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_hi_alu", "template": "T_T2_HI_MOV", "category": "t2_alu16"})
    lut.append({"opcode": "0x47", "name": "t2_bx", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_bx", "template": "T_T2_BX16", "category": "t2_br16"})
    for opc in range(0x48, 0x50):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldr_lit_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_rd_imm8x4", "template": "T_T2_LDR_LIT", "category": "t2_mem16"})
    mem_r_tpls = [
        "T_T2_STR_R", "T_T2_STRH_R", "T_T2_STRB_R", "T_T2_LDRSB_R",
        "T_T2_LDR_R", "T_T2_LDRH_R", "T_T2_LDRB_R", "T_T2_LDRSH_R",
    ]
    for opc in range(0x50, 0x60):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_mem_r_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_reg", "template": mem_r_tpls[(opc - 0x50) >> 1], "category": "t2_mem16"})
    for opc in range(0x60, 0x68):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_str_i5_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_imm5x4", "template": "T_T2_STR_IMM", "category": "t2_mem16"})
    for opc in range(0x68, 0x70):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldr_i5_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_imm5x4", "template": "T_T2_LDR_IMM", "category": "t2_mem16"})
    for opc in range(0x70, 0x78):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_strb_i5_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_imm5x1", "template": "T_T2_STRB_IMM", "category": "t2_mem16"})
    for opc in range(0x78, 0x80):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldrb_i5_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_imm5x1", "template": "T_T2_LDRB_IMM", "category": "t2_mem16"})
    for opc in range(0x80, 0x88):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_strh_i5_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_imm5x2", "template": "T_T2_STRH_IMM", "category": "t2_mem16"})
    for opc in range(0x88, 0x90):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldrh_i5_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_mem_imm5x2", "template": "T_T2_LDRH_IMM", "category": "t2_mem16"})
    for opc in range(0x90, 0x98):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_str_sp_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_rd_imm8x4", "template": "T_T2_SP_REL_ST", "category": "t2_mem16"})
    for opc in range(0x98, 0xA0):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldr_sp_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_rd_imm8x4", "template": "T_T2_SP_REL_LD", "category": "t2_mem16"})
    for opc in range(0xA0, 0xA8):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_adr_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_rd_imm8x4", "template": "T_T2_ADR", "category": "t2_alu16"})
    for opc in range(0xA8, 0xB0):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_add_sp_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_rd_imm8x4", "template": "T_T2_ADD_SP", "category": "t2_alu16"})
    lut.append({"opcode": "0xB0", "name": "t2_adj_sp", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_adj_sp", "template": "T_T2_ADD_SP", "category": "t2_alu16"})
    for opc in (0xB1, 0xB3):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_cbz_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_cbz", "template": "T_T2_CBZ", "category": "t2_br16"})
    for opc in (0xB9, 0xBB):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_cbnz_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_cbz", "template": "T_T2_CBNZ", "category": "t2_br16"})
    lut.append({"opcode": "0xB2", "name": "t2_ext16", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_ext16", "template": "T_T2_NOP", "category": "t2_zbb"})
    lut.append({"opcode": "0xB4", "name": "t2_push_nolr", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_pushpop", "template": "T_T2_PUSH16", "category": "t2_bitmask"})
    lut.append({"opcode": "0xB5", "name": "t2_push", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_pushpop", "template": "T_T2_PUSH16", "category": "t2_bitmask"})
    lut.append({"opcode": "0xBC", "name": "t2_pop_nopc", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_pushpop", "template": "T_T2_POP16", "category": "t2_bitmask"})
    lut.append({"opcode": "0xBD", "name": "t2_pop", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_pushpop", "template": "T_T2_POP16", "category": "t2_bitmask"})
    lut.append({"opcode": "0xBF", "name": "t2_it_nop", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_bf", "template": "T_T2_IT_PRED", "category": "t2_it"})
    for opc in range(0xC0, 0xC8):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_stmia_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_ldmstm", "template": "T_T2_STMIA16", "category": "t2_bitmask"})
    for opc in range(0xC8, 0xD0):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldmia_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_ldmstm", "template": "T_T2_LDMIA16", "category": "t2_bitmask"})
    bcc_names = [
        "T_T2_BCC_EQ", "T_T2_BCC_NE", "T_T2_BCC_CS", "T_T2_BCC_CC",
        "T_T2_BCC_MI", "T_T2_BCC_PL", "T_T2_BCC_VS", "T_T2_BCC_VC",
        "T_T2_BCC_HI", "T_T2_BCC_LS", "T_T2_BCC_GE", "T_T2_BCC_LT",
        "T_T2_BCC_GT", "T_T2_BCC_LE",
    ]
    for idx_cc, opc in enumerate(range(0xD0, 0xDE)):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_bcc_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_bcc", "template": bcc_names[idx_cc], "category": "t2_br16"})
    lut.append({"opcode": "0xDF", "name": "t2_svc", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_SVC", "category": "t2_ctrl"})
    for opc in range(0xE0, 0xE8):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_b16_{opc:02x}", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_b16", "template": "T_T2_B16", "category": "t2_br16"})
    lut.extend([
        {"opcode": "0xE8", "name": "t2_pop_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_POP_W", "category": "t2_bitmask32"},
        {"opcode": "0xE9", "name": "t2_push_ldrd_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_e9", "template": "T_T2_NOP", "category": "t2_bitmask32"},
        {"opcode": "0xEA", "name": "t2_alu32_ea", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_SH", "category": "t2_alu32"},
        {"opcode": "0xEB", "name": "t2_alu32_eb", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_SH", "category": "t2_alu32"},
        {"opcode": "0xF0", "name": "t2_f0_alu_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF1", "name": "t2_f1_alu_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF2", "name": "t2_f2_movw_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_MOVW_MOVT", "category": "t2_alu32"},
        {"opcode": "0xF3", "name": "t2_f3_misc_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF4", "name": "t2_f4_alu_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF5", "name": "t2_f5_cmp_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF6", "name": "t2_f6_movt_or_br", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_MOVW_MOVT", "category": "t2_alu32"},
        {"opcode": "0xF7", "name": "t2_f7_bl_or_alu", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f0_f7", "template": "T_T2_ALU32_IMM", "category": "t2_br32"},
        {"opcode": "0xF8", "name": "t2_ldr_str_f8", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f8", "template": "T_T2_NOP", "category": "t2_mem32"},
        {"opcode": "0xF9", "name": "t2_ldrb_f9", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_f8", "template": "T_T2_NOP", "category": "t2_mem32"},
        {"opcode": "0xFA", "name": "t2_ror_uxtb_fa", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_fa", "template": "T_T2_NOP", "category": "t2_zbb32"},
        {"opcode": "0xFB", "name": "t2_mul_mla_fb", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_t2_fb", "template": "T_T2_NOP", "category": "t2_mul32"},
    ])
    return _base_pack(
        pack_name="thumb2_v1",
        isa_family="armv7_thumb2_v1",
        mode_val="0x12",
        provenance_note="ARMv7-E Thumb-2 16b/32b + ustate_mode=1 IT pred shift + full Thumb-1/BL32 execution + loop_bitmask PUSH/POP/LDM/STM",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 1, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_AUX6_RENAME", "CAP_PARSEVM_PREFIX", "CAP_SYS_INTERCEPT"],
        op_shift=8, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=2, gmax=4,
    )


# =============================================================================
# 4. T08: jvm_se21_v1 (0x13) - Exact acc[0] Template Preservation + wide ustate
# =============================================================================

def build_jvm_pack() -> Dict[str, Any]:
    tpls = {
        "T_JVM_ICONST": _tpl(0, "jvm_stack", "ALU_PASSB", kind="stack_push", width="32b", push_arity=1, reg_direct=False, foldable=True),
        "T_JVM_ILOAD": _tpl(1, "jvm_local", "ALU_PASSB", kind="local_get", width="32b", push_arity=1, reg_direct=False, foldable=True),
        "T_JVM_ISTORE": _tpl(2, "jvm_local", "ALU_PASSB", kind="local_set", width="32b", pop_arity=1, reg_direct=False, foldable=True),
        "T_JVM_IALOAD": _tpl(3, "jvm_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, pop_arity=2, push_arity=1, reg_direct=False),
        "T_JVM_IASTORE": _tpl(4, "jvm_mem", "MEM_SW", kind="linmem_store", uop_class="UOP_STORE", width="32b", bounds_guard=True, pop_arity=3, reg_direct=False),
        "T_JVM_DUP": _tpl(5, "jvm_stack", "ALU_PASSB", kind="stack_push", width="64b", pop_arity=1, push_arity=2, reg_direct=False),
        "T_JVM_IADD": _tpl(6, "jvm_alu", "ALU_ADDW", kind="fold_binop", width="32b", pop_arity=2, push_arity=1, reg_direct=False, foldable=True),
        "T_JVM_ISUB": _tpl(7, "jvm_alu", "ALU_SUBW", kind="fold_binop", width="32b", pop_arity=2, push_arity=1, reg_direct=False, foldable=True),
        "T_JVM_IMUL": _tpl(8, "jvm_alu", "MD_MULW", kind="fold_binop", uop_class="UOP_MULDIV", width="32b", pop_arity=2, push_arity=1, reg_direct=False),
        "T_JVM_ISHIFT": _tpl(9, "jvm_alu", "ALU_SRLW", kind="fold_binop", width="32b", pop_arity=2, push_arity=1, reg_direct=False, foldable=True),
        "T_JVM_IBIT": _tpl(10, "jvm_alu", "ALU_XOR", kind="fold_binop", width="32b", pop_arity=2, push_arity=1, reg_direct=False, foldable=True),
        "T_JVM_IINC": _tpl(11, "jvm_local", "ALU_ADDW", kind="local_set", width="32b", reg_direct=False),
        "T_JVM_IFEQ": _tpl(12, "jvm_br", "BR_EQ", uop_class="UOP_BRANCH", width="32b", pop_arity=1, reg_direct=False),
        "T_JVM_IF_ICMP": _tpl(13, "jvm_br", "BR_NE", uop_class="UOP_BRANCH", width="32b", pop_arity=2, reg_direct=False),
        "T_JVM_GOTO": _tpl(14, "jvm_br", "BR_JAL", uop_class="UOP_BRANCH", width="32b", reg_direct=False),
        "T_JVM_IRETURN": _tpl(15, "jvm_br", "BR_RET", uop_class="UOP_BRANCH", width="32b", pop_arity=1, reg_direct=False),
        "T_JVM_GETFIELD": _tpl(16, "jvm_ic", "MEM_LW", uop_class="UOP_LOAD", width="32b", pop_arity=1, push_arity=1, reg_direct=False,
                               extra_ops=[_shape_guard(shape_off=0, expect_shape="0x11", deopt_id=3)]),
        "T_JVM_ARRAYLEN": _tpl(17, "jvm_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, pop_arity=1, push_arity=1, reg_direct=False),
        "T_JVM_WIDE_PFX": _tpl(18, "jvm_pfx", "BR_NOP", reg_direct=False, gmin=1, gmax=1),
    }

    # Preserve acc[0] (LUT tpl_id) and finish with ACCEPT cond_mode=1 src=0!
    pvm = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},
        {"label": "p_jvm_wide_set", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "p_jvm_idx_u1_u2", "op": "USTATE_CMP", "dst": 3, "mask": "0x01", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_j_w2"},
        {"op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 0, "src": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_j_w2", "op": "PEEK", "dst": 1, "offset": 0, "width": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 0, "src": 1, "cond_mode": 0},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 2}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "p_jvm_iinc", "op": "USTATE_CMP", "dst": 3, "mask": "0x01", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_j_iinc_w"},
        {"op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 0, "src": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 2}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_j_iinc_w", "op": "PEEK", "dst": 1, "offset": 0, "width": 2, "cond_mode": 0},
        {"op": "SET_FIELD", "dst": 0, "src": 1, "cond_mode": 0},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ]

    lut = [
        *[
            {"opcode": f"0x{op:02X}", "name": f"iconst_{op:02x}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ICONST", "category": "jvm_stack"}
            for op in range(0x02, 0x09)
        ],
        {"opcode": "0x10", "name": "bipush", "delegate_tier": "emit", "insn_len": 2, "template": "T_JVM_ICONST", "category": "jvm_stack"},
        {"opcode": "0x11", "name": "sipush", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_ICONST", "category": "jvm_stack"},
        {"opcode": "0x12", "name": "ldc", "delegate_tier": "emit", "insn_len": 2, "template": "T_JVM_ICONST", "category": "jvm_stack"},
        {"opcode": "0x15", "name": "iload", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_jvm_idx_u1_u2", "template": "T_JVM_ILOAD", "category": "jvm_local"},
        {"opcode": "0x19", "name": "aload", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_jvm_idx_u1_u2", "template": "T_JVM_ILOAD", "category": "jvm_local"},
        *[{"opcode": f"0x{op:02X}", "name": f"iload_{op-0x1A}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ILOAD", "category": "jvm_local"} for op in range(0x1A, 0x1E)],
        *[{"opcode": f"0x{op:02X}", "name": f"aload_{op-0x2A}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ILOAD", "category": "jvm_local"} for op in range(0x2A, 0x2E)],
        {"opcode": "0x2E", "name": "iaload", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IALOAD", "category": "jvm_mem"},
        {"opcode": "0x32", "name": "aaload", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IALOAD", "category": "jvm_mem"},
        {"opcode": "0x36", "name": "istore", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_jvm_idx_u1_u2", "template": "T_JVM_ISTORE", "category": "jvm_local"},
        {"opcode": "0x3A", "name": "astore", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_jvm_idx_u1_u2", "template": "T_JVM_ISTORE", "category": "jvm_local"},
        *[{"opcode": f"0x{op:02X}", "name": f"istore_{op-0x3B}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ISTORE", "category": "jvm_local"} for op in range(0x3B, 0x3F)],
        *[{"opcode": f"0x{op:02X}", "name": f"astore_{op-0x4B}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ISTORE", "category": "jvm_local"} for op in range(0x4B, 0x4F)],
        {"opcode": "0x4F", "name": "iastore", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IASTORE", "category": "jvm_mem"},
        {"opcode": "0x59", "name": "dup", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_DUP", "category": "jvm_stack"},
        {"opcode": "0x60", "name": "iadd", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IADD", "category": "jvm_alu"},
        {"opcode": "0x64", "name": "isub", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ISUB", "category": "jvm_alu"},
        {"opcode": "0x68", "name": "imul", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IMUL", "category": "jvm_alu"},
        {"opcode": "0x78", "name": "ishl", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ISHIFT", "category": "jvm_alu"},
        {"opcode": "0x7A", "name": "ishr", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ISHIFT", "category": "jvm_alu"},
        {"opcode": "0x7C", "name": "iushr", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ISHIFT", "category": "jvm_alu"},
        {"opcode": "0x7E", "name": "iand", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IBIT", "category": "jvm_alu"},
        {"opcode": "0x80", "name": "ior", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IBIT", "category": "jvm_alu"},
        {"opcode": "0x82", "name": "ixor", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IBIT", "category": "jvm_alu"},
        {"opcode": "0x84", "name": "iinc", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_jvm_iinc", "template": "T_JVM_IINC", "category": "jvm_local"},
        {"opcode": "0x99", "name": "ifeq", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_IFEQ", "category": "jvm_br"},
        {"opcode": "0x9F", "name": "if_icmpeq", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_IF_ICMP", "category": "jvm_br"},
        {"opcode": "0xA1", "name": "if_icmplt", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_IF_ICMP", "category": "jvm_br"},
        {"opcode": "0xA2", "name": "if_icmpge", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_IF_ICMP", "category": "jvm_br"},
        {"opcode": "0xA7", "name": "goto", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_GOTO", "category": "jvm_br"},
        {"opcode": "0xAC", "name": "ireturn", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_IRETURN", "category": "jvm_br"},
        {"opcode": "0xB4", "name": "getfield", "delegate_tier": "emit", "insn_len": 3, "template": "T_JVM_GETFIELD", "category": "jvm_ic"},
        {"opcode": "0xBE", "name": "arraylength", "delegate_tier": "emit", "insn_len": 1, "template": "T_JVM_ARRAYLEN", "category": "jvm_mem"},
        {"opcode": "0xC4", "name": "wide", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_jvm_wide_set", "template": "T_JVM_WIDE_PFX", "category": "jvm_pfx"},
    ]
    return _base_pack(
        pack_name="jvm_se21_v1",
        isa_family="jvm_se21_bytecode_v1",
        mode_val="0x13",
        provenance_note="Java SE 21 classfile bytecode (be_extract=True, endian_be=False byte-sequential fetch, Stack-RAT, wide ustate, getfield shape_ic_guard, 0 primitive tag guards)",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": True, "ustate_mode": 3, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_STACK_RAT", "CAP_LINMEM_GUARD", "CAP_PARSEVM_PREFIX"],
        stack_rat={"enabled": True, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": True},
        linmem_guard={"enabled": True, "addr_bits": 32, "guard_width_bits": 66, "page_bytes": 4096},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=1, gmax=5,
    )


# =============================================================================
# 5. T09: dalvik_dex_v1 (0x14) - Strict Unmapped-Opcode REJECT + VReg-Window
# =============================================================================

def build_dalvik_pack() -> Dict[str, Any]:
    tpls = {
        "T_DEX_NOP": _tpl(0, "dex_ctrl", "BR_NOP", gmin=2, gmax=2),
        "T_DEX_MOVE": _tpl(1, "dex_vreg", "ALU_PASSB", gmin=2, gmax=4),
        "T_DEX_MOVE16": _tpl(2, "dex_vreg_spill", "ALU_PASSB", gmin=4, gmax=4),
        "T_DEX_RETURN": _tpl(3, "dex_br", "BR_RET", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_DEX_CONST4": _tpl(4, "dex_const", "ALU_PASSB", gmin=2, gmax=2),
        "T_DEX_CONST16": _tpl(5, "dex_const", "ALU_PASSB", gmin=4, gmax=4),
        "T_DEX_CONST32": _tpl(6, "dex_const", "ALU_PASSB", gmin=6, gmax=6),
        "T_DEX_ARRLEN": _tpl(7, "dex_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, gmin=2, gmax=2),
        "T_DEX_GOTO16": _tpl(8, "dex_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_DEX_IF_CMP": _tpl(9, "dex_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_DEX_AGET": _tpl(10, "dex_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, gmin=4, gmax=4),
        "T_DEX_APUT": _tpl(11, "dex_mem", "MEM_SW", kind="linmem_store", uop_class="UOP_STORE", width="32b", bounds_guard=True, gmin=4, gmax=4),
        "T_DEX_IGET": _tpl(12, "dex_ic", "MEM_LW", uop_class="UOP_LOAD", width="32b", extra_ops=[_shape_guard(shape_off=0, expect_shape="0x22", deopt_id=4)], gmin=4, gmax=4),
        "T_DEX_ALU_3R": _tpl(13, "dex_alu", "ALU_ADDW", gmin=4, gmax=4),
        "T_DEX_ALU_2ADDR": _tpl(14, "dex_alu", "ALU_XOR", gmin=2, gmax=2),
        "T_DEX_MUL_LIT8": _tpl(15, "dex_alu", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_DEX_ALU_LIT8": _tpl(16, "dex_alu", "ALU_ADDW", gmin=4, gmax=4),
    }
    pvm = [{"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1}]
    lut = [
        {"opcode": "0x00", "name": "nop", "delegate_tier": "emit", "insn_len": 2, "template": "T_DEX_NOP", "category": "dex_ctrl"},
        {"opcode": "0x01", "name": "move", "delegate_tier": "emit", "insn_len": 2, "template": "T_DEX_MOVE", "category": "dex_vreg"},
        {"opcode": "0x02", "name": "move/from16", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_MOVE16", "category": "dex_vreg_spill"},
        {"opcode": "0x0F", "name": "return", "delegate_tier": "emit", "insn_len": 2, "template": "T_DEX_RETURN", "category": "dex_br"},
        {"opcode": "0x12", "name": "const/4", "delegate_tier": "emit", "insn_len": 2, "template": "T_DEX_CONST4", "category": "dex_const"},
        {"opcode": "0x13", "name": "const/16", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_CONST16", "category": "dex_const"},
        {"opcode": "0x14", "name": "const", "delegate_tier": "emit", "insn_len": 6, "template": "T_DEX_CONST32", "category": "dex_const"},
        {"opcode": "0x21", "name": "array-length", "delegate_tier": "emit", "insn_len": 2, "template": "T_DEX_ARRLEN", "category": "dex_mem"},
        {"opcode": "0x29", "name": "goto/16", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_GOTO16", "category": "dex_br"},
        *[{"opcode": f"0x{op:02X}", "name": f"if_cmp_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_IF_CMP", "category": "dex_br"} for op in range(0x32, 0x3E)],
        {"opcode": "0x44", "name": "aget", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_AGET", "category": "dex_mem"},
        {"opcode": "0x4B", "name": "aput", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_APUT", "category": "dex_mem"},
        {"opcode": "0x52", "name": "iget", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_IGET", "category": "dex_ic"},
        *[{"opcode": f"0x{op:02X}", "name": f"alu3r_{op:02x}", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_ALU_3R", "category": "dex_alu"} for op in range(0x90, 0x9B)],
        *[{"opcode": f"0x{op:02X}", "name": f"alu2r_{op:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_DEX_ALU_2ADDR", "category": "dex_alu"} for op in range(0xB0, 0xBB)],
        {"opcode": "0xD8", "name": "add-int/lit8", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_ALU_LIT8", "category": "dex_alu"},
        {"opcode": "0xDA", "name": "mul-int/lit8", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_MUL_LIT8", "category": "dex_alu"},
        {"opcode": "0xDD", "name": "and-int/lit8", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_ALU_LIT8", "category": "dex_alu"},
        {"opcode": "0xDF", "name": "xor-int/lit8", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_ALU_LIT8", "category": "dex_alu"},
        {"opcode": "0xE0", "name": "shl-int/lit8", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_ALU_LIT8", "category": "dex_alu"},
        {"opcode": "0xE2", "name": "ushr-int/lit8", "delegate_tier": "emit", "insn_len": 4, "template": "T_DEX_ALU_LIT8", "category": "dex_alu"},
    ]
    return _base_pack(
        pack_name="dalvik_dex_v1",
        isa_family="dalvik_dex_v035",
        mode_val="0x14",
        provenance_note="Android Dalvik/ART .dex v035 16b-unit LE, VReg-Window (v0..v15 PRF + v16+ Tile-L0 spill), iget shape_ic_guard, 0 primitive tag guards",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 0, "vreg_win": True, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_LINMEM_GUARD"],
        linmem_guard={"enabled": True, "addr_bits": 32, "guard_width_bits": 66, "page_bytes": 4096},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=2, gmax=6,
    )


# =============================================================================
# 6. T10: python_pep659_v1 (0x15) - Authentic 2-Chunk 20B LOAD_ATTR_INSTANCE_VALUE
# =============================================================================

def build_python_pep659_pack() -> Dict[str, Any]:
    smi_guard = _tag_guard(mask_imm="0x7", expect_imm="0x1", deopt_id=1)
    tpls = {
        "T_PY_CACHE": _tpl(0, "py_cache", "BR_NOP", reg_direct=False, foldable=True, gmin=2, gmax=2),
        "T_PY_RESUME": _tpl(1, "py_ctrl", "BR_NOP", reg_direct=False, gmin=2, gmax=2),
        "T_PY_LOAD_FAST": _tpl(2, "py_local", "ALU_PASSB", kind="local_get", push_arity=1, reg_direct=False, foldable=True, gmin=2, gmax=2),
        "T_PY_LOAD_FAST_2X": _tpl(3, "py_local", "ALU_PASSB", kind="local_get", push_arity=2, reg_direct=False, extra_ops=[{"kind": "local_get", "uop_class": "UOP_ALU", "rva23_op": "ALU_PASSB", "width": "64b"}], gmin=2, gmax=2),
        "T_PY_STORE_FAST": _tpl(4, "py_local", "ALU_PASSB", kind="local_set", pop_arity=1, reg_direct=False, foldable=True, gmin=2, gmax=2),
        "T_PY_LOAD_CONST": _tpl(5, "py_const", "ALU_PASSB", kind="stack_push", push_arity=1, reg_direct=False, foldable=True, gmin=2, gmax=2),
        "T_PY_UNARY_NEG": _tpl(6, "py_alu", "ALU_SUB", kind="fold_unop", pop_arity=1, push_arity=1, reg_direct=False, extra_ops=[smi_guard], gmin=2, gmax=2),
        "T_PY_BINOP_INT": _tpl(7, "py_pep659", "ALU_ADD", kind="fold_binop", pop_arity=2, push_arity=1, reg_direct=False, extra_ops=[smi_guard], gmin=12, gmax=12),
        "T_PY_BINOP_MUL_INT": _tpl(8, "py_pep659", "MD_MUL", kind="fold_binop", uop_class="UOP_MULDIV", pop_arity=2, push_arity=1, reg_direct=False, extra_ops=[smi_guard], gmin=12, gmax=12),
        "T_PY_BINOP_EXTEND": _tpl(9, "py_pep659", "ALU_XOR", kind="fold_binop", pop_arity=2, push_arity=1, reg_direct=False, extra_ops=[smi_guard], gmin=12, gmax=12),
        "T_PY_LOAD_GLOBAL_BI": _tpl(10, "py_ic", "ALU_PASSB", push_arity=1, reg_direct=False, extra_ops=[_shape_guard(shape_off=8, expect_shape="0x101", deopt_id=2)], gmin=10, gmax=10),
        "T_PY_CALL_BI_CLASS": _tpl(11, "py_ic", "ALU_PASSB", reg_direct=False, extra_ops=[_shape_guard(shape_off=8, expect_shape="0x102", deopt_id=3)], gmin=8, gmax=8),
        "T_PY_FOR_ITER_RANGE": _tpl(12, "py_br", "BR_NE", uop_class="UOP_BRANCH", reg_direct=False, gmin=4, gmax=4),
        "T_PY_JUMP_BWD": _tpl(13, "py_br", "BR_JAL", uop_class="UOP_BRANCH", reg_direct=False, gmin=4, gmax=4),
        "T_PY_END_FOR": _tpl(14, "py_ctrl", "BR_NOP", reg_direct=False, pop_arity=1, gmin=2, gmax=2),
        "T_PY_GET_ITER": _tpl(15, "py_iter", "ALU_PASSB", reg_direct=False, gmin=2, gmax=2),
        "T_PY_LOAD_ATTR_INST": _tpl(16, "py_ic", "MEM_LD", uop_class="UOP_LOAD", pop_arity=1, push_arity=1, reg_direct=False,
                                     extra_ops=[_shape_guard(shape_off=16, expect_shape="0x103", deopt_id=4)], gmin=20, gmax=20),
        "T_PY_RETURN": _tpl(17, "py_br", "BR_RET", uop_class="UOP_BRANCH", pop_arity=1, reg_direct=False, gmin=2, gmax=2),
    }
    # CPython 3.14 LOAD_ATTR_INSTANCE_VALUE (0xB4) is 20 bytes (2B op + 9x2B inline CACHE):
    # Authentic 2-chunk 16B streaming: LUT enters w/ ptr=2; CONSUME 14 -> ptr=16; CONSUME 4 -> slide 16B + ptr=4 -> ACCEPT(20B)!
    pvm = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},
        {"label": "p_py_20b", "op": "CONSUME", "aux_imm8": 14},
        {"op": "CONSUME", "aux_imm8": 4},
        {"op": "SET_LEN", "cond_mode": 1},
        {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ]
    lut = [
        {"opcode": "0x00", "name": "CACHE", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_CACHE", "category": "py_cache"},
        {"opcode": "0x09", "name": "END_FOR", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_END_FOR", "category": "py_ctrl"},
        {"opcode": "0x10", "name": "GET_ITER", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_GET_ITER", "category": "py_iter"},
        {"opcode": "0x1E", "name": "POP_ITER", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_END_FOR", "category": "py_ctrl"},
        {"opcode": "0x23", "name": "RETURN_VALUE", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_RETURN", "category": "py_br"},
        {"opcode": "0x29", "name": "UNARY_NEGATIVE", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_UNARY_NEG", "category": "py_alu"},
        {"opcode": "0x2C", "name": "BINARY_OP", "delegate_tier": "emit", "insn_len": 12, "template": "T_PY_BINOP_INT", "category": "py_pep659"},
        {"opcode": "0x56", "name": "LOAD_FAST_BORROW", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_LOAD_FAST", "category": "py_local"},
        {"opcode": "0x57", "name": "LOAD_FAST_BORROW_2X", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_LOAD_FAST_2X", "category": "py_local"},
        {"opcode": "0x5E", "name": "LOAD_SMALL_INT", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_LOAD_CONST", "category": "py_const"},
        {"opcode": "0x70", "name": "STORE_FAST", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_STORE_FAST", "category": "py_local"},
        {"opcode": "0x82", "name": "BINARY_OP_ADD_INT", "delegate_tier": "emit", "insn_len": 12, "template": "T_PY_BINOP_INT", "category": "py_pep659"},
        {"opcode": "0x84", "name": "BINARY_OP_EXTEND", "delegate_tier": "emit", "insn_len": 12, "template": "T_PY_BINOP_EXTEND", "category": "py_pep659"},
        {"opcode": "0x86", "name": "BINARY_OP_MULTIPLY_INT", "delegate_tier": "emit", "insn_len": 12, "template": "T_PY_BINOP_MUL_INT", "category": "py_pep659"},
        {"opcode": "0x8E", "name": "BINARY_OP_SUBTRACT_INT", "delegate_tier": "emit", "insn_len": 12, "template": "T_PY_BINOP_INT", "category": "py_pep659"},
        {"opcode": "0x92", "name": "CALL_BUILTIN_CLASS", "delegate_tier": "emit", "insn_len": 8, "template": "T_PY_CALL_BI_CLASS", "category": "py_ic"},
        {"opcode": "0xAC", "name": "FOR_ITER_LIST", "delegate_tier": "emit", "insn_len": 4, "template": "T_PY_FOR_ITER_RANGE", "category": "py_br"},
        {"opcode": "0xAD", "name": "FOR_ITER_RANGE", "delegate_tier": "emit", "insn_len": 4, "template": "T_PY_FOR_ITER_RANGE", "category": "py_br"},
        {"opcode": "0xB0", "name": "JUMP_BACKWARD_NO_JIT", "delegate_tier": "emit", "insn_len": 4, "template": "T_PY_JUMP_BWD", "category": "py_br"},
        {"opcode": "0xB4", "name": "LOAD_ATTR_INSTANCE_VALUE", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_py_20b", "template": "T_PY_LOAD_ATTR_INST", "category": "py_ic"},
        {"opcode": "0xBF", "name": "LOAD_CONST_MORTAL", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_LOAD_CONST", "category": "py_const"},
        {"opcode": "0xC0", "name": "LOAD_GLOBAL_BUILTIN", "delegate_tier": "emit", "insn_len": 10, "template": "T_PY_LOAD_GLOBAL_BI", "category": "py_ic"},
        {"opcode": "0xC4", "name": "RESUME_CHECK", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_RESUME", "category": "py_ctrl"},
    ]
    return _base_pack(
        pack_name="python_pep659_v1",
        isa_family="cpython_314_pep659_v1",
        mode_val="0x15",
        provenance_note="CPython 3.14 PEP 659 quickened bytecode + Stack-RAT + 2-chunk 20B LOAD_ATTR_INSTANCE_VALUE + tag/shape IC guards",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 0, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_STACK_RAT", "CAP_PMLEN16"],
        stack_rat={"enabled": True, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": True},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=2, gmax=16,
    )


# =============================================================================
# 7. T11: lua54_v1 (0x16) - Exact acc[0] Preservation + GETTABLE + 64-Iter Loop
# =============================================================================

def build_lua54_pack() -> Dict[str, Any]:
    int_tag = _tag_guard(mask_imm="0xFFFF", expect_imm="0xFFF8", deopt_id=1)
    tpls = {
        "T_LUA_MOVE": _tpl(0, "lua_vreg", "ALU_PASSB", gmin=4, gmax=4),
        "T_LUA_LOADI": _tpl(1, "lua_const", "ALU_PASSB", gmin=4, gmax=4),
        "T_LUA_LOADK": _tpl(2, "lua_const", "MEM_LD", uop_class="UOP_LOAD", gmin=4, gmax=4),
        "T_LUA_GETFIELD": _tpl(3, "lua_ic", "MEM_LD", uop_class="UOP_LOAD", extra_ops=[_shape_guard(shape_off=8, expect_shape="0x201", deopt_id=2)], gmin=4, gmax=4),
        "T_LUA_ALU_INT": _tpl(4, "lua_alu", "ALU_ADD", extra_ops=[int_tag], gmin=4, gmax=4),
        "T_LUA_MUL_INT": _tpl(5, "lua_alu", "MD_MUL", uop_class="UOP_MULDIV", extra_ops=[int_tag], gmin=4, gmax=4),
        "T_LUA_MMBIN": _tpl(6, "lua_ctrl", "BR_NOP", foldable=True, gmin=4, gmax=4),
        "T_LUA_JMP": _tpl(7, "lua_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LUA_CMP_SKIP": _tpl(8, "lua_br", "BR_NE", uop_class="UOP_BRANCH", extra_ops=[int_tag], gmin=4, gmax=4),
        "T_LUA_FORPREP": _tpl(9, "lua_loop", "ALU_SUB", extra_ops=[int_tag], gmin=4, gmax=4),
        "T_LUA_FORLOOP": _tpl(10, "lua_loop", "ALU_ADD", extra_ops=[int_tag], gmin=4, gmax=4),
        "T_LUA_RETURN1": _tpl(11, "lua_br", "BR_RET", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LUA_GETTABLE": _tpl(12, "lua_ic", "MEM_LD", uop_class="UOP_LOAD", extra_ops=[_shape_guard(shape_off=8, expect_shape="0x202", deopt_id=3)], gmin=4, gmax=4),
    }
    # Preserve acc[0] (LUT tpl_id); extract iABC fields A/B/C into fields[0..2] via acc[1..3]!
    pvm = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},
        {"label": "p_lua_iabc", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 7, "width": 8, "cond_mode": 0},   # A
        {"op": "SET_FIELD", "dst": 0, "src": 2, "cond_mode": 0},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 16, "width": 8, "cond_mode": 0},  # B
        {"op": "SET_FIELD", "dst": 1, "src": 2, "cond_mode": 0},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 24, "width": 8, "cond_mode": 0},  # C
        {"op": "SET_FIELD", "dst": 2, "src": 2, "cond_mode": 0},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ]
    lut = [
        {"opcode": "0x00", "name": "MOVE", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_MOVE", "category": "lua_vreg"},
        {"opcode": "0x01", "name": "LOADI", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_LOADI", "category": "lua_const"},
        {"opcode": "0x03", "name": "LOADK", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_LOADK", "category": "lua_const"},
        {"opcode": "0x0C", "name": "GETTABLE", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_lua_iabc", "template": "T_LUA_GETTABLE", "category": "lua_ic"},
        {"opcode": "0x0E", "name": "GETFIELD", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_lua_iabc", "template": "T_LUA_GETFIELD", "category": "lua_ic"},
        {"opcode": "0x15", "name": "ADDI", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x20", "name": "SHRI", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x21", "name": "SHLI", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x22", "name": "ADD", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x23", "name": "SUB", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x24", "name": "MUL", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_MUL_INT", "category": "lua_alu"},
        {"opcode": "0x29", "name": "BAND", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x2A", "name": "BOR", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x2B", "name": "BXOR", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_lua_iabc", "template": "T_LUA_ALU_INT", "category": "lua_alu"},
        {"opcode": "0x2E", "name": "MMBIN", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_MMBIN", "category": "lua_ctrl"},
        {"opcode": "0x2F", "name": "MMBINI", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_MMBIN", "category": "lua_ctrl"},
        {"opcode": "0x38", "name": "JMP", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_JMP", "category": "lua_br"},
        {"opcode": "0x39", "name": "EQ", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_CMP_SKIP", "category": "lua_br"},
        {"opcode": "0x3A", "name": "LT", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_CMP_SKIP", "category": "lua_br"},
        {"opcode": "0x3B", "name": "LE", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_CMP_SKIP", "category": "lua_br"},
        {"opcode": "0x48", "name": "RETURN1", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_RETURN1", "category": "lua_br"},
        {"opcode": "0x49", "name": "FORLOOP", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_FORLOOP", "category": "lua_loop"},
        {"opcode": "0x4A", "name": "FORPREP", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_FORPREP", "category": "lua_loop"},
    ]
    return _base_pack(
        pack_name="lua54_v1",
        isa_family="lua54_bytecode_v1",
        mode_val="0x16",
        provenance_note="Lua 5.4 32-bit iABC/iABx/isJ bytecode + VReg-Window + NaN-box tag_guard_eq + GETTABLE/GETFIELD shape_ic_guard",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 3, "vreg_win": True, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_PMLEN16"],
        op_shift=0, op_mask=0x7F, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=4,
    )


# =============================================================================
# 8. T12: js_v8_v1 (0x17) - Full 1/2/3-Op Wide/ExtraWide Scaling + Exact acc[0]
# =============================================================================

def build_js_v8_pack() -> Dict[str, Any]:
    smi_guard = _tag_guard(mask_imm="0x1", expect_imm="0x0", deopt_id=1)  # V8 Smi bit0 == 0
    map_guard = _shape_guard(shape_off=0, expect_shape="0x301", deopt_id=2)
    tpls = {
        "T_JS_WIDE_PFX": _tpl(0, "js_pfx", "BR_NOP", gmin=1, gmax=1),
        "T_JS_LDAR": _tpl(1, "js_acc", "ALU_PASSB", gmin=1, gmax=5),
        "T_JS_STAR": _tpl(2, "js_acc", "ALU_PASSB", gmin=1, gmax=3),
        "T_JS_LDAZERO": _tpl(3, "js_const", "ALU_ZERO", gmin=1, gmax=1),
        "T_JS_LDASMI": _tpl(4, "js_const", "ALU_PASSB", gmin=2, gmax=5),
        "T_JS_LDACONST": _tpl(5, "js_const", "MEM_LD", uop_class="UOP_LOAD", gmin=2, gmax=5),
        "T_JS_GETNAMEDPROP": _tpl(6, "js_ic", "MEM_LD", uop_class="UOP_LOAD", extra_ops=[map_guard], gmin=4, gmax=13),
        "T_JS_GETKEYEDPROP": _tpl(7, "js_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, gmin=3, gmax=9),
        "T_JS_ADD_SUB": _tpl(8, "js_alu", "ALU_ADD", extra_ops=[smi_guard], gmin=3, gmax=9),
        "T_JS_MUL": _tpl(9, "js_alu", "MD_MUL", uop_class="UOP_MULDIV", extra_ops=[smi_guard], gmin=3, gmax=9),
        "T_JS_BIT_SMI": _tpl(10, "js_alu", "ALU_AND", extra_ops=[smi_guard], gmin=3, gmax=9),
        "T_JS_INC": _tpl(11, "js_alu", "ALU_ADD", extra_ops=[smi_guard], gmin=2, gmax=5),
        "T_JS_TEST_LT": _tpl(12, "js_br", "ALU_SLT", extra_ops=[smi_guard], gmin=4, gmax=13),
        "T_JS_JUMP_LOOP": _tpl(13, "js_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=13),
        "T_JS_JUMP": _tpl(14, "js_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=2, gmax=5),
        "T_JS_JUMP_IF": _tpl(15, "js_br", "BR_EQ", uop_class="UOP_BRANCH", gmin=2, gmax=5),
        "T_JS_RETURN": _tpl(16, "js_br", "BR_RET", uop_class="UOP_BRANCH", gmin=1, gmax=1),
    }

    def _scale_prog(lbl: str, n1: int, n2: int, n4: int) -> List[Dict[str, Any]]:
        return [
            {"label": lbl, "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
            {"op": "BRANCH_FWD", "cond_mode": 1, "target": f"_{lbl}_w"},
            {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x02"},
            {"op": "BRANCH_FWD", "cond_mode": 1, "target": f"_{lbl}_xw"},
            {"op": "CONSUME", "aux_imm8": n1}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
            {"label": f"_{lbl}_w", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
            {"op": "CONSUME", "aux_imm8": n2}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
            {"label": f"_{lbl}_xw", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
            {"op": "CONSUME", "aux_imm8": n4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        ]

    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},
        {"label": "p_js_wide", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "p_js_xwide", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 2},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ]
    pvm.extend(_scale_prog("p_js_1op_scale", 1, 2, 4))
    pvm.extend(_scale_prog("p_js_2op_scale", 2, 4, 8))
    pvm.extend(_scale_prog("p_js_3op_scale", 3, 6, 12))

    lut = [
        {"opcode": "0x00", "name": "Wide", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_wide", "template": "T_JS_WIDE_PFX", "category": "js_pfx"},
        {"opcode": "0x01", "name": "ExtraWide", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_xwide", "template": "T_JS_WIDE_PFX", "category": "js_pfx"},
        {"opcode": "0x0B", "name": "Ldar", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_LDAR", "category": "js_acc"},
        {"opcode": "0x0C", "name": "LdaZero", "delegate_tier": "emit", "insn_len": 1, "template": "T_JS_LDAZERO", "category": "js_const"},
        {"opcode": "0x0D", "name": "LdaSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_LDASMI", "category": "js_const"},
        {"opcode": "0x13", "name": "LdaConstant", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_LDACONST", "category": "js_const"},
        {"opcode": "0x33", "name": "GetNamedProperty", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_3op_scale", "template": "T_JS_GETNAMEDPROP", "category": "js_ic"},
        {"opcode": "0x35", "name": "GetKeyedProperty", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_GETKEYEDPROP", "category": "js_mem"},
        {"opcode": "0x40", "name": "Add", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_ADD_SUB", "category": "js_alu"},
        {"opcode": "0x41", "name": "Sub", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_ADD_SUB", "category": "js_alu"},
        {"opcode": "0x42", "name": "Mul", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_MUL", "category": "js_alu"},
        {"opcode": "0x47", "name": "BitwiseXor", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x4D", "name": "AddSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_ADD_SUB", "category": "js_alu"},
        {"opcode": "0x4F", "name": "MulSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_MUL", "category": "js_alu"},
        {"opcode": "0x53", "name": "BitwiseOrSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x55", "name": "BitwiseAndSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x58", "name": "ShiftRightLogicalSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x59", "name": "Inc", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_INC", "category": "js_alu"},
        {"opcode": "0x77", "name": "TestLessThan", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_3op_scale", "template": "T_JS_TEST_LT", "category": "js_br"},
        {"opcode": "0x95", "name": "JumpLoop", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_3op_scale", "template": "T_JS_JUMP_LOOP", "category": "js_br"},
        {"opcode": "0x96", "name": "Jump", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_JUMP", "category": "js_br"},
        {"opcode": "0xA4", "name": "JumpIfToBooleanFalse", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_JUMP_IF", "category": "js_br"},
        {"opcode": "0xA6", "name": "JumpIfFalse", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_1op_scale", "template": "T_JS_JUMP_IF", "category": "js_br"},
        {"opcode": "0xB7", "name": "Return", "delegate_tier": "emit", "insn_len": 1, "template": "T_JS_RETURN", "category": "js_br"},
        *[{"opcode": f"0x{op:02X}", "name": f"Star{0xD2-op}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JS_STAR", "category": "js_acc"} for op in range(0xC3, 0xD3)],
    ]
    return _base_pack(
        pack_name="js_v8_v1",
        isa_family="v8_ignition_bytecode_v1",
        mode_val="0x17",
        provenance_note="Node V8 Ignition bytecode + VReg-Window + Temp_Acc + full 1/2/3-op Wide/ExtraWide ustate_mode=3 + Smi/Map* guards",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 3, "vreg_win": True, "vreg_acc": True, "vec_vlen256": False},
        hw_caps_req=["CAP_LINMEM_GUARD", "CAP_PARSEVM_PREFIX", "CAP_PMLEN16"],
        linmem_guard={"enabled": True, "addr_bits": 32, "guard_width_bits": 66, "page_bytes": 4096},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=1, gmax=13,
    )


# =============================================================================
# 9. T13: spirv_ml_v1 (0x18) - Authentic 16B Multi-Chunk SPIR-V + Single-Op TOSA
# =============================================================================

def build_spirv_ml_pack() -> Dict[str, Any]:
    tpls = {
        "T_SPV_HDR": _tpl(0, "spv_hdr", "BR_NOP", gmin=20, gmax=20),
        "T_SPV_META": _tpl(1, "spv_meta", "BR_NOP", gmin=4, gmax=20),
        "T_SPV_FN": _tpl(2, "spv_cfg", "BR_NOP", gmin=4, gmax=20),
        "T_SPV_LABEL": _tpl(3, "spv_cfg", "BR_NOP", gmin=8, gmax=8),
        "T_SPV_FADD": _tpl(4, "spv_fp", "RVV_VFADD_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=20),
        "T_SPV_FMUL": _tpl(5, "spv_fp", "RVV_VFMUL_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=20),
        "T_SPV_FDOT": _tpl(6, "spv_fp", "RVV_VFMACC_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=20),
        "T_SPV_FCMP": _tpl(7, "spv_fp", "RVV_VMSLT_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=20),
        "T_SPV_MERGE_BR": _tpl(8, "spv_simt", "BR_AUX6_CC", uop_class="UOP_BRANCH", gmin=8, gmax=16),
        "T_SPV_PHI": _tpl(9, "spv_simt", "RVV_VMERGE_VVM", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=28),
        "T_SPV_RET": _tpl(10, "spv_cfg", "BR_RET", uop_class="UOP_BRANCH", gmin=4, gmax=8),
        # Single clean loop_tile_mac op per TOSA descriptor (zero duplicate ops!)
        "T_TOSA_GEMM_INT8_32X": _tpl(11, "tosa_vlen256", "RVV_VMUL_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_i8", op0_extra={"tile_iters": 16}, gmin=8, gmax=8),
        "T_TOSA_CONV2D_INT8_32X": _tpl(12, "tosa_vlen256", "RVV_VMUL_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_i8", op0_extra={"tile_iters": 8}, gmin=8, gmax=8),
        "T_TOSA_GEMM_BF16_16X": _tpl(13, "tosa_vlen256", "RVV_VFMACC_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_f32", op0_extra={"tile_iters": 16}, gmin=8, gmax=8),
        "T_TOSA_CONV2D_BF16_16X": _tpl(14, "tosa_vlen256", "RVV_VFMACC_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_f32", op0_extra={"tile_iters": 8}, gmin=8, gmax=8),
        "T_TOSA_TILE_LOAD": _tpl(15, "tosa_mem", "RVV_VLE8", uop_class="UOP_VEC", width="v128_i8", gmin=8, gmax=8),
        "T_TOSA_TILE_STORE": _tpl(16, "tosa_mem", "RVV_VSE32", uop_class="UOP_VEC", width="v128_i32", gmin=8, gmax=8),
        "T_TOSA_TILE_RET": _tpl(17, "tosa_ctrl", "BR_RET", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=8, gmax=8),
    }

    # Authentic 16B multi-chunk streaming + exact acc[0] template preservation!
    # LUT enters with ptr=4, acc[0]=lut_tpl_id.
    # For 20B (wc=5 / header): CONSUME 12 (ptr=16), CONSUME 4 (slides 16B -> stream=16, ptr=4), ACCEPT(cm=1,src=0)!
    # For 28B (wc=7 OpPhi): CONSUME 12 (ptr=16), CONSUME 12 (slides 16B -> stream=16, ptr=12), ACCEPT(cm=1,src=0)!
    pvm = [
        {"label": "p_root_reject", "op": "REJECT", "aux_imm8": 1},
        {"label": "p_spv_hdr", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x07230203},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_spv_bad"},
        {"op": "CONSUME", "aux_imm8": 12},
        {"op": "CONSUME", "aux_imm8": 4},
        {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_spv_bad", "op": "REJECT", "aux_imm8": 1},

        {"label": "p_spv_by_wc", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 16, "width": 16, "cond_mode": 0},  # wc (words)
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 1}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc1"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 2}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc2"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 3}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc3"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 4}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc4"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 5}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc5"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 7}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc7"},
        {"op": "REJECT", "aux_imm8": 1},
        {"label": "_wc1", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_wc2", "op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_wc3", "op": "CONSUME", "aux_imm8": 8}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_wc4", "op": "CONSUME", "aux_imm8": 12}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_wc5", "op": "CONSUME", "aux_imm8": 12}, {"op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
        {"label": "_wc7", "op": "CONSUME", "aux_imm8": 12}, {"op": "CONSUME", "aux_imm8": 12}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},
    ]

    lut = [
        {"opcode": "0x03", "name": "spv_magic_hdr", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_hdr", "template": "T_SPV_HDR", "category": "spv_hdr"},
        *[{"opcode": f"0x{op:02X}", "name": f"spv_meta_{op:02x}", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_META", "category": "spv_meta"} for op in (14, 15, 17, 19, 20, 22, 23, 33, 43)],
        {"opcode": "0x36", "name": "OpFunction", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_FN", "category": "spv_cfg"},
        {"opcode": "0x37", "name": "OpFunctionParameter", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_FN", "category": "spv_cfg"},
        {"opcode": "0x38", "name": "OpFunctionEnd", "delegate_tier": "emit", "insn_len": 4, "template": "T_SPV_RET", "category": "spv_cfg"},
        {"opcode": "0x81", "name": "OpFAdd", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_FADD", "category": "spv_fp"},
        {"opcode": "0x85", "name": "OpFMul", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_FMUL", "category": "spv_fp"},
        {"opcode": "0x94", "name": "OpDot", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_FDOT", "category": "spv_fp"},
        {"opcode": "0xBA", "name": "OpFOrdGreaterThan", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_FCMP", "category": "spv_fp"},
        {"opcode": "0xF5", "name": "OpPhi", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_PHI", "category": "spv_simt"},
        {"opcode": "0xF7", "name": "OpSelectionMerge", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_MERGE_BR", "category": "spv_simt"},
        {"opcode": "0xF8", "name": "OpLabel", "delegate_tier": "emit", "insn_len": 8, "template": "T_SPV_LABEL", "category": "spv_cfg"},
        {"opcode": "0xF9", "name": "OpBranch", "delegate_tier": "emit", "insn_len": 8, "template": "T_SPV_MERGE_BR", "category": "spv_simt"},
        {"opcode": "0xFA", "name": "OpBranchConditional", "delegate_tier": "emit", "insn_len": 16, "template": "T_SPV_MERGE_BR", "category": "spv_simt"},
        {"opcode": "0xFD", "name": "OpReturnValue", "delegate_tier": "emit", "insn_len": 8, "template": "T_SPV_RET", "category": "spv_cfg"},
        {"opcode": "0xE0", "name": "TOSA_GEMM_INT8_32X", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_GEMM_INT8_32X", "category": "tosa_vlen256"},
        {"opcode": "0xE1", "name": "TOSA_CONV2D_INT8_32X", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_CONV2D_INT8_32X", "category": "tosa_vlen256"},
        {"opcode": "0xE2", "name": "TOSA_GEMM_BF16_16X", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_GEMM_BF16_16X", "category": "tosa_vlen256"},
        {"opcode": "0xE3", "name": "TOSA_CONV2D_BF16_16X", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_CONV2D_BF16_16X", "category": "tosa_vlen256"},
        {"opcode": "0xE4", "name": "TOSA_TILE_LOAD_V256", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_TILE_LOAD", "category": "tosa_mem"},
        {"opcode": "0xE5", "name": "TOSA_TILE_STORE_V256", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_TILE_STORE", "category": "tosa_mem"},
        {"opcode": "0xE6", "name": "TOSA_TILE_RET", "delegate_tier": "emit", "insn_len": 8, "template": "T_TOSA_TILE_RET", "category": "tosa_ctrl"},
    ]
    return _base_pack(
        pack_name="spirv_ml_v1",
        isa_family="spirv_tosa_ml_vlen256",
        mode_val="0x18",
        provenance_note="Khronos SPIR-V 1.5 binary SIMT shader (OpEntryPoint + 16B multi-chunk streaming) + custom 64b Chimera-Omni ML micro-tile descriptor IR (TOSA-inspired VLEN=256 loop_tile_mac, not Arm TOSA FlatBuffer)",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 3, "vreg_win": True, "vreg_acc": False, "vec_vlen256": True},
        hw_caps_req=["CAP_RVV128", "CAP_AUX6_RENAME", "VEC_SIMD_128B", "FP_IEEE754_F32_F64"],
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=16,
    )


# =============================================================================
# 10. T14: p4_ebpf_v1 (0x19) - Exact eBPF Template Preservation + IPv4 Proto + I08
# =============================================================================

def build_p4_ebpf_pack() -> Dict[str, Any]:
    tpls = {
        "T_P4_ETH": _tpl(0, "p4_hdr", "ALU_PASSB", uop_class="UOP_LOAD", gmin=14, gmax=14),
        "T_P4_VLAN": _tpl(1, "p4_hdr", "ALU_AND", gmin=4, gmax=4),
        "T_P4_MPLS": _tpl(2, "p4_hdr", "ALU_SRLW", gmin=4, gmax=4),
        "T_P4_IPV4_A": _tpl(3, "p4_l3", "ALU_PASSB", gmin=10, gmax=10),
        # Single clean fold_csum op (no duplicate op!)
        "T_P4_IPV4_B_CSUM": _tpl(4, "p4_csum", "ALU_ADD", kind="fold_csum", width="16b", op0_extra={"csum_mode": "rfc1071"}, gmin=10, gmax=10),
        "T_P4_IPV6_A": _tpl(5, "p4_l3", "ALU_PASSB", gmin=16, gmax=16),
        "T_P4_IPV6_B": _tpl(6, "p4_l3", "ALU_PASSB", gmin=16, gmax=16),
        "T_P4_IPV6_C": _tpl(7, "p4_l3", "ALU_PASSB", gmin=8, gmax=8),
        "T_P4_SRV6_HDR": _tpl(8, "p4_srv6", "ALU_PASSB", gmin=8, gmax=8),
        "T_P4_SRV6_SID": _tpl(9, "p4_srv6", "MEM_LD", uop_class="UOP_LOAD", gmin=16, gmax=16),
        "T_P4_UDP": _tpl(10, "p4_l4", "ALU_PASSB", gmin=8, gmax=8),
        "T_P4_TCP_A": _tpl(11, "p4_l4", "ALU_PASSB", gmin=16, gmax=16),
        "T_P4_TCP_B": _tpl(12, "p4_l4", "ALU_PASSB", gmin=4, gmax=4),
        "T_P4_QUIC_SHORT": _tpl(13, "p4_quic", "ALU_PASSB", gmin=13, gmax=13),
        "T_BPF_ALU64": _tpl(14, "bpf_alu", "ALU_ADD", gmin=8, gmax=8),
        "T_BPF_MOVSX_RFC9669": _tpl(15, "bpf_rfc9669", "ALU_SEXT_B", gmin=8, gmax=8),
        "T_BPF_SDIV_RFC9669": _tpl(16, "bpf_rfc9669", "MD_DIV", uop_class="UOP_MULDIV", gmin=8, gmax=8),
        "T_BPF_LDX": _tpl(17, "bpf_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, gmin=8, gmax=8),
        "T_BPF_JCC": _tpl(18, "bpf_br", "BR_NE", uop_class="UOP_BRANCH", gmin=8, gmax=8),
        "T_BPF_JA": _tpl(19, "bpf_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=8, gmax=8),
        "T_BPF_EXIT": _tpl(20, "bpf_br", "BR_RET", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=8, gmax=8),
    }

    # Strict forward-only DAG with clean ustate domain separation (ZERO MAC/eBPF collision!):
    #   - eBPF programs run at ustate == 0x00:
    #       LUT hit  -> p_ebpf_gate -> sees ustate==0x00 -> SET_LEN 8, ACCEPT exact eBPF tpl in acc[0].
    #       LUT miss -> p_root_miss -> sees ustate==0x00 -> REJECT illegal eBPF opcode!
    #   - P4 wire packets (`pkt_buf_mode=1`) enter at initial ustate == 0x01 (`ETH_START`):
    #       ANY of the 256 possible dst MAC first-octets (0x00..0xFF, incl. 0xFF broadcast,
    #       0x33 IPv6 multicast, and eBPF-colliding bytes like 0xB7/0x07/0x69) enters either
    #       p_ebpf_gate or p_root_miss, sees ustate!=0x00, jumps straight to p_p4_active -> _s_eth!
    pvm: List[Dict[str, Any]] = [
        {"label": "p_root_miss", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x00"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_p4_active"},
        {"op": "REJECT", "aux_imm8": 1},

        {"label": "p_ebpf_gate", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x00"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_p4_active"},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT", "cond_mode": 1, "src": 0},

        {"label": "p_p4_active", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_eth"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x11"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_vlan"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x13"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_mpls"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x10"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv4_a"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x14"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv4_b_udp"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x1E"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv4_b_tcp"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x12"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv6_a"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x15"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv6_b_udp"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x17"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv6_b_srv6"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x16"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv6_c_udp"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x1B"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv6_c_srv6"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x18"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_srv6_h"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x19"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_srv6_s0"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x1A"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_srv6_s1"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x20"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_udp"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x21"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_tcp_a"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x22"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_tcp_b"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x24"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_quic"},
        {"op": "REJECT", "aux_imm8": 1},

        {"label": "_s_eth", "op": "PEEK", "dst": 1, "offset": 12, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_ETH"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 14},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_dispatch_etype"},

        {"label": "_s_vlan", "op": "PEEK", "dst": 1, "offset": 2, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_VLAN"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"label": "_dispatch_etype", "op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x0800},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv4"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x8100},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_vlan"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x86DD},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv6"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x8847},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_mpls"},
        {"op": "REJECT", "aux_imm8": 1},
        {"label": "_nxt_ipv4", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x10}, {"op": "ACCEPT"},
        {"label": "_nxt_vlan", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x11}, {"op": "ACCEPT"},
        {"label": "_nxt_ipv6", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x12}, {"op": "ACCEPT"},
        {"label": "_nxt_mpls", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x13}, {"op": "ACCEPT"},

        {"label": "_s_mpls", "op": "PEEK", "dst": 1, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_MPLS"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 0, "imm32": 0x100},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_nxt_mpls"},
        {"op": "PEEK", "dst": 2, "offset": 4, "width": 1, "cond_mode": 1},
        {"op": "EXTRACT", "dst": 2, "src": 2, "offset": 4, "width": 4, "cond_mode": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 6},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv6"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 4},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv4"},
        {"op": "REJECT", "aux_imm8": 1},

        # IPv4_A (10B): verify ver_ihl==0x45 AND dispatch proto (17=UDP vs 6=TCP vs REJECT!)
        {"label": "_s_ipv4_a", "op": "PEEK", "dst": 1, "offset": 0, "width": 1, "cond_mode": 1},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x45},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_bad_v4"},
        {"op": "PEEK", "dst": 2, "offset": 9, "width": 1, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV4_A"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 10},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 17},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v4_udp"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 6},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v4_tcp"},
        {"label": "_bad_v4", "op": "REJECT", "aux_imm8": 1},
        {"label": "_v4_udp", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x14}, {"op": "ACCEPT"},
        {"label": "_v4_tcp", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x1E}, {"op": "ACCEPT"},

        {"label": "_s_ipv4_b_udp", "op": "PEEK", "dst": 1, "offset": 0, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV4_B_CSUM"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x20},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 10}, {"op": "ACCEPT"},

        {"label": "_s_ipv4_b_tcp", "op": "PEEK", "dst": 1, "offset": 0, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV4_B_CSUM"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x21},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 10}, {"op": "ACCEPT"},

        {"label": "_s_ipv6_a", "op": "PEEK", "dst": 2, "offset": 6, "width": 1, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV6_A"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 43},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v6a_srv6"},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x15}, {"op": "ACCEPT"},
        {"label": "_v6a_srv6", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x17}, {"op": "ACCEPT"},

        {"label": "_s_ipv6_b_udp", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV6_B"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x16},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},
        {"label": "_s_ipv6_b_srv6", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV6_B"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x1B},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},

        {"label": "_s_ipv6_c_udp", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV6_C"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x20},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},
        {"label": "_s_ipv6_c_srv6", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_IPV6_C"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x18},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},

        {"label": "_s_srv6_h", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_SRV6_HDR"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x19},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},
        {"label": "_s_srv6_s0", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_SRV6_SID"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x1A},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},
        {"label": "_s_srv6_s1", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_SRV6_SID"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x21},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},

        # UDP (8B): test dport==443 BEFORE peeking byte 8 so payloadless UDP never falsely truncates!
        {"label": "_s_udp", "op": "PEEK", "dst": 1, "offset": 2, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_UDP"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 443},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_hdr_accept"},
        {"op": "PEEK", "dst": 2, "offset": 8, "width": 1, "cond_mode": 1},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 1, "imm32": (0x40 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_hdr_accept"},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x24}, {"op": "ACCEPT"},

        {"label": "_s_tcp_a", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_TCP_A"]["id"] | 0x100},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x22},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},
        {"label": "_s_tcp_b", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_TCP_B"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_hdr_accept"},

        {"label": "_s_quic", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": tpls["T_P4_QUIC_SHORT"]["id"] | 0x100},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 13},
        {"label": "_hdr_accept", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x3F}, {"op": "ACCEPT"},
    ]

    # Pure eBPF opcode LUT (all 256 P4 dst MAC byte-0 values route cleanly via ustate=0x01 ETH_START!)
    lut: List[Dict[str, Any]] = [
        {"opcode": "0x05", "name": "bpf_ja", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_JA", "category": "bpf_br"},
        {"opcode": "0x07", "name": "bpf_add64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0x0F", "name": "bpf_add64_r", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0x15", "name": "bpf_jeq_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_JCC", "category": "bpf_br"},
        {"opcode": "0x37", "name": "bpf_sdiv64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_SDIV_RFC9669", "category": "bpf_rfc9669"},
        {"opcode": "0x47", "name": "bpf_or64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0x55", "name": "bpf_jne_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_JCC", "category": "bpf_br"},
        {"opcode": "0x57", "name": "bpf_and64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0x61", "name": "bpf_ldxw", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_LDX", "category": "bpf_mem"},
        {"opcode": "0x67", "name": "bpf_lsh64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0x69", "name": "bpf_ldxh", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_LDX", "category": "bpf_mem"},
        {"opcode": "0x71", "name": "bpf_ldxb", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_LDX", "category": "bpf_mem"},
        {"opcode": "0x77", "name": "bpf_rsh64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0x95", "name": "bpf_exit", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_EXIT", "category": "bpf_br"},
        {"opcode": "0xA7", "name": "bpf_xor64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0xAF", "name": "bpf_xor64_r", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0xB7", "name": "bpf_mov64_i", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_ALU64", "category": "bpf_alu"},
        {"opcode": "0xBF", "name": "bpf_movsx_r", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_ebpf_gate", "template": "T_BPF_MOVSX_RFC9669", "category": "bpf_rfc9669"},
    ]
    return _base_pack(
        pack_name="p4_ebpf_v1",
        isa_family="p4_16_rfc9669_ebpf_v1",
        mode_val="0x19",
        provenance_note="P4_16 wire-format packet header parser (be_extract=True, endian_be=False byte-sequential fetch, ustate=0x01 ETH_START, IPv4 proto dispatch, fold_csum RFC1071) + RFC 9669 eBPF XDP (ustate=0x00)",
        omni_config={"endian_be": False, "pkt_buf_mode": True, "pkt_fast": True, "be_extract": True, "ustate_mode": 3, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_ZBB", "CAP_LINMEM_GUARD", "CAP_PARSEVM_PREFIX"],
        linmem_guard={"enabled": True, "addr_bits": 32, "guard_width_bits": 66, "page_bytes": 4096},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=16,
    )


ALL_PACK_BUILDERS = [
    ("loongarch64_v1", build_loongarch64_pack),
    ("mips64_v1", build_mips64_pack),
    ("thumb2_v1", build_thumb2_pack),
    ("jvm_se21_v1", build_jvm_pack),
    ("dalvik_dex_v1", build_dalvik_pack),
    ("python_pep659_v1", build_python_pep659_pack),
    ("lua54_v1", build_lua54_pack),
    ("js_v8_v1", build_js_v8_pack),
    ("spirv_ml_v1", build_spirv_ml_pack),
    ("p4_ebpf_v1", build_p4_ebpf_pack),
]


def emit_and_validate_all_10_packs(*, write_files: bool = True) -> Dict[str, Any]:
    spec = json.loads((REPO_ROOT / "spec" / "chimera_idl.json").read_text(encoding="utf-8"))
    out: Dict[str, Any] = {}
    for pname, fn in ALL_PACK_BUILDERS:
        raw = ov.sign_omni_pack(fn(), spec)
        if write_files:
            p = PACKS_DIR / f"{pname}.json"
            p.write_text(json.dumps(raw, indent=2) + "\n", encoding="utf-8")
        cp = ov.validate_and_compile_omni_pack(raw, spec, verify_signature=True, enforce_cam_prefix_invariant=True)
        out[pname] = {"raw": raw, "compiled": cp}
    return out


def emit_and_validate_all_12_packs(*, write_files: bool = True) -> Dict[str, Any]:
    """Emit, sign, and validate all 12 Wave 25 Chimera-Omni packs (10 W25-3A + x86_64_omni_v2 + aarch64_omni_v2)."""
    from tools.chimera.omni_workloads import omni_native_v2_builders  # noqa: E402

    out = emit_and_validate_all_10_packs(write_files=write_files)
    out.update(omni_native_v2_builders.emit_and_validate_native_v2_packs(write_files=write_files))
    return out


if __name__ == "__main__":
    res = emit_and_validate_all_12_packs(write_files=True)
    for k, v in res.items():
        cp = v["compiled"]
        u = cp.utilization
        print(
            f"PACK_PASS {k:<18} mode={cp.sram_lut_mode_val:#04x} hash=0x{cp.pack_hash:08x} "
            f"lut={u['sram_lut_used']} pvm={u['parsevm_used']} tpls={u['templates_used']} "
            f"worst={u['parsevm_worst_steps']} caps=0x{cp.req_caps:08x} sig={cp.signature_verified}"
        )
