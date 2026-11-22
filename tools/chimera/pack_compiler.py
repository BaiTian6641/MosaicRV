#!/usr/bin/env python3
"""Project Chimera v0.4 Pack Compiler, Static Verifier, Disassembler, and Header Generator.

Consumes spec/chimera_idl.json and pack JSON files (packs/chimera/*.json):
  - Validates capabilities, opcodes, operands, fields, FP/Vec subops, and hardware resource limits
  - Detects overlapping / equal-priority / shadowed CAM rules
  - Performs ParseVM CFG & ParseStepBudget static verification
  - Performs MicroVM abstract-state CFG, ShortExpansionMax, & Delta Log (int/FP/Vec) verification
  - Generates deterministic C++17 constexpr header sim/unit/chimera_compiled_packs.h
    (with compiled pack binaries, SHA-256 / 32-bit pack_hash, and oracle fixtures)
  - Supports --disasm, --self-test (negative conflict/budget tests), --emit-header, --verify
"""

from __future__ import annotations

import argparse
import copy
import dataclasses
import hashlib
import json
import os
import subprocess
import sys
import tempfile
from typing import Any, Dict, List, Optional, Set, Tuple


SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "..", ".."))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import isa_oracles  # noqa: E402


DEFAULT_SPEC_PATH = os.path.join(REPO_ROOT, "spec", "chimera_idl.json")
DEFAULT_PACK_A_PATH = os.path.join(REPO_ROOT, "packs", "chimera", "fixed32_isa.json")
DEFAULT_PACK_B_PATH = os.path.join(REPO_ROOT, "packs", "chimera", "varlen_cisc_isa.json")
DEFAULT_HEADER_PATH = os.path.join(REPO_ROOT, "sim", "unit", "chimera_compiled_packs.h")

MASK64 = 0xFFFF_FFFF_FFFF_FFFF
MASK32 = 0xFFFF_FFFF

SIZE_NAME_TO_CODE = {
    "8b": 0,
    "16b": 1,
    "32b": 2,
    "64b": 3,
}

PVM_COND_MODE_NAME_TO_CODE = {
    "ALWAYS": 0,
    "IF_PRED": 1,
    "IF_NOT_PRED": 2,
}

MICRO_OPERAND_ALIASES = {
    "GUEST": "REG_GUEST_SLOT",
    "VEC": "REG_GUEST_SLOT",
    "REG_GUEST_SLOT": "REG_GUEST_SLOT",
    "TEMP": "REG_TEMP_SSA",
    "REG_TEMP_SSA": "REG_TEMP_SSA",
    "FIELD": "REG_PARSED_FIELD",
    "REG_PARSED_FIELD": "REG_PARSED_FIELD",
    "IMM": "REG_IMM",
    "REG_IMM": "REG_IMM",
    "AUX6": "REG_AUX6",
    "REG_AUX6": "REG_AUX6",
    "NEXT_PC": "REG_NEXT_PC",
    "REG_NEXT_PC": "REG_NEXT_PC",
    "FP": "REG_FP_SLOT",
    "REG_FP_SLOT": "REG_FP_SLOT",
    "FP_AUX5": "REG_FP_AUX5",
    "REG_FP_AUX5": "REG_FP_AUX5",
}

FP_RM_ALIASES = {
    "RNE": 0,
    "RTZ": 1,
    "RDN": 2,
    "RUP": 3,
    "RMM": 4,
    "DYN": 7,
    "DYNAMIC": 7,
}


class PackCompileError(Exception):
    """Raised on any invalid pack rule, overlap conflict, undefined symbol, or budget failure."""


def parse_int(val: Any) -> int:
    if isinstance(val, bool):
        raise PackCompileError(f"Expected integer, got bool {val}")
    if isinstance(val, int):
        return val
    if isinstance(val, str):
        try:
            return int(val, 0)
        except ValueError as exc:
            raise PackCompileError(f"Invalid integer literal {val!r}") from exc
    raise PackCompileError(f"Expected int or hex string, got {val!r}")


def pack_cam_desc(offset: int, width: int, sign_ext: bool, slot_target: int) -> int:
    if not (0 <= offset <= 127):
        raise PackCompileError(f"CAM descriptor offset {offset} out of 0..127")
    if not (1 <= width <= 63):
        raise PackCompileError(f"CAM descriptor width {width} out of 1..63")
    if not (0 <= slot_target <= 3):
        raise PackCompileError(f"CAM descriptor slot {slot_target} out of 0..3")
    if offset + width > 128:
        raise PackCompileError(f"CAM descriptor offset+width ({offset}+{width}) exceeds 128b window")
    off_lo = offset & 0x3F
    off_hi = (offset >> 6) & 0x1
    wid_lo = width & 0x1F
    wid_hi = (width >> 5) & 0x1
    sext_b = 1 if sign_ext else 0
    return (
        off_lo
        | (wid_lo << 6)
        | (sext_b << 11)
        | ((slot_target & 0x3) << 12)
        | (wid_hi << 14)
        | (off_hi << 15)
    )


def pack_cam_ctrl(
    valid: bool,
    mode_val: int,
    mode_mask: int,
    insn_len: int,
    tpl_id: int,
    imm_valid: bool,
    imm_slot: int,
) -> int:
    return (
        (1 if valid else 0)
        | ((mode_val & 0xFF) << 1)
        | ((mode_mask & 0xFF) << 9)
        | ((insn_len & 0x1F) << 17)
        | ((tpl_id & 0x3F) << 22)
        | ((1 if imm_valid else 0) << 28)
        | ((imm_slot & 0x3) << 29)
    )


def pack_pvm_insn(
    op: int,
    dst: int,
    src: int,
    offset: int,
    width: int,
    cond_mode: int,
    aux_imm8: int,
    imm32: int,
) -> int:
    return (
        (op & 0xF)
        | ((dst & 0x3) << 4)
        | ((src & 0x3) << 6)
        | ((offset & 0x3F) << 8)
        | ((width & 0x3F) << 14)
        | ((cond_mode & 0xF) << 20)
        | ((aux_imm8 & 0xFF) << 24)
        | ((imm32 & MASK32) << 32)
    )


def pack_uop(
    op: int,
    dst_type: int,
    dst_idx: int,
    s1_type: int,
    s1_idx: int,
    s2_type: int,
    s2_idx: int,
    op_size: int,
    update_aux: bool,
    imm32: int,
) -> int:
    return (
        (op & 0x1F)
        | ((dst_type & 0x7) << 5)
        | ((dst_idx & 0x1F) << 8)
        | ((s1_type & 0x7) << 13)
        | ((s1_idx & 0x1F) << 16)
        | ((s2_type & 0x7) << 21)
        | ((s2_idx & 0x1F) << 24)
        | ((op_size & 0x3) << 29)
        | ((1 if update_aux else 0) << 31)
        | ((imm32 & MASK32) << 32)
    )


def pack_tpl_desc(
    valid: bool,
    start_pc: int,
    mpp_valid: bool = False,
    mpp_is_store: bool = False,
    mpp_size: int = 3,
    mpp_base_is_fld: bool = False,
    mpp_base_sel: int = 0,
    mpp_disp_is_fld: bool = False,
    mpp_disp_fld_sel: int = 0,
    mpp_disp_imm: int = 0,
) -> int:
    return (
        (1 if valid else 0)
        | ((start_pc & 0xFF) << 1)
        | ((1 if mpp_valid else 0) << 9)
        | ((1 if mpp_is_store else 0) << 10)
        | ((mpp_size & 0x3) << 11)
        | ((1 if mpp_base_is_fld else 0) << 13)
        | ((mpp_base_sel & 0x1F) << 14)
        | ((1 if mpp_disp_is_fld else 0) << 19)
        | ((mpp_disp_fld_sel & 0x3) << 20)
        | ((mpp_disp_imm & MASK32) << 32)
    )


def pack_aux_permute_lut(lut: Dict[str, Any]) -> int:
    for k in ("pos0_af", "pos1_pf", "pos2_sf", "pos3_zf", "pos4_of", "pos5_cf"):
        v = parse_int(lut.get(k, 0))
        if not (0 <= v <= 31):
            raise PackCompileError(f"aux_permute_lut {k}={v} out of 0..31")
    p0 = parse_int(lut["pos0_af"])
    p1 = parse_int(lut["pos1_pf"])
    p2 = parse_int(lut["pos2_sf"])
    p3 = parse_int(lut["pos3_zf"])
    p4 = parse_int(lut["pos4_of"])
    p5 = parse_int(lut["pos5_cf"])
    hi = 1 if lut.get("hi_half", False) else 0
    return p0 | (p1 << 5) | (p2 << 10) | (p3 << 15) | (p4 << 20) | (p5 << 25) | (hi << 30)


@dataclasses.dataclass
class CompiledCamEntry:
    index: int
    name: str
    priority: int
    mask: int
    pattern: int
    ctrl: int
    descs: int
    imm_val: int
    mode_val: int
    mode_mask: int
    insn_len: int
    tpl_id: int
    tpl_name: str


@dataclasses.dataclass
class CompiledTemplate:
    tpl_id: int
    name: str
    start_pc: int
    desc_word: int
    max_steps: int
    max_guest_writes: int
    max_fp_writes: int
    max_vec_writes: int
    max_stores: int
    max_vstores: int


@dataclasses.dataclass
class CompiledPack:
    pack_name: str
    isa_family: str
    version: str
    magic: int
    req_caps: int
    pack_hash: int
    sha256_hex: str
    parse_step_budget: int
    short_expansion_max: int
    parse_worst_steps: int
    micro_worst_steps: int
    cam_entries: List[CompiledCamEntry]
    parse_prog: List[int]
    parse_asm: List[str]
    templates: List[CompiledTemplate]
    micro_prog: List[int]
    micro_asm: List[str]


