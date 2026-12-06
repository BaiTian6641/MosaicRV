#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Standalone Chimera-Omni (Wave 25) Pack Schema v2 Validator & Decode Simulator.

Extends `tools/chimera/pack_compiler.py` (without modifying it) with the frozen
Wave 25 Chimera-Omni schema contract:
  - Optional top-level `omni_config`:
      { endian_be, pkt_buf_mode, pkt_fast, be_extract, ustate_mode (0..3),
        vreg_win, vreg_acc, vec_vlen256 }
  - Wave 25 ParseVM opcodes: USTATE_SET, USTATE_CMP, USTATE_SHIFT
  - Wave 25 emitter template op kinds:
      tag_guard_eq (mask_imm, expect_imm, deopt_id)
      shape_ic_guard (shape_off, expect_shape, deopt_id)
      loop_bitmask (bounded 1..16 bit-scanner)
      loop_tile_mac (bounded 1..16 Tile-L0 -> VLEN=256 tensor micro-loop)
      fold_csum (RFC 1071 ones'-complement fold + CRC32C assist)
  - Optional template `idx31_is_zero`: true on reg_direct templates.

Also enforces the Lean-proved prefix mask invariant on CAM rules
(mask bits strictly within 8 * insn_len) and provides a full stream decoder
to prove 100% decode coverage over real compiled/emitted workload binaries.
"""
from __future__ import annotations

import copy
import dataclasses
import hashlib
import json
import pathlib
import struct
import sys
import zlib
from typing import Any, Dict, List, Optional, Set, Tuple

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
CHIMERA_DIR = SCRIPT_DIR.parent
REPO_ROOT = CHIMERA_DIR.parent.parent
if str(CHIMERA_DIR) not in sys.path:
    sys.path.insert(0, str(CHIMERA_DIR))

import pack_compiler as pc  # noqa: E402

MASK32 = pc.MASK32
MASK64 = pc.MASK64

OMNI_EXTRA_PARSEVM_OPCODES: Dict[str, int] = {
    "USTATE_SET": 16,
    "USTATE_CMP": 17,
    "USTATE_SHIFT": 18,
}

OMNI_EXTRA_EMIT_OP_KINDS: Dict[str, int] = {
    "tag_guard_eq": 12,
    "shape_ic_guard": 13,
    "loop_bitmask": 14,
    "loop_tile_mac": 15,
    "fold_csum": 16,
}

OMNI_CONFIG_BOOL_KEYS = (
    "endian_be",
    "pkt_buf_mode",
    "pkt_fast",
    "be_extract",
    "vreg_win",
    "vreg_acc",
    "vec_vlen256",
)


class OmniPackError(pc.PackCompileError):
    """Raised on any Chimera-Omni pack schema, CFG, overlap, or decode error."""


def _pack_omni_pvm_insn(
    op: int,
    dst: int,
    src: int,
    offset: int,
    width: int,
    cond_mode: int,
    aux_imm8: int,
    imm32: int,
) -> int:
    # Preserve identical 64b layout for op 0..15; for op 16..18 encode op[3:0] + hi bit in cond_mode/reserved or 5-bit view in canonical hash
    return (
        (op & 0x1F)
        | ((dst & 0x3) << 5)
        | ((src & 0x3) << 7)
        | ((offset & 0x3F) << 9)
        | ((width & 0x3F) << 15)
        | ((cond_mode & 0xF) << 21)
        | ((aux_imm8 & 0xFF) << 25)
        | ((imm32 & 0x7FFFFFFF) << 33)
    )


def _pack_omni_emit_op(
    op_kind: int,
    uop_class: int,
    rva23_op: int,
    width_fmt: int,
    stack_pop: int,
    stack_push: int,
    flags5: int,
    aux3: int,
    imm32: int,
) -> int:
    return (
        (op_kind & 0x1F)
        | ((uop_class & 0x7) << 5)
        | ((rva23_op & 0xFF) << 8)
        | ((width_fmt & 0xF) << 16)
        | ((stack_pop & 0x7) << 20)
        | ((stack_push & 0x3) << 23)
        | ((flags5 & 0x1F) << 25)
        | ((aux3 & 0x3) << 30)
        | ((imm32 & MASK32) << 32)
    )


def validate_omni_config(pack_data: Dict[str, Any], pack_name: str) -> Optional[Dict[str, Any]]:
    if "omni_config" not in pack_data:
        return None
    oc = pack_data["omni_config"]
    if not isinstance(oc, dict):
        raise OmniPackError(f"Pack '{pack_name}': omni_config must be an object")
    expected_keys = set(OMNI_CONFIG_BOOL_KEYS) | {"ustate_mode"}
    extra_keys = set(oc.keys()) - expected_keys
    if extra_keys:
        raise OmniPackError(f"Pack '{pack_name}': unexpected omni_config keys {sorted(extra_keys)}")
    norm: Dict[str, Any] = {}
    for bk in OMNI_CONFIG_BOOL_KEYS:
        if bk in oc and not isinstance(oc[bk], bool):
            raise OmniPackError(f"Pack '{pack_name}': omni_config.{bk} must be bool")
        norm[bk] = bool(oc.get(bk, False))
    umode = pc.parse_int(oc.get("ustate_mode", 0))
    if umode not in (0, 1, 2, 3):
        raise OmniPackError(f"Pack '{pack_name}': omni_config.ustate_mode={umode} must be 0..3")
    norm["ustate_mode"] = umode
    return norm


@dataclasses.dataclass
class CompiledOmniPack:
    pack_name: str
    isa_family: str
    version: str
    magic: int
    req_caps: int
    req_cap_names: List[str]
    pack_req_ztso: int
    pack_hash: int
    crc32: int
    sha256_hex: str
    sram_lut_op_shift: int
    sram_lut_op_mask: int
    sram_lut_mode_val: int
    sram_lut_mode_mask: int
    sram_lut_words: List[int]
    sram_lut_entries: List[pc.CompiledLutEntryV2]
    cam_entries: List[pc.CompiledCamEntry]
    parse_prog: List[int]
    parse_prog_meta: List[Dict[str, Any]]
    parse_entry_points: Dict[str, int]
    parse_step_budget: int
    parse_worst_steps: int
    templates: List[pc.CompiledEmitterTemplateV2]
    emitter_prog: List[int]
    short_expansion_max: int
    emitter_worst_uops: int
    stack_rat_cfg: Dict[str, Any]
    linmem_guard_cfg: Dict[str, Any]
    omni_config: Optional[Dict[str, Any]]
    utilization: Dict[str, Any]
    signature_verified: Optional[bool]
    used_omni_extensions: bool


def validate_and_compile_omni_pack(
    pack_data: Dict[str, Any],
    spec: Dict[str, Any],
    *,
    verify_signature: bool = False,
    enforce_cam_prefix_invariant: bool = True,
) -> CompiledOmniPack:
    """Validate and compile a Chimera v2 or Wave 25 Chimera-Omni pack JSON."""
    schema_ver = pc.parse_int(pack_data.get("schema_version", 1))
    if schema_ver != 2:
        raise OmniPackError(f"Chimera-Omni pack must use schema_version=2 (got {schema_ver})")

    consts = spec["constants"]
    pvm_spec = spec["parsevm"]
    pack_name = str(pack_data.get("pack_name", "")).strip()
    if not pack_name:
        raise OmniPackError("Missing pack_name")
    isa_family = str(pack_data.get("isa_family", "chimera_omni"))
    version = str(pack_data.get("version", "2.5.0"))
    magic = pc.parse_int(pack_data.get("manifest_magic", pc.CHIMERA_V2_MANIFEST_MAGIC)) & MASK32

    omni_cfg = validate_omni_config(pack_data, pack_name)

    cap_name_to_bit: Dict[str, int] = {name: int(bit) for bit, name in consts["HW_CAPS_BITS"].items()}
    cap_name_to_bit.update(pc.V2_EXTRA_HW_CAPS_BITS)
    raw_caps = list(pack_data.get("hw_caps_req", [])) + list(pack_data.get("required_caps", []))
    req_cap_names: List[str] = []
    req_cap_set: Set[str] = set()
    req_caps = 0
    for cap in raw_caps:
        cs = str(cap)
        if cs not in cap_name_to_bit:
            raise OmniPackError(f"Pack '{pack_name}': undefined hw capability '{cs}'")
        if cs not in req_cap_set:
            req_cap_set.add(cs)
            req_cap_names.append(cs)
        req_caps |= 1 << cap_name_to_bit[cs]

    pack_req_ztso = 1 if bool(pack_data.get("pack_req_ztso", 0)) else 0
    if pack_req_ztso and "CAP_ZTSO" not in req_cap_set:
        raise OmniPackError(f"Pack '{pack_name}': pack_req_ztso=1 requires CAP_ZTSO")

    stack_rat_cfg = copy.deepcopy(pack_data.get("stack_rat", {}))
    sr_en = bool(stack_rat_cfg.get("enabled", False))
    sr_depth = pc.parse_int(stack_rat_cfg.get("depth", pc.V2_STACK_RAT_MAX_DEPTH))
    sr_locals = pc.parse_int(stack_rat_cfg.get("local_slots", pc.V2_STACK_RAT_MAX_LOCALS))
    sr_temps = pc.parse_int(stack_rat_cfg.get("temp_ssa_regs", pc.V2_TEMP_SSA_MAX))
    if sr_en:
        if "CAP_STACK_RAT" not in req_cap_set:
            raise OmniPackError(f"Pack '{pack_name}': stack_rat.enabled requires CAP_STACK_RAT")
        if not (1 <= sr_depth <= pc.V2_STACK_RAT_MAX_DEPTH):
            raise OmniPackError(f"Pack '{pack_name}': stack_rat.depth={sr_depth} out of bounds")
        if not (1 <= sr_locals <= pc.V2_STACK_RAT_MAX_LOCALS):
            raise OmniPackError(f"Pack '{pack_name}': stack_rat.local_slots={sr_locals} out of bounds")
        if not (1 <= sr_temps <= pc.V2_TEMP_SSA_MAX):
            raise OmniPackError(f"Pack '{pack_name}': stack_rat.temp_ssa_regs={sr_temps} out of bounds")
    stack_rat_cfg = {
        "enabled": sr_en,
        "depth": sr_depth,
        "local_slots": sr_locals,
        "temp_ssa_regs": sr_temps,
        "folding": bool(stack_rat_cfg.get("folding", False)),
    }

    linmem_cfg = copy.deepcopy(pack_data.get("linmem_guard", {}))
    lm_en = bool(linmem_cfg.get("enabled", False))
    if lm_en and "CAP_LINMEM_GUARD" not in req_cap_set:
        raise OmniPackError(f"Pack '{pack_name}': linmem_guard.enabled requires CAP_LINMEM_GUARD")
    linmem_cfg = {
        "enabled": lm_en,
        "addr_bits": pc.parse_int(linmem_cfg.get("addr_bits", 32)),
        "guard_width_bits": pc.parse_int(linmem_cfg.get("guard_width_bits", 66)),
        "page_bytes": pc.parse_int(linmem_cfg.get("page_bytes", 4096)),
    }

    has_v25_meta = any(k in pack_data for k in ("prefix_spec", "macro_boundary", "bitfield_profiles"))
    prefix_spec_cfg: Dict[str, Any] = {}
    if "prefix_spec" in pack_data:
        raw_ps = pack_data["prefix_spec"]
        max_pfx = pc.parse_int(raw_ps.get("max_prefixes", 4))
        if not (1 <= max_pfx <= 4):
            raise OmniPackError(f"Pack '{pack_name}': prefix_spec.max_prefixes out of 1..4")
        if "CAP_PARSEVM_PREFIX" not in req_cap_set:
            raise OmniPackError(f"Pack '{pack_name}': prefix_spec requires CAP_PARSEVM_PREFIX")
        prefix_spec_cfg = {
            "max_prefixes": max_pfx,
            "escape_bytes": [pc.parse_int(b) & 0xFF for b in raw_ps.get("escape_bytes", [])],
            "flag_bits": copy.deepcopy(raw_ps.get("flag_bits", {})),
        }

    macro_boundary_cfg: Dict[str, Any] = {}
    if "macro_boundary" in pack_data:
        raw_mb = pack_data["macro_boundary"]
        min_b = pc.parse_int(raw_mb.get("min_bytes", 1))
        max_b = pc.parse_int(raw_mb.get("max_bytes", 15))
        if not (1 <= min_b <= max_b <= 16):
            raise OmniPackError(f"Pack '{pack_name}': macro_boundary bytes {min_b}..{max_b} invalid")
        sys_cause = pc.parse_int(raw_mb.get("sys_intercept_cause", 22))
        if sys_cause != 22:
            raise OmniPackError(f"Pack '{pack_name}': sys_intercept_cause must be 22")
        mb_aux6 = bool(raw_mb.get("aux6_rename", False))
        mb_pmlen16 = bool(raw_mb.get("pmlen16", False))
        if mb_aux6 and "CAP_AUX6_RENAME" not in req_cap_set:
            raise OmniPackError(f"Pack '{pack_name}': aux6_rename requires CAP_AUX6_RENAME")
        if mb_pmlen16 and "CAP_PMLEN16" not in req_cap_set:
            raise OmniPackError(f"Pack '{pack_name}': pmlen16 requires CAP_PMLEN16")
        macro_boundary_cfg = {
            "min_bytes": min_b,
            "max_bytes": max_b,
            "atomic_rollback": bool(raw_mb.get("atomic_rollback", True)),
            "sys_intercept_cause": sys_cause,
            "aux6_rename": mb_aux6,
            "pmlen16": mb_pmlen16,
        }

    bitfield_profiles_cfg: Dict[str, Any] = {}
    if "bitfield_profiles" in pack_data:
        for pname, pfields in pack_data["bitfield_profiles"].items():
            norm_pf: Dict[str, Dict[str, Any]] = {}
            for fname, fdef in pfields.items():
                hi_b = pc.parse_int(fdef["hi"])
                lo_b = pc.parse_int(fdef["lo"])
                if not (0 <= lo_b <= hi_b < 128):
                    raise OmniPackError(f"Pack '{pack_name}': invalid bitfield {pname}.{fname}")
                norm_pf[str(fname)] = {"hi": hi_b, "lo": lo_b, "sign_ext": bool(fdef.get("sign_ext", False))}
            bitfield_profiles_cfg[str(pname)] = norm_pf

    budgets = pack_data.get("budgets", {})
    parse_step_budget = pc.parse_int(budgets.get("ParseStepBudget", pc.V2_PARSEVM_MAX_STEPS))
    short_exp_max = pc.parse_int(budgets.get("ShortExpansionMax", pc.V2_EMITTER_SHORT_EXP_MAX))
    max_cam_entries = pc.parse_int(budgets.get("OverflowCamEntries", pc.V2_CAM_ENTRIES))
    if not (1 <= parse_step_budget <= pc.V2_PARSEVM_MAX_STEPS):
        raise OmniPackError(f"Pack '{pack_name}': ParseStepBudget={parse_step_budget} out of 1..128")
    if not (1 <= short_exp_max <= pc.V2_EMITTER_SHORT_EXP_MAX):
        raise OmniPackError(f"Pack '{pack_name}': ShortExpansionMax={short_exp_max} out of 1..16")
    if not (1 <= max_cam_entries <= pc.V2_CAM_ENTRIES):
        raise OmniPackError(f"Pack '{pack_name}': OverflowCamEntries={max_cam_entries} out of 1..32")

    emit_kinds = dict(pc.V2_EMIT_OP_KINDS)
    emit_kinds.update(OMNI_EXTRA_EMIT_OP_KINDS)

    raw_templates = pack_data.get("emitter_templates", {})
    if not isinstance(raw_templates, dict) or not raw_templates:
        raise OmniPackError(f"Pack '{pack_name}': missing emitter_templates")
    if len(raw_templates) > pc.V2_EMITTER_TEMPLATE_ENTRIES:
        raise OmniPackError(f"Pack '{pack_name}': > {pc.V2_EMITTER_TEMPLATE_ENTRIES} templates")

    used_omni_ext = omni_cfg is not None
    emitter_prog: List[int] = []
    compiled_templates: List[pc.CompiledEmitterTemplateV2] = []
    tpl_by_name: Dict[str, pc.CompiledEmitterTemplateV2] = {}
    used_tpl_ids: Set[int] = set()
    emitter_worst_uops = 0

    for tname, tdef in raw_templates.items():
        tid = pc.parse_int(tdef["id"])
        if not (0 <= tid < pc.V2_EMITTER_TEMPLATE_ENTRIES):
            raise OmniPackError(f"Template '{tname}' id={tid} out of 0..255")
        if tid in used_tpl_ids:
            raise OmniPackError(f"Duplicate template id {tid} on '{tname}'")
        used_tpl_ids.add(tid)

        if bool(tdef.get("idx31_is_zero", False)):
            used_omni_ext = True

        ops = tdef.get("ops", [])
        if not isinstance(ops, list) or not ops:
            raise OmniPackError(f"Template '{tname}' must have >= 1 op")
        if len(ops) > short_exp_max:
            raise OmniPackError(f"Template '{tname}' has {len(ops)} ops > ShortExpansionMax={short_exp_max}")

        tpl_req_caps_mask = 0
        for cap in tdef.get("req_caps", []):
            cs = str(cap)
            if cs not in req_cap_set:
                raise OmniPackError(f"Template '{tname}' requires '{cs}' missing from hw_caps_req")
            tpl_req_caps_mask |= 1 << cap_name_to_bit[cs]

        start_pc = len(emitter_prog)
        if start_pc + len(ops) > pc.V2_EMITTER_PROG_ENTRIES:
            raise OmniPackError(f"Pack '{pack_name}': emitter_prog > {pc.V2_EMITTER_PROG_ENTRIES}")

        foldable = bool(tdef.get("foldable", False))
        atomic_macro = bool(tdef.get("atomic_macro", True))
        category = str(tdef.get("category", "general"))
        tpl_linmem_guard = False
        tpl_req_ztso = bool(tdef.get("req_ztso", False))
        if tpl_req_ztso and not pack_req_ztso:
            raise OmniPackError(f"Template '{tname}': req_ztso=true without pack_req_ztso=1")
        if bool(tdef.get("is_sys_intercept", False)):
            if "CAP_SYS_INTERCEPT" not in req_cap_set:
                raise OmniPackError(f"Template '{tname}': is_sys_intercept without CAP_SYS_INTERCEPT")
            tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_SYS_INTERCEPT"]
        if bool(tdef.get("pmlen16", False)):
            if "CAP_PMLEN16" not in req_cap_set:
                raise OmniPackError(f"Template '{tname}': pmlen16 without CAP_PMLEN16")
            tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_PMLEN16"]
        if "guest_len_min" in tdef or "guest_len_max" in tdef:
            gl_min = pc.parse_int(tdef.get("guest_len_min", 1))
            gl_max = pc.parse_int(tdef.get("guest_len_max", 16))
            if not (1 <= gl_min <= gl_max <= 16):
                raise OmniPackError(f"Template '{tname}': guest_len_min/max out of 1..16")

        pop_arity = pc.parse_int(tdef.get("pop_arity", 0))
        push_arity = pc.parse_int(tdef.get("push_arity", 0))
        if not (0 <= pop_arity <= 7) or not (0 <= push_arity <= 3):
            raise OmniPackError(f"Template '{tname}': pop/push arity out of bounds")

        for idx_op, op_spec in enumerate(ops):
            kind = str(op_spec.get("kind", ""))
            if kind not in emit_kinds:
                raise OmniPackError(f"Template '{tname}' op[{idx_op}]: unknown kind '{kind}'")
            if kind in OMNI_EXTRA_EMIT_OP_KINDS:
                used_omni_ext = True

            # Validate Wave 25 op arguments explicitly
            if kind == "tag_guard_eq":
                for req_k in ("mask_imm", "expect_imm", "deopt_id"):
                    if req_k not in op_spec:
                        raise OmniPackError(f"Template '{tname}' op[{idx_op}] (tag_guard_eq) missing '{req_k}'")
                    _ = pc.parse_int(op_spec[req_k])
            elif kind == "shape_ic_guard":
                for req_k in ("shape_off", "expect_shape", "deopt_id"):
                    if req_k not in op_spec:
                        raise OmniPackError(f"Template '{tname}' op[{idx_op}] (shape_ic_guard) missing '{req_k}'")
                    _ = pc.parse_int(op_spec[req_k])
            elif kind == "loop_bitmask":
                max_it = pc.parse_int(op_spec.get("max_iters", 16))
                if not (1 <= max_it <= 16):
                    raise OmniPackError(f"Template '{tname}' loop_bitmask max_iters={max_it} out of 1..16")
            elif kind == "loop_tile_mac":
                tit = pc.parse_int(op_spec.get("tile_iters", 8))
                if not (1 <= tit <= 16):
                    raise OmniPackError(f"Template '{tname}' loop_tile_mac tile_iters={tit} out of 1..16")
            elif kind == "fold_csum":
                cmode_s = str(op_spec.get("csum_mode", "rfc1071"))
                if cmode_s not in ("rfc1071", "crc32c"):
                    raise OmniPackError(f"Template '{tname}' fold_csum invalid csum_mode '{cmode_s}'")

            uclass_name = str(op_spec.get("uop_class", "UOP_ALU"))
            if uclass_name not in pc.V2_UOP_CLASSES:
                raise OmniPackError(f"Template '{tname}' op[{idx_op}]: unknown uop_class '{uclass_name}'")
            rva23_name = str(op_spec.get("rva23_op", "ALU_ADD"))
            if rva23_name not in pc.V2_RVA23_OP_CODES:
                raise OmniPackError(f"Template '{tname}' op[{idx_op}]: unknown rva23_op '{rva23_name}'")

            implied_cap = pc.V2_OP_IMPLIED_CAPS.get(rva23_name)
            if implied_cap is not None and implied_cap not in req_cap_set:
                raise OmniPackError(
                    f"Template '{tname}' op[{idx_op}] ({rva23_name}) requires '{implied_cap}' in hw_caps_req"
                )
            if uclass_name == "UOP_VEC" or rva23_name.startswith("RVV_"):
                if "CAP_RVV128" not in req_cap_set:
                    raise OmniPackError(f"Template '{tname}' op[{idx_op}] requires CAP_RVV128")
                tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_RVV128"]
            if implied_cap is not None:
                tpl_req_caps_mask |= 1 << cap_name_to_bit[implied_cap]

            wfmt_name = str(op_spec.get("width", "64b"))
            if wfmt_name not in pc.V2_WIDTH_FMT_CODES:
                raise OmniPackError(f"Template '{tname}' op[{idx_op}]: invalid width '{wfmt_name}'")

            spop = pc.parse_int(op_spec.get("stack_pop", 0))
            spush = pc.parse_int(op_spec.get("stack_push", 0))
            bounds_guard = bool(op_spec.get("bounds_guard", False))
            if kind in ("linmem_load", "linmem_store", "linmem_atomic"):
                if lm_en and not bounds_guard:
                    raise OmniPackError(f"Template '{tname}' op[{idx_op}] ({kind}) must set bounds_guard=true")
                tpl_linmem_guard = tpl_linmem_guard or bounds_guard
                if "CAP_LINMEM_GUARD" in req_cap_set:
                    tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_LINMEM_GUARD"]

            ztso_ord = bool(op_spec.get("ztso_ord", False))
            if ztso_ord:
                if not pack_req_ztso:
                    raise OmniPackError(f"Template '{tname}' op[{idx_op}] sets ztso_ord=true with pack_req_ztso=0")
                tpl_req_ztso = True
                tpl_req_caps_mask |= 1 << cap_name_to_bit["CAP_ZTSO"]

            macro_first = 1 if (atomic_macro and idx_op == 0) else 0
            macro_last = 1 if (atomic_macro and idx_op == len(ops) - 1) else 0
            flags5 = (
                macro_first
                | (macro_last << 1)
                | ((1 if bounds_guard else 0) << 2)
                | ((1 if ztso_ord else 0) << 3)
                | ((1 if foldable else 0) << 4)
            )
            aux3 = pc.parse_int(op_spec.get("aux", 0)) & 0x7
            imm32 = pc.parse_int(op_spec.get("imm32", 0)) & MASK32
            if kind == "tag_guard_eq":
                imm32 = (pc.parse_int(op_spec["deopt_id"]) & 0xFFFF) | ((pc.parse_int(op_spec["expect_imm"]) & 0xFFFF) << 16)
            elif kind == "shape_ic_guard":
                imm32 = (pc.parse_int(op_spec["deopt_id"]) & 0xFFFF) | ((pc.parse_int(op_spec["shape_off"]) & 0xFFFF) << 16)

            if kind in pc.V2_EMIT_OP_KINDS:
                eword = pc.pack_v2_emit_op(
                    emit_kinds[kind],
                    pc.V2_UOP_CLASSES[uclass_name],
                    pc.V2_RVA23_OP_CODES[rva23_name],
                    pc.V2_WIDTH_FMT_CODES[wfmt_name],
                    spop,
                    spush,
                    flags5,
                    aux3,
                    imm32,
                )
            else:
                eword = _pack_omni_emit_op(
                    emit_kinds[kind],
                    pc.V2_UOP_CLASSES[uclass_name],
                    pc.V2_RVA23_OP_CODES[rva23_name],
                    pc.V2_WIDTH_FMT_CODES[wfmt_name],
                    spop,
                    spush,
                    flags5,
                    aux3,
                    imm32,
                )
            emitter_prog.append(eword)

        desc_word = pc.pack_v2_tpl_desc(
            True, start_pc, len(ops), pop_arity, push_arity, foldable, tpl_linmem_guard, tpl_req_ztso, tpl_req_caps_mask
        )
        emitter_worst_uops = max(emitter_worst_uops, len(ops))
        ct = pc.CompiledEmitterTemplateV2(
            tpl_id=tid,
            name=tname,
            start_pc=start_pc,
            uop_count=len(ops),
            pop_arity=pop_arity,
            push_arity=push_arity,
            foldable=foldable,
            linmem_guard=tpl_linmem_guard,
            req_ztso=tpl_req_ztso,
            req_caps=tpl_req_caps_mask,
            desc_word=desc_word,
            category=category,
        )
        tpl_by_name[tname] = ct
        compiled_templates.append(ct)

    compiled_templates.sort(key=lambda t: t.tpl_id)

    # ParseVM program
    pvm_opcodes: Dict[str, int] = dict(pvm_spec["opcodes"])
    pvm_opcodes.update(pc.V2_EXTRA_PARSEVM_OPCODES)
    pvm_opcodes.update(OMNI_EXTRA_PARSEVM_OPCODES)

    raw_parse = pack_data.get("parsevm_program", [])
    if len(raw_parse) > pc.V2_PARSEVM_PROG_ENTRIES:
        raise OmniPackError(f"Pack '{pack_name}': parsevm_program > {pc.V2_PARSEVM_PROG_ENTRIES}")

    parse_labels: Dict[str, int] = {}
    for idx, insn in enumerate(raw_parse):
        if "label" in insn:
            lbl = str(insn["label"])
            if lbl in parse_labels:
                raise OmniPackError(f"Pack '{pack_name}': duplicate parsevm label '{lbl}'")
            parse_labels[lbl] = idx

    parse_prog: List[int] = []
    parse_meta: List[Dict[str, Any]] = []
    leb128_ops_used = 0

    for idx, insn in enumerate(raw_parse):
        op_name = str(insn.get("op", ""))
        if op_name not in pvm_opcodes:
            raise OmniPackError(f"Pack '{pack_name}' parse pc={idx}: undefined opcode '{op_name}'")
        if op_name in OMNI_EXTRA_PARSEVM_OPCODES:
            used_omni_ext = True
        op_code = pvm_opcodes[op_name]
        dst = pc.parse_int(insn.get("dst", 0))
        src = pc.parse_int(insn.get("src", 0))
        offset = pc.parse_int(insn.get("offset", 0))
        width = pc.parse_int(insn.get("width", 0))
        cm_raw = insn.get("cond_mode", 0)
        cmode = pc.PVM_COND_MODE_NAME_TO_CODE[cm_raw] if isinstance(cm_raw, str) else pc.parse_int(cm_raw)
        aux8 = pc.parse_int(insn.get("aux_imm8", 0))
        imm32 = pc.parse_int(insn.get("imm32", 0)) & MASK32

        if not (0 <= dst <= 3) or not (0 <= src <= 3):
            raise OmniPackError(f"ParseVM pc={idx}: dst/src out of 0..3")
        if not (0 <= offset <= 63) or not (0 <= width <= 63):
            raise OmniPackError(f"ParseVM pc={idx}: offset/width out of 0..63")

        step_cost = 1
        if op_name in ("DECODE_ULEB128", "DECODE_SLEB128"):
            max_bytes = pc.parse_int(insn.get("max_bytes", width))
            if not (1 <= max_bytes <= 10):
                raise OmniPackError(f"ParseVM pc={idx}: LEB max_bytes={max_bytes} out of 1..10")
            if op_name == "DECODE_SLEB128" or bool(insn.get("signed", False)):
                cmode |= 0x1
            if bool(insn.get("is64", max_bytes > 5)):
                cmode |= 0x2
            if bool(insn.get("strict_end", True)):
                cmode |= 0x4
            if bool(insn.get("to_field", False)):
                cmode |= 0x8
            width = max_bytes
            step_cost = max_bytes
            leb128_ops_used += 1
        elif op_name == "CONSUME" and (bool(insn.get("varint_vec", False)) or ((cmode & 0x2) != 0)):
            max_vec_bytes = pc.parse_int(insn.get("max_vec_bytes", 56))
            if not (1 <= max_vec_bytes <= 62):
                raise OmniPackError(f"ParseVM pc={idx} (CONSUME varint_vec): max_vec_bytes={max_vec_bytes} out of 1..62")
            cmode |= 0x2
            if bool(insn.get("strict_end", True)):
                cmode |= 0x4
            step_cost = max_vec_bytes
            leb128_ops_used += 1
        elif op_name == "PEEK_LE":
            nbytes = pc.parse_int(insn.get("nbytes", width))
            if nbytes not in (1, 2, 4, 8, 16):
                raise OmniPackError(f"ParseVM pc={idx}: PEEK_LE nbytes={nbytes} invalid")
            width = nbytes
            step_cost = 2 if nbytes == 16 else 1
        elif op_name == "PREFIX_ACC":
            if "mask" in insn or "pattern" in insn or "flags" in insn:
                pm = pc.parse_int(insn.get("mask", 0xFF)) & 0xFF
                pp = pc.parse_int(insn.get("pattern", 0)) & 0xFF
                pf = pc.parse_int(insn.get("flags", 0)) & 0xFFFF
                imm32 = pm | (pp << 8) | (pf << 16)
        elif op_name == "VEC_HINT":
            cmode = 0xC | (cmode & 0x3)
            if "hint" in insn:
                aux8 = pc.parse_int(insn["hint"]) & 0xFF
        elif op_name == "SEC_DISPATCH":
            if "mask" in insn or "pattern" in insn:
                pm = pc.parse_int(insn.get("mask", 0xFF)) & 0xFF
                pp = pc.parse_int(insn.get("pattern", 0)) & 0xFF
                imm32 = pm | (pp << 8)
        elif op_name == "BITFIELD_ASM":
            if "hi" in insn and "lo" in insn:
                hi_b = pc.parse_int(insn["hi"])
                lo_b = pc.parse_int(insn["lo"])
                if not (0 <= lo_b <= hi_b < 64):
                    raise OmniPackError(f"ParseVM pc={idx} BITFIELD_ASM invalid slice [{hi_b}:{lo_b}]")
                offset = lo_b
                width = (hi_b - lo_b + 1) & 0x3F
            if "shift" in insn:
                aux8 = pc.parse_int(insn["shift"]) & 0x3F
            if bool(insn.get("from_window", False)):
                cmode |= 1
            if bool(insn.get("sign_ext", False)):
                cmode |= 2
            if bool(insn.get("or_acc", False)):
                cmode |= 4
            if bool(insn.get("to_field", False)):
                cmode |= 8
        elif op_name in ("USTATE_SET", "USTATE_CMP", "USTATE_SHIFT"):
            if "ustate_val" in insn:
                aux8 = pc.parse_int(insn["ustate_val"]) & 0xFF
            if "mask" in insn or "expect" in insn:
                um = pc.parse_int(insn.get("mask", 0xFF)) & 0xFF
                ue = pc.parse_int(insn.get("expect", 0)) & 0xFF
                imm32 = um | (ue << 8)

        target_pc = -1
        if op_name == "BRANCH_FWD":
            if "target" in insn:
                tlbl = str(insn["target"])
                if tlbl not in parse_labels:
                    raise OmniPackError(f"ParseVM pc={idx}: undefined target '{tlbl}'")
                target_pc = parse_labels[tlbl]
                cmode |= 8
                aux8 = target_pc
            else:
                target_pc = (aux8 & 0xFF) if (cmode & 8) else (idx + (aux8 & 0xFF))
        elif op_name == "SEC_DISPATCH" and "target" in insn:
            tlbl = str(insn["target"])
            if tlbl not in parse_labels:
                raise OmniPackError(f"ParseVM pc={idx}: undefined SEC_DISPATCH target '{tlbl}'")
            target_pc = parse_labels[tlbl]
            cmode |= 8
            aux8 = target_pc
        elif op_name == "ACCEPT":
            if "template" in insn:
                tname = str(insn["template"])
                if tname not in tpl_by_name:
                    raise OmniPackError(f"ParseVM pc={idx}: undefined template '{tname}'")
                aux8 = tpl_by_name[tname].tpl_id

        if op_code <= 15:
            pword = pc.pack_pvm_insn(op_code, dst, src, offset, width, cmode, aux8, imm32)
        else:
            pword = _pack_omni_pvm_insn(op_code, dst, src, offset, width, cmode, aux8, imm32)
        parse_prog.append(pword)
        parse_meta.append({
            "pc": idx,
            "op_code": op_code,
            "op_name": op_name,
            "dst": dst,
            "src": src,
            "offset": offset,
            "width": width,
            "cond_mode": cmode,
            "aux_imm8": aux8,
            "imm32": imm32,
            "target_pc": target_pc,
            "step_cost": step_cost,
            "raw": insn,
        })

    # Tier-1 SRAM LUT
    sram_lut = pack_data.get("sram_lut")
    if not isinstance(sram_lut, dict):
        raise OmniPackError(f"Pack '{pack_name}': missing sram_lut")
    op_shift = pc.parse_int(sram_lut.get("op_shift", 0))
    op_mask = pc.parse_int(sram_lut.get("op_mask", 0xFF))
    lut_mode_val = pc.parse_int(sram_lut.get("mode_val", 0x01)) & 0xFF
    lut_mode_mask = pc.parse_int(sram_lut.get("mode_mask", 0xFF)) & 0xFF
    if not (0 <= op_shift <= 56) or not (1 <= op_mask <= 0xFF):
        raise OmniPackError(f"Pack '{pack_name}': invalid sram_lut op_shift/op_mask")

    raw_lut_entries = sram_lut.get("entries", [])
    if not raw_lut_entries or len(raw_lut_entries) > pc.V2_SRAM_LUT_ENTRIES:
        raise OmniPackError(f"Pack '{pack_name}': sram_lut.entries count {len(raw_lut_entries)} invalid")

    sram_lut_words = [
        pc.pack_v2_lut_entry(False, pc.V2_LUT_DELEGATE_CODES["trap"], 1, 0, 0, 0, 0, lut_mode_val, 0)
        for _ in range(pc.V2_SRAM_LUT_ENTRIES)
    ]
    seen_lut_opcodes: Dict[int, str] = {}
    cam_delegate_prefixes: Set[int] = set()
    parse_entry_points: Dict[str, int] = {"root": 0}
    compiled_lut_entries: List[pc.CompiledLutEntryV2] = []
    lut_category_counts: Dict[str, int] = {}

    for entry in raw_lut_entries:
        opcode = pc.parse_int(entry["opcode"])
        ename = str(entry.get("name", f"op_0x{opcode:02x}"))
        if not (0 <= opcode < pc.V2_SRAM_LUT_ENTRIES):
            raise OmniPackError(f"sram_lut '{ename}' opcode 0x{opcode:x} out of range")
        if (opcode & ~op_mask) != 0:
            raise OmniPackError(f"sram_lut '{ename}' opcode 0x{opcode:02x} outside op_mask 0x{op_mask:02x}")
        if opcode in seen_lut_opcodes:
            raise OmniPackError(f"sram_lut duplicate opcode 0x{opcode:02x}: {seen_lut_opcodes[opcode]} vs {ename}")
        seen_lut_opcodes[opcode] = ename

        dtier = str(entry.get("delegate_tier", "emit"))
        if dtier not in pc.V2_LUT_DELEGATE_CODES:
            raise OmniPackError(f"sram_lut '{ename}': invalid delegate_tier '{dtier}'")
        dcode = pc.V2_LUT_DELEGATE_CODES[dtier]
        e_mode = pc.parse_int(entry.get("mode_val", lut_mode_val)) & 0xFF
        ilen = pc.parse_int(entry.get("insn_len", 1))
        if not (1 <= ilen <= consts["MAX_INSN_BYTES"]):
            raise OmniPackError(f"sram_lut '{ename}': insn_len={ilen} out of 1..16")

        target_id = 0
        target_name = ""
        aux32 = pc.parse_int(entry.get("aux32", 0)) & MASK32
        spop = 0
        spush = 0
        lut_flags = 0

        if dtier == "emit":
            tname = str(entry.get("template", ""))
            if tname not in tpl_by_name:
                raise OmniPackError(f"sram_lut '{ename}': undefined template '{tname}'")
            ct = tpl_by_name[tname]
            target_id, target_name = ct.tpl_id, tname
            spop, spush = ct.pop_arity, ct.push_arity
            lut_flags = (1 if ct.foldable else 0) | ((1 if ct.linmem_guard else 0) << 1) | ((1 if ct.req_ztso else 0) << 2)
        elif dtier == "parsevm":
            plbl = str(entry.get("parse_entry", ""))
            if plbl not in parse_labels:
                raise OmniPackError(f"sram_lut '{ename}': undefined parse_entry '{plbl}'")
            target_id = parse_labels[plbl]
            target_name = plbl
            parse_entry_points[plbl] = target_id
            if "template" in entry:
                tname = str(entry["template"])
                if tname not in tpl_by_name:
                    raise OmniPackError(f"sram_lut '{ename}': undefined template '{tname}'")
                ct = tpl_by_name[tname]
                spop, spush = ct.pop_arity, ct.push_arity
                aux32 = ct.tpl_id
                lut_flags = (1 if ct.foldable else 0) | ((1 if ct.linmem_guard else 0) << 1) | ((1 if ct.req_ztso else 0) << 2)
        elif dtier == "cam":
            cam_delegate_prefixes.add(opcode)
            target_name = "tier2_cam"
        else:
            target_name = "trap_illegal"

        cat = str(entry.get("category", "core"))
        lut_category_counts[cat] = lut_category_counts.get(cat, 0) + 1
        word = pc.pack_v2_lut_entry(True, dcode, ilen, target_id, spop, spush, lut_flags, e_mode, aux32)
        sram_lut_words[opcode] = word
        compiled_lut_entries.append(
            pc.CompiledLutEntryV2(
                opcode=opcode, name=ename, delegate_tier=dtier, insn_len=ilen,
                target_id=target_id, target_name=target_name, mode_val=e_mode,
                stack_pop=spop, stack_push=spush, category=cat, word=word,
            )
        )
    compiled_lut_entries.sort(key=lambda e: e.opcode)

    # Tier-2 Overflow CAM
    raw_cam = pack_data.get("cam_rules", [])
    if len(raw_cam) > max_cam_entries:
        raise OmniPackError(f"Pack '{pack_name}': cam_rules > {max_cam_entries}")

    parsed_cam_rules: List[Dict[str, Any]] = []
    cam_prefixes_matched: Set[int] = set()
    for idx, rule in enumerate(raw_cam):
        rname = str(rule.get("name", f"cam_{idx}"))
        prio = pc.parse_int(rule.get("priority", idx))
        mask = pc.parse_int(rule["mask"]) & MASK64
        pattern = pc.parse_int(rule["pattern"]) & MASK64
        if (pattern & ~mask) != 0:
            raise OmniPackError(f"CAM rule '{rname}' has pattern bits outside mask")
        ilen = pc.parse_int(rule["insn_len"])
        if not (1 <= ilen <= consts["MAX_INSN_BYTES"]):
            raise OmniPackError(f"CAM rule '{rname}' insn_len={ilen} out of 1..16")
        # Lean-proved prefix mask invariant: mask bits cannot exceed 8 * insn_len
        if enforce_cam_prefix_invariant and ilen < 8 and (mask >> (8 * ilen)) != 0:
            raise OmniPackError(
                f"CAM rule '{rname}' violates Lean prefix-mask invariant: mask 0x{mask:x} exceeds insn_len={ilen} bytes"
            )
        mval = pc.parse_int(rule.get("mode_val", lut_mode_val)) & 0xFF
        mmask = pc.parse_int(rule.get("mode_mask", lut_mode_mask)) & 0xFF
        if (mval & ~mmask) != 0:
            raise OmniPackError(f"CAM rule '{rname}' mode_val bits outside mode_mask")

        if op_shift == 0 and ((mask & op_mask) == op_mask):
            prefix_b0 = pattern & op_mask
            if prefix_b0 in seen_lut_opcodes and prefix_b0 not in cam_delegate_prefixes:
                raise OmniPackError(
                    f"Tier-1/Tier-2 conflict: CAM '{rname}' matches byte-0 0x{prefix_b0:02x} not marked delegate_tier='cam'"
                )
            cam_prefixes_matched.add(prefix_b0)

        delegate_pvm = False
        if "parse_entry" in rule:
            plbl = str(rule["parse_entry"])
            if plbl not in parse_labels:
                raise OmniPackError(f"CAM '{rname}' undefined parse_entry '{plbl}'")
            target_id = parse_labels[plbl]
            parse_entry_points[plbl] = target_id
            delegate_pvm = True
            tname = str(rule.get("template", plbl))
            if "template" in rule and rule["template"] not in tpl_by_name:
                raise OmniPackError(f"CAM '{rname}' undefined template '{rule['template']}'")
        else:
            tname = str(rule["template"])
            if tname not in tpl_by_name:
                raise OmniPackError(f"CAM '{rname}' undefined template '{tname}'")
            target_id = tpl_by_name[tname].tpl_id

        imm_spec = rule.get("imm")
        imm_valid = imm_spec is not None
        imm_slot = pc.parse_int(imm_spec.get("slot", 3)) if imm_valid else 3
        imm_val = (pc.parse_int(imm_spec.get("val", 0)) & MASK64) if imm_valid else 0

        fields = rule.get("fields", [])
        if len(fields) > 4:
            raise OmniPackError(f"CAM '{rname}' has >4 fields")
        descs_word = 0
        used_slots: Set[int] = set()
        for f_idx, fspec in enumerate(fields):
            slot = pc.parse_int(fspec["slot"])
            if slot in used_slots:
                raise OmniPackError(f"CAM '{rname}' duplicate field slot {slot}")
            used_slots.add(slot)
            d_word = pc.pack_cam_desc(
                pc.parse_int(fspec["offset"]),
                pc.parse_int(fspec["width"]),
                bool(fspec.get("sign_ext", False)),
                slot,
            )
            descs_word |= d_word << (f_idx * 16)

        ctrl_word = pc.pack_v2_cam_ctrl(True, mval, mmask, ilen, target_id, delegate_pvm, imm_valid, imm_slot)
        parsed_cam_rules.append({
            "orig_idx": idx, "name": rname, "priority": prio,
            "mask": mask, "pattern": pattern, "mode_val": mval, "mode_mask": mmask,
            "insn_len": ilen, "tpl_id": target_id, "tpl_name": tname,
            "ctrl": ctrl_word, "descs": descs_word, "imm_val": imm_val,
        })

    pc._check_cam_overlaps(parsed_cam_rules)
    for pref in sorted(cam_delegate_prefixes):
        if pref not in cam_prefixes_matched:
            raise OmniPackError(f"sram_lut delegates 0x{pref:02x} to CAM, but no cam_rule matches")
    parsed_cam_rules.sort(key=lambda r: (r["priority"], r["orig_idx"]))
    cam_entries = [
        pc.CompiledCamEntry(
            index=hw_idx, name=r["name"], priority=r["priority"],
            mask=r["mask"], pattern=r["pattern"], ctrl=r["ctrl"],
            descs=r["descs"], imm_val=r["imm_val"], mode_val=r["mode_val"],
            mode_mask=r["mode_mask"], insn_len=r["insn_len"],
            tpl_id=r["tpl_id"], tpl_name=r["tpl_name"],
        )
        for hw_idx, r in enumerate(parsed_cam_rules)
    ]

    parse_worst_steps = pc._verify_parsevm_cfg_v2(
        parse_meta,
        list(parse_entry_points.values()),
        parse_step_budget,
        pc.V2_PARSEVM_MAX_STEPS,
        pvm_opcodes["ACCEPT"],
        pvm_opcodes["REJECT"],
        pvm_opcodes["BRANCH_FWD"],
    )

    # Canonical payload hash/CRC32 (exact match to pack_compiler.py for legacy packs)
    payload = bytearray()
    payload.extend(struct.pack("<II", magic, 2))
    payload.extend(
        pack_name.encode("utf-8") + b"\0" + isa_family.encode("utf-8") + b"\0" + version.encode("utf-8") + b"\0"
    )
    payload.extend(
        struct.pack(
            "<IIIIBBBB",
            req_caps & MASK32, pack_req_ztso, parse_step_budget, short_exp_max,
            op_shift & 0xFF, op_mask & 0xFF, lut_mode_val & 0xFF, lut_mode_mask & 0xFF,
        )
    )
    payload.extend(
        struct.pack(
            "<IIIII",
            len(sram_lut_words), len(cam_entries), len(parse_prog), len(compiled_templates), len(emitter_prog)
        )
    )
    for w in sram_lut_words:
        payload.extend(w.to_bytes(8, "little"))
    for c in cam_entries:
        for w in (c.mask, c.pattern, c.ctrl, c.descs, c.imm_val):
            payload.extend(w.to_bytes(8, "little"))
    for pw in parse_prog:
        payload.extend(pw.to_bytes(8, "little"))
    for t in compiled_templates:
        payload.extend(t.tpl_id.to_bytes(2, "little") + t.desc_word.to_bytes(8, "little"))
    for ew in emitter_prog:
        payload.extend(ew.to_bytes(8, "little"))
    if has_v25_meta:
        v25_meta_bytes = json.dumps(
            {
                "prefix_spec": prefix_spec_cfg,
                "macro_boundary": macro_boundary_cfg,
                "bitfield_profiles": bitfield_profiles_cfg,
            },
            sort_keys=True,
            separators=(",", ":"),
        ).encode("utf-8")
        payload.extend(struct.pack("<I", len(v25_meta_bytes)))
        payload.extend(v25_meta_bytes)
    if omni_cfg is not None:
        omni_bytes = json.dumps(omni_cfg, sort_keys=True, separators=(",", ":")).encode("utf-8")
        payload.extend(struct.pack("<I", len(omni_bytes)))
        payload.extend(omni_bytes)

    digest = hashlib.sha256(payload).digest()
    sha256_hex = digest.hex()
    crc32_val = zlib.crc32(payload) & MASK32
    pack_hash = int.from_bytes(digest[:4], "little") or 1

    sig_verified: Optional[bool] = None
    sig_block = pack_data.get("signature")
    if isinstance(sig_block, dict) and ("sha256" in sig_block or "crc32" in sig_block):
        sig_ok = True
        if "sha256" in sig_block and str(sig_block["sha256"]).lower() != sha256_hex:
            sig_ok = False
        if "crc32" in sig_block and pc.parse_int(sig_block["crc32"]) != crc32_val:
            sig_ok = False
        if "pack_hash" in sig_block and pc.parse_int(sig_block["pack_hash"]) != pack_hash:
            sig_ok = False
        sig_verified = sig_ok
        if verify_signature and not sig_ok:
            raise OmniPackError(
                f"Pack '{pack_name}': signature mismatch! computed sha256={sha256_hex} crc32=0x{crc32_val:08x} hash=0x{pack_hash:08x}"
            )

    lut_direct = sum(1 for e in compiled_lut_entries if e.delegate_tier == "emit")
    lut_pvm = sum(1 for e in compiled_lut_entries if e.delegate_tier == "parsevm")
    lut_cam = sum(1 for e in compiled_lut_entries if e.delegate_tier == "cam")
    lut_trap = sum(1 for e in compiled_lut_entries if e.delegate_tier == "trap")
    utilization = {
        "sram_lut_used": len(compiled_lut_entries),
        "sram_lut_capacity": pc.V2_SRAM_LUT_ENTRIES,
        "sram_lut_breakdown": {
            "direct_emit": lut_direct,
            "parsevm_imm": lut_pvm,
            "tier2_cam_prefix": lut_cam,
            "explicit_trap": lut_trap,
        },
        "sram_lut_categories": dict(sorted(lut_category_counts.items())),
        "cam_used": len(cam_entries),
        "cam_capacity": max_cam_entries,
        "parsevm_used": len(parse_prog),
        "parsevm_capacity": pc.V2_PARSEVM_PROG_ENTRIES,
        "parsevm_entry_points": len(parse_entry_points),
        "parsevm_leb128_ops": leb128_ops_used,
        "parsevm_worst_steps": parse_worst_steps,
        "parsevm_step_budget": parse_step_budget,
        "templates_used": len(compiled_templates),
        "templates_capacity": pc.V2_EMITTER_TEMPLATE_ENTRIES,
        "emitter_prog_used": len(emitter_prog),
        "emitter_prog_capacity": pc.V2_EMITTER_PROG_ENTRIES,
        "emitter_worst_uops": emitter_worst_uops,
        "short_expansion_max": short_exp_max,
        "total_mapped_opcodes": len(compiled_lut_entries) - lut_cam + len(cam_entries),
        "binary_bytes": len(payload) + 44,
    }

    return CompiledOmniPack(
        pack_name=pack_name,
        isa_family=isa_family,
        version=version,
        magic=magic,
        req_caps=req_caps,
        req_cap_names=req_cap_names,
        pack_req_ztso=pack_req_ztso,
        pack_hash=pack_hash,
        crc32=crc32_val,
        sha256_hex=sha256_hex,
        sram_lut_op_shift=op_shift,
        sram_lut_op_mask=op_mask,
        sram_lut_mode_val=lut_mode_val,
        sram_lut_mode_mask=lut_mode_mask,
        sram_lut_words=sram_lut_words,
        sram_lut_entries=compiled_lut_entries,
        cam_entries=cam_entries,
        parse_prog=parse_prog,
        parse_prog_meta=parse_meta,
        parse_entry_points=parse_entry_points,
        parse_step_budget=parse_step_budget,
        parse_worst_steps=parse_worst_steps,
        templates=compiled_templates,
        emitter_prog=emitter_prog,
        short_expansion_max=short_exp_max,
        emitter_worst_uops=emitter_worst_uops,
        stack_rat_cfg=stack_rat_cfg,
        linmem_guard_cfg=linmem_cfg,
        omni_config=omni_cfg,
        utilization=utilization,
        signature_verified=sig_verified,
        used_omni_extensions=used_omni_ext,
    )


def sign_omni_pack(pack_data: Dict[str, Any], spec: Dict[str, Any]) -> Dict[str, Any]:
    cp = validate_and_compile_omni_pack(pack_data, spec, verify_signature=False)
    pack_data["signature"] = {
        "algorithm": "sha256+crc32",
        "pack_hash": f"0x{cp.pack_hash:08x}",
        "crc32": f"0x{cp.crc32:08x}",
        "sha256": cp.sha256_hex,
    }
    validate_and_compile_omni_pack(pack_data, spec, verify_signature=True)
    return pack_data


def _extract_bits(val: int, off: int, wid: int, signed: bool) -> int:
    mask = (1 << wid) - 1
    raw = (val >> off) & mask
    if signed and wid > 0 and ((raw >> (wid - 1)) & 1):
        raw |= (~0 << wid) & MASK64
    return raw & MASK64


def _build_win128(insn_bytes: bytes, endian_be: bool, word_swap_bytes: int = 4) -> int:
    """Build 128-bit instruction window respecting omni_config.endian_be.
    For fixed-32b BE ISAs (MIPS64 BE), each 4-byte word is byte-swapped so bit[31:0]
    has standard architectural bit positions; for byte-stream BE (JVM/P4),
    bytes[0..15] sit at bytes 0..15 little-endian in window[127:0] with BE field extract."""
    b = insn_bytes[:16].ljust(16, b"\x00")
    if endian_be and word_swap_bytes == 4:
        swapped = bytearray()
        for i in range(0, 16, 4):
            swapped.extend(b[i : i + 4][::-1])
        return int.from_bytes(swapped, "little")
    return int.from_bytes(b, "little")


def simulate_omni_decode(
    raw: Dict[str, Any],
    cp: CompiledOmniPack,
    insn_bytes: bytes,
    mode_key: int,
    *,
    ustate_in: int = 0,
    fixed_word_be_swap: bool = False,
) -> Dict[str, Any]:
    """Cycle-accurate Chimera-Omni 3-tier decoder + ParseVM v3 reference simulator."""
    fetch_bytes = min(len(insn_bytes), 16)
    valid_bytes = min(len(insn_bytes), 32)  # 32B dual-page fetch queue for multi-chunk CONSUME
    endian_be = bool((cp.omni_config or {}).get("endian_be", False))
    win128 = _build_win128(insn_bytes[:fetch_bytes], endian_be and fixed_word_be_swap, word_swap_bytes=4)
    win256 = int.from_bytes(insn_bytes[:valid_bytes], "little") if valid_bytes else 0
    win64 = win128 & MASK64
    id_to_tname = {int(v["id"]): k for k, v in raw["emitter_templates"].items()}
    parse_labels = cp.parse_entry_points

    op_shift = cp.sram_lut_op_shift
    op_mask = cp.sram_lut_op_mask
    lut_mode_ok = (mode_key & cp.sram_lut_mode_mask) == cp.sram_lut_mode_val
    if lut_mode_ok and (fetch_bytes <= (op_shift >> 3)):
        return {"status": "need_more", "fault": 2, "ustate_out": ustate_in}

    lut_by_opc = {
        pc.parse_int(e["opcode"]): e
        for e in raw["sram_lut"]["entries"]
        if e.get("delegate_tier") not in ("cam", "trap")
    }
    trap_opcs = {
        pc.parse_int(e["opcode"])
        for e in raw["sram_lut"]["entries"]
        if e.get("delegate_tier") == "trap"
    }

    p_pc = 0
    ptr = 0
    fields = [0, 0, 0, 0]
    acc = [0, 0, 0, 0]
    f3_wr = False
    ustate = ustate_in & 0xFF
    ustate_mode = (cp.omni_config or {}).get("ustate_mode", 0)

    def _finish_accept(ilen: int, tid: int, f0: int, f1: int, f2: int, f3: int, steps: int, tier: str) -> Dict[str, Any]:
        # Apply implicit ustate_mode 1 (Thumb-2 IT shift) if instruction wasn't IT itself and ustate_out not explicitly modified
        nonlocal ustate
        pred_active = False
        if ustate_mode == 1 and (ustate & 0x0F) != 0 and tier != "ustate_set":
            pred_active = True
            # Shift mask[3:0] left by 1, maintaining firstcond[3:1]
            mask4 = ustate & 0x0F
            new_mask = (mask4 << 1) & 0x0F
            if new_mask == 0:
                ustate = 0
            else:
                cond_hi = ustate & 0xE0
                cond0 = (mask4 >> 3) & 1
                ustate = cond_hi | (cond0 << 4) | new_mask
        return {
            "status": "accept",
            "tier": tier,
            "insn_len": ilen,
            "tpl_id": tid,
            "tpl_name": id_to_tname.get(tid, f"UNKNOWN_{tid}"),
            "f0": f0,
            "f1": f1,
            "f2": f2,
            "f3": f3,
            "steps": steps,
            "ustate_out": ustate,
            "predicated": pred_active,
        }

    # Tier-2 CAM takes precedence when LUT delegates to CAM or misses!
    cam_hit_entry: Optional[pc.CompiledCamEntry] = None
    for c in cp.cam_entries:
        if (mode_key & c.mode_mask) == c.mode_val and (win64 & c.mask) == c.pattern:
            cam_hit_entry = c
            break

    if lut_mode_ok:
        opc = (win64 >> op_shift) & op_mask
        if opc in trap_opcs and cam_hit_entry is None:
            return {"status": "reject", "fault": 1, "ustate_out": ustate}
        if opc in lut_by_opc:
            ent = lut_by_opc[opc]
            ilen = pc.parse_int(ent["insn_len"])
            if fetch_bytes < ilen:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            tname = str(ent["template"])
            tid = int(raw["emitter_templates"][tname]["id"])
            if ent.get("delegate_tier", "emit") == "emit":
                return _finish_accept(ilen, tid, 0, 0, 0, (tid | 0x100), 1, "lut_emit")
            p_pc = parse_labels[str(ent["parse_entry"])]
            ptr = ilen
            acc[0] = tid & 0xFF
            fields[3] = tid | 0x100
        elif cam_hit_entry is not None:
            if fetch_bytes < cam_hit_entry.insn_len:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            if (cam_hit_entry.ctrl >> 30) & 1:
                p_pc = cam_hit_entry.tpl_id
                ptr = cam_hit_entry.insn_len
                acc[0] = 0
            else:
                f_cam = [0, 0, 0, cam_hit_entry.tpl_id | 0x100]
                for f_idx in range(4):
                    dw = (cam_hit_entry.descs >> (f_idx * 16)) & 0xFFFF
                    f_wid = ((dw >> 6) & 0x1F) | (((dw >> 14) & 1) << 5)
                    if f_wid != 0:
                        f_off = (dw & 0x3F) | (((dw >> 15) & 1) << 6)
                        f_sgn = bool((dw >> 11) & 1)
                        sl = (dw >> 12) & 3
                        f_cam[sl] = _extract_bits(win128, f_off, f_wid, f_sgn)
                return _finish_accept(
                    cam_hit_entry.insn_len, cam_hit_entry.tpl_id,
                    f_cam[0], f_cam[1], f_cam[2], f_cam[3], 1, "cam_emit"
                )
        else:
            # Tier-1 miss -> ParseVM root
            p_pc = 0

    pfx_flags = 0
    pfx_cnt = 0
    pred = False
    vm_len = 0
    ustate_set_this_insn = False

    for step in range(cp.parse_step_budget):
        if p_pc >= len(cp.parse_prog_meta):
            return {"status": "reject", "fault": 3, "ustate_out": ustate}
        ins = cp.parse_prog_meta[p_pc]
        op = ins["op_code"]
        op_name = ins["op_name"]
        dst = ins["dst"]
        src = ins["src"]
        off = ins["offset"]
        wid = ins["width"]
        cm = ins["cond_mode"]
        aux8 = ins["aux_imm8"]
        imm32 = ins["imm32"]
        sext32 = (imm32 | (~0 << 32)) & MASK64 if (imm32 & 0x80000000) else imm32
        next_pc = p_pc + 1

        if op_name == "PEEK":
            sb = (off & 0xF) if (cm & 1) else (ptr + (off & 0xF))
            nb = 1 if (wid & 0xF) == 0 else min(wid & 0xF, 8)
            if sb + nb > valid_bytes:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            raw_b = insn_bytes[sb : sb + nb]
            if endian_be and not fixed_word_be_swap:
                val = int.from_bytes(raw_b, "big")
            else:
                val = int.from_bytes(raw_b, "little")
            if (cm & 2) and nb < 8 and (val & (1 << (nb * 8 - 1))):
                val |= (~0 << (nb * 8)) & MASK64
            acc[dst] = val & MASK64
            if cm & 8:
                fields[dst] = acc[dst]
                if dst == 3:
                    f3_wr = True
        elif op_name == "CONSUME":
            adv = (acc[src] & 0x1F) if (cm & 1) else (aux8 & 0x1F)
            if ptr + adv > valid_bytes:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            ptr += adv
        elif op_name == "EXTRACT":
            if cm & 1:
                bit_off = ptr * 8 + off
                src_win = win128 if bit_off + (wid if wid else 64) <= 128 and fixed_word_be_swap else win256
                val = _extract_bits(src_win, bit_off, wid if wid else 64, bool(cm & 2))
            else:
                val = _extract_bits(acc[src], off, wid if wid else 64, bool(cm & 2))
            acc[dst] = val
        elif op_name == "SIGN_EXT":
            acc[dst] = _extract_bits(acc[src], 0, wid if wid else 64, True)
        elif op_name == "TEST_MASK":
            m = cm & 3
            if m == 0:
                r = ((acc[src] & MASK32) & imm32) != 0
            elif m == 1:
                r = ((acc[src] & 0xFFFF) & (imm32 & 0xFFFF)) == ((imm32 >> 16) & 0xFFFF)
            elif m == 2:
                r = (mode_key & (imm32 & 0xFF)) == ((imm32 >> 16) & 0xFF)
            else:
                r = (acc[src] & MASK32) == imm32
            pred = (not r) if (cm & 4) else r
        elif op_name == "BRANCH_FWD":
            m = cm & 3
            take = (m == 0) or (m == 1 and pred) or (m == 2 and not pred)
            if take:
                next_pc = aux8 if (cm & 8) else (p_pc + aux8)
        elif op_name == "SET_FIELD":
            if cm & 4:
                val = (acc[src] + sext32) & MASK64
            elif cm & 1:
                val = sext32 if (cm & 2) else imm32
            else:
                val = acc[src]
            fields[dst] = val
            if dst == 3:
                f3_wr = True
        elif op_name == "SET_LEN":
            cand = ptr if (cm & 1) else (aux8 & 0x1F)
            if cand == 0 or cand > valid_bytes:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            vm_len = cand
        elif op_name == "ACCEPT":
            cand = vm_len if vm_len != 0 else ptr
            if cand == 0 or cand > valid_bytes:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            raw_tid = (acc[src] & 0xFF) if (cm & 1) else (aux8 & 0xFF)
            f3_out = fields[3] if f3_wr else pfx_flags
            eff_tid = (f3_out & 0xFF) if (f3_out & 0x100) else raw_tid
            return _finish_accept(
                cand, eff_tid, fields[0], fields[1], fields[2], f3_out,
                step + 1, "ustate_set" if ustate_set_this_insn else "parsevm"
            )
        elif op_name == "REJECT":
            return {"status": "reject", "fault": aux8 or 1, "ustate_out": ustate}
        elif op_name in ("DECODE_ULEB128", "DECODE_SLEB128"):
            is_signed = (op_name == "DECODE_SLEB128") or bool(cm & 1)
            is_64 = bool(cm & 2)
            strict_end = bool(cm & 4)
            max_b = min(wid if wid else (10 if is_64 else 5), 10 if is_64 else 5)
            val = 0
            shift = 0
            last_b = 0
            consumed = 0
            while True:
                if consumed >= max_b:
                    return {"status": "reject", "fault": 1, "ustate_out": ustate}
                if ptr >= valid_bytes:
                    return {"status": "need_more", "fault": 2, "ustate_out": ustate}
                b = insn_bytes[ptr]
                ptr += 1
                consumed += 1
                val |= (b & 0x7F) << shift
                shift += 7
                last_b = b
                if not (b & 0x80):
                    break
            if strict_end and consumed == max_b:
                if not is_64 and max_b == 5:
                    if is_signed:
                        top = (last_b >> 4) & 0x7
                        sbit = (last_b >> 3) & 1
                        if top != (0x7 if sbit else 0x0):
                            return {"status": "reject", "fault": 1, "ustate_out": ustate}
                    elif (last_b & 0x70) != 0:
                        return {"status": "reject", "fault": 1, "ustate_out": ustate}
                elif is_64 and max_b == 10:
                    if is_signed:
                        top = (last_b >> 1) & 0x3F
                        sbit = last_b & 1
                        if top != (0x3F if sbit else 0x00):
                            return {"status": "reject", "fault": 1, "ustate_out": ustate}
                    elif (last_b & 0x7E) != 0:
                        return {"status": "reject", "fault": 1, "ustate_out": ustate}
            if is_signed and (last_b & 0x40):
                val |= (~0 << shift) & MASK64
            acc[dst] = val & MASK64
            if cm & 8:
                fields[dst] = acc[dst]
                if dst == 3:
                    f3_wr = True
        elif op_name == "PEEK_LE":
            sb = (off & 0xF) if (cm & 1) else (ptr + (off & 0xF))
            nb = 1 if (wid & 0x1F) == 0 else min(wid & 0x1F, 8)
            if sb + nb > valid_bytes:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            val = ((win128 >> (sb * 8)) & MASK64) if nb == 8 else _extract_bits(win128, sb * 8, nb * 8, bool(cm & 2))
            acc[dst] = val
            if cm & 8:
                fields[dst] = val
                if dst == 3:
                    f3_wr = True
            if not (cm & 4):
                ptr = sb + nb
        elif op_name in ("PREFIX_ACC", "VEC_HINT"):
            if (cm >> 2) == 3:
                vh = (acc[src] & 0xFF) if (cm & 1) else aux8
                pfx_flags |= 0x0040
                if cm & 2:
                    acc[dst] = vh
                    fields[dst] = vh
            elif cm & 4:
                acc[dst] = pfx_flags
            else:
                if ptr >= valid_bytes:
                    return {"status": "need_more", "fault": 2, "ustate_out": ustate}
                b = (win128 >> (ptr * 8)) & 0xFF
                if (b & (imm32 & 0xFF)) == ((imm32 >> 8) & 0xFF):
                    pfx_flags |= (imm32 >> 16) & 0xFFFF
                    ptr += 1
                    pfx_cnt = min(pfx_cnt + 1, 4)
                    pred = True
                else:
                    pred = False
        elif op_name == "SEC_DISPATCH":
            if ptr >= valid_bytes:
                return {"status": "need_more", "fault": 2, "ustate_out": ustate}
            b = (win128 >> (ptr * 8)) & 0xFF
            if (b & (imm32 & 0xFF)) == ((imm32 >> 8) & 0xFF):
                if ptr + 2 > valid_bytes:
                    return {"status": "need_more", "fault": 2, "ustate_out": ustate}
                pfx_flags |= 0x0020
                ptr += 2 if (cm & 2) else 1
                pred = True
                acc[dst] = (win128 >> ((ptr - 1) * 8 if (cm & 2) else (ptr * 8))) & 0xFF
                if aux8 != 0:
                    next_pc = aux8 if (cm & 8) else (p_pc + aux8)
            else:
                pred = False
        elif op_name == "BITFIELD_ASM":
            src_val = win128 if (cm & 1) else acc[src]
            ext = _extract_bits(src_val, off, wid if wid else 64, bool(cm & 2))
            sh = (ext << (aux8 & 0x3F)) & MASK64
            res = ((acc[dst] | sh) & MASK64) if (cm & 4) else sh
            acc[dst] = res
            if cm & 8:
                fields[dst] = res
                if dst == 3:
                    f3_wr = True
        elif op_name == "USTATE_SET":
            if cm & 1:
                ustate = aux8 & 0xFF
            else:
                ustate = (acc[src] & 0xFF)
            acc[dst] = ustate
            ustate_set_this_insn = True
        elif op_name == "USTATE_CMP":
            m_b = imm32 & 0xFF
            e_b = (imm32 >> 8) & 0xFF
            if m_b == 0:
                res_b = (ustate != 0)
            else:
                res_b = ((ustate & m_b) == e_b)
            pred = (not res_b) if (cm & 4) else res_b
            acc[dst] = ustate
        elif op_name == "USTATE_SHIFT":
            if ustate_mode == 1:
                m4 = (ustate & 0xF)
                nm = (m4 << 1) & 0xF
                ustate = 0 if nm == 0 else ((ustate & 0xE0) | (((m4 >> 3) & 1) << 4) | nm)
            elif ustate_mode == 2:
                ustate = (ustate >> 1) & 0xFF
            else:
                ustate = (ustate << 1) & 0xFF
            acc[dst] = ustate
            pred = (ustate != 0)
        else:
            return {"status": "reject", "fault": 3, "ustate_out": ustate}
        p_pc = next_pc

    return {"status": "reject", "fault": 4, "ustate_out": ustate}


def decode_stream_100pct(
    raw: Dict[str, Any],
    cp: CompiledOmniPack,
    stream: bytes,
    mode_key: int,
    *,
    fixed_word_be_swap: bool = False,
    allow_trailing_nop_pad: bool = False,
    expected_insn_count: Optional[int] = None,
    initial_ustate: int = 0,
    stop_on_ustate: Optional[int] = None,
) -> Dict[str, Any]:
    """Decode an entire real compiled/emitted byte stream and verify 100% coverage."""
    off = 0
    insns: List[Dict[str, Any]] = []
    ustate = initial_ustate & 0xFF
    templates_seen: Dict[str, int] = {}
    tiers_seen: Dict[str, int] = {}
    max_steps = 0

    while off < len(stream):
        dec = simulate_omni_decode(
            raw, cp, stream[off : off + 32], mode_key,
            ustate_in=ustate, fixed_word_be_swap=fixed_word_be_swap,
        )
        if dec["status"] != "accept":
            raise OmniPackError(
                f"Pack '{cp.pack_name}' failed to decode byte offset {off} "
                f"(bytes={stream[off:off+8].hex()}, ustate=0x{ustate:02x}): {dec}"
            )
        ilen = int(dec["insn_len"])
        if ilen <= 0 or off + ilen > len(stream):
            raise OmniPackError(
                f"Pack '{cp.pack_name}' bad insn_len={ilen} at offset {off}/{len(stream)}"
            )
        ustate = int(dec["ustate_out"])
        tname = str(dec["tpl_name"])
        tier = str(dec["tier"])
        templates_seen[tname] = templates_seen.get(tname, 0) + 1
        tiers_seen[tier] = tiers_seen.get(tier, 0) + 1
        max_steps = max(max_steps, int(dec["steps"]))
        insns.append({
            "offset": off,
            "len": ilen,
            "bytes": stream[off : off + ilen].hex(),
            "template": tname,
            "tier": tier,
            "predicated": bool(dec.get("predicated", False)),
            "ustate_out": ustate,
        })
        off += ilen
        if stop_on_ustate is not None and ustate == stop_on_ustate:
            break

    if expected_insn_count is not None and len(insns) != expected_insn_count:
        raise OmniPackError(
            f"Pack '{cp.pack_name}' decoded {len(insns)} insns != expected {expected_insn_count}"
        )

    return {
        "total_bytes": len(stream),
        "decoded_bytes": off,
        "coverage_pct": 100.0 if off == len(stream) else round(100.0 * off / max(1, len(stream)), 2),
        "insn_count": len(insns),
        "max_parse_steps": max_steps,
        "tiers": tiers_seen,
        "unique_templates": len(templates_seen),
        "template_hist": dict(sorted(templates_seen.items())),
        "insns": insns,
    }


def self_test_existing_packs() -> None:
    spec = json.loads((REPO_ROOT / "spec" / "chimera_idl.json").read_text(encoding="utf-8"))
    for pname in (
        "wasm_core_v1",
        "cisc_varlen_reg_v2",
        "risc64_fixed32_v2",
        "x86_64_modern_v1",
        "aarch64_v82a_v1",
        "ebpf_core_v1",
    ):
        raw = json.loads((CHIMERA_DIR / "packs" / f"{pname}.json").read_text(encoding="utf-8"))
        cp_ref = pc.compile_pack_v2(raw, spec, verify_signature=True)
        cp_omni = validate_and_compile_omni_pack(
            raw, spec, verify_signature=True, enforce_cam_prefix_invariant=False
        )
        assert cp_omni.pack_hash == cp_ref.pack_hash, f"{pname} hash mismatch"
        assert cp_omni.crc32 == cp_ref.crc32, f"{pname} crc32 mismatch"
        assert cp_omni.sha256_hex == cp_ref.sha256_hex, f"{pname} sha256 mismatch"
        print(f"EXISTING_PACK_COMPAT_PASS {pname}: hash=0x{cp_omni.pack_hash:08x} sig_ok={cp_omni.signature_verified}")


if __name__ == "__main__":
    self_test_existing_packs()
