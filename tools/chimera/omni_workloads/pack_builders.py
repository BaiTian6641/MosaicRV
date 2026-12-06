#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Builders for all 10 new Wave 25 Chimera-Omni Packs (R01-clean, schema_version=2).

Builds and cryptographically signs:
  1. loongarch64_v1  (0x10) - LoongArch64 + LASX 256-bit + BITFIELD_ASM
  2. mips64_v1       (0x11) - MIPS64 BE + ustate_mode=2 DEFER_BR_1 branch delay slots
  3. thumb2_v1       (0x12) - ARMv7/Thumb-2 16b/32b + ustate_mode=1 IT pred + loop_bitmask PUSH/POP
  4. jvm_se21_v1     (0x13) - Java SE 21 BE + wide ustate + Stack-RAT + 0 tag guards + getfield IC
  5. dalvik_dex_v1   (0x14) - Dalvik/ART DEX 16b-unit + VReg-Window + 0 tag guards + iget IC
  6. python_pep659_v1(0x15) - CPython 3.14 PEP 659 Stack-RAT + inline CACHE + tag/shape IC guards
  7. lua54_v1        (0x16) - Lua 5.4 iABC/iABx/isJ VReg-Window + tag/metatable IC guards
  8. js_v8_v1        (0x17) - V8 Ignition 1B + Wide/ExtraWide ustate + VReg-Acc + Smi/Map* guards
  9. spirv_ml_v1     (0x18) - Khronos SPIR-V shader (wc-driven ParseVM) + ML/TOSA VLEN=256 loop_tile_mac
 10. p4_ebpf_v1      (0x19) - P4_16 pkt_buf_mode/ustate_mode=3 header graph + fold_csum + RFC 9669 eBPF