def load_spec(spec_path: str) -> dict:
    with open(spec_path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def _branch_cond_map(spec: dict) -> Dict[str, int]:
    out: Dict[str, int] = {}
    for code_str, desc in spec["microvm"]["branch_cond_codes"].items():
        code = int(code_str)
        mnemonic = desc.split()[0]
        out[mnemonic] = code
        out[code_str] = code
    return out


def _check_cam_overlaps(rules: List[Dict[str, Any]]) -> None:
    """Reject equal-priority overlaps and completely shadowed CAM rules."""
    n = len(rules)
    for i in range(n):
        a = rules[i]
        for j in range(i + 1, n):
            b = rules[j]
            m_both = a["mask"] & b["mask"]
            bit_overlap = (a["pattern"] & m_both) == (b["pattern"] & m_both)
            mm_both = a["mode_mask"] & b["mode_mask"]
            mode_overlap = (a["mode_val"] & mm_both) == (b["mode_val"] & mm_both)
            if not (bit_overlap and mode_overlap):
                continue

            if a["priority"] == b["priority"]:
                raise PackCompileError(
                    f"Ambiguous overlapping CAM rules '{a['name']}' and '{b['name']}' "
                    f"with equal priority {a['priority']}"
                )

            # Higher priority = smaller priority number (placed earlier in CAM)
            hi, lo = (a, b) if a["priority"] < b["priority"] else (b, a)
            # Check if hi completely shadows lo (every input matching lo also matches hi)
            hi_covers_bits = (hi["mask"] & lo["mask"]) == hi["mask"]
            hi_covers_mode = (hi["mode_mask"] & lo["mode_mask"]) == hi["mode_mask"]
            if hi_covers_bits and hi_covers_mode and hi["insn_len"] <= lo["insn_len"]:
                raise PackCompileError(
                    f"CAM rule '{hi['name']}' (priority={hi['priority']}) completely shadows "
                    f"lower-priority rule '{lo['name']}' (priority={lo['priority']})"
                )


def _verify_parsevm_cfg(
    prog_meta: List[Dict[str, Any]],
    parse_step_budget: int,
    max_hw_steps: int,
    op_Accept: int,
    op_Reject: int,
    op_Branch: int,
) -> int:
    """Verify ParseVM CFG is acyclic/bounded, well-formed, and within ParseStepBudget."""
    n = len(prog_meta)
    if n == 0:
        raise PackCompileError("ParseVM program cannot be empty")

    adj: Dict[int, List[int]] = {}
    for pc, insn in enumerate(prog_meta):
        op = insn["op_code"]
        if op in (op_Accept, op_Reject):
            adj[pc] = []
        elif op == op_Branch:
            cmode = insn["cond_mode"]
            tgt = insn["target_pc"]
            if not (0 <= tgt < n):
                raise PackCompileError(f"ParseVM pc={pc} BRANCH_FWD target {tgt} out of 0..{n-1}")
            c_type = cmode & 0x3
            if c_type == 0:
                adj[pc] = [tgt]
            elif c_type in (1, 2):
                if pc + 1 >= n:
                    raise PackCompileError(f"ParseVM pc={pc} conditional branch can fall off end")
                adj[pc] = [tgt, pc + 1]
            else:
                raise PackCompileError(f"ParseVM pc={pc} invalid BRANCH_FWD cond_mode {cmode}")
        else:
            if pc + 1 >= n:
                raise PackCompileError(f"ParseVM pc={pc} ({insn['op_name']}) falls off end of program")
            adj[pc] = [pc + 1]

    # DFS 3-color cycle detection + longest path (in dynamic steps) from pc=0
    color: Dict[int, int] = {}  # 0=unvisited, 1=visiting, 2=done
    longest: Dict[int, int] = {}

    def dfs(u: int) -> int:
        st = color.get(u, 0)
        if st == 1:
            raise PackCompileError(f"ParseVM CFG cycle detected involving pc={u}")
        if st == 2:
            return longest[u]
        color[u] = 1
        succs = adj[u]
        if not succs:
            res = 1
        else:
            res = 1 + max(dfs(v) for v in succs)
        color[u] = 2
        longest[u] = res
        return res

    worst_steps = dfs(0)
    if worst_steps > parse_step_budget:
        raise PackCompileError(
            f"ParseVM worst-case steps ({worst_steps}) exceeds ParseStepBudget ({parse_step_budget})"
        )
    if worst_steps > max_hw_steps:
        raise PackCompileError(
            f"ParseVM worst-case steps ({worst_steps}) exceeds hardware PARSEVM_MAX_STEPS ({max_hw_steps})"
        )
    return worst_steps


def _verify_microvm_template_cfg(
    tpl_name: str,
    start_pc: int,
    uops_meta: List[Dict[str, Any]],
    short_exp_max: int,
    hw_max_steps: int,
    max_delta_writes: int,
    max_delta_fp_writes: int,
    max_delta_vec_writes: int,
    max_delta_stores: int,
    max_delta_vstores: int,
    consts: dict,
) -> Tuple[int, int, int, int, int, int]:
    """Abstract-state CFG verification for one MicroVM template.

    Tracks known constant TEMP registers (e.g. return/op/mode tags) so shared
    subroutines (READ_REG / WRITE_REG) resolve without false cycles while real
    cycles, step-budget violations, missing terminators, and int/FP/Vec/store
    Delta Log overflows are strictly rejected.
    """
    n = len(uops_meta)
    op_exp_done = consts["UOP_EXPANSION_DONE"]
    op_trap = consts["UOP_TRAP"]
    op_assist = consts["UOP_ASSIST"]
    op_br = consts["UOP_BRANCH_COND"]
    op_zext = consts["UOP_ZERO_EXT"]
    op_add = consts["UOP_ADD"]
    op_sub = consts["UOP_SUB"]
    op_and = consts["UOP_AND"]
    op_or = consts["UOP_OR"]
    op_xor = consts["UOP_XOR"]
    op_store = consts["UOP_STORE"]
    op_load = consts["UOP_LOAD"]
    op_fp_op = consts["UOP_FP_OP"]
    op_fload = consts["UOP_FLOAD"]
    op_fstore = consts["UOP_FSTORE"]
    op_vset_cfg = consts["UOP_VSET_CFG"]
    op_vint_op = consts["UOP_VINT_OP"]
    op_vfp_op = consts["UOP_VFP_OP"]
    op_vreduce = consts["UOP_VREDUCE"]
    op_vload = consts["UOP_VLOAD"]
    op_vstore = consts["UOP_VSTORE"]
    fp_int_dst_subops = consts["FP_INT_DST_SUBOPS"]
    vred_max_int_subop = consts["VRED_MAX_INT_SUBOP"]
    vred_max_fp_subop = consts["VRED_MAX_FP_SUBOP"]
    reg_guest = consts["REG_GUEST_SLOT"]
    reg_temp = consts["REG_TEMP_SSA"]
    reg_field = consts["REG_PARSED_FIELD"]
    reg_imm = consts["REG_IMM"]
    reg_next_pc = consts["REG_NEXT_PC"]
    reg_fp = consts["REG_FP_SLOT"]

    memo: Dict[Tuple[int, Tuple[Optional[int], ...]], Tuple[int, int, int, int, int, int]] = {}
    visiting: Set[Tuple[int, Tuple[Optional[int], ...]]] = set()

    def eval_op_val(
        otype: int,
        oidx: int,
        imm32: int,
        temps: Tuple[Optional[int], ...],
    ) -> Optional[int]:
        if otype == reg_temp:
            return temps[oidx & 0xF]
        if otype == reg_imm:
            if oidx == 1:
                return isa_oracles.sext(imm32, 32) & MASK64
            if oidx == 2:
                return (imm32 & MASK32) << 32
            return imm32 & MASK32
        return None

    def mask_for_sz(sz: int) -> int:
        return (0xFF, 0xFFFF, 0xFFFFFFFF, MASK64)[sz]

    def dfs(
        upc: int,
        temps: Tuple[Optional[int], ...],
        depth: int,
    ) -> Tuple[int, int, int, int, int, int]:
        if not (0 <= upc < n):
            raise PackCompileError(f"Template '{tpl_name}': microPC {upc} out of bounds 0..{n-1}")
        if depth > short_exp_max or depth > hw_max_steps:
            raise PackCompileError(
                f"Template '{tpl_name}' exceeded ShortExpansionMax/MICROVM_MAX_STEPS "
                f"({depth} > min({short_exp_max}, {hw_max_steps})) at upc={upc}"
            )
        state = (upc, temps)
        if state in visiting:
            raise PackCompileError(f"Template '{tpl_name}': infinite cycle detected at upc={upc}")
        if state in memo:
            return memo[state]

        visiting.add(state)
        u = uops_meta[upc]
        op = u["op_code"]
        dst_t = u["dst_type"]
        dst_i = u["dst_idx"]
        s1_t = u["s1_type"]
        s1_i = u["s1_idx"]
        s2_t = u["s2_type"]
        s2_i = u["s2_idx"]
        sz = u["op_size"]
        imm32 = u["imm32"]

        if op in (op_exp_done, op_trap, op_assist):
            visiting.remove(state)
            res = (1, 0, 0, 0, 0, 0)
            memo[state] = res
            return res

        t_list = list(temps)
        v1 = eval_op_val(s1_t, s1_i, imm32, temps)
        v2 = eval_op_val(s2_t, s2_i, imm32, temps)
        sm = mask_for_sz(sz)

        writes_here = 0
        fp_writes_here = 0
        vec_writes_here = 0
        stores_here = 0
        vstores_here = 0

        if op in (op_store, op_fstore):
            stores_here = 1
        elif op == op_vstore:
            vstores_here = 1
        elif op == op_fload:
            if dst_t != reg_temp:
                fp_writes_here = 1
        elif op == op_vload:
            vec_writes_here = 1
        elif op == op_fp_op:
            subop = imm32 & 0xFF
            indirect_fields = bool((imm32 >> 23) & 1)
            if subop in fp_int_dst_subops:
                if (dst_t == reg_guest) or (indirect_fields and dst_t == reg_field):
                    writes_here = 1
            else:
                if (dst_t == reg_fp) or (dst_t == reg_field):
                    fp_writes_here = 1
        elif op == op_vset_cfg:
            if (dst_t == reg_guest) and ((imm32 >> 22) & 1):
                writes_here = 1
        elif op in (op_vint_op, op_vfp_op):
            vec_writes_here = 1
        elif op == op_vreduce:
            subop = imm32 & 0xFF
            if subop <= vred_max_fp_subop:
                if dst_t == reg_temp:
                    pass
                elif (imm32 >> 18) & 1:
                    writes_here = 1
                else:
                    vec_writes_here = 1
        elif op not in (op_br, consts["UOP_CMP"], consts["UOP_NOP"]):
            if dst_t == reg_guest:
                writes_here = 1
            elif dst_t == reg_fp:
                fp_writes_here = 1

        if dst_t == reg_temp and op not in (op_br, op_store, op_fstore, op_vstore, consts["UOP_CMP"], consts["UOP_NOP"]):
            ti = dst_i & 0xF
            if op == op_zext and v1 is not None:
                t_list[ti] = v1 & sm
            elif op == op_add and v1 is not None and v2 is not None:
                t_list[ti] = ((v1 & sm) + (v2 & sm)) & sm
            elif op == op_sub and v1 is not None and v2 is not None:
                t_list[ti] = ((v1 & sm) - (v2 & sm)) & sm
            elif op == op_and and v1 is not None and v2 is not None:
                t_list[ti] = (v1 & v2) & sm
            elif op == op_or and v1 is not None and v2 is not None:
                t_list[ti] = (v1 | v2) & sm
            elif op == op_xor and v1 is not None and v2 is not None:
                t_list[ti] = (v1 ^ v2) & sm
            else:
                t_list[ti] = None
        next_temps = tuple(t_list)

        if op == op_br and dst_t != reg_next_pc:
            cond = dst_i & 0xF
            tgt = imm32 & 0xFF
            if cond == 0:
                succs = [tgt]
            elif cond == 15 and v1 is not None:
                succs = [tgt] if v1 != 0 else [upc + 1]
            else:
                succs = [tgt, upc + 1]
        else:
            succs = [upc + 1]

        best_steps = 0
        best_writes = 0
        best_fp_writes = 0
        best_vec_writes = 0
        best_stores = 0
        best_vstores = 0
        for nxt in succs:
            s_sub, w_sub, fw_sub, vw_sub, st_sub, vst_sub = dfs(nxt, next_temps, depth + 1)
            best_steps = max(best_steps, 1 + s_sub)
            best_writes = max(best_writes, writes_here + w_sub)
            best_fp_writes = max(best_fp_writes, fp_writes_here + fw_sub)
            best_vec_writes = max(best_vec_writes, vec_writes_here + vw_sub)
            best_stores = max(best_stores, stores_here + st_sub)
            best_vstores = max(best_vstores, vstores_here + vst_sub)

        visiting.remove(state)
        if best_steps > short_exp_max or best_steps > hw_max_steps:
            raise PackCompileError(
                f"Template '{tpl_name}' path steps ({best_steps}) exceeds "
                f"ShortExpansionMax/MICROVM_MAX_STEPS ({min(short_exp_max, hw_max_steps)})"
            )
        if best_writes > max_delta_writes:
            raise PackCompileError(
                f"Template '{tpl_name}' slot writes ({best_writes}) exceeds "
                f"DELTA_LOG_MAX_WRITES ({max_delta_writes})"
            )
        if best_fp_writes > max_delta_fp_writes:
            raise PackCompileError(
                f"Template '{tpl_name}' FP slot writes ({best_fp_writes}) exceeds "
                f"DELTA_LOG_MAX_FP_WRITES ({max_delta_fp_writes})"
            )
        if best_vec_writes > max_delta_vec_writes:
            raise PackCompileError(
                f"Template '{tpl_name}' Vec slot writes ({best_vec_writes}) exceeds "
                f"DELTA_LOG_MAX_VEC_WRITES ({max_delta_vec_writes})"
            )
        if best_stores > max_delta_stores:
            raise PackCompileError(
                f"Template '{tpl_name}' store ops ({best_stores}) exceeds "
                f"DELTA_LOG_MAX_STORES ({max_delta_stores})"
            )
        if best_vstores > max_delta_vstores:
            raise PackCompileError(
                f"Template '{tpl_name}' vstore ops ({best_vstores}) exceeds "
                f"DELTA_LOG_MAX_VSTORES ({max_delta_vstores})"
            )
        res = (best_steps, best_writes, best_fp_writes, best_vec_writes, best_stores, best_vstores)
        memo[state] = res
        return res

    init_temps: Tuple[Optional[int], ...] = (0,) * 16
    return dfs(start_pc, init_temps, 1)


def compile_pack(pack_data: dict, spec: dict) -> CompiledPack:
    consts = spec["constants"]
    pvm_spec = spec["parsevm"]
    mvm_spec = spec["microvm"]

    pack_name = str(pack_data.get("pack_name", "")).strip()
    if not pack_name:
        raise PackCompileError("Missing pack_name")
    isa_family = str(pack_data.get("isa_family", "custom"))
    version = str(pack_data.get("version", "0.3.0"))

    # 1. Capabilities check
    cap_name_to_bit = {name: int(bit) for bit, name in consts["HW_CAPS_BITS"].items()}
    req_caps = 0
    for cap in pack_data.get("required_caps", []):
        if cap not in cap_name_to_bit:
            raise PackCompileError(f"Pack '{pack_name}': undefined capability '{cap}'")
        req_caps |= 1 << cap_name_to_bit[cap]

    # 2. Budgets check
    budgets = pack_data.get("budgets", {})
    parse_step_budget = parse_int(budgets.get("ParseStepBudget", consts["PARSEVM_MAX_STEPS"]))
    short_exp_max = parse_int(budgets.get("ShortExpansionMax", consts["MICROVM_MAX_STEPS"]))
    if parse_step_budget <= 0 or parse_step_budget > consts["PARSEVM_MAX_STEPS"]:
        raise PackCompileError(
            f"Pack '{pack_name}': ParseStepBudget {parse_step_budget} out of 1..{consts['PARSEVM_MAX_STEPS']}"
        )
    if short_exp_max <= 0 or short_exp_max > consts["MICROVM_MAX_STEPS"]:
        raise PackCompileError(
            f"Pack '{pack_name}': ShortExpansionMax {short_exp_max} out of 1..{consts['MICROVM_MAX_STEPS']}"
        )

    # 3. MicroVM program & label assembly
    mvm_opcodes = mvm_spec["opcodes"]
    op_mux = mvm_spec["operand_mux"]
    br_conds = _branch_cond_map(spec)

    raw_micro = pack_data.get("microvm_program", [])
    if len(raw_micro) > consts["MICROVM_PROG_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': microvm_program length {len(raw_micro)} exceeds "
            f"MICROVM_PROG_ENTRIES ({consts['MICROVM_PROG_ENTRIES']})"
        )

    micro_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw_micro):
        if "label" in insn:
            lbl = insn["label"]
            if lbl in micro_labels:
                raise PackCompileError(f"Pack '{pack_name}': duplicate microvm label '{lbl}'")
            micro_labels[lbl] = idx

    fp_subops = mvm_spec.get("fp_subops", {})
    vint_subops = mvm_spec.get("vint_subops", {})
    vfp_subops = mvm_spec.get("vfp_subops", {})
    vreduce_subops = mvm_spec.get("vreduce_subops", {})

    def parse_fp_rm(raw_rm: Any) -> int:
        if isinstance(raw_rm, str):
            key = raw_rm.upper()
            if key not in FP_RM_ALIASES:
                raise PackCompileError(f"Pack '{pack_name}': invalid fp_rm '{raw_rm}'")
            return FP_RM_ALIASES[key]
        val = parse_int(raw_rm)
        if val not in (0, 1, 2, 3, 4, 7):
            raise PackCompileError(f"Pack '{pack_name}': fp_rm {val} not in {{0..4, 7}}")
        return val

    def parse_operand(spec_val: Any, role: str) -> Tuple[int, int]:
        if spec_val is None:
            return 0, 0
        if not (isinstance(spec_val, (list, tuple)) and len(spec_val) == 2):
            raise PackCompileError(f"Pack '{pack_name}': invalid {role} operand {spec_val!r}")
        tname, oidx = spec_val[0], parse_int(spec_val[1])
        canon = MICRO_OPERAND_ALIASES.get(str(tname))
        if canon is None or canon not in op_mux:
            raise PackCompileError(f"Pack '{pack_name}': undefined operand mux '{tname}'")
        tcode = op_mux[canon]
        if canon == "REG_GUEST_SLOT" and not (0 <= oidx < max(consts["GUEST_SLOTS"], consts.get("GUEST_VEC_SLOTS", 32))):
            raise PackCompileError(f"GUEST/VEC slot {oidx} out of range")
        if canon == "REG_FP_SLOT" and not (0 <= oidx < consts.get("GUEST_FP_SLOTS", 32)):
            raise PackCompileError(f"FP slot {oidx} out of range")
        if canon == "REG_FP_AUX5" and not (0 <= oidx <= 1):
            raise PackCompileError(f"FP_AUX5 idx {oidx} out of 0..1")
        if canon == "REG_TEMP_SSA" and not (0 <= oidx < consts["TEMP_SSA_REGS"]):
            raise PackCompileError(f"TEMP SSA reg {oidx} out of range")
        if canon == "REG_PARSED_FIELD" and not (0 <= oidx < consts["PARSEVM_NUM_FIELDS"]):
            raise PackCompileError(f"PARSED_FIELD {oidx} out of range")
        if not (0 <= oidx <= 31):
            raise PackCompileError(f"Operand index {oidx} out of 5-bit range")
        return tcode, oidx

    micro_prog: List[int] = []
    micro_asm: List[str] = []
    uops_meta: List[Dict[str, Any]] = []
    for idx, insn in enumerate(raw_micro):
        op_name = insn.get("op")
        if op_name not in mvm_opcodes:
            raise PackCompileError(f"Pack '{pack_name}' upc={idx}: undefined microvm opcode '{op_name}'")
        op_code = mvm_opcodes[op_name]
        dst_t, dst_i = parse_operand(insn.get("dst"), "dst")
        s1_t, s1_i = parse_operand(insn.get("s1"), "s1")
        s2_t, s2_i = parse_operand(insn.get("s2"), "s2")

        sz_raw = insn.get("size", "64b")
        if isinstance(sz_raw, str):
            if sz_raw not in SIZE_NAME_TO_CODE:
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: invalid op_size '{sz_raw}'")
            op_size = SIZE_NAME_TO_CODE[sz_raw]
        else:
            op_size = parse_int(sz_raw)
            if not (0 <= op_size <= 3):
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: op_size {op_size} out of 0..3")

        upd_aux = bool(insn.get("update_aux", False))
        if "aux_permute_lut" in insn:
            imm32 = pack_aux_permute_lut(insn["aux_permute_lut"])
        elif "imm32" in insn:
            imm32 = parse_int(insn["imm32"]) & MASK32
        elif op_name == "UOP_FP_OP" and "fp_subop" in insn:
            sub_raw = insn["fp_subop"]
            sub_val = fp_subops[sub_raw] if isinstance(sub_raw, str) and sub_raw in fp_subops else parse_int(sub_raw)
            if isinstance(sub_raw, str) and sub_raw not in fp_subops:
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: unknown fp_subop '{sub_raw}'")
            fmt_raw = insn.get("fp_fmt", "f64")
            if isinstance(fmt_raw, str):
                fmt_val = 1 if fmt_raw.lower() in ("f32", "s", "single") else 0
            else:
                fmt_val = parse_int(fmt_raw) & 1
            rm_val = parse_fp_rm(insn.get("fp_rm", 7))
            s3_val = parse_int(insn.get("fp_s3", insn.get("s3_idx", 0))) & 0xFF
            is_u = 1 if insn.get("is_unsigned", False) else 0
            s3_t = 1 if insn.get("s3_is_temp", False) else 0
            sup_a5 = 1 if insn.get("suppress_aux5", False) else 0
            ind_fp = 1 if insn.get("indirect_fp_fields", False) else 0
            imm32 = (
                (sub_val & 0xFF)
                | (fmt_val << 8)
                | ((rm_val & 0x7) << 9)
                | (s3_val << 12)
                | (is_u << 20)
                | (s3_t << 21)
                | (sup_a5 << 22)
                | (ind_fp << 23)
            ) & MASK32
        elif op_name == "UOP_VSET_CFG" and "vl" in insn:
            vl_val = parse_int(insn["vl"]) & 0x1F
            mask_all = 1 if insn.get("mask_all", "vmask" not in insn) else 0
            vmask_val = parse_int(insn.get("vmask", 0xFFFF)) & 0xFFFF
            dst_wr_g = 1 if insn.get("dst_wr_guest", False) else 0
            imm32 = (vl_val | (vmask_val << 5) | (mask_all << 21) | (dst_wr_g << 22)) & MASK32
        elif op_name in ("UOP_VINT_OP", "UOP_VFP_OP", "UOP_VREDUCE") and ("vec_subop" in insn or "vsubop" in insn):
            vsub_raw = insn.get("vec_subop", insn.get("vsubop"))
            table = {"UOP_VINT_OP": vint_subops, "UOP_VFP_OP": vfp_subops, "UOP_VREDUCE": vreduce_subops}[op_name]
            if isinstance(vsub_raw, str):
                if vsub_raw not in table:
                    raise PackCompileError(f"Pack '{pack_name}' upc={idx}: unknown vec_subop '{vsub_raw}'")
                vsub_val = table[vsub_raw]
            else:
                vsub_val = parse_int(vsub_raw)
            is_u = 1 if insn.get("is_unsigned", False) else 0
            rm_val = parse_fp_rm(insn.get("fp_rm", 7))
            s3_val = parse_int(insn.get("s3_idx", 0)) & 0x1F
            seed_first = 1 if insn.get("seed_first_active", False) else 0
            dst_sg = 1 if insn.get("dst_is_scalar_guest", False) else 0
            splat_ind = 1 if insn.get("splat_scalar_indirect", False) else 0
            s3_fld = 1 if insn.get("s3_is_field", False) else 0
            full_128 = 1 if insn.get("full_128b", False) else 0
            imm32 = (
                (vsub_val & 0xFF)
                | (is_u << 8)
                | ((rm_val & 0x7) << 9)
                | (s3_val << 12)
                | (seed_first << 17)
                | (dst_sg << 18)
                | (splat_ind << 19)
                | (s3_fld << 21)
                | (full_128 << 24)
            ) & MASK32
        else:
            imm32 = 0

        if op_name == "UOP_BRANCH_COND":
            cond_raw = insn.get("cond", "AL")
            if str(cond_raw) not in br_conds:
                raise PackCompileError(f"Pack '{pack_name}' upc={idx}: undefined branch cond '{cond_raw}'")
            dst_i = br_conds[str(cond_raw)]
            if "target" in insn:
                tgt_lbl = insn["target"]
                if tgt_lbl not in micro_labels:
                    raise PackCompileError(f"Pack '{pack_name}' upc={idx}: undefined target label '{tgt_lbl}'")
                imm32 = micro_labels[tgt_lbl]

        word = pack_uop(op_code, dst_t, dst_i, s1_t, s1_i, s2_t, s2_i, op_size, upd_aux, imm32)
        micro_prog.append(word)
        lbl_str = f"{insn['label']}: " if "label" in insn else ""
        micro_asm.append(f"[{idx:3d}] {lbl_str}{op_name} dst=({dst_t},{dst_i}) s1=({s1_t},{s1_i}) s2=({s2_t},{s2_i}) sz={op_size} aux={int(upd_aux)} imm=0x{imm32:08x}")
        uops_meta.append({
            "op_code": op_code,
            "op_name": op_name,
            "dst_type": dst_t,
            "dst_idx": dst_i,
            "s1_type": s1_t,
            "s1_idx": s1_i,
            "s2_type": s2_t,
            "s2_idx": s2_i,
            "op_size": op_size,
            "imm32": imm32,
        })

    # 4. Templates validation & MicroVM abstract-state CFG verification
    raw_templates = pack_data.get("templates", {})
    if len(raw_templates) > consts["MICROVM_TEMPLATE_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': template count {len(raw_templates)} exceeds {consts['MICROVM_TEMPLATE_ENTRIES']}"
        )

    fp_int_dst_names = ("FCMP_EQ", "FCMP_LT", "FCMP_LE", "FCVT_F2I", "FMV_F2I", "FCLASS")
    mvm_consts = {
        "UOP_NOP": mvm_opcodes["UOP_NOP"],
        "UOP_ADD": mvm_opcodes["UOP_ADD"],
        "UOP_SUB": mvm_opcodes["UOP_SUB"],
        "UOP_AND": mvm_opcodes["UOP_AND"],
        "UOP_OR": mvm_opcodes["UOP_OR"],
        "UOP_XOR": mvm_opcodes["UOP_XOR"],
        "UOP_CMP": mvm_opcodes["UOP_CMP"],
        "UOP_LOAD": mvm_opcodes["UOP_LOAD"],
        "UOP_STORE": mvm_opcodes["UOP_STORE"],
        "UOP_BRANCH_COND": mvm_opcodes["UOP_BRANCH_COND"],
        "UOP_TRAP": mvm_opcodes["UOP_TRAP"],
        "UOP_ASSIST": mvm_opcodes["UOP_ASSIST"],
        "UOP_EXPANSION_DONE": mvm_opcodes["UOP_EXPANSION_DONE"],
        "UOP_ZERO_EXT": mvm_opcodes["UOP_ZERO_EXT"],
        "UOP_FP_OP": mvm_opcodes["UOP_FP_OP"],
        "UOP_FLOAD": mvm_opcodes["UOP_FLOAD"],
        "UOP_FSTORE": mvm_opcodes["UOP_FSTORE"],
        "UOP_VSET_CFG": mvm_opcodes["UOP_VSET_CFG"],
        "UOP_VINT_OP": mvm_opcodes["UOP_VINT_OP"],
        "UOP_VFP_OP": mvm_opcodes["UOP_VFP_OP"],
        "UOP_VREDUCE": mvm_opcodes["UOP_VREDUCE"],
        "UOP_VLOAD": mvm_opcodes["UOP_VLOAD"],
        "UOP_VSTORE": mvm_opcodes["UOP_VSTORE"],
        "FP_INT_DST_SUBOPS": {fp_subops[n] for n in fp_int_dst_names if n in fp_subops},
        "VRED_MAX_INT_SUBOP": vreduce_subops.get("VREDMIN_INT", 2),
        "VRED_MAX_FP_SUBOP": vreduce_subops.get("VREDMIN_FP", 5),
        "REG_GUEST_SLOT": op_mux["REG_GUEST_SLOT"],
        "REG_TEMP_SSA": op_mux["REG_TEMP_SSA"],
        "REG_PARSED_FIELD": op_mux["REG_PARSED_FIELD"],
        "REG_IMM": op_mux["REG_IMM"],
        "REG_NEXT_PC": op_mux["REG_NEXT_PC"],
        "REG_FP_SLOT": op_mux["REG_FP_SLOT"],
    }

    tpl_by_name: Dict[str, CompiledTemplate] = {}
    used_tpl_ids: Set[int] = set()
    compiled_templates: List[CompiledTemplate] = []
    micro_worst_steps = 0

    for tname, tdef in raw_templates.items():
        tid = parse_int(tdef["id"])
        if not (0 <= tid < consts["MICROVM_TEMPLATE_ENTRIES"]):
            raise PackCompileError(f"Template '{tname}' id={tid} out of 0..63")
        if tid in used_tpl_ids:
            raise PackCompileError(f"Duplicate template id {tid} on '{tname}'")
        used_tpl_ids.add(tid)

        elbl = tdef["entry_label"]
        if elbl not in micro_labels:
            raise PackCompileError(f"Template '{tname}' entry_label '{elbl}' not found in microvm_program")
        start_pc = micro_labels[elbl]

        mpp = tdef.get("mpp_hint", {})
        mpp_valid = bool(mpp.get("valid", False))
        mpp_is_store = bool(mpp.get("is_store", False))
        mpp_sz_raw = mpp.get("size", "64b")
        mpp_size = SIZE_NAME_TO_CODE[mpp_sz_raw] if isinstance(mpp_sz_raw, str) else parse_int(mpp_sz_raw)
        mpp_base_is_fld = bool(mpp.get("base_is_field", False))
        mpp_base_sel = parse_int(mpp.get("base_sel", 0))
        mpp_disp_is_fld = bool(mpp.get("disp_is_field", False))
        mpp_disp_fld_sel = parse_int(mpp.get("disp_field_sel", 0))
        mpp_disp_imm = parse_int(mpp.get("disp_imm", 0))

        desc_word = pack_tpl_desc(
            True,
            start_pc,
            mpp_valid,
            mpp_is_store,
            mpp_size,
            mpp_base_is_fld,
            mpp_base_sel,
            mpp_disp_is_fld,
            mpp_disp_fld_sel,
            mpp_disp_imm,
        )
        max_steps, max_wr, max_fp_wr, max_vec_wr, max_st, max_vst = _verify_microvm_template_cfg(
            tname,
            start_pc,
            uops_meta,
            short_exp_max,
            consts["MICROVM_MAX_STEPS"],
            consts["DELTA_LOG_MAX_WRITES"],
            consts.get("DELTA_LOG_MAX_FP_WRITES", 2),
            consts.get("DELTA_LOG_MAX_VEC_WRITES", 2),
            consts["DELTA_LOG_MAX_STORES"],
            consts.get("DELTA_LOG_MAX_VSTORES", 1),
            mvm_consts,
        )
        micro_worst_steps = max(micro_worst_steps, max_steps)
        ct = CompiledTemplate(tid, tname, start_pc, desc_word, max_steps, max_wr, max_fp_wr, max_vec_wr, max_st, max_vst)
        tpl_by_name[tname] = ct
        compiled_templates.append(ct)

    compiled_templates.sort(key=lambda t: t.tpl_id)

    # 5. ParseVM assembly & CFG verification
    pvm_opcodes = pvm_spec["opcodes"]
    raw_parse = pack_data.get("parsevm_program", [])
    if len(raw_parse) > consts["PARSEVM_PROG_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': parsevm_program length {len(raw_parse)} exceeds "
            f"PARSEVM_PROG_ENTRIES ({consts['PARSEVM_PROG_ENTRIES']})"
        )

    parse_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw_parse):
        if "label" in insn:
            lbl = insn["label"]
            if lbl in parse_labels:
                raise PackCompileError(f"Pack '{pack_name}': duplicate parsevm label '{lbl}'")
            parse_labels[lbl] = idx

    parse_prog: List[int] = []
    parse_asm: List[str] = []
    parse_meta: List[Dict[str, Any]] = []
    for idx, insn in enumerate(raw_parse):
        op_name = insn.get("op")
        if op_name not in pvm_opcodes:
            raise PackCompileError(f"Pack '{pack_name}' parse pc={idx}: undefined parsevm opcode '{op_name}'")
        op_code = pvm_opcodes[op_name]
        dst = parse_int(insn.get("dst", 0))
        src = parse_int(insn.get("src", 0))
        offset = parse_int(insn.get("offset", 0))
        width = parse_int(insn.get("width", 0))
        cm_raw = insn.get("cond_mode", 0)
        cmode = PVM_COND_MODE_NAME_TO_CODE[cm_raw] if isinstance(cm_raw, str) else parse_int(cm_raw)
        aux8 = parse_int(insn.get("aux_imm8", 0))
        imm32 = parse_int(insn.get("imm32", 0)) & MASK32

        if not (0 <= dst <= 3) or not (0 <= src <= 3):
            raise PackCompileError(f"ParseVM pc={idx}: dst/src out of 0..3")
        if not (0 <= offset <= 63) or not (0 <= width <= 63):
            raise PackCompileError(f"ParseVM pc={idx}: offset/width out of 0..63")

        target_pc = -1
        if op_name == "BRANCH_FWD":
            if "target" in insn:
                tlbl = insn["target"]
                if tlbl not in parse_labels:
                    raise PackCompileError(f"ParseVM pc={idx}: undefined target '{tlbl}'")
                target_pc = parse_labels[tlbl]
                # Use absolute branch mode (bit 3) so all labels resolve directly in 0..63
                cmode |= 8
                aux8 = target_pc
            else:
                if cmode & 8:
                    target_pc = aux8 & 0x3F
                else:
                    target_pc = idx + (aux8 & 0x3F)
        elif op_name == "ACCEPT":
            if "template" in insn:
                tname = insn["template"]
                if tname not in tpl_by_name:
                    raise PackCompileError(f"ParseVM pc={idx}: undefined template '{tname}'")
                aux8 = tpl_by_name[tname].tpl_id

        word = pack_pvm_insn(op_code, dst, src, offset, width, cmode, aux8, imm32)
        parse_prog.append(word)
        lbl_str = f"{insn['label']}: " if "label" in insn else ""
        parse_asm.append(f"[{idx:2d}] {lbl_str}{op_name} dst={dst} src={src} off={offset} wid={width} cm=0x{cmode:x} aux8={aux8} imm=0x{imm32:08x}")
        parse_meta.append({
            "op_code": op_code,
            "op_name": op_name,
            "cond_mode": cmode,
            "target_pc": target_pc,
        })

    parse_worst_steps = _verify_parsevm_cfg(
        parse_meta,
        parse_step_budget,
        consts["PARSEVM_MAX_STEPS"],
        pvm_opcodes["ACCEPT"],
        pvm_opcodes["REJECT"],
        pvm_opcodes["BRANCH_FWD"],
    )

    # 6. CAM rules validation & overlap/priority check
    raw_cam = pack_data.get("cam_rules", [])
    if len(raw_cam) > consts["PARSEVM_CAM_ENTRIES"]:
        raise PackCompileError(
            f"Pack '{pack_name}': cam_rules count {len(raw_cam)} exceeds {consts['PARSEVM_CAM_ENTRIES']}"
        )

    parsed_cam_rules: List[Dict[str, Any]] = []
    for idx, rule in enumerate(raw_cam):
        rname = str(rule.get("name", f"cam_{idx}"))
        prio = parse_int(rule.get("priority", idx))
        mask = parse_int(rule["mask"]) & MASK64
        pattern = parse_int(rule["pattern"]) & MASK64
        if (pattern & ~mask) != 0:
            raise PackCompileError(f"CAM rule '{rname}' has pattern bits outside mask")
        mode_val = parse_int(rule.get("mode_val", 0)) & 0xFF
        mode_mask = parse_int(rule.get("mode_mask", 0xFF)) & 0xFF
        if (mode_val & ~mode_mask) != 0:
            raise PackCompileError(f"CAM rule '{rname}' has mode_val bits outside mode_mask")
        insn_len = parse_int(rule["insn_len"])
        if not (1 <= insn_len <= consts["MAX_INSN_BYTES"]):
            raise PackCompileError(f"CAM rule '{rname}' insn_len {insn_len} out of 1..16")
        tname = rule["template"]
        if tname not in tpl_by_name:
            raise PackCompileError(f"CAM rule '{rname}' references undefined template '{tname}'")
        tpl_id = tpl_by_name[tname].tpl_id

        imm_spec = rule.get("imm")
        imm_valid = imm_spec is not None
        imm_slot = parse_int(imm_spec.get("slot", 3)) if imm_valid else 3
        imm_val = (parse_int(imm_spec.get("val", 0)) & MASK64) if imm_valid else 0
        if not (0 <= imm_slot <= 3):
            raise PackCompileError(f"CAM rule '{rname}' imm slot {imm_slot} out of 0..3")

        fields = rule.get("fields", [])
        if len(fields) > 4:
            raise PackCompileError(f"CAM rule '{rname}' defines > 4 field descriptors")
        descs_word = 0
        used_slots: Set[int] = set()
        for f_idx, fspec in enumerate(fields):
            slot = parse_int(fspec["slot"])
            if slot in used_slots:
                raise PackCompileError(f"CAM rule '{rname}' assigns field slot {slot} twice")
            used_slots.add(slot)
            d_word = pack_cam_desc(
                parse_int(fspec["offset"]),
                parse_int(fspec["width"]),
                bool(fspec.get("sign_ext", False)),
                slot,
            )
            descs_word |= d_word << (f_idx * 16)

        ctrl_word = pack_cam_ctrl(True, mode_val, mode_mask, insn_len, tpl_id, imm_valid, imm_slot)
        parsed_cam_rules.append({
            "orig_idx": idx,
            "name": rname,
            "priority": prio,
            "mask": mask,
            "pattern": pattern,
            "mode_val": mode_val,
            "mode_mask": mode_mask,
            "insn_len": insn_len,
            "tpl_id": tpl_id,
            "tpl_name": tname,
            "ctrl": ctrl_word,
            "descs": descs_word,
            "imm_val": imm_val,
        })

    _check_cam_overlaps(parsed_cam_rules)
    parsed_cam_rules.sort(key=lambda r: (r["priority"], r["orig_idx"]))

    cam_entries: List[CompiledCamEntry] = []
    for hw_idx, r in enumerate(parsed_cam_rules):
        cam_entries.append(
            CompiledCamEntry(
                index=hw_idx,
                name=r["name"],
                priority=r["priority"],
                mask=r["mask"],
                pattern=r["pattern"],
                ctrl=r["ctrl"],
                descs=r["descs"],
                imm_val=r["imm_val"],
                mode_val=r["mode_val"],
                mode_mask=r["mode_mask"],
                insn_len=r["insn_len"],
                tpl_id=r["tpl_id"],
                tpl_name=r["tpl_name"],
            )
        )

    # 7. Compute deterministic SHA-256 & non-zero 32-bit pack_hash over compiled image
    hasher = hashlib.sha256()
    hasher.update(pack_name.encode("utf-8") + b"\0" + isa_family.encode("utf-8") + b"\0")
    hasher.update(req_caps.to_bytes(4, "little"))
    hasher.update(parse_step_budget.to_bytes(4, "little"))
    for c in cam_entries:
        for w in (c.mask, c.pattern, c.ctrl, c.descs, c.imm_val):
            hasher.update(w.to_bytes(8, "little"))
    for pw in parse_prog:
        hasher.update(pw.to_bytes(8, "little"))
    for t in compiled_templates:
        hasher.update(t.tpl_id.to_bytes(2, "little") + t.desc_word.to_bytes(8, "little"))
    for mw in micro_prog:
        hasher.update(mw.to_bytes(8, "little"))
    digest = hasher.digest()
    pack_hash = int.from_bytes(digest[:4], "little")
    if pack_hash == 0:
        pack_hash = 1

    return CompiledPack(
        pack_name=pack_name,
        isa_family=isa_family,
        version=version,
        magic=parse_int(consts["MANIFEST_MAGIC"]),
        req_caps=req_caps,
        pack_hash=pack_hash,
        sha256_hex=digest.hex(),
        parse_step_budget=parse_step_budget,
        short_expansion_max=short_exp_max,
        parse_worst_steps=parse_worst_steps,
        micro_worst_steps=micro_worst_steps,
        cam_entries=cam_entries,
        parse_prog=parse_prog,
        parse_asm=parse_asm,
        templates=compiled_templates,
        micro_prog=micro_prog,
        micro_asm=micro_asm,
    )


