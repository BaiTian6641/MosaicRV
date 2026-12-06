#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Emit build/wave16b_chimera/wasm_std_chimera_data.h containing:
  1) Dynamically compiled `tools/chimera/packs/wasm_core_v1.json` hardware tables
     (strictly R01: zero hardcoded opcodes in Chimera RTL), with full support for
     `global.get/set` (mapped to linear-memory global slot 0x4020) and `i64.extend_i32_u`.
  2) Unmodified standard W3C `.wasm` binaries (`coremark_w3c.wasm` & `dhrystone_w3c.wasm`)
     parsed into function bytecode arrays + structured CF tables + br_table tables +
     initial active data segments for live `Vmosaic_chimera_v2_fe` Verilator execution.
"""
from __future__ import annotations

import pathlib
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "tools" / "chimera"))
import build_wasm_std_benchmarks as bmod  # noqa: E402
import emit_wasm_std_sw_header as smod  # noqa: E402
import wasm_benchmarks as wb  # noqa: E402

WASM_DIR = REPO_ROOT / "tests" / "benchmarks" / "wasm"
OUT_DIR = REPO_ROOT / "build" / "wave16b_chimera"
OUT_HDR = OUT_DIR / "wasm_std_chimera_data.h"


def parse_cf_and_brtables(code: bytes) -> tuple[list[tuple[int, int, int, int, int]], list[tuple[int, int, list[int]]]]:
    """Return (cf_nodes, br_tables) for a function body.
    cf_node: (pc, kind, cont_pc, else_pc, end_pc)
      kind: 1=block, 2=loop, 3=if, 6=func_end
    br_table: (pc, total_insn_bytes, targets_incl_default)
    """
    r = bmod.Reader(code)
    cf_nodes: list[tuple[int, int, int, int, int]] = []
    br_tables: list[tuple[int, int, list[int]]] = []
    stack: list[int] = []  # indices into cf_nodes

    while r.remaining() > 0:
        pc = r.pos
        op = r.read_u8()
        if op in (0x02, 0x03, 0x04):
            _bt = r.read_sleb()
            kind = 1 if op == 0x02 else (2 if op == 0x03 else 3)
            cont_pc = r.pos
            idx = len(cf_nodes)
            cf_nodes.append((pc, kind, cont_pc, -1, -1))
            stack.append(idx)
        elif op == 0x05:
            idx = stack[-1]
            p0, k0, c0, _el0, e0 = cf_nodes[idx]
            cf_nodes[idx] = (p0, k0, c0, r.pos, e0)
        elif op == 0x0B:
            if stack:
                idx = stack.pop()
                p0, k0, c0, el0, _e0 = cf_nodes[idx]
                cf_nodes[idx] = (p0, k0, c0, el0, r.pos)
            else:
                cf_nodes.append((pc, 6, r.pos, -1, r.pos))
        elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24):
            _ = r.read_uleb()
        elif op == 0x0E:
            cnt = r.read_uleb()
            targets = [r.read_uleb() for _ in range(cnt + 1)]
            br_tables.append((pc, r.pos - pc, targets))
        elif op == 0x11:
            _ = r.read_uleb()
            _ = r.read_uleb()
        elif 0x28 <= op <= 0x3E:
            _ = r.read_uleb()
            _ = r.read_uleb()
        elif op in (0x3F, 0x40):
            _ = r.read_u8()
        elif op in (0x41, 0x42):
            _ = r.read_sleb()
        elif op == 0x43:
            r.pos += 4
        elif op == 0x44:
            r.pos += 8

    return cf_nodes, br_tables


def lower_pack_with_std_fixes() -> dict:
    hw = wb.lower_pack_to_hw_cfg(wb.DEFAULT_PACK_PATH, mode_val_override=1)
    # Build mutable map of template words (tid -> word64)
    tpl_map = dict(hw["tpl_words"])
    name_to_tid = {name: tid for tid, name in hw["tpl_names"].items()}

    # 1) T_GLOBAL_GET (0x23): pop_cnt=0, push_en=1, use_imm=1, imm32=0x4020 (global backing slot)
    tid_gget = name_to_tid["T_GLOBAL_GET"]
    tpl_map[tid_gget] = wb.pack_emitter_tpl_word(
        wb.TPL_LINMEM_LOAD, dom=wb.DOM_INT, pop_cnt=0, push_en=True,
        use_imm=True, flag0=False, flag1=False, native_op=wb.RVA23_MEM_OPS["MEM_LWU"],
        aux_ctrl=wb.MSZ_4B, imm32=0x4020,
    )
    # 2) T_GLOBAL_SET (0x24): pop_cnt=1, push_en=0, use_imm=1, flag0=True (marks 1-pop global store), imm32=0x4020
    tid_gset = name_to_tid["T_GLOBAL_SET"]
    tpl_map[tid_gset] = wb.pack_emitter_tpl_word(
        wb.TPL_LINMEM_STORE, dom=wb.DOM_INT, pop_cnt=1, push_en=False,
        use_imm=True, flag0=True, flag1=False, native_op=wb.RVA23_MEM_OPS["MEM_SW"],
        aux_ctrl=wb.MSZ_4B, imm32=0x4020,
    )
    # 3) T_I64_EXTEND_I32_U (0xad): pop_cnt=1, push_en=1, is_ext_alu=1, native_op=46 (ALU_ZEXT_W)
    tid_zextw = name_to_tid["T_I64_EXTEND_I32_U"]
    tpl_map[tid_zextw] = wb.pack_emitter_tpl_word(
        wb.TPL_ALU, dom=wb.DOM_INT, pop_cnt=1, push_en=True,
        is_ext_alu=True, flag0=False, native_op=46,
    )
    # 4) Fix p_memarg ParseVM program: route `align` to field[2] (NOT field[0]!) so
    #    field[0] stays 0 and b_ea_c = linmem_base + 0 + offset for ALL LLVM natural alignments
    #    (align=0/1/2/3/4) without adding align bytes to the linear memory address,
    #    while strictly preserving cmode[2]=1 (strict LEB128 terminal unused-bit check)!
    pvm_prog = list(hw["parsevm_prog"])
    leb_meta = [dict(e) for e in hw.get("leb_metadata", [])]
    p_memarg_pc = hw.get("parsevm_entries", {}).get("p_memarg", -1)
    for i, insn in enumerate(pvm_prog):
        op0 = insn & 0xF
        dst0 = (insn >> 4) & 0x3
        cm0 = (insn >> 20) & 0xF
        if (p_memarg_pc >= 0 and i == p_memarg_pc) or (
            i >= 38 and op0 == wb.PVM_VARINT7 and dst0 == 0 and (cm0 & 0b1011) == 0b1000 and i + 1 < len(pvm_prog)
        ):
            n_insn = pvm_prog[i + 1]
            if (n_insn & 0xF) == wb.PVM_VARINT7 and ((n_insn >> 4) & 0x3) == 1 and ((n_insn >> 20) & 0b1011) == 0b1000:
                new_word = wb.pack_pvm_insn(wb.PVM_VARINT7, dst=2, cmode=(cm0 | 0b0100))
                pvm_prog[i] = new_word
                for rec in leb_meta:
                    if rec["pc"] == i:
                        rec["dst"] = 2
                        rec["strict_end"] = True
                        rec["hw_word"] = f"0x{new_word:016x}"
                break
    hw["parsevm_prog"] = pvm_prog
    hw["leb_metadata"] = leb_meta

    # 5) Tag multi-uop & structured-CF templates with R01 pack metadata bits (zero RTL opcodes!):
    #    * T_SELECT (3-uop Zicond AtomicMacro) & structured CF opcodes (0x02..0x11):
    #      bit [18] (solo_before) | bit [16] (break_after) so CF ops never merge into
    #      preceding non-CF superblocks and T_SELECT always gets a dedicated 3-uop bundle.
    #    * T_LOCAL_SET/TEE (up to 2-uop Stack-RAT CoW): bit [19] (max2_uop: appends cleanly
    #      whenever bbuf_cnt < EMIT_W-1, i.e. 3-op bundles on EMIT_W=4!) | bit [16] (break_after)
    tid_select = name_to_tid["T_SELECT"]
    cf_opcodes = {0x02, 0x03, 0x04, 0x05, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11}
    cow2_tids = {
        name_to_tid["T_LOCAL_SET"],
        name_to_tid["T_LOCAL_TEE"],
    }
    new_lut = []
    for idx, sw0, sw1, sw2 in hw["lut_entries"]:
        tid = sw2 & 0xFF
        if tid == tid_select or idx in cf_opcodes:
            sw2 |= (1 << 18) | (1 << 16)
        elif tid in cow2_tids:
            sw2 |= (1 << 19) | (1 << 16)
        new_lut.append((idx, sw0, sw1, sw2))
    hw["lut_entries"] = new_lut

    hw["tpl_words"] = sorted(tpl_map.items())
    return hw


def emit_mod_cpp(var_name: str, mod_path: pathlib.Path) -> str:
    mod = smod.parse_wasm_module(mod_path)
    lines: list[str] = []
    lines.append(f"inline const StdWasmModule& Get_{var_name}() {{")
    lines.append("  static const StdWasmModule m = []() {")
    lines.append("    StdWasmModule mod;")
    lines.append(f'    mod.name = "{var_name}";')
    lines.append(f"    mod.global0_init = {mod['globals_init'][0]}u;")
    for ename, eidx in sorted(mod["exports"].items()):
        lines.append(f'    mod.exports["{ename}"] = {eidx}u;')

    # Initial linear memory data segments
    lines.append("    mod.init_mem.assign(65536, 0);")
    for addr, chunk in mod["data_segs"]:
        hex_b = ", ".join(f"0x{b:02X}" for b in chunk)
        lines.append(f"    {{ static const uint8_t seg[] = {{{hex_b}}};")
        lines.append(f"      for (size_t i = 0; i < {len(chunk)}u; ++i) mod.init_mem[{addr}u + i] = seg[i]; }}")

    lines.append(f"    mod.funcs.resize({len(mod['funcs'])}u);")
    code_cursor = 0
    for fi, f in enumerate(mod["funcs"]):
        cf_nodes, br_tables = parse_cf_and_brtables(f["code"])
        hex_c = ", ".join(f"0x{b:02X}" for b in f["code"])
        lines.append(f"    {{ // func {fi}")
        lines.append(f"      auto& fn = mod.funcs[{fi}];")
        lines.append(
            f"      fn.n_params = {f['n_params']}u; fn.n_locals = {f['n_locals']}u; "
            f"fn.n_results = {f['n_results']}u; fn.code_base = {code_cursor}u;"
        )
        # Align each function on 16-byte boundary inside contiguous code space
        code_cursor = (code_cursor + len(f["code"]) + 15) & ~15
        lines.append(f"      static const uint8_t code_{fi}[] = {{{hex_c}}};")
        lines.append(f"      fn.code.assign(code_{fi}, code_{fi} + {len(f['code'])}u);")
        for pc, kind, cont_pc, else_pc, end_pc in cf_nodes:
            lines.append(f"      fn.cf[{pc}u] = CfNode{{{pc}u, {kind}u, {cont_pc}u, {else_pc}, {end_pc}}};")
        for pc, tot_b, targets in br_tables:
            t_str = ", ".join(f"{t}u" for t in targets)
            lines.append(f"      fn.br_tables[{pc}u] = BrTableInfo{{{pc}u, {tot_b}u, {{{t_str}}}}};")
        lines.append("    }")

    lines.append("    return mod;")
    lines.append("  }();")
    lines.append("  return m;")
    lines.append("}")
    return "\n".join(lines)


def main() -> int:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    hw = lower_pack_with_std_fixes()

    lines: list[str] = [
        "// SPDX-License-Identifier: Apache-2.0",
        "// AUTO-GENERATED by tools/chimera/emit_wasm_std_chimera_header.py",
        "#pragma once",
        "#include <cstdint>",
        "#include <string>",
        "#include <unordered_map>",
        "#include <vector>",
        "",
        "namespace wasm_std_chimera {",
        "",
        f"constexpr uint32_t kPackMagic      = 0x{hw['manifest']['magic']:08X}u;",
        f"constexpr uint32_t kPackHash       = 0x{hw['manifest']['pack_hash']:08X}u;",
        f"constexpr uint32_t kPackCrc32      = 0x{hw['manifest']['crc32']:08X}u;",
        f"constexpr uint32_t kPackReqCaps    = 0x{hw['manifest']['req_caps']:08X}u;",
        f"constexpr uint64_t kManifestSw0    = 0x{hw['manifest']['sw0']:016X}ULL;",
        f"constexpr uint64_t kManifestSw1    = 0x{hw['manifest']['sw1']:016X}ULL;",
        f"constexpr uint64_t kManifestSw2    = 0x{hw['manifest']['sw2']:016X}ULL;",
        f"constexpr uint64_t kManifestSw3    = 0x{hw['manifest']['sw3']:016X}ULL;",
        f"constexpr uint64_t kLutCtrlWord    = 0x{hw['lut_ctrl_word']:016X}ULL;",
        "",
        "struct LutCfgEntry { uint8_t idx; uint64_t sw0; uint64_t sw1; uint64_t sw2; };",
        "struct CamCfgEntry { uint8_t idx; uint64_t mask; uint64_t pat; uint64_t ctrl; uint64_t desc; uint64_t imm; };",
        "struct TplCfgEntry { uint8_t idx; uint64_t word; };",
        "struct CfNode { uint16_t pc = 0; uint8_t kind = 0; uint16_t cont_pc = 0; int32_t else_pc = -1; int32_t end_pc = -1; };",
        "struct BrTableInfo { uint16_t pc = 0; uint16_t total_bytes = 0; std::vector<uint32_t> targets; };",
        "",
        "struct StdWasmFunc {",
        "  uint8_t n_params = 0;",
        "  uint8_t n_locals = 0;",
        "  uint8_t n_results = 0;",
        "  uint32_t code_base = 0;",
        "  std::vector<uint8_t> code;",
        "  std::unordered_map<uint16_t, CfNode> cf;",
        "  std::unordered_map<uint16_t, BrTableInfo> br_tables;",
        "};",
        "",
        "struct StdWasmModule {",
        "  std::string name;",
        "  uint32_t global0_init = 0x4000u;",
        "  std::vector<uint8_t> init_mem;",
        "  std::vector<StdWasmFunc> funcs;",
        "  std::unordered_map<std::string, uint32_t> exports;",
        "};",
        "",
        "inline const std::vector<LutCfgEntry>& GetLutEntries() {",
        "  static const std::vector<LutCfgEntry> v = {",
    ]
    for idx, sw0, sw1, sw2 in hw["lut_entries"]:
        lines.append(f"    {{{idx}u, 0x{sw0:016X}ULL, 0x{sw1:016X}ULL, 0x{sw2:016X}ULL}},")
    lines += [
        "  };",
        "  return v;",
        "}",
        "",
        "inline const std::vector<CamCfgEntry>& GetCamEntries() {",
        "  static const std::vector<CamCfgEntry> v = {",
    ]
    for idx, mask, pat, ctrl, desc, imm in hw["cam_entries"]:
        lines.append(
            f"    {{{idx}u, 0x{mask:016X}ULL, 0x{pat:016X}ULL, 0x{ctrl:016X}ULL, 0x{desc:016X}ULL, 0x{imm:016X}ULL}},"
        )
    lines += [
        "  };",
        "  return v;",
        "}",
        "",
        "inline const std::vector<uint64_t>& GetParseVmProg() {",
        "  static const std::vector<uint64_t> v = {",
    ]
    for insn in hw["parsevm_prog"]:
        lines.append(f"    0x{insn:016X}ULL,")
    lines += [
        "  };",
        "  return v;",
        "}",
        "",
        "inline const std::vector<TplCfgEntry>& GetTplEntries() {",
        "  static const std::vector<TplCfgEntry> v = {",
    ]
    for tid, w64 in hw["tpl_words"]:
        lines.append(f"    {{{tid}u, 0x{w64:016X}ULL}},")
    lines += [
        "  };",
        "  return v;",
        "}",
        "",
        emit_mod_cpp("coremark_w3c", WASM_DIR / "coremark_w3c.wasm"),
        "",
        emit_mod_cpp("dhrystone_w3c", WASM_DIR / "dhrystone_w3c.wasm"),
        "",
        "}  // namespace wasm_std_chimera",
        "",
    ]

    OUT_HDR.write_text("\n".join(lines), encoding="utf-8")
    print(f"Wrote {OUT_HDR} ({OUT_HDR.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