"""
from __future__ import annotations

import json
import pathlib
import sys
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
CHIMERA_DIR = SCRIPT_DIR.parent
REPO_ROOT = CHIMERA_DIR.parent.parent
PACKS_DIR = CHIMERA_DIR / "packs"
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.chimera.omni_workloads import omni_pack_validator as ov


# =============================================================================
# Shared Pack Construction Helpers (Clean, Non-Duplicated)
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
    req_caps: Optional[List[str]] = None,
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
        "req_ztso": False,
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
    bitfield_profiles: Optional[Dict[str, Any]] = None,
    gmin: int = 1,
    gmax: int = 16,
) -> Dict[str, Any]:
    caps = []
    for c in BASE_CAPS + hw_caps_req:
        if c not in caps:
            caps.append(c)
    raw: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": pack_name,
        "isa_family": isa_family,
        "version": "2.5.0",
        "manifest_magic": "0x43484d34",
        "target_core": "MosaicRV W4-Chimera-Omni",
        "r01_compliance": "zero_hardcoded_external_isa_generic_dynamic_pack_only",
        "pack_req_ztso": 0,
        "spec_provenance": {"summary": provenance_note, "mode_val": mode_val},
        "omni_config": omni_config,
        "hw_caps_req": caps,
        "budgets": {
            "ParseStepBudget": 128,
            "ShortExpansionMax": 8,
            "OverflowCamEntries": 32,
        },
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
# 1. T03: loongarch64_v1 (0x10)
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
        "T_LA_NOR": _tpl(7, "la_alu", "ALU_XNOR", gmin=4, gmax=4),
        "T_LA_SLL_W": _tpl(8, "la_shift", "ALU_SLLW", gmin=4, gmax=4),
        "T_LA_SRL_W": _tpl(9, "la_shift", "ALU_SRLW", gmin=4, gmax=4),
        "T_LA_MUL_W": _tpl(10, "la_mul", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_LA_SLTU": _tpl(11, "la_alu", "ALU_SLTU", gmin=4, gmax=4),
        "T_LA_MASKEQZ": _tpl(12, "la_zicond", "ALU_CZERO_EQZ", gmin=4, gmax=4),
        "T_LA_MASKNEZ": _tpl(13, "la_zicond", "ALU_CZERO_NEZ", gmin=4, gmax=4),
        "T_LA_CLZ_W": _tpl(14, "la_zbb", "ALU_CLZW", gmin=4, gmax=4),
        "T_LA_CTZ_W": _tpl(15, "la_zbb", "ALU_CTZW", gmin=4, gmax=4),
        "T_LA_BSTRINS_D": _tpl(16, "la_bitfield", "ALU_OR", gmin=4, gmax=4),
        "T_LA_BSTRPICK_D": _tpl(17, "la_bitfield", "ALU_SRL", gmin=4, gmax=4),
        "T_LA_ADDI_W": _tpl(18, "la_imm", "ALU_ADDW", gmin=4, gmax=4),
        "T_LA_ADDI_D": _tpl(19, "la_imm", "ALU_ADD", gmin=4, gmax=4),
        "T_LA_ANDI": _tpl(20, "la_imm", "ALU_AND", gmin=4, gmax=4),
        "T_LA_ORI": _tpl(21, "la_imm", "ALU_OR", gmin=4, gmax=4),
        "T_LA_XORI": _tpl(22, "la_imm", "ALU_XOR", gmin=4, gmax=4),
        "T_LA_LU12I_W": _tpl(23, "la_imm", "ALU_PASSB", gmin=4, gmax=4),
        "T_LA_PCADDU12I": _tpl(24, "la_imm", "ALU_ADD", gmin=4, gmax=4),
        "T_LA_LD_W": _tpl(25, "la_mem", "MEM_LW", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_LA_LD_D": _tpl(26, "la_mem", "MEM_LD", uop_class="UOP_LOAD", width="64b", gmin=4, gmax=4),
        "T_LA_ST_W": _tpl(27, "la_mem", "MEM_SW", uop_class="UOP_STORE", width="32b", gmin=4, gmax=4),
        "T_LA_ST_D": _tpl(28, "la_mem", "MEM_SD", uop_class="UOP_STORE", width="64b", gmin=4, gmax=4),
        "T_LA_JIRL": _tpl(29, "la_br", "BR_JALR", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_B": _tpl(30, "la_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BEQ": _tpl(31, "la_br", "BR_EQ", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BNE": _tpl(32, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BLT": _tpl(33, "la_br", "BR_NE", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_BGE": _tpl(34, "la_br", "BR_EQ", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_LA_XVLD": _tpl(35, "la_lasx", "RVV_VLE32", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVST": _tpl(36, "la_lasx", "RVV_VSE32", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVADD_W": _tpl(37, "la_lasx", "RVV_VADD_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_XVMUL_W": _tpl(38, "la_lasx", "RVV_VMUL_VV", uop_class="UOP_VEC", width="v128_i32", gmin=4, gmax=4),
        "T_LA_ZERO_SINK_CMP": _tpl(39, "la_zero", "ALU_SLT", idx31_is_zero=True, gmin=4, gmax=4),
    }

    # top8 byte = w[31:24] (`op_shift=24, op_mask=0xFF`)
    # 0x00 covers R3/bitmanip/bstrins/bstrpick -> ParseVM inspects top10/subop cleanly
    pvm: List[Dict[str, Any]] = [
        {"label": "p_la_root", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "EXTRACT", "dst": 0, "src": 1, "offset": 0, "width": 5, "cond_mode": 0},    # rd
        {"op": "EXTRACT", "dst": 1, "src": 1, "offset": 5, "width": 5, "cond_mode": 0},    # rj
        {"op": "PEEK_LE", "dst": 2, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 22, "shift": 0},         # top10
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002},                      # bstrins.d / bstrpick.d
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_bstr"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x003},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_bstr"},
        {"op": "BITFIELD_ASM", "dst": 3, "src": 2, "hi": 31, "lo": 15, "shift": 0},         # top17
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0020},                     # add.w
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_addw"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0021},                     # add.d
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_addd"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0029},                     # and
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_and"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002A},                     # or
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_or"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x002B},                     # xor
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_xor"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0081},                     # slli.w
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_sll"},
        {"op": "TEST_MASK", "src": 3, "cond_mode": 3, "imm32": 0x0089},                     # srli.w
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_la_srl"},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_MUL_W"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_MUL_W"},
        {"label": "_la_bstr", "op": "BITFIELD_ASM", "dst": 2, "src": 2, "hi": 15, "lo": 10, "shift": 0, "to_field": True},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_BSTRINS_D"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_BSTRINS_D"},
        {"label": "_la_addw", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_ADD_W"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_ADD_W"},
        {"label": "_la_addd", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_ADD_D"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_ADD_D"},
        {"label": "_la_and", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_AND"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_AND"},
        {"label": "_la_or", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_OR"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_OR"},
        {"label": "_la_xor", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_XOR"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_XOR"},
        {"label": "_la_sll", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_SLL_W"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_SLL_W"},
        {"label": "_la_srl", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_LA_SRL_W"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_LA_SRL_W"},
        {"label": "p_la_si12", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "BITFIELD_ASM", "dst": 0, "src": 1, "hi": 4, "lo": 0, "shift": 0, "to_field": True},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 21, "lo": 10, "shift": 0, "sign_ext": True, "to_field": True},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
    ]

    lut = [
        {"opcode": "0x00", "name": "la_top00_alu_bstr", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_root", "template": "T_LA_ADD_W", "category": "la_alu"},
        {"opcode": "0x02", "name": "la_addi_w", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_si12", "template": "T_LA_ADDI_W", "category": "la_imm"},
        {"opcode": "0x03", "name": "la_imm12_bit", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_la_si12", "template": "T_LA_ORI", "category": "la_imm"},
        {"opcode": "0x14", "name": "la_lu12i_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LU12I_W", "category": "la_imm"},
        {"opcode": "0x15", "name": "la_lu12i_w_hi", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LU12I_W", "category": "la_imm"},
        {"opcode": "0x1c", "name": "la_pcaddu12i", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_PCADDU12I", "category": "la_imm"},
        {"opcode": "0x28", "name": "la_ld_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_LD_W", "category": "la_mem"},
        {"opcode": "0x29", "name": "la_st_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_ST_W", "category": "la_mem"},
        {"opcode": "0x2a", "name": "la_st_w_hi", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_ST_W", "category": "la_mem"},
        {"opcode": "0x2c", "name": "la_xvld_xvst", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_XVLD", "category": "la_lasx"},
        {"opcode": "0x2d", "name": "la_xvst", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_XVST", "category": "la_lasx"},
        {"opcode": "0x4c", "name": "la_jirl", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_JIRL", "category": "la_br"},
        {"opcode": "0x50", "name": "la_b", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_B", "category": "la_br"},
        {"opcode": "0x53", "name": "la_b_hi", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_B", "category": "la_br"},
        {"opcode": "0x58", "name": "la_beq", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BEQ", "category": "la_br"},
        {"opcode": "0x5c", "name": "la_bne", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BNE", "category": "la_br"},
        {"opcode": "0x60", "name": "la_blt", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BLT", "category": "la_br"},
        {"opcode": "0x64", "name": "la_bge", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BGE", "category": "la_br"},
        {"opcode": "0x6b", "name": "la_bge_hi", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_BGE", "category": "la_br"},
        {"opcode": "0x6c", "name": "la_lasx_vadd", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_XVADD_W", "category": "la_lasx"},
        {"opcode": "0x74", "name": "la_lasx_vmul", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_XVMUL_W", "category": "la_lasx"},
        {"opcode": "0x75", "name": "la_lasx_misc", "delegate_tier": "emit", "insn_len": 4, "template": "T_LA_XVADD_W", "category": "la_lasx"},
    ]
    return _base_pack(
        pack_name="loongarch64_v1",
        isa_family="loongarch64_lasx_v1",
        mode_val="0x10",
        provenance_note="LoongArch64 + LASX 256-bit SIMD + bstrins/bstrpick BITFIELD_ASM",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 0, "vreg_win": False, "vreg_acc": False, "vec_vlen256": True},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_RVV128", "CAP_AUX6_RENAME"],
        op_shift=24, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=4,
    )


# =============================================================================
# 2. T04: mips64_v1 (0x11)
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
        "T_MIPS_SELEQZ": _tpl(10, "mips_r6", "ALU_CZERO_EQZ", gmin=4, gmax=4),
        "T_MIPS_SELNEZ": _tpl(11, "mips_r6", "ALU_CZERO_NEZ", gmin=4, gmax=4),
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
        "T_MIPS_SLOT_COMMIT": _tpl(25, "mips_slot", "ALU_ADD", idx31_is_zero=True, gmin=4, gmax=4),
    }

    # In raw big-endian MIPS64 words [b0,b1,b2,b3], (b0 >> 2) & 0x3F IS opcode[31:26]!
    pvm: List[Dict[str, Any]] = [
        {"label": "p_mips_special", "op": "PEEK", "dst": 1, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 0, "width": 6, "cond_mode": 0},   # funct
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0x08},                      # JR -> set defer slot!
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_m_jr"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_m_sp_fin"},
        {"op": "USTATE_SHIFT", "dst": 3},                                                  # consume delay slot -> 0
        {"label": "_m_sp_fin", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
        {"label": "_m_jr", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_MIPS_JR_DEFER"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT", "template": "T_MIPS_JR_DEFER"},
        {"label": "p_mips_defer_br", "op": "PEEK", "dst": 1, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
        {"label": "p_mips_slot_clear", "op": "PEEK", "dst": 1, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_m_nc"},
        {"op": "USTATE_SHIFT", "dst": 3},
        {"label": "_m_nc", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
    ]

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
        {"opcode": "0x1C", "name": "mips_special2", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_MUL", "category": "mips_mul"},
        {"opcode": "0x23", "name": "mips_lw", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_LW", "category": "mips_mem"},
        {"opcode": "0x2B", "name": "mips_sw", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_mips_slot_clear", "template": "T_MIPS_SW", "category": "mips_mem"},
    ]
    return _base_pack(
        pack_name="mips64_v1",
        isa_family="mips64_r2_r6_be_v1",
        mode_val="0x11",
        provenance_note="MIPS64 Big-Endian + ustate_mode=2 DEFER_BR_1 branch delay slots",
        omni_config={"endian_be": True, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": True, "ustate_mode": 2, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_AUX6_RENAME"],
        op_shift=2, op_mask=0x3F, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=4,
    )


# =============================================================================
# 3. T05: thumb2_v1 (0x12)
# =============================================================================

def build_thumb2_pack() -> Dict[str, Any]:
    tpls = {
        "T_T2_NOP": _tpl(0, "t2_ctrl", "BR_NOP", gmin=2, gmax=2),
        "T_T2_SHIFT16": _tpl(1, "t2_alu16", "ALU_SLLW", gmin=2, gmax=2),
        "T_T2_ALU16_IMM3": _tpl(2, "t2_alu16", "ALU_ADDW", gmin=2, gmax=2),
        "T_T2_MOV_IMM8": _tpl(3, "t2_alu16", "ALU_PASSB", gmin=2, gmax=2),
        "T_T2_CMP_IMM8": _tpl(4, "t2_alu16", "ALU_SUBW", gmin=2, gmax=2),
        "T_T2_DP16": _tpl(5, "t2_alu16", "ALU_XOR", gmin=2, gmax=2),
        "T_T2_SP_REL_ST": _tpl(6, "t2_mem16", "MEM_SW", uop_class="UOP_STORE", width="32b", gmin=2, gmax=2),
        "T_T2_SP_REL_LD": _tpl(7, "t2_mem16", "MEM_LW", uop_class="UOP_LOAD", width="32b", gmin=2, gmax=2),
        "T_T2_ADD_SP": _tpl(8, "t2_alu16", "ALU_ADDW", gmin=2, gmax=2),
        "T_T2_CBZ": _tpl(9, "t2_br16", "BR_EQ", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_T2_UXTB": _tpl(10, "t2_zbb", "ALU_AND", gmin=2, gmax=2),
        "T_T2_PUSH16": _tpl(11, "t2_bitmask", "MEM_SW", kind="loop_bitmask", uop_class="UOP_STORE", width="32b",
                            extra_ops=[{"kind": "loop_bitmask", "max_iters": 16, "uop_class": "UOP_STORE", "rva23_op": "MEM_SW", "width": "32b"}], gmin=2, gmax=2),
        "T_T2_POP16": _tpl(12, "t2_bitmask", "MEM_LW", kind="loop_bitmask", uop_class="UOP_LOAD", width="32b",
                           extra_ops=[{"kind": "loop_bitmask", "max_iters": 16, "uop_class": "UOP_LOAD", "rva23_op": "MEM_LW", "width": "32b"}], gmin=2, gmax=2),
        "T_T2_IT_PRED": _tpl(13, "t2_it", "ALU_PASSB", gmin=2, gmax=2),
        "T_T2_B_CC16": _tpl(14, "t2_br16", "BR_AUX6_CC", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_T2_B16": _tpl(15, "t2_br16", "BR_JAL", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_T2_BX16": _tpl(16, "t2_br16", "BR_JALR", uop_class="UOP_BRANCH", gmin=2, gmax=2),
        "T_T2_POP_W": _tpl(17, "t2_bitmask32", "MEM_LW", kind="loop_bitmask", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_T2_PUSH_LDRD_W": _tpl(18, "t2_bitmask32", "MEM_STP", kind="loop_bitmask", uop_class="UOP_STORE", width="32b", gmin=4, gmax=4),
        "T_T2_ALU32_SH": _tpl(19, "t2_alu32", "ALU_XOR", gmin=4, gmax=4),
        "T_T2_ALU32_IMM": _tpl(20, "t2_alu32", "ALU_ADDW", gmin=4, gmax=4),
        "T_T2_MOVW_MOVT": _tpl(21, "t2_alu32", "ALU_PASSB", gmin=4, gmax=4),
        "T_T2_BR32_BL": _tpl(22, "t2_br32", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=4),
        "T_T2_MEM32": _tpl(23, "t2_mem32", "MEM_LW", uop_class="UOP_LOAD", width="32b", gmin=4, gmax=4),
        "T_T2_MUL_MLA32": _tpl(24, "t2_mul32", "MD_MULW", uop_class="UOP_MULDIV", gmin=4, gmax=4),
        "T_T2_ROR_UXTB32": _tpl(25, "t2_zbb32", "ALU_RORW", gmin=4, gmax=4),
    }

    pvm = [
        {"label": "p_t2_bf", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 2, "cond_mode": 1},
        {"op": "BITFIELD_ASM", "dst": 2, "src": 1, "hi": 7, "lo": 0, "shift": 0},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 0},                   # 0xBF00 = NOP
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_t2_nop"},
        {"op": "USTATE_SET", "dst": 3, "src": 2, "cond_mode": 0},                   # set ustate = IT mask
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_T2_IT_PRED"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_IT_PRED"},
        {"label": "_t2_nop", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_T2_NOP"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT", "template": "T_T2_NOP"},
    ]

    lut: List[Dict[str, Any]] = []
    # 16b top8 ranges in clang Thumb-2:
    for opc in range(0x00, 0x18):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_shift16_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_SHIFT16", "category": "t2_alu16"})
    for opc in range(0x18, 0x20):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_addsub16_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_ALU16_IMM3", "category": "t2_alu16"})
    for opc in range(0x20, 0x28):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_movi16_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_MOV_IMM8", "category": "t2_alu16"})
    for opc in range(0x28, 0x30):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_cmpi16_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_CMP_IMM8", "category": "t2_alu16"})
    for opc in range(0x30, 0x40):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_alu8_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_ALU16_IMM3", "category": "t2_alu16"})
    for opc in range(0x40, 0x47):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_dp16_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_DP16", "category": "t2_alu16"})
    lut.append({"opcode": "0x47", "name": "t2_bx", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_BX16", "category": "t2_br16"})
    for opc in range(0x90, 0x98):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_str_sp_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_SP_REL_ST", "category": "t2_mem16"})
    for opc in range(0x98, 0xA0):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_ldr_sp_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_SP_REL_LD", "category": "t2_mem16"})
    for opc in (0xA8, 0xA9, 0xAA, 0xAB, 0xB0):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_add_sp_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_ADD_SP", "category": "t2_alu16"})
    for opc in (0xB1, 0xB3, 0xB9, 0xBB):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_cbz_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_CBZ", "category": "t2_br16"})
    lut.append({"opcode": "0xB2", "name": "t2_uxtb", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_UXTB", "category": "t2_zbb"})
    lut.append({"opcode": "0xB5", "name": "t2_push", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_PUSH16", "category": "t2_bitmask"})
    lut.append({"opcode": "0xBD", "name": "t2_pop", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_POP16", "category": "t2_bitmask"})
    lut.append({"opcode": "0xBF", "name": "t2_it_nop", "delegate_tier": "parsevm", "insn_len": 2, "parse_entry": "p_t2_bf", "template": "T_T2_IT_PRED", "category": "t2_it"})
    for opc in range(0xD0, 0xDE):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_bcc_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_B_CC16", "category": "t2_br16"})
    for opc in range(0xE0, 0xE8):
        lut.append({"opcode": f"0x{opc:02X}", "name": f"t2_b16_{opc:02x}", "delegate_tier": "emit", "insn_len": 2, "template": "T_T2_B16", "category": "t2_br16"})
    # 32-bit Thumb-2 (top8 >= 0xE8)
    lut.extend([
        {"opcode": "0xE8", "name": "t2_pop_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_POP_W", "category": "t2_bitmask32"},
        {"opcode": "0xE9", "name": "t2_push_ldrd_w", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_PUSH_LDRD_W", "category": "t2_bitmask32"},
        {"opcode": "0xEA", "name": "t2_alu32_ea", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_SH", "category": "t2_alu32"},
        {"opcode": "0xEB", "name": "t2_alu32_eb", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_SH", "category": "t2_alu32"},
        {"opcode": "0xF0", "name": "t2_alu32_f0", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF1", "name": "t2_alu32_f1", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF2", "name": "t2_movw_f2", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_MOVW_MOVT", "category": "t2_alu32"},
        {"opcode": "0xF3", "name": "t2_misc_f3", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF4", "name": "t2_br32_f4", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_BR32_BL", "category": "t2_br32"},
        {"opcode": "0xF5", "name": "t2_cmp_f5", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ALU32_IMM", "category": "t2_alu32"},
        {"opcode": "0xF6", "name": "t2_movt_f6", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_MOVW_MOVT", "category": "t2_alu32"},
        {"opcode": "0xF7", "name": "t2_bl_f7", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_BR32_BL", "category": "t2_br32"},
        {"opcode": "0xF8", "name": "t2_ldr_str_f8", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_MEM32", "category": "t2_mem32"},
        {"opcode": "0xF9", "name": "t2_ldrb_f9", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_MEM32", "category": "t2_mem32"},
        {"opcode": "0xFA", "name": "t2_ror_uxtb_fa", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_ROR_UXTB32", "category": "t2_zbb32"},
        {"opcode": "0xFB", "name": "t2_mul_mla_fb", "delegate_tier": "emit", "insn_len": 4, "template": "T_T2_MUL_MLA32", "category": "t2_mul32"},
    ])
    return _base_pack(
        pack_name="thumb2_v1",
        isa_family="armv7_thumb2_v1",
        mode_val="0x12",
        provenance_note="ARMv7-E Thumb-2 16b/32b + ustate_mode=1 IT pred shift + loop_bitmask PUSH/POP",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 1, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_ZBB", "CAP_ZICOND", "CAP_AUX6_RENAME", "CAP_PARSEVM_PREFIX"],
        op_shift=8, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=2, gmax=4,
    )


# =============================================================================
# 4. T08: jvm_se21_v1 (0x13) - Zero primitive tag guards + wide + getfield IC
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

    pvm = [
        {"label": "p_jvm_wide_set", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 1}, {"op": "ACCEPT"},
        {"label": "p_jvm_idx_u1_u2", "op": "USTATE_CMP", "dst": 3, "mask": "0x01", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_j_w2"},
        {"op": "PEEK", "dst": 0, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 1}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_j_w2", "op": "PEEK", "dst": 0, "offset": 0, "width": 2, "cond_mode": 0},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 2}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "p_jvm_iinc", "op": "USTATE_CMP", "dst": 3, "mask": "0x01", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_j_iinc_w"},
        {"op": "PEEK", "dst": 0, "offset": 0, "width": 1, "cond_mode": 0},
        {"op": "CONSUME", "aux_imm8": 2}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_j_iinc_w", "op": "PEEK", "dst": 0, "offset": 0, "width": 2, "cond_mode": 0},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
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
        provenance_note="Java SE 21 classfile bytecode (big-endian, Stack-RAT, wide ustate, getfield shape_ic_guard, 0 primitive tag guards)",
        omni_config={"endian_be": True, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": True, "ustate_mode": 3, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_STACK_RAT", "CAP_LINMEM_GUARD", "CAP_PARSEVM_PREFIX"],
        stack_rat={"enabled": True, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": True},
        linmem_guard={"enabled": True, "addr_bits": 32, "guard_width_bits": 66, "page_bytes": 4096},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=1, gmax=5,
    )


# =============================================================================
# 5. T09: dalvik_dex_v1 (0x14) - VReg-Window + 0 tag guards + iget IC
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
    pvm = [{"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT"}]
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
# 6. T10: python_pep659_v1 (0x15) - Live CPython 3.14 PEP 659 + Guards + Caches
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
                                     extra_ops=[_shape_guard(shape_off=16, expect_shape="0x103", deopt_id=4)], gmin=16, gmax=16),
        "T_PY_RETURN": _tpl(17, "py_br", "BR_RET", uop_class="UOP_BRANCH", pop_arity=1, reg_direct=False, gmin=2, gmax=2),
    }
    pvm = [{"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 2}, {"op": "ACCEPT"}]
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
        {"opcode": "0xB4", "name": "LOAD_ATTR_INSTANCE_VALUE", "delegate_tier": "emit", "insn_len": 16, "template": "T_PY_LOAD_ATTR_INST", "category": "py_ic"},
        {"opcode": "0xBF", "name": "LOAD_CONST_MORTAL", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_LOAD_CONST", "category": "py_const"},
        {"opcode": "0xC0", "name": "LOAD_GLOBAL_BUILTIN", "delegate_tier": "emit", "insn_len": 10, "template": "T_PY_LOAD_GLOBAL_BI", "category": "py_ic"},
        {"opcode": "0xC4", "name": "RESUME_CHECK", "delegate_tier": "emit", "insn_len": 2, "template": "T_PY_RESUME", "category": "py_ctrl"},
    ]
    return _base_pack(
        pack_name="python_pep659_v1",
        isa_family="cpython_314_pep659_v1",
        mode_val="0x15",
        provenance_note="CPython 3.14 PEP 659 quickened bytecode + Stack-RAT + tag_guard_eq + shape_ic_guard + inline CACHE skips",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 0, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_STACK_RAT", "CAP_PMLEN16"],
        stack_rat={"enabled": True, "depth": 16, "local_slots": 16, "temp_ssa_regs": 8, "folding": True},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=2, gmax=16,
    )


# =============================================================================
# 7. T11: lua54_v1 (0x16)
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
    }
    pvm = [
        {"label": "p_lua_iabc", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 5},
        {"op": "EXTRACT", "dst": 0, "src": 1, "offset": 7, "width": 8, "cond_mode": 0},   # A
        {"op": "EXTRACT", "dst": 1, "src": 1, "offset": 16, "width": 8, "cond_mode": 0},  # B
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 24, "width": 8, "cond_mode": 0},  # C
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
    ]
    lut = [
        {"opcode": "0x00", "name": "MOVE", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_MOVE", "category": "lua_vreg"},
        {"opcode": "0x01", "name": "LOADI", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_LOADI", "category": "lua_const"},
        {"opcode": "0x03", "name": "LOADK", "delegate_tier": "emit", "insn_len": 4, "template": "T_LUA_LOADK", "category": "lua_const"},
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
        provenance_note="Lua 5.4 32-bit iABC/iABx/isJ bytecode + VReg-Window + NaN-box tag_guard_eq + GETFIELD shape_ic_guard",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 3, "vreg_win": True, "vreg_acc": False, "vec_vlen256": False},
        hw_caps_req=["CAP_PMLEN16"],
        op_shift=0, op_mask=0x7F, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=4,
    )


# =============================================================================
# 8. T12: js_v8_v1 (0x17) - Live Node v26 V8 Ignition + Wide/ExtraWide ustate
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
        "T_JS_GETNAMEDPROP": _tpl(6, "js_ic", "MEM_LD", uop_class="UOP_LOAD", extra_ops=[map_guard], gmin=4, gmax=10),
        "T_JS_GETKEYEDPROP": _tpl(7, "js_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, gmin=3, gmax=7),
        "T_JS_ADD_SUB": _tpl(8, "js_alu", "ALU_ADD", extra_ops=[smi_guard], gmin=3, gmax=7),
        "T_JS_MUL": _tpl(9, "js_alu", "MD_MUL", uop_class="UOP_MULDIV", extra_ops=[smi_guard], gmin=3, gmax=7),
        "T_JS_BIT_SMI": _tpl(10, "js_alu", "ALU_AND", extra_ops=[smi_guard], gmin=3, gmax=9),
        "T_JS_INC": _tpl(11, "js_alu", "ALU_ADD", extra_ops=[smi_guard], gmin=2, gmax=5),
        "T_JS_TEST_LT": _tpl(12, "js_br", "ALU_SLT", extra_ops=[smi_guard], gmin=4, gmax=8),
        "T_JS_JUMP_LOOP": _tpl(13, "js_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=4, gmax=10),
        "T_JS_JUMP": _tpl(14, "js_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=2, gmax=5),
        "T_JS_JUMP_IF": _tpl(15, "js_br", "BR_EQ", uop_class="UOP_BRANCH", gmin=2, gmax=5),
        "T_JS_RETURN": _tpl(16, "js_br", "BR_RET", uop_class="UOP_BRANCH", gmin=1, gmax=1),
    }

    # ParseVM handles Wide(ustate=1, x2 operand bytes) & ExtraWide(ustate=2, x4 operand bytes) on V8 2-operand (1+2=3B -> 1+4=5B) ops!
    pvm = [
        {"label": "p_js_wide", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 1},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 1}, {"op": "ACCEPT"},
        {"label": "p_js_xwide", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 2},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 1}, {"op": "ACCEPT"},
        # 2-operand scaled op (normal=3B [op, imm8, fbv8], Wide=5B [op, imm16, fbv16], ExtraWide=9B)
        {"label": "p_js_2op_scale", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_js_2op_w"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x02"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_js_2op_xw"},
        {"op": "CONSUME", "aux_imm8": 3}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_js_2op_w", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 5}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_js_2op_xw", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 9}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
    ]

    lut = [
        {"opcode": "0x00", "name": "Wide", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_wide", "template": "T_JS_WIDE_PFX", "category": "js_pfx"},
        {"opcode": "0x01", "name": "ExtraWide", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_xwide", "template": "T_JS_WIDE_PFX", "category": "js_pfx"},
        {"opcode": "0x0B", "name": "Ldar", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_LDAR", "category": "js_acc"},
        {"opcode": "0x0C", "name": "LdaZero", "delegate_tier": "emit", "insn_len": 1, "template": "T_JS_LDAZERO", "category": "js_const"},
        {"opcode": "0x0D", "name": "LdaSmi", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_LDASMI", "category": "js_const"},
        {"opcode": "0x13", "name": "LdaConstant", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_LDACONST", "category": "js_const"},
        {"opcode": "0x33", "name": "GetNamedProperty", "delegate_tier": "emit", "insn_len": 4, "template": "T_JS_GETNAMEDPROP", "category": "js_ic"},
        {"opcode": "0x35", "name": "GetKeyedProperty", "delegate_tier": "emit", "insn_len": 3, "template": "T_JS_GETKEYEDPROP", "category": "js_mem"},
        {"opcode": "0x40", "name": "Add", "delegate_tier": "parsevm", "insn_len": 0 + 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_ADD_SUB", "category": "js_alu"},
        {"opcode": "0x41", "name": "Sub", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_ADD_SUB", "category": "js_alu"},
        {"opcode": "0x42", "name": "Mul", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_MUL", "category": "js_alu"},
        {"opcode": "0x47", "name": "BitwiseXor", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x4D", "name": "AddSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_ADD_SUB", "category": "js_alu"},
        {"opcode": "0x4F", "name": "MulSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_MUL", "category": "js_alu"},
        {"opcode": "0x53", "name": "BitwiseOrSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x55", "name": "BitwiseAndSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x58", "name": "ShiftRightLogicalSmi", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_js_2op_scale", "template": "T_JS_BIT_SMI", "category": "js_alu"},
        {"opcode": "0x59", "name": "Inc", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_INC", "category": "js_alu"},
        {"opcode": "0x77", "name": "TestLessThan", "delegate_tier": "emit", "insn_len": 4, "template": "T_JS_TEST_LT", "category": "js_br"},
        {"opcode": "0x95", "name": "JumpLoop", "delegate_tier": "emit", "insn_len": 4, "template": "T_JS_JUMP_LOOP", "category": "js_br"},
        {"opcode": "0x96", "name": "Jump", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_JUMP", "category": "js_br"},
        {"opcode": "0xA4", "name": "JumpIfToBooleanFalse", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_JUMP_IF", "category": "js_br"},
        {"opcode": "0xA6", "name": "JumpIfFalse", "delegate_tier": "emit", "insn_len": 2, "template": "T_JS_JUMP_IF", "category": "js_br"},
        {"opcode": "0xB7", "name": "Return", "delegate_tier": "emit", "insn_len": 1, "template": "T_JS_RETURN", "category": "js_br"},
        *[{"opcode": f"0x{op:02X}", "name": f"Star{0xD2-op}", "delegate_tier": "emit", "insn_len": 1, "template": "T_JS_STAR", "category": "js_acc"} for op in range(0xC3, 0xD3)],
    ]
    # Note: for parsevm entries above, ParseVM sets ptr=ilen initially; using insn_len=0 is invalid, wait - in p_js_2op_scale we CONSUME 3/5/9 from ptr!
    # Wait: if LUT entry had insn_len=1, ptr starts at 1! So in ParseVM CONSUME should consume (2, 4, 8) OR check `ptr=1` -> CONSUME 2 (=3B), 4 (=5B), 8 (=9B)!
    pvm[6:] = [
        {"label": "p_js_2op_scale", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x01"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_js_2op_w"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x02"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_js_2op_xw"},
        {"op": "CONSUME", "aux_imm8": 2}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_js_2op_w", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_js_2op_xw", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0},
        {"op": "CONSUME", "aux_imm8": 8}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
    ]
    return _base_pack(
        pack_name="js_v8_v1",
        isa_family="v8_ignition_bytecode_v1",
        mode_val="0x17",
        provenance_note="Node V8 Ignition bytecode + VReg-Window + Temp_Acc + Wide/ExtraWide ustate_mode=3 + Smi tag_guard_eq + Map* shape_ic_guard",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 3, "vreg_win": True, "vreg_acc": True, "vec_vlen256": False},
        hw_caps_req=["CAP_LINMEM_GUARD", "CAP_PARSEVM_PREFIX", "CAP_PMLEN16"],
        linmem_guard={"enabled": True, "addr_bits": 32, "guard_width_bits": 66, "page_bytes": 4096},
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=1, gmax=10,
    )


# =============================================================================
# 9. T13: spirv_ml_v1 (0x18) - Binary SPIR-V Shader + ML/TOSA VLEN=256 Tile
# =============================================================================

def build_spirv_ml_pack() -> Dict[str, Any]:
    tpls = {
        "T_SPV_HDR": _tpl(0, "spv_hdr", "BR_NOP", gmin=4, gmax=16),
        "T_SPV_META": _tpl(1, "spv_meta", "BR_NOP", gmin=4, gmax=16),
        "T_SPV_FN": _tpl(2, "spv_cfg", "BR_NOP", gmin=4, gmax=16),
        "T_SPV_LABEL": _tpl(3, "spv_cfg", "BR_NOP", gmin=8, gmax=8),
        "T_SPV_FADD": _tpl(4, "spv_fp", "RVV_VFADD_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=16),
        "T_SPV_FMUL": _tpl(5, "spv_fp", "RVV_VFMUL_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=16),
        "T_SPV_FDOT": _tpl(6, "spv_fp", "RVV_VFMACC_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=16),
        "T_SPV_FCMP": _tpl(7, "spv_fp", "RVV_VMSLT_VV", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=16),
        "T_SPV_MERGE_BR": _tpl(8, "spv_simt", "BR_AUX6_CC", uop_class="UOP_BRANCH", gmin=8, gmax=16),
        "T_SPV_PHI": _tpl(9, "spv_simt", "RVV_VMERGE_VVM", uop_class="UOP_VEC", width="v128_f32", gmin=4, gmax=16),
        "T_SPV_RET": _tpl(10, "spv_cfg", "BR_RET", uop_class="UOP_BRANCH", gmin=4, gmax=8),
        # ML/TOSA VLEN=256 Micro-Tile Descriptors (loop_tile_mac 1..16!)
        "T_TOSA_GEMM_INT8_32X": _tpl(11, "tosa_vlen256", "RVV_VMUL_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_i8",
                                     extra_ops=[{"kind": "loop_tile_mac", "tile_iters": 16, "uop_class": "UOP_VEC", "rva23_op": "RVV_VADD_VV", "width": "v128_i32"}], gmin=8, gmax=8),
        "T_TOSA_CONV2D_INT8_32X": _tpl(12, "tosa_vlen256", "RVV_VMUL_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_i8",
                                       extra_ops=[{"kind": "loop_tile_mac", "tile_iters": 8, "uop_class": "UOP_VEC", "rva23_op": "RVV_VADD_VV", "width": "v128_i32"}], gmin=8, gmax=8),
        "T_TOSA_GEMM_BF16_16X": _tpl(13, "tosa_vlen256", "RVV_VFMACC_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_f32",
                                     extra_ops=[{"kind": "loop_tile_mac", "tile_iters": 16, "uop_class": "UOP_VEC", "rva23_op": "RVV_VFADD_VV", "width": "v128_f32"}], gmin=8, gmax=8),
        "T_TOSA_CONV2D_BF16_16X": _tpl(14, "tosa_vlen256", "RVV_VFMACC_VV", kind="loop_tile_mac", uop_class="UOP_VEC", width="v128_f32",
                                       extra_ops=[{"kind": "loop_tile_mac", "tile_iters": 8, "uop_class": "UOP_VEC", "rva23_op": "RVV_VFADD_VV", "width": "v128_f32"}], gmin=8, gmax=8),
        "T_TOSA_TILE_LOAD": _tpl(15, "tosa_mem", "RVV_VLE8", uop_class="UOP_VEC", width="v128_i8", gmin=8, gmax=8),
        "T_TOSA_TILE_STORE": _tpl(16, "tosa_mem", "RVV_VSE32", uop_class="UOP_VEC", width="v128_i32", gmin=8, gmax=8),
        "T_TOSA_TILE_RET": _tpl(17, "tosa_ctrl", "BR_RET", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=8, gmax=8),
    }

    # ParseVM parses SPIR-V 5-word magic header OR any SPIR-V instruction by word_count = word0[31:16]!
    # Note LUT enters ParseVM with ptr = insn_len = 4; we peek word0 at offset 0 (cond_mode=1) to read wc!
    pvm = [
        {"label": "p_spv_hdr", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 1},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 0x07230203},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_spv_bad"},
        {"op": "CONSUME", "aux_imm8": 16},
        {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_spv_bad", "op": "REJECT", "aux_imm8": 1},

        {"label": "p_spv_by_wc", "op": "PEEK_LE", "dst": 1, "offset": 0, "nbytes": 4, "cond_mode": 1},
        {"op": "EXTRACT", "dst": 2, "src": 1, "offset": 16, "width": 16, "cond_mode": 0},  # wc (words)
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 1}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc1"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 2}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc2"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 3}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc3"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 4}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc4"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 5}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc5"},
        {"op": "TEST_MASK", "src": 2, "cond_mode": 3, "imm32": 7}, {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_wc7"},
        {"op": "REJECT", "aux_imm8": 1},
        {"label": "_wc1", "op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4}, {"op": "ACCEPT"},
        {"label": "_wc2", "op": "CONSUME", "aux_imm8": 4}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_wc3", "op": "CONSUME", "aux_imm8": 8}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_wc4", "op": "CONSUME", "aux_imm8": 12}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_wc5", "op": "CONSUME", "aux_imm8": 16}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
        {"label": "_wc7", "op": "CONSUME", "aux_imm8": 12}, {"op": "CONSUME", "aux_imm8": 12}, {"op": "SET_LEN", "cond_mode": 1}, {"op": "ACCEPT"},
    ]

    lut = [
        {"opcode": "0x03", "name": "spv_magic_hdr", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_hdr", "template": "T_SPV_HDR", "category": "spv_hdr"},
        *[{"opcode": f"0x{op:02X}", "name": f"spv_meta_{op:02x}", "delegate_tier": "parsevm", "insn_len": 4, "parse_entry": "p_spv_by_wc", "template": "T_SPV_META", "category": "spv_meta"} for op in (14, 17, 19, 20, 22, 23, 33, 43)],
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
        # 64-bit ML/TOSA Descriptors (0xE0..0xE6)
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
        provenance_note="Khronos SPIR-V binary SIMT shader (OpDot/OpSelectionMerge) + ML/TOSA 32xINT8/16xBF16 VLEN=256 loop_tile_mac",
        omni_config={"endian_be": False, "pkt_buf_mode": False, "pkt_fast": False, "be_extract": False, "ustate_mode": 3, "vreg_win": True, "vreg_acc": False, "vec_vlen256": True},
        hw_caps_req=["CAP_RVV128", "CAP_AUX6_RENAME", "VEC_SIMD_128B", "FP_IEEE754_F32_F64"],
        op_shift=0, op_mask=0xFF, lut_entries=lut, templates=tpls, parse_vm=pvm, gmin=4, gmax=16,
    )


# =============================================================================
# 10. T14: p4_ebpf_v1 (0x19) - P4_16 Wire Header Graph + fold_csum + RFC 9669 eBPF
# =============================================================================

def build_p4_ebpf_pack() -> Dict[str, Any]:
    tpls = {
        "T_P4_ETH": _tpl(0, "p4_hdr", "ALU_PASSB", uop_class="UOP_LOAD", gmin=14, gmax=14),
        "T_P4_VLAN": _tpl(1, "p4_hdr", "ALU_AND", gmin=4, gmax=4),
        "T_P4_MPLS": _tpl(2, "p4_hdr", "ALU_SRLW", gmin=4, gmax=4),
        "T_P4_IPV4_A": _tpl(3, "p4_l3", "ALU_PASSB", gmin=10, gmax=10),
        "T_P4_IPV4_B_CSUM": _tpl(4, "p4_csum", "ALU_ADD", kind="fold_csum",
                                 extra_ops=[{"kind": "fold_csum", "csum_mode": "rfc1071", "uop_class": "UOP_ALU", "rva23_op": "ALU_ADD", "width": "16b"}], gmin=10, gmax=10),
        "T_P4_IPV6_A": _tpl(5, "p4_l3", "ALU_PASSB", gmin=16, gmax=16),
        "T_P4_IPV6_B": _tpl(6, "p4_l3", "ALU_PASSB", gmin=16, gmax=16),
        "T_P4_IPV6_C": _tpl(7, "p4_l3", "ALU_PASSB", gmin=8, gmax=8),
        "T_P4_SRV6_HDR": _tpl(8, "p4_srv6", "ALU_PASSB", gmin=8, gmax=8),
        "T_P4_SRV6_SID": _tpl(9, "p4_srv6", "MEM_LD", uop_class="UOP_LOAD", gmin=16, gmax=16),
        "T_P4_UDP": _tpl(10, "p4_l4", "ALU_PASSB", gmin=8, gmax=8),
        "T_P4_TCP_A": _tpl(11, "p4_l4", "ALU_PASSB", gmin=16, gmax=16),
        "T_P4_TCP_B": _tpl(12, "p4_l4", "ALU_PASSB", gmin=4, gmax=4),
        "T_P4_QUIC_SHORT": _tpl(13, "p4_quic", "ALU_PASSB", gmin=13, gmax=13),
        # eBPF + RFC 9669 XDP templates
        "T_BPF_ALU64": _tpl(14, "bpf_alu", "ALU_ADD", gmin=8, gmax=8),
        "T_BPF_MOVSX_RFC9669": _tpl(15, "bpf_rfc9669", "ALU_SEXT_B", gmin=8, gmax=8),
        "T_BPF_SDIV_RFC9669": _tpl(16, "bpf_rfc9669", "MD_DIV", uop_class="UOP_MULDIV", gmin=8, gmax=8),
        "T_BPF_LDX": _tpl(17, "bpf_mem", "MEM_LW", kind="linmem_load", uop_class="UOP_LOAD", width="32b", bounds_guard=True, gmin=8, gmax=8),
        "T_BPF_JCC": _tpl(18, "bpf_br", "BR_NE", uop_class="UOP_BRANCH", gmin=8, gmax=8),
        "T_BPF_JA": _tpl(19, "bpf_br", "BR_JAL", uop_class="UOP_BRANCH", gmin=8, gmax=8),
        "T_BPF_EXIT": _tpl(20, "bpf_br", "BR_RET", uop_class="UOP_BRANCH", idx31_is_zero=True, gmin=8, gmax=8),
    }

    # P4 Header State IDs in parse_ustate_q (ustate_mode=3):
    # 0x00=ETH, 0x10=IPV4_A, 0x14=IPV4_B(RFC1071), 0x11=VLAN, 0x12=IPV6_A, 0x15=IPV6_B, 0x16=IPV6_C,
    # 0x13=MPLS, 0x18=SRV6_HDR, 0x19=SRV6_SID0, 0x1A=SRV6_SID1, 0x20=UDP, 0x21=TCP_A, 0x22=TCP_B,
    # 0x24=QUIC_SHORT, 0x3F=HDR_ACCEPT
    # Note: eBPF byte-0 opcodes NEVER use 0x00 or 0x02 (we validate Ethernet MAC byte0 in {0x00, 0x01, 0x02}),
    # so LUT delegates byte0 0x00/0x02 (and ALL ustate != 0 via ParseVM root) into P4 ParseVM!
    pvm: List[Dict[str, Any]] = [
        # Root entry (pc=0) handles all P4 header states ustate != 0 + ETH at ustate=0!
        {"label": "p_p4_root", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x00"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_eth"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x11"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_vlan"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x13"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_mpls"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x10"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv4_a"},
        {"op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x14"},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_s_ipv4_b"},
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

        # State 0x00: Ethernet (14B) -> peek EtherType[12..13] BE (cond_mode=0 SET_LEN=14 ptr-independent)
        {"label": "_s_eth", "op": "PEEK", "dst": 0, "offset": 12, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_ETH"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 14},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_dispatch_etype"},

        # State 0x11: 802.1Q VLAN (4B) -> peek inner EtherType[2..3] BE
        {"label": "_s_vlan", "op": "PEEK", "dst": 0, "offset": 2, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_VLAN"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        # Shared EtherType transition switch
        {"label": "_dispatch_etype", "op": "TEST_MASK", "src": 0, "cond_mode": 3, "imm32": 0x0800},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv4"},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 3, "imm32": 0x8100},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_vlan"},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 3, "imm32": 0x86DD},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv6"},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 3, "imm32": 0x8847},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_mpls"},
        {"op": "REJECT", "aux_imm8": 1},
        {"label": "_nxt_ipv4", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x10}, {"op": "ACCEPT"},
        {"label": "_nxt_vlan", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x11}, {"op": "ACCEPT"},
        {"label": "_nxt_ipv6", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x12}, {"op": "ACCEPT"},
        {"label": "_nxt_mpls", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x13}, {"op": "ACCEPT"},

        # State 0x13: MPLS LSE (4B)
        {"label": "_s_mpls", "op": "PEEK", "dst": 0, "offset": 0, "width": 4, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_MPLS"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 0, "imm32": 0x100},  # BoS bit
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_nxt_mpls"},
        {"op": "PEEK", "dst": 1, "offset": 4, "width": 1, "cond_mode": 1},
        {"op": "EXTRACT", "dst": 1, "src": 1, "offset": 4, "width": 4, "cond_mode": 0},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 6},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv6"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 4},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_nxt_ipv4"},
        {"op": "REJECT", "aux_imm8": 1},

        # State 0x10: IPv4_A (10B) validates ver_ihl==0x45 & peeks proto at byte 9
        {"label": "_s_ipv4_a", "op": "PEEK", "dst": 0, "offset": 0, "width": 1, "cond_mode": 1},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 3, "imm32": 0x45},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_bad_v4"},
        {"op": "PEEK", "dst": 1, "offset": 9, "width": 1, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV4_A"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x14},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 10}, {"op": "ACCEPT"},
        {"label": "_bad_v4", "op": "REJECT", "aux_imm8": 1},

        # State 0x14: IPv4_B (10B, RFC 1071 csum fold) -> UDP (0x20)
        {"label": "_s_ipv4_b", "op": "PEEK", "dst": 0, "offset": 0, "width": 2, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV4_B_CSUM"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x20},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 10}, {"op": "ACCEPT"},

        # States 0x12/0x15/0x17/0x16/0x1B: IPv6 40B split 16 + 16 + 8 tracking nexthdr (17=UDP vs 43=SRv6)!
        {"label": "_s_ipv6_a", "op": "PEEK", "dst": 1, "offset": 6, "width": 1, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV6_A"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 3, "imm32": 43},
        {"op": "BRANCH_FWD", "cond_mode": 1, "target": "_v6a_srv6"},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x15}, {"op": "ACCEPT"},
        {"label": "_v6a_srv6", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x17}, {"op": "ACCEPT"},

        {"label": "_s_ipv6_b_udp", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV6_B"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x16},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},
        {"label": "_s_ipv6_b_srv6", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV6_B"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x1B},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},

        {"label": "_s_ipv6_c_udp", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV6_C"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x20},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},
        {"label": "_s_ipv6_c_srv6", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_IPV6_C"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x18},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},

        # States 0x18/0x19/0x1A: SRv6 8B base + 16B SID0 + 16B SID1 -> TCP
        {"label": "_s_srv6_h", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_SRV6_HDR"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x19},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},
        {"label": "_s_srv6_s0", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_SRV6_SID"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x1A},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},
        {"label": "_s_srv6_s1", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_SRV6_SID"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x21},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},

        # State 0x20: UDP 8B -> if dport==443 and (next_b & 0xC0)==0x40 -> QUIC_SHORT(0x24), else HDR_ACCEPT(0x3F)
        {"label": "_s_udp", "op": "PEEK", "dst": 0, "offset": 2, "width": 2, "cond_mode": 1},
        {"op": "PEEK", "dst": 1, "offset": 8, "width": 1, "cond_mode": 1},
        {"op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_UDP"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8},
        {"op": "TEST_MASK", "src": 0, "cond_mode": 3, "imm32": 443},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_hdr_accept"},
        {"op": "TEST_MASK", "src": 1, "cond_mode": 1, "imm32": (0x40 << 16) | 0xC0},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "_hdr_accept"},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x24}, {"op": "ACCEPT"},

        # States 0x21/0x22: TCP 16B + 4B -> HDR_ACCEPT(0x3F)
        {"label": "_s_tcp_a", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_TCP_A"]["id"] | 0x100)},
        {"op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x22},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 16}, {"op": "ACCEPT"},
        {"label": "_s_tcp_b", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_TCP_B"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 4},
        {"op": "BRANCH_FWD", "cond_mode": 0, "target": "_hdr_accept"},

        # State 0x24: QUIC Short Header (13B) -> HDR_ACCEPT(0x3F)
        {"label": "_s_quic", "op": "SET_FIELD", "dst": 3, "cond_mode": 1, "imm32": (tpls["T_P4_QUIC_SHORT"]["id"] | 0x100)},
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 13},
        {"label": "_hdr_accept", "op": "USTATE_SET", "dst": 3, "cond_mode": 1, "ustate_val": 0x3F}, {"op": "ACCEPT"},

        # Shared eBPF vs active P4 packet gate: if ustate != 0, redirect into p_p4_root!
        {"label": "p_ebpf_or_p4", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x00"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_p4_root"},  #Wait: p_p4_root is backward! Fix with forward jump or put p_ebpf_or_p4 BEFORE p_p4_root!
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},
    ]
    # Note: Ensure ParseVM DAG strictly jumps FORWARD! Place P4 ustate != 0 check at root and let eBPF check inside LUT ONLY when ustate==0!
    # Check: if p_ebpf_or_p4 sits AFTER p_p4_root it cannot jump backward to p_p4_root!
    # Fix cleanly: Move p_ebpf_or_p4 BEFORE p_p4_root (at the top? Wait: pc=0 falls through when ustate != 0!)
    # Look! Put:
    #   pc=0: label="p_ebpf_gate": USTATE_CMP ustate==0 -> if ustate==0: SET_LEN 8; ACCEPT (takes template from LUT!)
    #                              if ustate!=0: falls straight through to pc=4 (p_p4_root)!!
    #   Wait: what if byte0 IS 0x00 or 0x02 (ETH start when ustate==0)? Those LUT entries specify parse_entry="p_p4_root", so they start at pc=4 (skipping p_ebpf_gate!)!
    #   AND any byte0 != 0x00, 0x02 enters `p_ebpf_gate` (if eBPF at ustate=0, accepts 8B eBPF! If inside P4 header graph ustate!=0, falls through to `p_p4_root`!)!!
    #   ZERO backward jumps! Every BRANCH_FWD goes strictly forward!
    pvm_gate = [
        {"label": "p_ebpf_gate", "op": "USTATE_CMP", "dst": 3, "mask": "0xFF", "expect": "0x00"},
        {"op": "BRANCH_FWD", "cond_mode": 2, "target": "p_p4_root"},  # strictly forward!
        {"op": "SET_LEN", "cond_mode": 0, "aux_imm8": 8}, {"op": "ACCEPT"},
    ]
    # Remove the trailing dummy p_ebpf_or_p4 from pvm and prepend pvm_gate!
    pvm = pvm_gate + pvm[:-4]

    lut: List[Dict[str, Any]] = [
        {"opcode": "0x00", "name": "p4_eth_00", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_p4_root", "template": "T_P4_ETH", "category": "p4_hdr"},
        {"opcode": "0x01", "name": "p4_eth_01_mc", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_p4_root", "template": "T_P4_ETH", "category": "p4_hdr"},
        {"opcode": "0x02", "name": "p4_eth_02_la", "delegate_tier": "parsevm", "insn_len": 1, "parse_entry": "p_p4_root", "template": "T_P4_ETH", "category": "p4_hdr"},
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
        provenance_note="P4_16 wire-format packet header parser (ustate_mode=3, fold_csum RFC1071) + RFC 9669 eBPF XDP filter/redirect",
        omni_config={"endian_be": True, "pkt_buf_mode": True, "pkt_fast": True, "be_extract": True, "ustate_mode": 3, "vreg_win": False, "vreg_acc": False, "vec_vlen256": False},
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


if __name__ == "__main__":
    res = emit_and_validate_all_10_packs(write_files=True)
    for k, v in res.items():
        cp = v["compiled"]
        u = cp.utilization
        print(
            f"PACK_PASS {k:<18} mode={cp.sram_lut_mode_val:#04x} hash=0x{cp.pack_hash:08x} "
            f"lut={u['sram_lut_used']} pvm={u['parsevm_used']} tpls={u['templates_used']} "
            f"caps=0x{cp.req_caps:08x} sig={cp.signature_verified}"
        )