def format_disasm(cp: CompiledPack) -> str:
    lines: List[str] = []
    lines.append(f"=== Chimera Pack Disassembly: {cp.pack_name} ({cp.isa_family} v{cp.version}) ===")
    lines.append(
        f"  pack_hash=0x{cp.pack_hash:08x} sha256={cp.sha256_hex} magic=0x{cp.magic:08x} req_caps=0x{cp.req_caps:08x}"
    )
    lines.append(
        f"  resources: cam_used={len(cp.cam_entries)}/32 parse_used={len(cp.parse_prog)}/64 "
        f"templates={len(cp.templates)}/64 micro_used={len(cp.micro_prog)}/256"
    )
    lines.append(
        f"  budgets  : ParseVM worst={cp.parse_worst_steps} <= ParseStepBudget={cp.parse_step_budget}; "
        f"MicroVM worst={cp.micro_worst_steps} <= ShortExpansionMax={cp.short_expansion_max}"
    )
    lines.append("  [CAM Rules (index order = priority)]")
    for c in cp.cam_entries:
        lines.append(
            f"    CAM[{c.index:2d}] {c.name:<12} prio={c.priority:2d} mode=(0x{c.mode_val:02x}&0x{c.mode_mask:02x}) "
            f"len={c.insn_len} tpl={c.tpl_id:2d}({c.tpl_name}) mask=0x{c.mask:016x} pat=0x{c.pattern:016x} "
            f"descs=0x{c.descs:016x} imm=0x{c.imm_val:x}"
        )
    lines.append("  [ParseVM Program]")
    for s in cp.parse_asm:
        lines.append(f"    {s}")
    lines.append("  [Template Descriptor Table]")
    for t in cp.templates:
        lines.append(
            f"    TPL[{t.tpl_id:2d}] {t.name:<16} start_pc={t.start_pc:3d} desc=0x{t.desc_word:016x} "
            f"worst_steps={t.max_steps:2d} wr<={t.max_guest_writes} fp<={t.max_fp_writes} "
            f"vec<={t.max_vec_writes} st<={t.max_stores} vst<={t.max_vstores}"
        )
    lines.append("  [MicroVM Program]")
    for s in cp.micro_asm:
        lines.append(f"    {s}")
    return "\n".join(lines)


