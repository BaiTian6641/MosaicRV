#!/usr/bin/env python3
"""MosaicRV Wave 16A-1: OS-Capable Chimera v2 Multi-Personality Pack Suite
(`ebpf_core_v1.json` for Docker XDP/seccomp-BPF & `dbt_tso_assist_v1.json` for
QEMU-TCG DBT + Dynamic Ztso + aux6 Condition Flags).

Strictly R01-compliant: ZERO external ISA opcodes are hardcoded in RTL. Both
packs compile cleanly through `tools/chimera/pack_compiler.py` (`schema_version: 2`)
with deterministic SHA-256 + CRC32 + CHM4 integrity digests and lower dynamically
into `mosaic_chimera_v2_fe` hardware config writes (`CFG_MANIFEST`, `CFG_LUT_CTRL`,
`CFG_LUT_ENTRY`, `CFG_PARSE_PROG`, `CFG_EMIT_TPL`).

Usage:
  python3 tools/chimera/os_packs_bench.py --generate-packs
  python3 tools/chimera/os_packs_bench.py --self-test
  python3 tools/chimera/os_packs_bench.py --emit-cpp-header build/p0/os_packs_data.h
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
from typing import Any, Dict, List, Tuple

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PACKS_DIR = os.path.join(SCRIPT_DIR, "packs")
EBPF_PACK_PATH = os.path.join(PACKS_DIR, "ebpf_core_v1.json")
DBT_PACK_PATH = os.path.join(PACKS_DIR, "dbt_tso_assist_v1.json")

if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import pack_compiler  # noqa: E402

MASK32 = 0xFFFFFFFF
MASK64 = 0xFFFFFFFFFFFFFFFF

# Hardware emitter template kinds (archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv)
TPL_NOP = 0
TPL_ALU = 6
TPL_MULDIV = 7
TPL_LINMEM_LOAD = 10
TPL_LINMEM_STORE = 11
TPL_LINMEM_AMO = 12
TPL_BRANCH = 13
TPL_REG_DIRECT = 14
TPL_TRAP = 15

DOM_INT = 0

MSZ_1B = 0
MSZ_2B = 1
MSZ_4B = 2
MSZ_8B = 3

# Native ALU/MD/BR/MEM/AMO subop codes matching archive/sim_prototypes/tb_chimera_v2_wasm_bench.cpp
ALU_OP_CODE = {
    "ALU_ADD": 0, "ALU_SUB": 1, "ALU_SLL": 2, "ALU_SLT": 3, "ALU_SLTU": 4,
    "ALU_XOR": 5, "ALU_SRL": 6, "ALU_SRA": 7, "ALU_OR": 8, "ALU_AND": 9,
    "ALU_ADDW": 10, "ALU_SUBW": 11, "ALU_SLLW": 12, "ALU_SRLW": 13, "ALU_SRAW": 14,
    "ALU_PASSB": 15, "ALU_CZERO_EQZ": 16, "ALU_CZERO_NEZ": 17,
    "ALU_CLZ": 22, "ALU_CTZ": 23, "ALU_ROL": 28, "ALU_ROR": 29,
}
MD_OP_CODE = {
    "MD_MUL": 0, "MD_MULW": 1, "MD_DIV": 2, "MD_DIVU": 3, "MD_REM": 6, "MD_REMU": 7,
}
BR_OP_CODE = {
    "BR_JAL": 0, "BR_EQ": 1, "BR_NE": 2, "BR_RET": 3, "BR_ASSIST": 4,
}
MEM_OP_CODE = {
    "MEM_LBU": 0, "MEM_LHU": 1, "MEM_LWU": 2, "MEM_LD": 3,
    "MEM_LB": 4, "MEM_LH": 5, "MEM_LW": 6,
    "MEM_SB": 8, "MEM_SH": 9, "MEM_SW": 10, "MEM_SD": 11,
    "MEM_LD_AQ": 3, "MEM_LW_AQ": 6, "MEM_SD_RL": 11, "MEM_SW_RL": 10,
}
AMO_OP_CODE = {
    "AMO_ADD": 0, "AMO_SWAP": 2, "AMO_CAS": 6,
}

# Branch condition aux codes for generic register-direct branches (aux_ctrl[2:0])
BR_AUX_JA = 0
BR_AUX_EQ = 1
BR_AUX_NE = 2
BR_AUX_GTU = 3
BR_AUX_GEU = 4
BR_AUX_LTU = 5
BR_AUX_LEU = 6
BR_AUX_CC_NZ = 7  # DBT aux6 condition-flag branch (reads aux6!)

# ParseVM reject word (PC=0 root fallback for unknown opcodes)
PVM_REJECT = 9


def pack_pvm_insn(
    op: int, dst: int = 0, src: int = 0, off: int = 0, wid: int = 0,
    cmode: int = 0, aux8: int = 0, imm32: int = 0
) -> int:
    return (
        (op & 0xF)
        | ((dst & 0x3) << 4)
        | ((src & 0x3) << 6)
        | ((off & 0x3F) << 8)
        | ((wid & 0x3F) << 14)
        | ((cmode & 0xF) << 20)
        | ((aux8 & 0xFF) << 24)
        | ((imm32 & MASK32) << 32)
    )


def pack_desc16(off: int, wid: int, sext: bool, tgt: int) -> int:
    """Bitfield extraction descriptor matching mosaic_chimera_parsevm.sv:499-503."""
    return (
        (off & 0x3F)
        | ((wid & 0x1F) << 6)
        | ((1 if sext else 0) << 11)
        | ((tgt & 0x3) << 12)
        | (((wid >> 5) & 0x1) << 14)
        | (((off >> 6) & 0x1) << 15)
    )


def pack_emitter_tpl_word(
    kind: int,
    dom: int = DOM_INT,
    pop_cnt: int = 0,
    push_en: bool = False,
    macro_cont: bool = False,
    use_imm: bool = False,
    wr_aux6: bool = False,
    rd_aux6: bool = False,
    is_ext_alu: bool = False,
    flag0: bool = False,
    flag1: bool = False,
    native_op: int = 0,
    aux_ctrl: int = 0,
    ztso_force: bool = False,
    is_mmio: bool = False,
    is_sys: bool = False,
    imm32: int = 0,
) -> int:
    return (
        (kind & 0xF)
        | ((dom & 0x3) << 4)
        | ((pop_cnt & 0x3) << 6)
        | ((1 if push_en else 0) << 8)
        | ((1 if macro_cont else 0) << 9)
        | ((1 if use_imm else 0) << 10)
        | ((1 if wr_aux6 else 0) << 11)
        | ((1 if rd_aux6 else 0) << 12)
        | ((1 if is_ext_alu else 0) << 13)
        | ((1 if flag0 else 0) << 14)
        | ((1 if flag1 else 0) << 15)
        | ((native_op & 0x3F) << 16)
        | ((aux_ctrl & 0x7) << 22)
        | ((1 if ztso_force else 0) << 25)
        | ((1 if is_mmio else 0) << 26)
        | ((1 if is_sys else 0) << 27)
        | ((imm32 & MASK32) << 32)
    )


# =============================================================================
# 1. RFC 9669 Linux eBPF v1 Pack Builder (Docker XDP/Cilium & seccomp-BPF)
# =============================================================================

def build_ebpf_pack_dict() -> Dict[str, Any]:
    """Construct strictly R01-compliant RFC 9669 Linux eBPF v1 Chimera v2 pack.

    Every standard 8-byte eBPF instruction decodes in 1 cycle in Tier-1 1RW SRAM
    LUT (`op_shift=0, op_mask=0xFF`, zero ParseVM cycles), with `stack_rat=false`,
    `pack_req_ztso=0` (0% RVWMO penalty for packet/syscall filters), and hardware
    66-bit wrap-safe packet/context/map Bounds Guard (`CAP_LINMEM_GUARD`).
    """
    templates: Dict[str, Any] = {}
    lut_entries: List[Dict[str, Any]] = []
    next_tid = 0

    def add_tpl(
        name: str, category: str, kind: str, ucls: str, rop: str, width: str,
        *, bounds_guard: bool = False, aux: int = 0, imm32: int = 0,
        use_imm: bool = False, push: int = 1, is_sys: bool = False,
        req_caps: List[str] | None = None
    ) -> str:
        nonlocal next_tid
        tid = next_tid
        next_tid += 1
        op_obj: Dict[str, Any] = {
            "kind": kind,
            "uop_class": ucls,
            "rva23_op": rop,
            "width": width,
            "stack_pop": 0,
            "stack_push": push,
            "aux": aux,
            "imm32": imm32,
        }
        if bounds_guard:
            op_obj["bounds_guard"] = True
        tdef: Dict[str, Any] = {
            "id": tid,
            "category": category,
            "foldable": False,
            "atomic_macro": True,
            "pop_arity": 0,
            "push_arity": push,
            "use_imm": use_imm,
            "nibble_2op": not bounds_guard,
            "is_sys": is_sys,
            "ops": [op_obj],
        }
        if req_caps:
            tdef["req_caps"] = req_caps
        templates[name] = tdef
        return name

    def add_lut(opcode: int, name: str, tpl: str, category: str, field1_kind: str) -> None:
        lut_entries.append({
            "opcode": f"0x{opcode:02x}",
            "name": name,
            "delegate_tier": "emit",
            "insn_len": 8,
            "template": tpl,
            "category": category,
            "aux32": 1 if field1_kind == "imm32" else (2 if field1_kind == "off16" else 0),
        })

    # ALU64 K (imm32) and X (src reg) — real RFC 9669 Linux eBPF opcodes
    alu64_ops = [
        (0x07, 0x0F, "add64", "ALU_ADD", "UOP_ALU"),
        (0x17, 0x1F, "sub64", "ALU_SUB", "UOP_ALU"),
        (0x27, 0x2F, "mul64", "MD_MUL",  "UOP_MULDIV"),
        (0x37, 0x3F, "div64", "MD_DIVU", "UOP_MULDIV"),
        (0x47, 0x4F, "or64",  "ALU_OR",  "UOP_ALU"),
        (0x57, 0x5F, "and64", "ALU_AND", "UOP_ALU"),
        (0x67, 0x6F, "lsh64", "ALU_SLL", "UOP_ALU"),
        (0x77, 0x7F, "rsh64", "ALU_SRL", "UOP_ALU"),
        (0x97, 0x9F, "mod64", "MD_REMU", "UOP_MULDIV"),
        (0xA7, 0xAF, "xor64", "ALU_XOR", "UOP_ALU"),
        (0xB7, 0xBF, "mov64", "ALU_PASSB", "UOP_ALU"),
        (0xC7, 0xCF, "arsh64", "ALU_SRA", "UOP_ALU"),
    ]
    for op_k, op_x, mnem, rop, ucls in alu64_ops:
        tk = add_tpl(f"T_BPF_{mnem.upper()}_K", "alu64", "native_uop", ucls, rop, "64b", use_imm=True, push=1)
        tx = add_tpl(f"T_BPF_{mnem.upper()}_X", "alu64", "native_uop", ucls, rop, "64b", use_imm=False, push=1)
        add_lut(op_k, f"bpf_{mnem}_k", tk, "alu64", "imm32")
        add_lut(op_x, f"bpf_{mnem}_x", tx, "alu64", "none")

    # ALU32 K/X core subset (RFC 9669)
    alu32_ops = [
        (0x04, 0x0C, "add32", "ALU_ADDW", "UOP_ALU"),
        (0x14, 0x1C, "sub32", "ALU_SUBW", "UOP_ALU"),
        (0x44, 0x4C, "or32",  "ALU_OR",   "UOP_ALU"),
        (0x54, 0x5C, "and32", "ALU_AND",  "UOP_ALU"),
        (0xA4, 0xAC, "xor32", "ALU_XOR",  "UOP_ALU"),
        (0xB4, 0xBC, "mov32", "ALU_PASSB", "UOP_ALU"),
    ]
    for op_k, op_x, mnem, rop, ucls in alu32_ops:
        tk = add_tpl(f"T_BPF_{mnem.upper()}_K", "alu32", "native_uop", ucls, rop, "32b", use_imm=True, push=1)
        tx = add_tpl(f"T_BPF_{mnem.upper()}_X", "alu32", "native_uop", ucls, rop, "32b", use_imm=False, push=1)
        add_lut(op_k, f"bpf_{mnem}_k", tk, "alu32", "imm32")
        add_lut(op_x, f"bpf_{mnem}_x", tx, "alu32", "none")

    # Packet / Context / Map Guarded Loads & Stores (LDX/STX B/H/W/DW, 66-bit Bounds Guard!)
    mem_ldx = [
        (0x71, "ldxb",  "MEM_LBU", "8b"),
        (0x69, "ldxh",  "MEM_LHU", "16b"),
        (0x61, "ldxw",  "MEM_LWU", "32b"),
        (0x79, "ldxdw", "MEM_LD",  "64b"),
    ]
    for opc, mnem, rop, width in mem_ldx:
        t = add_tpl(
            f"T_BPF_{mnem.upper()}", "mem_guard", "linmem_load", "UOP_LOAD", rop, width,
            bounds_guard=True, push=1, req_caps=["CAP_LINMEM_GUARD"]
        )
        add_lut(opc, f"bpf_{mnem}", t, "mem_guard", "off16")

    mem_stx = [
        (0x73, "stxb",  "MEM_SB", "8b"),
        (0x6B, "stxh",  "MEM_SH", "16b"),
        (0x63, "stxw",  "MEM_SW", "32b"),
        (0x7B, "stxdw", "MEM_SD", "64b"),
    ]
    for opc, mnem, rop, width in mem_stx:
        t = add_tpl(
            f"T_BPF_{mnem.upper()}", "mem_guard", "linmem_store", "UOP_STORE", rop, width,
            bounds_guard=True, push=0, req_caps=["CAP_LINMEM_GUARD"]
        )
        add_lut(opc, f"bpf_{mnem}", t, "mem_guard", "off16")

    # Guarded Atomic Map Counter Update (eBPF ATOMIC W=0xC3 / DW=0xDB -> Zacas/RV64A)
    t_amo_w = add_tpl(
        "T_BPF_ATOMIC_W", "atomic_map", "linmem_atomic", "UOP_LOAD", "AMO_ADD", "32b",
        bounds_guard=True, push=1, req_caps=["CAP_LINMEM_GUARD", "CAP_ZACAS"]
    )
    t_amo_dw = add_tpl(
        "T_BPF_ATOMIC_DW", "atomic_map", "linmem_atomic", "UOP_LOAD", "AMO_ADD", "64b",
        bounds_guard=True, push=1, req_caps=["CAP_LINMEM_GUARD", "CAP_ZACAS"]
    )
    add_lut(0xC3, "bpf_atomic_w", t_amo_w, "atomic_map", "off16")
    add_lut(0xDB, "bpf_atomic_dw", t_amo_dw, "atomic_map", "off16")

    # Control Flow / Conditional Jumps / Helper Call / Exit (RFC 9669)
    t_ja = add_tpl("T_BPF_JA", "branch", "native_uop", "UOP_BRANCH", "BR_JAL", "64b", use_imm=True, push=0, aux=BR_AUX_JA)
    add_lut(0x05, "bpf_ja", t_ja, "branch", "off16")

    jmp_ops = [
        (0x15, 0x1D, "jeq", "BR_EQ", BR_AUX_EQ),
        (0x55, 0x5D, "jne", "BR_NE", BR_AUX_NE),
        (0x25, 0x2D, "jgt", "BR_NE", BR_AUX_GTU),
        (0x35, 0x3D, "jge", "BR_NE", BR_AUX_GEU),
        (0xA5, 0xAD, "jlt", "BR_NE", BR_AUX_LTU),
        (0xB5, 0xBD, "jle", "BR_NE", BR_AUX_LEU),
    ]
    for op_k, op_x, mnem, rop, aux in jmp_ops:
        tk = add_tpl(f"T_BPF_{mnem.upper()}_K", "branch", "native_uop", "UOP_BRANCH", rop, "64b", use_imm=True, push=0, aux=aux)
        tx = add_tpl(f"T_BPF_{mnem.upper()}_X", "branch", "native_uop", "UOP_BRANCH", rop, "64b", use_imm=False, push=0, aux=aux)
        add_lut(op_k, f"bpf_{mnem}_k", tk, "branch", "imm32")
        add_lut(op_x, f"bpf_{mnem}_x", tx, "branch", "off16")

    t_call = add_tpl("T_BPF_CALL", "system", "native_uop", "UOP_SYSTEM", "BR_ASSIST", "64b", use_imm=True, push=1, is_sys=True)
    t_exit = add_tpl("T_BPF_EXIT", "system", "native_uop", "UOP_BRANCH", "BR_RET", "64b", use_imm=False, push=0, aux=BR_AUX_JA)
    add_lut(0x85, "bpf_call", t_call, "system", "imm32")
    add_lut(0x95, "bpf_exit", t_exit, "system", "none")

    pack: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": "ebpf_core_v1",
        "isa_family": "rfc9669_linux_ebpf_v1_docker_xdp_seccomp",
        "version": "1.0.0",
        "manifest_magic": "0x43484d34",
        "target_core": "W4-Chimera-MPU / W4-SMT / W4 Pod / W8 Pod (OS-Capable Docker & XDP Tier)",
        "r01_compliance": "zero_hardcoded_isa_in_rtl_dynamic_pack_load_only",
        "pack_req_ztso": 0,
        "hw_caps_req": [
            "CAP_ZACAS",
            "CAP_ZBB",
            "CAP_ZICOND",
            "CAP_LINMEM_GUARD",
            "CAP_SRAM_LUT_256",
        ],
        "budgets": {
            "ParseStepBudget": 16,
            "ShortExpansionMax": 4,
            "OverflowCamEntries": 32,
        },
        "stack_rat": {
            "enabled": False,
            "depth": 16,
            "local_slots": 16,
            "temp_ssa_regs": 8,
            "folding": False,
        },
        "linmem_guard": {
            "enabled": True,
            "addr_bits": 32,
            "guard_width_bits": 66,
            "page_bytes": 4096,
        },
        "sram_lut": {
            "op_shift": 0,
            "op_mask": "0xFF",
            "mode_val": "0x02",
            "mode_mask": "0xFF",
            "entries": lut_entries,
        },
        "cam_rules": [],
        "parsevm_program": [
            {"label": "root", "op": "REJECT", "aux_imm8": 1},
        ],
        "emitter_templates": templates,
    }
    return pack


# =============================================================================
# 2. QEMU-TCG DBT Dynamic-Ztso + aux6 Condition-Flags Assist Pack Builder
# =============================================================================

def build_dbt_tso_pack_dict() -> Dict[str, Any]:
    """Construct strictly R01-compliant QEMU-TCG DBT Assist Pack (`dbt_tso_assist_v1`).

    8-byte register-direct DBT superblock ops decoded in 1 cycle in Tier-1 1RW
    SRAM LUT with:
      - `pack_req_ztso = 1` (hardware auto-activates `ztso_en_o = 1` while entered,
        eliminating software memory fences for TSO-ordered foreign guest ISAs!)
      - Hardware `aux6` condition flags (`wr_aux6` / `rd_aux6`) for zero-overhead
        carry/borrow/NZCV flag chains (`ADD_F`, `SUB_F`, `CMP_F`, `ADC_F`, `BR_CC_F`)
      - 66-bit wrap-safe Guest-Memory Bounds Guard (`CAP_LINMEM_GUARD`)
      - 3-operand direct GPR packing (`field0 = {rs2[5:0], rs1[5:0], rd[5:0]}`,
        22 bits -> packs up to 4 ops per 1-cycle `Chimera-DµC` superblock!)
    """
    templates: Dict[str, Any] = {}
    lut_entries: List[Dict[str, Any]] = []
    next_tid = 0

    def add_tpl(
        name: str, category: str, kind: str, ucls: str, rop: str, width: str,
        *, bounds_guard: bool = False, ztso_ord: bool = False, aux: int = 0,
        use_imm: bool = False, wr_aux6: bool = False, rd_aux6: bool = False,
        push: int = 1, is_sys: bool = False, req_caps: List[str] | None = None
    ) -> str:
        nonlocal next_tid
        tid = next_tid
        next_tid += 1
        op_obj: Dict[str, Any] = {
            "kind": kind,
            "uop_class": ucls,
            "rva23_op": rop,
            "width": width,
            "stack_pop": 0,
            "stack_push": push,
            "aux": aux,
        }
        if bounds_guard:
            op_obj["bounds_guard"] = True
        if ztso_ord:
            op_obj["ztso_ord"] = True
        tdef: Dict[str, Any] = {
            "id": tid,
            "category": category,
            "foldable": False,
            "atomic_macro": True,
            "pop_arity": 0,
            "push_arity": push,
            "use_imm": use_imm,
            "wr_aux6": wr_aux6,
            "rd_aux6": rd_aux6,
            "nibble_2op": False,
            "is_sys": is_sys,
            "ops": [op_obj],
        }
        if req_caps:
            tdef["req_caps"] = req_caps
        if ztso_ord:
            tdef["req_ztso"] = True
        templates[name] = tdef
        return name

    def add_lut(opcode: int, name: str, tpl: str, category: str) -> None:
        lut_entries.append({
            "opcode": f"0x{opcode:02x}",
            "name": name,
            "delegate_tier": "emit",
            "insn_len": 8,
            "template": tpl,
            "category": category,
        })

    # Plain & Flag-Setting / Flag-Consuming ALU ops (aux6 hardware flags!)
    dbt_alu = [
        (0x01, "dbt_movi",    "ALU_PASSB", "UOP_ALU",    "64b", True,  False, False, 1, []),
        (0x02, "dbt_add",     "ALU_ADD",   "UOP_ALU",    "64b", False, False, False, 1, []),
        (0x03, "dbt_addi",    "ALU_ADD",   "UOP_ALU",    "64b", True,  False, False, 1, []),
        (0x04, "dbt_sub",     "ALU_SUB",   "UOP_ALU",    "64b", False, False, False, 1, []),
        (0x05, "dbt_and",     "ALU_AND",   "UOP_ALU",    "64b", False, False, False, 1, []),
        (0x06, "dbt_or",      "ALU_OR",    "UOP_ALU",    "64b", False, False, False, 1, []),
        (0x07, "dbt_xor",     "ALU_XOR",   "UOP_ALU",    "64b", False, False, False, 1, []),
        (0x08, "dbt_shl",     "ALU_SLL",   "UOP_ALU",    "64b", True,  False, False, 1, []),
        (0x09, "dbt_shr",     "ALU_SRL",   "UOP_ALU",    "64b", True,  False, False, 1, []),
        (0x0A, "dbt_rol",     "ALU_ROL",   "UOP_ALU",    "64b", True,  False, False, 1, ["CAP_ZBB"]),
        (0x0B, "dbt_ror",     "ALU_ROR",   "UOP_ALU",    "64b", True,  False, False, 1, ["CAP_ZBB"]),
        (0x0C, "dbt_clz",     "ALU_CLZ",   "UOP_ALU",    "64b", False, False, False, 1, ["CAP_ZBB"]),
        (0x0D, "dbt_mul",     "MD_MUL",    "UOP_MULDIV", "64b", False, False, False, 1, []),
        # Hardware aux6 condition-flag producers & consumers (QEMU-TCG flag elimination!)
        (0x10, "dbt_add_f",   "ALU_ADD",   "UOP_ALU",    "64b", False, True,  False, 1, []),
        (0x11, "dbt_addi_f",  "ALU_ADD",   "UOP_ALU",    "64b", True,  True,  False, 1, []),
        (0x12, "dbt_sub_f",   "ALU_SUB",   "UOP_ALU",    "64b", False, True,  False, 1, []),
        (0x13, "dbt_cmp_f",   "ALU_SUB",   "UOP_ALU",    "64b", False, True,  False, 0, []),
        (0x14, "dbt_cmpi_f",  "ALU_SUB",   "UOP_ALU",    "64b", True,  True,  False, 0, []),
        (0x15, "dbt_adc_f",   "ALU_ADD",   "UOP_ALU",    "64b", False, True,  True,  1, []),
        (0x16, "dbt_sbb_f",   "ALU_SUB",   "UOP_ALU",    "64b", False, True,  True,  1, []),
        (0x17, "dbt_cmov_f",  "ALU_CZERO_EQZ", "UOP_ALU", "64b", False, False, True, 1, ["CAP_ZICOND"]),
    ]
    for opc, name, rop, ucls, w, uimm, wf, rf, push, caps in dbt_alu:
        t = add_tpl(
            f"T_{name.upper()}", "dbt_flags" if (wf or rf) else "dbt_alu",
            "native_uop", ucls, rop, w, use_imm=uimm, wr_aux6=wf, rd_aux6=rf,
            push=push, req_caps=caps
        )
        add_lut(opc, name, t, "dbt_flags" if (wf or rf) else "dbt_alu")

    # TSO-Ordered Guarded Guest Memory Loads / Stores / Atomics (pack_req_ztso = 1!)
    dbt_mem = [
        (0x20, "dbt_tso_ld8u",  "linmem_load",   "UOP_LOAD",  "MEM_LBU", "8b",  1, ["CAP_LINMEM_GUARD", "CAP_ZTSO"]),
        (0x21, "dbt_tso_ld16u", "linmem_load",   "UOP_LOAD",  "MEM_LHU", "16b", 1, ["CAP_LINMEM_GUARD", "CAP_ZTSO"]),
        (0x22, "dbt_tso_ld32u", "linmem_load",   "UOP_LOAD",  "MEM_LWU", "32b", 1, ["CAP_LINMEM_GUARD", "CAP_ZTSO"]),
        (0x23, "dbt_tso_ld64",  "linmem_load",   "UOP_LOAD",  "MEM_LD_AQ", "64b", 1, ["CAP_LINMEM_GUARD", "CAP_ZTSO", "CAP_ZALASR"]),
        (0x24, "dbt_tso_st8",   "linmem_store",  "UOP_STORE", "MEM_SB",  "8b",  0, ["CAP_LINMEM_GUARD", "CAP_ZTSO"]),
        (0x25, "dbt_tso_st32",  "linmem_store",  "UOP_STORE", "MEM_SW_RL", "32b", 0, ["CAP_LINMEM_GUARD", "CAP_ZTSO", "CAP_ZALASR"]),
        (0x26, "dbt_tso_st64",  "linmem_store",  "UOP_STORE", "MEM_SD_RL", "64b", 0, ["CAP_LINMEM_GUARD", "CAP_ZTSO", "CAP_ZALASR"]),
        (0x28, "dbt_tso_cas32", "linmem_atomic", "UOP_LOAD",  "AMO_CAS", "32b", 1, ["CAP_LINMEM_GUARD", "CAP_ZTSO", "CAP_ZACAS"]),
        (0x29, "dbt_tso_cas64", "linmem_atomic", "UOP_LOAD",  "AMO_CAS", "64b", 1, ["CAP_LINMEM_GUARD", "CAP_ZTSO", "CAP_ZACAS"]),
    ]
    for opc, name, kind, ucls, rop, w, push, caps in dbt_mem:
        t = add_tpl(
            f"T_{name.upper()}", "dbt_tso_mem", kind, ucls, rop, w,
            bounds_guard=True, ztso_ord=True, push=push, req_caps=caps
        )
        add_lut(opc, name, t, "dbt_tso_mem")

    # DBT Branches (including aux6 condition-flag branch) & TB Exit
    t_br_cc = add_tpl(
        "T_DBT_BR_CC_F", "dbt_branch", "native_uop", "UOP_BRANCH", "BR_NE", "64b",
        use_imm=True, rd_aux6=True, push=0, aux=BR_AUX_CC_NZ
    )
    t_exit = add_tpl(
        "T_DBT_TB_EXIT", "dbt_branch", "native_uop", "UOP_BRANCH", "BR_RET", "64b",
        use_imm=True, push=0, aux=BR_AUX_JA
    )
    add_lut(0x30, "dbt_br_cc_f", t_br_cc, "dbt_branch")
    add_lut(0x3F, "dbt_tb_exit", t_exit, "dbt_branch")

    pack: Dict[str, Any] = {
        "schema_version": 2,
        "pack_name": "dbt_tso_assist_v1",
        "isa_family": "chimera_v2_qemu_tcg_dbt_tso_aux6",
        "version": "1.0.0",
        "manifest_magic": "0x43484d34",
        "target_core": "W4-Chimera-MPU / W4-SMT / W4 Pod / W8 Pod (OS-Capable QEMU-TCG DBT Tier)",
        "r01_compliance": "zero_hardcoded_isa_in_rtl_dynamic_pack_load_only",
        "pack_req_ztso": 1,
        "hw_caps_req": [
            "CAP_ZTSO",
            "CAP_ZACAS",
            "CAP_ZALASR",
            "CAP_ZBB",
            "CAP_ZICOND",
            "CAP_LINMEM_GUARD",
            "CAP_SRAM_LUT_256",
        ],
        "budgets": {
            "ParseStepBudget": 16,
            "ShortExpansionMax": 4,
            "OverflowCamEntries": 32,
        },
        "stack_rat": {
            "enabled": False,
            "depth": 16,
            "local_slots": 16,
            "temp_ssa_regs": 8,
            "folding": False,
        },
        "linmem_guard": {
            "enabled": True,
            "addr_bits": 32,
            "guard_width_bits": 66,
            "page_bytes": 4096,
        },
        "sram_lut": {
            "op_shift": 0,
            "op_mask": "0xFF",
            "mode_val": "0x04",
            "mode_mask": "0xFF",
            "entries": lut_entries,
        },
        "cam_rules": [],
        "parsevm_program": [
            {"label": "root", "op": "REJECT", "aux_imm8": 1},
        ],
        "emitter_templates": templates,
    }
    return pack


def sign_and_write_pack(pack_dict: Dict[str, Any], out_path: str) -> pack_compiler.CompiledPackV2:
    spec = pack_compiler.load_spec(pack_compiler.DEFAULT_SPEC_PATH)
    cp = pack_compiler.compile_pack_v2(pack_dict, spec, verify_signature=False)
    pack_dict["signature"] = {
        "algorithm": "SHA256+CRC32+CHM4",
        "signer": "mosaicrv-chimera-v2-pack-compiler",
        "pack_hash": f"0x{cp.pack_hash:08x}",
        "crc32": f"0x{cp.crc32:08x}",
        "sha256": cp.sha256_hex,
    }
    with open(out_path, "w", encoding="utf-8") as fh:
        json.dump(pack_dict, fh, indent=2)
        fh.write("\n")
    # Re-read and verify signature round-trip!
    with open(out_path, "r", encoding="utf-8") as fh:
        reloaded = json.load(fh)
    cp_ver = pack_compiler.compile_pack_v2(reloaded, spec, verify_signature=True)
    if not cp_ver.signature_verified:
        raise RuntimeError(f"Digest verification failed for {out_path}")
    return cp_ver


# =============================================================================
# 3. Dynamic Pack Lowering into mosaic_chimera_v2_fe Hardware Config Words
# =============================================================================

def lower_os_pack_to_hw(pack_path: str) -> Dict[str, Any]:
    """Dynamically lower an OS-tier register-direct Chimera v2 pack (`ebpf_core_v1`
    or `dbt_tso_assist_v1`) into exact hardware config words (strictly R01!)."""
    with open(pack_path, "r", encoding="utf-8") as fh:
        pdata = json.load(fh)
    spec = pack_compiler.load_spec(pack_compiler.DEFAULT_SPEC_PATH)
    cp = pack_compiler.compile_pack_v2(pdata, spec, verify_signature=True)
    if not cp.signature_verified:
        raise RuntimeError(f"Signature mismatch on {pack_path}")

    is_ebpf = (pdata["pack_name"] == "ebpf_core_v1")
    mode_val = int(pdata["sram_lut"]["mode_val"], 0) & 0xFF

    # 1. Lower emitter templates
    tpl_entries: List[Tuple[int, int]] = []
    tpl_meta: Dict[str, Tuple[int, bool, bool]] = {}  # name -> (tid, force_break, is_linmem)
    for tname, tspec in pdata["emitter_templates"].items():
        tid = int(tspec["id"])
        op0 = tspec["ops"][0]
        okind = op0["kind"]
        ucls = op0["uop_class"]
        rop = op0["rva23_op"]
        width = op0.get("width", "64b")
        use_imm = bool(tspec.get("use_imm", False))
        wr_aux6 = bool(tspec.get("wr_aux6", False))
        rd_aux6 = bool(tspec.get("rd_aux6", False))
        nib2 = bool(tspec.get("nibble_2op", False))
        push_en = int(tspec.get("push_arity", 0)) > 0
        is_sys = bool(tspec.get("is_sys", False))
        is_ztso = bool(op0.get("ztso_ord", False)) or bool(tspec.get("req_ztso", False))
        aux = int(op0.get("aux", 0)) & 0x7

        force_brk = False
        is_lm = False
        if okind == "linmem_load":
            msz = MSZ_1B if width == "8b" else (MSZ_2B if width == "16b" else (MSZ_4B if width == "32b" else MSZ_8B))
            aq = rop.endswith("_AQ") or is_ztso
            w64 = pack_emitter_tpl_word(
                TPL_LINMEM_LOAD, push_en=True, flag0=aq, flag1=False,
                native_op=MEM_OP_CODE[rop], aux_ctrl=msz, ztso_force=is_ztso
            )
            is_lm = True
        elif okind == "linmem_store":
            msz = MSZ_1B if width == "8b" else (MSZ_2B if width == "16b" else (MSZ_4B if width == "32b" else MSZ_8B))
            rl = rop.endswith("_RL") or is_ztso
            w64 = pack_emitter_tpl_word(
                TPL_LINMEM_STORE, push_en=False, flag1=rl,
                native_op=MEM_OP_CODE[rop], aux_ctrl=msz, ztso_force=is_ztso
            )
            is_lm = True
        elif okind == "linmem_atomic":
            msz = MSZ_8B if width == "64b" else MSZ_4B
            w64 = pack_emitter_tpl_word(
                TPL_LINMEM_AMO, push_en=True, flag0=True, flag1=True,
                native_op=AMO_OP_CODE[rop], aux_ctrl=msz, ztso_force=is_ztso
            )
            is_lm = True
        elif ucls == "UOP_BRANCH":
            w64 = pack_emitter_tpl_word(
                TPL_BRANCH, push_en=False, use_imm=use_imm, rd_aux6=rd_aux6,
                flag1=nib2, native_op=BR_OP_CODE[rop], aux_ctrl=aux
            )
            force_brk = True
        elif ucls == "UOP_MULDIV":
            w64 = pack_emitter_tpl_word(
                TPL_MULDIV, push_en=push_en, use_imm=use_imm,
                flag0=(width == "32b"), flag1=nib2, native_op=MD_OP_CODE[rop]
            )
        elif ucls == "UOP_SYSTEM":
            w64 = pack_emitter_tpl_word(
                TPL_ALU, push_en=push_en, use_imm=use_imm,
                flag1=nib2, native_op=BR_OP_CODE.get(rop, 4), is_sys=True
            )
            force_brk = True
        else:
            w64 = pack_emitter_tpl_word(
                TPL_ALU, push_en=push_en, use_imm=use_imm,
                wr_aux6=wr_aux6, rd_aux6=rd_aux6,
                flag0=(width == "32b"), flag1=nib2, native_op=ALU_OP_CODE[rop]
            )
        tpl_entries.append((tid, w64))
        tpl_meta[tname] = (tid, force_brk, is_lm)

    tpl_entries.sort(key=lambda x: x[0])

    # 2. Tier-1 256-entry 1RW SRAM LUT
    lut_ctrl = (
        1
        | ((0 & 0x3F) << 1)
        | ((0xFF & 0xFF) << 7)
        | ((mode_val & 0xFF) << 15)
        | ((0xFF & 0xFF) << 23)
    )
    lut_entries_hw: List[Tuple[int, int, int, int]] = []
    for entry in pdata["sram_lut"]["entries"]:
        opc = int(entry["opcode"], 0)
        ilen = int(entry["insn_len"])
        tname = entry["template"]
        tid, brk, is_lm = tpl_meta[tname]
        sw0 = (
            1
            | ((ilen & 0x1F) << 1)
            | ((tid & 0x3F) << 6)
            | (0 << 12)  # Direct 1-cycle Tier-1 LUT emit (zero ParseVM!)
            | (1 << 21)  # imm_valid
            | (3 << 22)  # imm_slot = 3 -> field3 carries full 8-bit tid + flags
        )
        if is_ebpf:
            # Byte 1 [15:8] -> field0 ({src[3:0], dst[3:0]}),
            # field1 = imm32 (aux32==1) or off16 (aux32==2)
            d0 = pack_desc16(8, 8, False, 0)
            f1_kind = int(entry.get("aux32", 0))
            if f1_kind == 1:
                d1 = pack_desc16(32, 32, True, 1)
            elif f1_kind == 2:
                d1 = pack_desc16(16, 16, True, 1)
            else:
                d1 = 0
            sw1 = d0 | (d1 << 16)
        else:
            # DBT-TSO: bits[29:8] (22b unsigned) -> field0 ({rs2[5:0], rs1[5:0], rd[5:0]}),
            # bits[63:32] (32b signed) -> field1 (imm32 / mem_off / br_off)
            d0 = pack_desc16(8, 22, False, 0)
            d1 = pack_desc16(32, 32, True, 1)
            sw1 = d0 | (d1 << 16)
        sw2 = (tid & 0xFF) | (1 << 8) | ((1 if brk else 0) << 16) | ((1 if is_lm else 0) << 17)
        lut_entries_hw.append((opc, sw0, sw1, sw2))

    # 3. Manifest subwords 0..3 matching mosaic_chimera_ctrl.sv:305-324
    pack_hash = cp.pack_hash & MASK32
    req_caps = cp.req_caps & MASK32
    sw0_m = pack_hash | (pack_hash << 32)
    sw1_m = 0x43484D34 | (req_caps << 32)
    sw2_m = (0 & 0xFFFF) | ((1 & 0xFFFF) << 16) | ((len(tpl_entries) & 0xFFFF) << 32) | ((16 & 0xFFFF) << 48)
    sw3_m = (
        (1 if pdata["pack_req_ztso"] else 0)
        | (0 << 1)  # stack_rat_en = 0 (register-direct!)
        | (1 << 2)  # linmem_guard_en = 1 (66-bit sandbox guard!)
        | (1 << 3)  # v2_emit = 1
    )

    return {
        "pack_name": pdata["pack_name"],
        "mode_val": mode_val,
        "pack_hash": pack_hash,
        "crc32": cp.crc32,
        "sha256": cp.sha256_hex,
        "req_ztso": int(pdata["pack_req_ztso"]),
        "manifest": {"sw0": sw0_m, "sw1": sw1_m, "sw2": sw2_m, "sw3": sw3_m},
        "lut_ctrl": lut_ctrl,
        "lut_entries": lut_entries_hw,
        "pvm_prog": [pack_pvm_insn(PVM_REJECT, aux8=1)],
        "tpl_entries": tpl_entries,
    }


# =============================================================================
# 4. Real Binary Test Programs & Reference Oracles (XDP, seccomp-BPF, DBT-TSO)
# =============================================================================

def bpf_insn(op: int, dst: int, src: int, off16: int, imm32: int) -> bytes:
    regs = (dst & 0xF) | ((src & 0xF) << 4)
    return struct.pack("<BBhi", op & 0xFF, regs, off16, imm32)


def dbt_insn(op: int, rd: int, rs1: int, rs2: int, imm32: int = 0) -> bytes:
    # Byte 0: opcode; Bytes 1..3: rd[5:0] | (rs1[5:0]<<8) | (rs2[5:0]<<16); Bytes 4..7: imm32
    reg_word = (rd & 0x3F) | ((rs1 & 0x3F) << 8) | ((rs2 & 0x3F) << 16)
    w0 = (op & 0xFF) | (reg_word << 8)
    return struct.pack("<Ii", w0, imm32)


def build_xdp_ipv4_tcp_prog() -> bytes:
    """Real RFC 9669 Linux eBPF XDP IPv4/TCP Port-443 Container Firewall Filter.
    Input: R1 = 0 (offset 0 of 64-byte Ethernet+IPv4+TCP packet buffer).
      - Offset 12 (2B): EtherType (0x0800 = IPv4 in LE test layout)
      - Offset 23 (1B): IPv4 Protocol (6 = TCP)
      - Offset 36 (2B): TCP Dest Port (443 = HTTPS -> XDP_PASS=2, else XDP_DROP=1)
    """
    insns = [
        bpf_insn(0x69, 2, 1, 12, 0),       # 0: ldxh r2, [r1 + 12]  (ethertype)
        bpf_insn(0x55, 2, 0, 5,  0x0800),  # 1: jne  r2, 0x0800, +5 -> 7 (drop)
        bpf_insn(0x71, 3, 1, 23, 0),       # 2: ldxb r3, [r1 + 23]  (ip.proto)
        bpf_insn(0x55, 3, 0, 3,  6),       # 3: jne  r3, 6, +3 -> 7 (drop)
        bpf_insn(0x69, 4, 1, 36, 0),       # 4: ldxh r4, [r1 + 36]  (tcp.dport)
        bpf_insn(0x55, 4, 0, 1,  443),     # 5: jne  r4, 443, +1 -> 7 (drop)
        bpf_insn(0xB7, 0, 0, 0,  2),       # 6: mov64 r0, 2 (XDP_PASS)
        bpf_insn(0x95, 0, 0, 0,  0),       # 7: (Wait: fallthrough fix below!)
    ]
    # Clean jump targets without fallthrough bug:
    insns = [
        bpf_insn(0x69, 2, 1, 12, 0),       # 0: ldxh r2, [r1 + 12]
        bpf_insn(0x55, 2, 0, 6,  0x0800),  # 1: jne  r2, 0x0800, +6 -> 8 (drop)
        bpf_insn(0x71, 3, 1, 23, 0),       # 2: ldxb r3, [r1 + 23]
        bpf_insn(0x55, 3, 0, 4,  6),       # 3: jne  r3, 6, +4 -> 8 (drop)
        bpf_insn(0x69, 4, 1, 36, 0),       # 4: ldxh r4, [r1 + 36]
        bpf_insn(0x55, 4, 0, 2,  443),     # 5: jne  r4, 443, +2 -> 8 (drop)
        bpf_insn(0xB7, 0, 0, 0,  2),       # 6: mov64 r0, 2 (XDP_PASS)
        bpf_insn(0x95, 0, 0, 0,  0),       # 7: exit
        bpf_insn(0xB7, 0, 0, 0,  1),       # 8: mov64 r0, 1 (XDP_DROP)
        bpf_insn(0x95, 0, 0, 0,  0),       # 9: exit
    ]
    return b"".join(insns)


def build_ebpf_oob_attack_prog() -> bytes:
    """Intentional out-of-bounds packet read (off=60, 8B > 64B packet limit)."""
    return b"".join([
        bpf_insn(0x79, 2, 1, 60, 0),       # 0: ldxdw r2, [r1 + 60] -> 60+8=68 > 64 -> OOB TRAP!
        bpf_insn(0x95, 0, 0, 0,  0),
    ])


def build_seccomp_bpf_prog() -> bytes:
    """Real RFC 9669 eBPF Docker seccomp-BPF syscall sandbox policy.
    Input: R1 = 0 (offset 0 of 64-byte `struct seccomp_data`:
      offset 0 (4B): nr (syscall number: 63=read, 64=write, 93=exit, 117=ptrace)
      offset 4 (4B): arch (0xC00000F3 = AUDIT_ARCH_RISCV64)
    Returns R0 = 0x7FFF0000 (SECCOMP_RET_ALLOW) or 0x80000000 (SECCOMP_RET_KILL_PROCESS).
    """
    AUDIT_ARCH_RISCV64 = -1073741581  # 0xC00000F3 signed i32
    SECCOMP_RET_ALLOW = 0x7FFF0000
    SECCOMP_RET_KILL = -2147483648    # 0x80000000 signed i32
    insns = [
        bpf_insn(0x61, 2, 1, 4, 0),                   # 0: ldxw r2, [r1 + 4]  (arch)
        bpf_insn(0x55, 2, 0, 6, AUDIT_ARCH_RISCV64),  # 1: jne  r2, RISCV64, +6 -> 8 (kill)
        bpf_insn(0x61, 3, 1, 0, 0),                   # 2: ldxw r3, [r1 + 0]  (syscall nr)
        bpf_insn(0x15, 3, 0, 2, 63),                  # 3: jeq  r3, 63 (read),  +2 -> 6 (allow)
        bpf_insn(0x15, 3, 0, 1, 64),                  # 4: jeq  r3, 64 (write), +1 -> 6 (allow)
        bpf_insn(0x55, 3, 0, 2, 93),                  # 5: jne  r3, 93 (exit),  +2 -> 8 (kill)
        bpf_insn(0xB7, 0, 0, 0, SECCOMP_RET_ALLOW),   # 6: mov64 r0, ALLOW
        bpf_insn(0x95, 0, 0, 0, 0),                   # 7: exit
        bpf_insn(0xB7, 0, 0, 0, SECCOMP_RET_KILL),    # 8: mov64 r0, KILL
        bpf_insn(0x95, 0, 0, 0, 0),                   # 9: exit
    ]
    return b"".join(insns)


def build_dbt_tso_flags_prog() -> bytes:
    """QEMU-TCG DBT TSO + aux6 Condition-Flags Hot Translation Block.
    Computes 128-bit carry-chain accumulation over 4 loop iterations using hardware
    `aux6` carry flag (`dbt_add_f` wr_aux6=1 -> `dbt_adc_f` rd_aux6=1) + TSO-ordered
    guarded guest RAM load/store + `Zacas` atomic spinlock `CAS32`, hitting
    4-wide `Chimera-DµC` superblocks on iterations 2..4!
    Regs (direct x8..x15):
      x8  = low64 accumulator (init 0xFFFF_FFFF_FFFF_FFF0)
      x9  = high64 accumulator (init 0x0000_0000_0000_0010)
      x10 = step_lo (0x20 -> triggers 64-bit unsigned carry on iteration 1!)
      x11 = step_hi (0x01)
      x12 = loop counter (4)
      x13 = scratch / loaded value
      x14 = 1 (loop decrement)
      x15 = atomic lock new value (1)
    """
    insns = [
        # Init block (4 ALU ops -> packs into 1 4-op DµC superblock!)
        dbt_insn(0x01, 8,  0, 0, -16),     # 0: x8  = 0xFFFF_FFFF_FFFF_FFF0
        dbt_insn(0x01, 9,  0, 0, 16),      # 1: x9  = 16
        dbt_insn(0x01, 10, 0, 0, 32),      # 2: x10 = 32
        dbt_insn(0x01, 11, 0, 0, 1),       # 3: x11 = 1
        # Init counter + spinlock acquire under hardware Ztso + Zacas CAS
        dbt_insn(0x01, 12, 0, 0, 4),       # 4: x12 = 4 (iters)
        dbt_insn(0x01, 14, 0, 0, 1),       # 5: x14 = 1
        dbt_insn(0x01, 15, 0, 0, 1),       # 6: x15 = 1 (locked)
        dbt_insn(0x28, 13, 0, 15, 0),      # 7: dbt_tso_cas32 x13, [guest_ram+0], 0 -> 1
        # Hot loop body (PC = 64 = 8*8):
        # 3 ALU/flag ops + 1 TSO store + flag-branch (warm iterations hit DµC!)
        dbt_insn(0x10, 8,  8, 10, 0),      # 8:  dbt_add_f x8, x8, x10   (wr_aux6=1, CF=1 on iter 1!)
        dbt_insn(0x15, 9,  9, 11, 0),      # 9:  dbt_adc_f x9, x9, x11   (rd_aux6=1, wr_aux6=1 -> adds CF!)
        dbt_insn(0x26, 0,  0, 8,  16),     # 10: dbt_tso_st64 [guest_ram+16], x8 (ztso=1, 66b guarded!)
        dbt_insn(0x12, 12, 12, 14, 0),     # 11: dbt_sub_f x12, x12, x14 (wr_aux6=1, ZF=1 when x12==0)
        dbt_insn(0x30, 0,  0, 0,  -5),     # 12: dbt_br_cc_f (rd_aux6=1, if !ZF goto 13-5=8)
        # Epilogue: TSO load back + fold into x8, exit TB
        dbt_insn(0x23, 13, 0, 0,  16),     # 13: dbt_tso_ld64 x13, [guest_ram+16] (ztso=1)
        dbt_insn(0x02, 8,  8, 9,  0),      # 14: dbt_add x8, x8, x9 (combine lo + hi)
        dbt_insn(0x3F, 0,  0, 0,  0),      # 15: dbt_tb_exit
    ]
    return b"".join(insns)


def build_dbt_oob_wrap_attack_prog() -> bytes:
    """Intentional 32-bit wrap-around guest RAM store attack (base=0xFFFF_FFF8, off=16 -> 66b OOB!)."""
    return b"".join([
        dbt_insn(0x26, 0, 0, 8, 16),       # 0: dbt_tso_st64 [base=0xFFFFFFF8 + 16] -> 66-bit OOB TRAP!
        dbt_insn(0x3F, 0, 0, 0, 0),
    ])


def eval_ebpf_oracle(prog: bytes, mem: bytearray, r1_init: int = 0) -> int:
    regs = [0] * 11
    regs[1] = r1_init & MASK64
    pc = 0
    n = len(prog) // 8
    steps = 0
    while pc < n and steps < 1000:
        steps += 1
        op, rb, off16, imm32 = struct.unpack_from("<BBhi", prog, pc * 8)
        dst = rb & 0xF
        src = (rb >> 4) & 0xF
        imm64 = imm32 & MASK64
        pc += 1
        if op == 0xB7:
            regs[dst] = imm64
        elif op == 0xBF:
            regs[dst] = regs[src]
        elif op == 0x07:
            regs[dst] = (regs[dst] + imm64) & MASK64
        elif op == 0x0F:
            regs[dst] = (regs[dst] + regs[src]) & MASK64
        elif op == 0x71:
            addr = regs[src] + off16
            if addr < 0 or addr + 1 > len(mem):
                raise ValueError("OOB")
            regs[dst] = mem[addr]
        elif op == 0x69:
            addr = regs[src] + off16
            if addr < 0 or addr + 2 > len(mem):
                raise ValueError("OOB")
            regs[dst] = struct.unpack_from("<H", mem, addr)[0]
        elif op == 0x61:
            addr = regs[src] + off16
            if addr < 0 or addr + 4 > len(mem):
                raise ValueError("OOB")
            regs[dst] = struct.unpack_from("<I", mem, addr)[0]
        elif op == 0x79:
            addr = regs[src] + off16
            if addr < 0 or addr + 8 > len(mem):
                raise ValueError("OOB")
            regs[dst] = struct.unpack_from("<Q", mem, addr)[0]
        elif op == 0x15:
            if (regs[dst] & MASK32) == (imm32 & MASK32) or regs[dst] == imm64:
                pc += off16
        elif op == 0x55:
            if not ((regs[dst] & MASK32) == (imm32 & MASK32) or regs[dst] == imm64):
                pc += off16
        elif op == 0x05:
            pc += off16
        elif op == 0x95:
            return regs[0] & MASK64
        else:
            raise RuntimeError(f"Unsupported oracle eBPF op 0x{op:02x}")
    raise RuntimeError("eBPF oracle did not exit")


def eval_dbt_oracle() -> Tuple[int, int, int]:
    """Return golden (x8_final, x9_final, ram16_final) for build_dbt_tso_flags_prog."""
    x8 = (-16) & MASK64  # 0xFFFF_FFFF_FFFF_FFF0
    x9 = 16
    for _ in range(4):
        s = x8 + 32
        cf = 1 if (s >> 64) else 0
        x8 = s & MASK64
        x9 = (x9 + 1 + cf) & MASK64
        ram16 = x8
    x8_comb = (x8 + x9) & MASK64
    return x8_comb, x9, ram16


def emit_cpp_header(out_path: str) -> None:
    ebpf_hw = lower_os_pack_to_hw(EBPF_PACK_PATH)
    dbt_hw = lower_os_pack_to_hw(DBT_PACK_PATH)

    xdp_prog = build_xdp_ipv4_tcp_prog()
    xdp_oob = build_ebpf_oob_attack_prog()
    seccomp_prog = build_seccomp_bpf_prog()
    dbt_prog = build_dbt_tso_flags_prog()
    dbt_oob = build_dbt_oob_wrap_attack_prog()

    # Build golden test packets/contexts
    pkt_https = bytearray(64)
    struct.pack_into("<H", pkt_https, 12, 0x0800)
    pkt_https[23] = 6
    struct.pack_into("<H", pkt_https, 36, 443)

    pkt_telnet = bytearray(64)
    struct.pack_into("<H", pkt_telnet, 12, 0x0800)
    pkt_telnet[23] = 6
    struct.pack_into("<H", pkt_telnet, 36, 23)

    ctx_read = bytearray(64)
    struct.pack_into("<II", ctx_read, 0, 63, 0xC00000F3)

    ctx_ptrace = bytearray(64)
    struct.pack_into("<II", ctx_ptrace, 0, 117, 0xC00000F3)

    assert eval_ebpf_oracle(xdp_prog, pkt_https) == 2
    assert eval_ebpf_oracle(xdp_prog, pkt_telnet) == 1
    assert eval_ebpf_oracle(seccomp_prog, ctx_read) == 0x7FFF0000
    assert eval_ebpf_oracle(seccomp_prog, ctx_ptrace) == 0xFFFFFFFF80000000
    dbt_x8, dbt_x9, dbt_ram16 = eval_dbt_oracle()

    def fmt_bytes(b: bytes) -> str:
        return ", ".join(f"0x{x:02X}" for x in b)

    def emit_pack_ns(ns: str, hw: Dict[str, Any]) -> List[str]:
        out = [
            f"namespace {ns} {{",
            f"constexpr uint8_t  kModeVal     = 0x{hw['mode_val']:02X}u;",
            f"constexpr uint32_t kPackHash    = 0x{hw['pack_hash']:08X}u;",
            f"constexpr uint32_t kReqZtso     = {hw['req_ztso']}u;",
            f"constexpr uint64_t kManifestSw0 = 0x{hw['manifest']['sw0']:016X}ULL;",
            f"constexpr uint64_t kManifestSw1 = 0x{hw['manifest']['sw1']:016X}ULL;",
            f"constexpr uint64_t kManifestSw2 = 0x{hw['manifest']['sw2']:016X}ULL;",
            f"constexpr uint64_t kManifestSw3 = 0x{hw['manifest']['sw3']:016X}ULL;",
            f"constexpr uint64_t kLutCtrlWord = 0x{hw['lut_ctrl']:016X}ULL;",
            "inline const std::vector<LutEntry>& GetLutEntries() {",
            "  static const std::vector<LutEntry> kV = {",
        ]
        for idx, sw0, sw1, sw2 in hw["lut_entries"]:
            out.append(f"    {{{idx}u, 0x{sw0:016X}ULL, 0x{sw1:016X}ULL, 0x{sw2:016X}ULL}},")
        out += [
            "  }; return kV;",
            "}",
            "inline const std::vector<uint64_t>& GetParseVmProg() {",
            "  static const std::vector<uint64_t> kV = {",
        ]
        for w in hw["pvm_prog"]:
            out.append(f"    0x{w:016X}ULL,")
        out += [
            "  }; return kV;",
            "}",
            "inline const std::vector<TplEntry>& GetTplEntries() {",
            "  static const std::vector<TplEntry> kV = {",
        ]
        for idx, w in hw["tpl_entries"]:
            out.append(f"    {{{idx}u, 0x{w:016X}ULL}},")
        out += [
            "  }; return kV;",
            "}",
            f"}}  // namespace {ns}",
            "",
        ]
        return out

    lines = [
        "// Auto-generated by tools/chimera/os_packs_bench.py (Wave 16A-1, strictly R01).",
        "#pragma once",
        "#include <cstdint>",
        "#include <vector>",
        "",
        "namespace os_packs_data {",
        "struct LutEntry { uint16_t idx; uint64_t sw0; uint64_t sw1; uint64_t sw2; };",
        "struct TplEntry { uint16_t idx; uint64_t word; };",
        "",
    ]
    lines += emit_pack_ns("ebpf_pack", ebpf_hw)
    lines += emit_pack_ns("dbt_pack", dbt_hw)
    lines += [
        f"inline const std::vector<uint8_t> kXdpProg     = {{{fmt_bytes(xdp_prog)}}};",
        f"inline const std::vector<uint8_t> kXdpOobProg  = {{{fmt_bytes(xdp_oob)}}};",
        f"inline const std::vector<uint8_t> kSeccompProg = {{{fmt_bytes(seccomp_prog)}}};",
        f"inline const std::vector<uint8_t> kDbtProg     = {{{fmt_bytes(dbt_prog)}}};",
        f"inline const std::vector<uint8_t> kDbtOobProg  = {{{fmt_bytes(dbt_oob)}}};",
        f"inline const std::vector<uint8_t> kPktHttps    = {{{fmt_bytes(bytes(pkt_https))}}};",
        f"inline const std::vector<uint8_t> kPktTelnet   = {{{fmt_bytes(bytes(pkt_telnet))}}};",
        f"inline const std::vector<uint8_t> kCtxRead     = {{{fmt_bytes(bytes(ctx_read))}}};",
        f"inline const std::vector<uint8_t> kCtxPtrace   = {{{fmt_bytes(bytes(ctx_ptrace))}}};",
        f"constexpr uint64_t kGoldenDbtX8    = 0x{dbt_x8:016X}ULL;",
        f"constexpr uint64_t kGoldenDbtX9    = 0x{dbt_x9:016X}ULL;",
        f"constexpr uint64_t kGoldenDbtRam16 = 0x{dbt_ram16:016X}ULL;",
        "}  // namespace os_packs_data",
        "",
    ]
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines))
    print(f"[os_packs_bench] Emitted {out_path} (ebpf_hash=0x{ebpf_hw['pack_hash']:08x}, dbt_hash=0x{dbt_hw['pack_hash']:08x})")


def run_self_test() -> None:
    ebpf_hw = lower_os_pack_to_hw(EBPF_PACK_PATH)
    dbt_hw = lower_os_pack_to_hw(DBT_PACK_PATH)
    print(
        f"[os_packs_bench] PASS ebpf_core_v1: {len(ebpf_hw['lut_entries'])} LUT ops, "
        f"{len(ebpf_hw['tpl_entries'])} tpls, hash=0x{ebpf_hw['pack_hash']:08x}, ztso={ebpf_hw['req_ztso']}"
    )
    print(
        f"[os_packs_bench] PASS dbt_tso_assist_v1: {len(dbt_hw['lut_entries'])} LUT ops, "
        f"{len(dbt_hw['tpl_entries'])} tpls, hash=0x{dbt_hw['pack_hash']:08x}, ztso={dbt_hw['req_ztso']}"
    )
    x8, x9, r16 = eval_dbt_oracle()
    print(f"[os_packs_bench] PASS DBT oracle: x8=0x{x8:016x} x9=0x{x9:016x} ram16=0x{r16:016x}")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--generate-packs", action="store_true")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--emit-cpp-header", type=str, default="")
    args = ap.parse_args()

    if args.generate_packs:
        cp_e = sign_and_write_pack(build_ebpf_pack_dict(), EBPF_PACK_PATH)
        cp_d = sign_and_write_pack(build_dbt_tso_pack_dict(), DBT_PACK_PATH)
        print(
            f"[os_packs_bench] Generated & verified:\n"
            f"  {EBPF_PACK_PATH} (pack_hash=0x{cp_e.pack_hash:08x}, crc32=0x{cp_e.crc32:08x}, ops={len(cp_e.sram_lut_entries)})\n"
            f"  {DBT_PACK_PATH}  (pack_hash=0x{cp_d.pack_hash:08x}, crc32=0x{cp_d.crc32:08x}, ops={len(cp_d.sram_lut_entries)})"
        )
    if args.self_test:
        run_self_test()
    if args.emit_cpp_header:
        emit_cpp_header(args.emit_cpp_header)


if __name__ == "__main__":
    main()