def _format_u8_array(data: bytes, indent: str = "    ") -> str:
    rows: List[str] = []
    for i in range(0, len(data), 16):
        chunk = data[i : i + 16]
        rows.append(indent + ", ".join(f"0x{b:02x}u" for b in chunk))
    return ",\n".join(rows)


def _emit_fixture_cpp(var_prefix: str, suite_part: dict) -> List[str]:
    out: List[str] = []
    imem = suite_part["imem_bytes"]
    dmem_items = sorted(suite_part["dmem_init"].items())
    init_slots = suite_part["init_slots"]
    init_fp_slots = suite_part.get("init_fp_slots", [0] * 32)
    init_vec_slots = suite_part.get("init_vec_slots", [(0, 0)] * 32)
    commits: List[isa_oracles.CommitRecord] = suite_part["commits"]

    out.append(f"inline constexpr uint64_t {var_prefix}InitPc = 0x{suite_part['init_pc']:016x}ULL;")
    out.append(f"inline constexpr uint64_t {var_prefix}EndPc = 0x{suite_part['end_pc']:016x}ULL;")
    out.append(f"inline constexpr uint8_t {var_prefix}Imem[{len(imem)}] = {{")
    out.append(_format_u8_array(imem))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitSlots[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_slots[i+k]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitFpSlots[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_fp_slots[i+k]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitVecSlotsLo[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_vec_slots[i+k][0]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr uint64_t {var_prefix}InitVecSlotsHi[32] = {{")
    for i in range(0, 32, 4):
        out.append("    " + ", ".join(f"0x{init_vec_slots[i+k][1]:016x}ULL" for k in range(4)) + ("," if i + 4 < 32 else ""))
    out.append("};")
    out.append(f"inline constexpr MemInit {var_prefix}Dmem[{len(dmem_items)}] = {{")
    for idx, (addr, val) in enumerate(dmem_items):
        comma = "," if idx + 1 < len(dmem_items) else ""
        out.append(f"    {{0x{addr:016x}ULL, 0x{val:016x}ULL}}{comma}")
    out.append("};")
    out.append(f"inline constexpr GoldenCommit {var_prefix}Commits[{len(commits)}] = {{")
    for idx, rec in enumerate(commits):
        mw = rec.mem_write
        mw_v = 1 if mw is not None else 0
        mw_a = mw[0] if mw is not None else 0
        mw_d = mw[1] if mw is not None else 0
        mw_s = mw[2] if mw is not None else 0
        mw_d_hi = mw[3] if (mw is not None and len(mw) > 3) else 0
        # Compact delta list (up to 4 slots modified per instruction, plus aux6 + slot31)
        changed_idxs = [s for s in range(32) if (rec.modified_slots_mask >> s) & 1]
        assert len(changed_idxs) <= 4, f"Too many modified slots ({len(changed_idxs)}) in golden commit!"
        d_pairs = [(s, rec.guest_slots[s]) for s in changed_idxs]
        while len(d_pairs) < 4:
            d_pairs.append((255, 0))
        deltas_str = ", ".join(f"{{{s}u, 0x{v:016x}ULL}}" for s, v in d_pairs)

        fp_mask = getattr(rec, "modified_fp_slots_mask", 0)
        fp_slots = getattr(rec, "fp_slots", [0] * 32)
        changed_fp = [s for s in range(32) if (fp_mask >> s) & 1]
        assert len(changed_fp) <= 2, f"Too many modified FP slots ({len(changed_fp)}) in golden commit!"
        fp_pairs = [(s, fp_slots[s]) for s in changed_fp]
        while len(fp_pairs) < 2:
            fp_pairs.append((255, 0))
        fp_deltas_str = ", ".join(f"{{{s}u, 0x{v:016x}ULL}}" for s, v in fp_pairs)

        vec_mask = getattr(rec, "modified_vec_slots_mask", 0)
        vec_slots = getattr(rec, "vec_slots", [(0, 0)] * 32)
        changed_vec = [s for s in range(32) if (vec_mask >> s) & 1]
        assert len(changed_vec) <= 2, f"Too many modified Vec slots ({len(changed_vec)}) in golden commit!"
        vec_pairs = [(s, vec_slots[s][0], vec_slots[s][1]) for s in changed_vec]
        while len(vec_pairs) < 2:
            vec_pairs.append((255, 0, 0))
        vec_deltas_str = ", ".join(f"{{{s}u, 0x{lo:016x}ULL, 0x{hi:016x}ULL}}" for s, lo, hi in vec_pairs)

        fp_aux5 = getattr(rec, "fp_aux5", 0)
        fp_rm = getattr(rec, "fp_rm", 0)
        vl = getattr(rec, "vl", 0)
        vsew = getattr(rec, "vsew", 0)
        vmask = getattr(rec, "vmask", 0xFFFF)
        comma = "," if idx + 1 < len(commits) else ""
        out.append(
            f"    {{0x{rec.commit_pc:016x}ULL, 0x{rec.next_pc:016x}ULL, {rec.insn_len}u, "
            f"0x{rec.modified_slots_mask:08x}u, 0x{rec.aux6:02x}u, "
            f"0x{fp_aux5:02x}u, {fp_rm}u, {vl}u, {vsew}u, 0x{vmask:04x}u, "
            f"{mw_v}u, 0x{mw_a:016x}ULL, 0x{mw_d:016x}ULL, 0x{mw_d_hi:016x}ULL, {mw_s}u, "
            f"{{{deltas_str}}}, {{{fp_deltas_str}}}, {{{vec_deltas_str}}}}}" + comma
        )
    out.append("};")
    return out


def _emit_pack_cpp(struct_name: str, cp: CompiledPack) -> List[str]:
    out: List[str] = []
    out.append(f"// Pack: {cp.pack_name} ({cp.isa_family} v{cp.version})")
    out.append(f"// SHA-256: {cp.sha256_hex}")
    out.append(f"inline constexpr PackManifest {struct_name}Manifest = {{")
    out.append(f"    0x{cp.pack_hash:08x}u, 0x{cp.magic:08x}u, 0x{cp.req_caps:08x}u,")
    out.append(
        f"    {len(cp.cam_entries)}u, {len(cp.parse_prog)}u, {len(cp.micro_prog)}u, "
        f"{cp.parse_step_budget}u, {len(cp.templates)}u, {cp.parse_worst_steps}u, {cp.micro_worst_steps}u"
    )
    out.append("};")
    out.append(f"inline constexpr const char* {struct_name}Sha256 = \"{cp.sha256_hex}\";")

    out.append(f"inline constexpr CamEntry {struct_name}Cam[{len(cp.cam_entries)}] = {{")
    for idx, c in enumerate(cp.cam_entries):
        comma = "," if idx + 1 < len(cp.cam_entries) else ""
        out.append(
            f"    {{0x{c.mask:016x}ULL, 0x{c.pattern:016x}ULL, 0x{c.ctrl:016x}ULL, "
            f"0x{c.descs:016x}ULL, 0x{c.imm_val:016x}ULL}}{comma}  // {c.name}"
        )
    out.append("};")

    out.append(f"inline constexpr uint64_t {struct_name}ParseProg[{len(cp.parse_prog)}] = {{")
    for idx, w in enumerate(cp.parse_prog):
        comma = "," if idx + 1 < len(cp.parse_prog) else ""
        out.append(f"    0x{w:016x}ULL{comma}")
    out.append("};")

    out.append(f"inline constexpr TplEntry {struct_name}Templates[{len(cp.templates)}] = {{")
    for idx, t in enumerate(cp.templates):
        comma = "," if idx + 1 < len(cp.templates) else ""
        out.append(f"    {{{t.tpl_id}u, 0x{t.desc_word:016x}ULL}}{comma}  // {t.name}")
    out.append("};")

    out.append(f"inline constexpr uint64_t {struct_name}MicroProg[{len(cp.micro_prog)}] = {{")
    for idx, w in enumerate(cp.micro_prog):
        comma = "," if idx + 1 < len(cp.micro_prog) else ""
        out.append(f"    0x{w:016x}ULL{comma}")
    out.append("};")
    return out


def generate_cpp_header(pack_a: CompiledPack, pack_b: CompiledPack, seed: int = 1) -> str:
    suite_a = isa_oracles.generate_fixed32_suite(seed=seed, rand_target_dynamic=240)
    suite_b = isa_oracles.generate_varlen_cisc_suite(seed=seed, rand_target_dynamic=240)

    lines: List[str] = [
        "// AUTO-GENERATED DETERMINISTICALLY BY tools/chimera/pack_compiler.py",
        "// Do NOT edit manually; re-run `python3 tools/chimera/pack_compiler.py --emit-header sim/unit/chimera_compiled_packs.h`.",
        "",
        "#ifndef MOSAIC_CHIMERA_COMPILED_PACKS_H_",
        "#define MOSAIC_CHIMERA_COMPILED_PACKS_H_",
        "",
        "#include <cstddef>",
        "#include <cstdint>",
        "",
        "namespace chimera_packs {",
        "",
        "struct PackManifest {",
        "  uint32_t pack_hash;",
        "  uint32_t magic;",
        "  uint32_t req_caps;",
        "  uint16_t cam_used;",
        "  uint16_t parse_used;",
        "  uint16_t micro_used;",
        "  uint16_t max_steps;",
        "  uint16_t tpl_count;",
        "  uint16_t parse_worst_steps;",
        "  uint16_t micro_worst_steps;",
        "};",
        "",
        "struct CamEntry {",
        "  uint64_t mask;",
        "  uint64_t pattern;",
        "  uint64_t ctrl;",
        "  uint64_t descs;",
        "  uint64_t imm_val;",
        "};",
        "",
        "struct TplEntry {",
        "  uint8_t tpl_id;",
        "  uint64_t desc;",
        "};",
        "",
        "struct MemInit {",
        "  uint64_t addr;",
        "  uint64_t val;",
        "};",
        "",
        "struct SlotDelta {",
        "  uint8_t slot;",
        "  uint64_t val;",
        "};",
        "",
        "struct FpDelta {",
        "  uint8_t slot;",
        "  uint64_t val;",
        "};",
        "",
        "struct VecDelta {",
        "  uint8_t slot;",
        "  uint64_t lo;",
        "  uint64_t hi;",
        "};",
        "",
        "struct GoldenCommit {",
        "  uint64_t commit_pc;",
        "  uint64_t next_pc;",
        "  uint8_t insn_len;",
        "  uint32_t slots_mask;",
        "  uint8_t aux6;",
        "  uint8_t fp_aux5;",
        "  uint8_t fp_rm;",
        "  uint8_t vl;",
        "  uint8_t vsew;",
        "  uint16_t vmask;",
        "  uint8_t mem_write_valid;",
        "  uint64_t mem_write_addr;",
        "  uint64_t mem_write_data;",
        "  uint64_t mem_write_data_hi;",
        "  uint8_t mem_write_size;",
        "  SlotDelta deltas[4];",
        "  FpDelta fp_deltas[2];",
        "  VecDelta vec_deltas[2];",
        "};",
        "",
    ]
    lines.extend(_emit_pack_cpp("kPackA", pack_a))
    lines.append("")
    lines.extend(_emit_pack_cpp("kPackB", pack_b))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackADir", suite_a["directed"]))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackARand", suite_a["randomized"]))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackBDir", suite_b["directed"]))
    lines.append("")
    lines.extend(_emit_fixture_cpp("kPackBRand", suite_b["randomized"]))
    lines.extend([
        "",
        "}  // namespace chimera_packs",
        "",
        "#endif  // MOSAIC_CHIMERA_COMPILED_PACKS_H_",
        "",
    ])
    return "\n".join(lines)


def run_self_test(spec: dict, pack_a_raw: dict, pack_b_raw: dict) -> int:
    # 1. Negative test: overlapping equal-priority CAM rules MUST fail
    bad_overlap = copy.deepcopy(pack_a_raw)
    dup_rule = copy.deepcopy(bad_overlap["cam_rules"][0])
    dup_rule["name"] = "AMBIGUOUS_DUP"
    dup_rule["template"] = "SUB_W"
    bad_overlap["cam_rules"].append(dup_rule)
    try:
        compile_pack(bad_overlap, spec)
        raise AssertionError("Expected PackCompileError on ambiguous equal-priority overlap")
    except PackCompileError:
        pass

    # 2. Negative test: broader rule shadowing narrower lower-priority rule MUST fail
    bad_shadow = copy.deepcopy(pack_a_raw)
    bad_shadow["cam_rules"][1]["priority"] = 99
    broad = {
        "name": "BROAD_SHADOW",
        "priority": 0,
        "mask": "0x00000000",
        "pattern": "0x00000000",
        "mode_val": "0x01",
        "mode_mask": "0xFF",
        "insn_len": 4,
        "template": "ADD_W",
    }
    bad_shadow["cam_rules"].insert(0, broad)
    try:
        compile_pack(bad_shadow, spec)
        raise AssertionError("Expected PackCompileError on shadowed CAM rule")
    except PackCompileError:
        pass

    # 3. Negative test: undefined ParseVM opcode / undefined MicroVM opcode / undefined cap
    bad_cap = copy.deepcopy(pack_a_raw)
    bad_cap["required_caps"].append("NONEXISTENT_CAP")
    try:
        compile_pack(bad_cap, spec)
        raise AssertionError("Expected PackCompileError on undefined cap")
    except PackCompileError:
        pass

    bad_pvm = copy.deepcopy(pack_a_raw)
    bad_pvm["parsevm_program"][0]["op"] = "PVM_BOGUS_OP"
    try:
        compile_pack(bad_pvm, spec)
        raise AssertionError("Expected PackCompileError on undefined ParseVM opcode")
    except PackCompileError:
        pass

    bad_mvm = copy.deepcopy(pack_a_raw)
    bad_mvm["microvm_program"][0]["op"] = "UOP_BOGUS_OP"
    try:
        compile_pack(bad_mvm, spec)
        raise AssertionError("Expected PackCompileError on undefined MicroVM opcode")
    except PackCompileError:
        pass

    # 4. Negative test: ParseVM CFG cycle / budget exceeded
    bad_pcfg = copy.deepcopy(pack_a_raw)
    bad_pcfg["parsevm_program"] = [
        {"label": "loop", "op": "BRANCH_FWD", "cond_mode": 0, "target": "loop"}
    ]
    try:
        compile_pack(bad_pcfg, spec)
        raise AssertionError("Expected PackCompileError on ParseVM cycle")
    except PackCompileError:
        pass

    bad_pbudget = copy.deepcopy(pack_a_raw)
    bad_pbudget["budgets"]["ParseStepBudget"] = 3
    try:
        compile_pack(bad_pbudget, spec)
        raise AssertionError("Expected PackCompileError on ParseStepBudget exceeded")
    except PackCompileError:
        pass

    # 5. Negative test: MicroVM ShortExpansionMax exceeded & Delta Log > 4 writes
    bad_mbudget = copy.deepcopy(pack_a_raw)
    bad_mbudget["budgets"]["ShortExpansionMax"] = 8
    try:
        compile_pack(bad_mbudget, spec)
        raise AssertionError("Expected PackCompileError on ShortExpansionMax exceeded")
    except PackCompileError:
        pass

    bad_delta = copy.deepcopy(pack_a_raw)
    bad_delta["templates"]["ADD_X"] = {"id": 14, "entry_label": "ovf_test"}
    bad_delta["microvm_program"].extend([
        {"label": "ovf_test", "op": "UOP_ZERO_EXT", "dst": ["GUEST", 0], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 1], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 2], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 3], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_ZERO_EXT", "dst": ["GUEST", 4], "s1": ["IMM", 0], "imm32": 1},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_delta, spec)
        raise AssertionError("Expected PackCompileError on Delta Log > 4 writes")
    except PackCompileError:
        pass

    bad_fp_delta = copy.deepcopy(pack_a_raw)
    bad_fp_delta["templates"]["BAD_FP_OVF"] = {"id": 62, "entry_label": "fp_ovf_test"}
    bad_fp_delta["microvm_program"].extend([
        {"label": "fp_ovf_test", "op": "UOP_FP_OP", "dst": ["FP", 0], "s1": ["FP", 0], "s2": ["FP", 1], "fp_subop": "FADD"},
        {"op": "UOP_FP_OP", "dst": ["FP", 1], "s1": ["FP", 0], "s2": ["FP", 1], "fp_subop": "FADD"},
        {"op": "UOP_FP_OP", "dst": ["FP", 2], "s1": ["FP", 0], "s2": ["FP", 1], "fp_subop": "FADD"},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_fp_delta, spec)
        raise AssertionError("Expected PackCompileError on FP Delta Log > 2 writes")
    except PackCompileError:
        pass

    bad_vec_delta = copy.deepcopy(pack_a_raw)
    bad_vec_delta["templates"]["BAD_VEC_OVF"] = {"id": 63, "entry_label": "vec_ovf_test"}
    bad_vec_delta["microvm_program"].extend([
        {"label": "vec_ovf_test", "op": "UOP_VINT_OP", "dst": ["VEC", 0], "s1": ["VEC", 0], "s2": ["VEC", 1], "vec_subop": "VADD"},
        {"op": "UOP_VINT_OP", "dst": ["VEC", 1], "s1": ["VEC", 0], "s2": ["VEC", 1], "vec_subop": "VADD"},
        {"op": "UOP_VINT_OP", "dst": ["VEC", 2], "s1": ["VEC", 0], "s2": ["VEC", 1], "vec_subop": "VADD"},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_vec_delta, spec)
        raise AssertionError("Expected PackCompileError on Vec Delta Log > 2 writes")
    except PackCompileError:
        pass

    bad_vstore = copy.deepcopy(pack_a_raw)
    bad_vstore["templates"]["BAD_VST_OVF"] = {"id": 61, "entry_label": "vst_ovf_test"}
    bad_vstore["microvm_program"].extend([
        {"label": "vst_ovf_test", "op": "UOP_VSTORE", "s1": ["GUEST", 0], "s2": ["VEC", 0], "imm32": 0},
        {"op": "UOP_VSTORE", "s1": ["GUEST", 0], "s2": ["VEC", 1], "imm32": 16},
        {"op": "UOP_EXPANSION_DONE"},
    ])
    try:
        compile_pack(bad_vstore, spec)
        raise AssertionError("Expected PackCompileError on VSTORE > 1")
    except PackCompileError:
        pass

    # 6. CLI subprocess negative test with intentionally ambiguous overlapping pack JSON
    with tempfile.TemporaryDirectory() as tmpd:
        bad_path = os.path.join(tmpd, "ambiguous_pack.json")
        with open(bad_path, "w", encoding="utf-8") as fh:
            json.dump(bad_overlap, fh)
        proc = subprocess.run(
            [sys.executable, os.path.abspath(__file__), "--spec", DEFAULT_SPEC_PATH, "--pack", bad_path],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        if proc.returncode == 0:
            raise AssertionError("Subprocess CLI must exit non-zero on ambiguous overlapping pack!")

    # 7. Positive compile check on Pack A and Pack B
    cp_a = compile_pack(pack_a_raw, spec)
    cp_b = compile_pack(pack_b_raw, spec)
    print(
        f"pack_compiler.py --self-test PASS: 12/12 negative controls rejected (incl. CLI rc!=0); "
        f"PackA(hash=0x{cp_a.pack_hash:08x}, cam={len(cp_a.cam_entries)}, parse={len(cp_a.parse_prog)}/{cp_a.parse_worst_steps}st, "
        f"micro={len(cp_a.micro_prog)}/{cp_a.micro_worst_steps}st) "
        f"PackB(hash=0x{cp_b.pack_hash:08x}, cam={len(cp_b.cam_entries)}, parse={len(cp_b.parse_prog)}/{cp_b.parse_worst_steps}st, "
        f"micro={len(cp_b.micro_prog)}/{cp_b.micro_worst_steps}st)"
    )
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Project Chimera v0.4 Pack Compiler")
    parser.add_argument("--spec", default=DEFAULT_SPEC_PATH, help="Path to spec/chimera_idl.json")
    parser.add_argument("--pack", help="Compile a single pack JSON (and check validity)")
    parser.add_argument("--pack-a", default=DEFAULT_PACK_A_PATH, help="Path to Pack A JSON")
    parser.add_argument("--pack-b", default=DEFAULT_PACK_B_PATH, help="Path to Pack B JSON")
    parser.add_argument("--disasm", action="store_true", help="Print pack disassembly and resource/budget map")
    parser.add_argument("--emit-header", help="Write deterministic C++17 compiled packs header to path")
    parser.add_argument("--header", default=DEFAULT_HEADER_PATH, help="Header path checked by --verify")
    parser.add_argument("--verify", action="store_true", help="Compile Pack A & Pack B and verify header matches")
    parser.add_argument("--self-test", action="store_true", help="Run compiler negative & positive self-tests")
    parser.add_argument("--seed", type=int, default=1, help="Seed for embedded golden oracle test fixtures")
    args = parser.parse_args()

    spec = load_spec(args.spec)

    if args.pack:
        try:
            with open(args.pack, "r", encoding="utf-8") as fh:
                raw = json.load(fh)
            cp = compile_pack(raw, spec)
            if args.disasm:
                print(format_disasm(cp))
            else:
                print(
                    f"COMPILED {cp.pack_name}: hash=0x{cp.pack_hash:08x} "
                    f"cam={len(cp.cam_entries)} parse={len(cp.parse_prog)} micro={len(cp.micro_prog)}"
                )
            return 0
        except (PackCompileError, json.JSONDecodeError, KeyError) as exc:
            print(f"COMPILE ERROR: {exc}", file=sys.stderr)
            return 1

    with open(args.pack_a, "r", encoding="utf-8") as fh:
        pack_a_raw = json.load(fh)
    with open(args.pack_b, "r", encoding="utf-8") as fh:
        pack_b_raw = json.load(fh)

    if args.self_test:
        try:
            return run_self_test(spec, pack_a_raw, pack_b_raw)
        except (PackCompileError, AssertionError) as exc:
            print(f"SELF-TEST FAIL: {exc}", file=sys.stderr)
            return 1

    try:
        cp_a = compile_pack(pack_a_raw, spec)
        cp_b = compile_pack(pack_b_raw, spec)
    except PackCompileError as exc:
        print(f"COMPILE ERROR: {exc}", file=sys.stderr)
        return 1

    if args.disasm:
        print(format_disasm(cp_a))
        print()
        print(format_disasm(cp_b))

    if args.emit_header:
        hdr_text = generate_cpp_header(cp_a, cp_b, seed=args.seed)
        os.makedirs(os.path.dirname(os.path.abspath(args.emit_header)), exist_ok=True)
        with open(args.emit_header, "w", encoding="utf-8") as fh:
            fh.write(hdr_text)
        print(
            f"EMITTED {args.emit_header} ({len(hdr_text)} bytes): "
            f"PackA=0x{cp_a.pack_hash:08x}, PackB=0x{cp_b.pack_hash:08x}"
        )

    if args.verify:
        expected = generate_cpp_header(cp_a, cp_b, seed=args.seed)
        if not os.path.isfile(args.header):
            print(f"VERIFY FAIL: header {args.header} missing; run --emit-header first", file=sys.stderr)
            return 1
        with open(args.header, "r", encoding="utf-8") as fh:
            actual = fh.read()
        if actual != expected:
            print(f"VERIFY FAIL: {args.header} differs from deterministic compiler output!", file=sys.stderr)
            return 1
        print(
            f"pack_compiler.py --verify PASS: PackA(hash=0x{cp_a.pack_hash:08x}, "
            f"cam={len(cp_a.cam_entries)}, parse={len(cp_a.parse_prog)}, tpl={len(cp_a.templates)}, "
            f"micro={len(cp_a.micro_prog)}, parse_worst={cp_a.parse_worst_steps}, micro_worst={cp_a.micro_worst_steps}) "
            f"PackB(hash=0x{cp_b.pack_hash:08x}, cam={len(cp_b.cam_entries)}, parse={len(cp_b.parse_prog)}, "
            f"tpl={len(cp_b.templates)}, micro={len(cp_b.micro_prog)}, parse_worst={cp_b.parse_worst_steps}, "
            f"micro_worst={cp_b.micro_worst_steps}) header_match=true"
        )

    return 0


if __name__ == "__main__":
    sys.exit(main())
