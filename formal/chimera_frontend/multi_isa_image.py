# SPDX-License-Identifier: Apache-2.0
"""Extract deterministic per-case SV configuration tables for `x86_64_modern_v1`
and `aarch64_v82a_v1` directly from the signed manifests & real `pack_compiler.py`.
Used inline by `multi_isa_packs.sby`; never writes the repository checkout.
"""
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools/chimera"))
import multi_isa_packs  # noqa: E402
import pack_compiler  # noqa: E402

X86_HEX = ["90", "0fbdc1", "480fbdc1", "f30fbdc1", "62f17d48fec2"]
A64_HEX = ["1f2003d5", "2000028b", "20040091", "ff430091", "e303018b", "ff0300f1"]


def _trace_visited_pcs(cp, lut_rows, cam_rows, op_shift: int, op_mask: int, pack_mode: int, eff_mode: int, b: bytes) -> tuple[set[int], int]:
    visited: set[int] = set()
    valid_bytes = 16
    win = int.from_bytes(b.ljust(16, b"\x00"), "little")
    mask64 = (1 << 64) - 1
    mask32 = 0xFFFFFFFF

    lut_mode_ok = eff_mode == pack_mode
    opc = ((win & mask64) >> op_shift) & op_mask
    pc = 0
    ptr = 0
    acc = [0, 0, 0, 0]
    fields = [0, 0, 0, 0]

    if lut_mode_ok and opc in lut_rows:
        sw0, _ = lut_rows[opc]
        if (sw0 >> 12) & 1:
            pc = (sw0 >> 13) & 0xFF
            ptr = (sw0 >> 1) & 0x1F
            acc[0] = (sw0 >> 6) & 0x3F
        else:
            return visited, 2
    elif any(((eff_mode & ((c[3] >> 9) & 0xFF)) == ((c[3] >> 1) & 0xFF)) and (((win & mask64) & c[1]) == c[2]) for c in cam_rows):
        return visited, 2
    else:
        pc = 0
        ptr = 0

    pfx_flags = 0
    pfx_cnt = 0
    pred = False
    steps = 2
    for _ in range(128):
        if pc >= len(cp.parse_prog):
            break
        visited.add(pc)
        steps += 1
        w = cp.parse_prog[pc]
        op = w & 0xF
        dst = (w >> 4) & 3
        src = (w >> 6) & 3
        off = (w >> 8) & 0x3F
        wid = (w >> 14) & 0x3F
        cm = (w >> 20) & 0xF
        aux8 = (w >> 24) & 0xFF
        imm32 = (w >> 32) & mask32
        sext32 = (imm32 | (~0 << 32)) & mask64 if (imm32 & 0x80000000) else imm32
        next_pc = pc + 1

        if op in (8, 9):
            break
        if op == 4:
            m = cm & 3
            if m == 0:
                r = ((acc[src] & mask32) & imm32) != 0
            elif m == 1:
                r = ((acc[src] & 0xFFFF) & (imm32 & 0xFFFF)) == ((imm32 >> 16) & 0xFFFF)
            elif m == 2:
                r = (eff_mode & (imm32 & 0xFF)) == ((imm32 >> 16) & 0xFF)
            else:
                r = (acc[src] & mask32) == imm32
            pred = (not r) if (cm & 4) else r
        elif op == 5:
            m = cm & 3
            if (m == 0) or (m == 1 and pred) or (m == 2 and not pred):
                next_pc = aux8 if (cm & 8) else (pc + aux8)
        elif op == 6:
            if cm & 4:
                val = (acc[src] + sext32) & mask64
            elif cm & 1:
                val = sext32 if (cm & 2) else imm32
            else:
                val = acc[src]
            fields[dst] = val
        elif op == 7:
            cand = ptr if (cm & 1) else (aux8 & 0x1F)
            if cand == 0 or cand > valid_bytes:
                break
        elif op == 12:
            sb = (off & 0xF) if (cm & 1) else (ptr + (off & 0xF))
            nb = 1 if (wid & 0xF) == 0 else min(wid & 0xF, 8)
            if sb + nb > valid_bytes:
                break
            val = ((win >> (sb * 8)) & mask64) if nb == 8 else multi_isa_packs._extract_bits(win, sb * 8, nb * 8, bool(cm & 2))
            acc[dst] = val
            if cm & 8:
                fields[dst] = val
            if not (cm & 4):
                ptr = sb + nb
        elif op == 13:
            if (cm >> 2) == 3:
                vh = (acc[src] & 0xFF) if (cm & 1) else aux8
                pfx_flags |= 0x40
                if cm & 2:
                    acc[dst] = vh
                    fields[dst] = vh
            elif cm & 4:
                acc[dst] = pfx_flags
            else:
                if ptr >= valid_bytes:
                    break
                b0 = (win >> (ptr * 8)) & 0xFF
                if (b0 & (imm32 & 0xFF)) == ((imm32 >> 8) & 0xFF):
                    if pfx_cnt >= 4 and (cm & 2):
                        break
                    nf = pfx_flags | ((imm32 >> 16) & 0xFFFF)
                    if cm & 1:
                        nf = (nf & ~0x0F00) | ((b0 & 0xF) << 8)
                    pfx_flags = nf
                    ptr += 1
                    pfx_cnt = min(pfx_cnt + 1, 4)
                    pred = True
                else:
                    pred = False
        elif op == 14:
            if ptr >= valid_bytes:
                break
            b0 = (win >> (ptr * 8)) & 0xFF
            if (b0 & (imm32 & 0xFF)) == ((imm32 >> 8) & 0xFF):
                if ptr + 2 > valid_bytes:
                    break
                pfx_flags |= 0x20
                ptr += 2 if (cm & 2) else 1
                pred = True
                acc[dst] = (win >> ((ptr - 1) * 8 if (cm & 2) else (ptr * 8))) & 0xFF
                if aux8 != 0:
                    next_pc = aux8 if (cm & 8) else (pc + aux8)
            else:
                pred = False
        elif op == 15:
            ext = multi_isa_packs._extract_bits(acc[src], off, wid if wid else 64, bool(cm & 2))
            sh = (ext << (aux8 & 0x3F)) & mask64
            res = ((acc[dst] | sh) & mask64) if (cm & 4) else sh
            acc[dst] = res
            if cm & 8:
                fields[dst] = res
        pc = next_pc
    return visited, steps + 4


def _load_case(pack_name: str, insn_hex: str, mode_key: int):
    spec = json.loads((ROOT / "spec/chimera_idl.json").read_text())
    raw = json.loads((ROOT / f"tools/chimera/packs/{pack_name}.json").read_text())
    cp = pack_compiler.compile_pack(raw, spec, verify_signature=True)
    assert cp.signature_verified is True

    sram_lut = raw["sram_lut"]
    op_shift = int(sram_lut.get("op_shift", 0))
    op_mask = int(str(sram_lut.get("op_mask", "0xFF")), 0)
    mode_val = int(str(sram_lut.get("mode_val", mode_key)), 0)
    mode_mask = int(str(sram_lut.get("mode_mask", "0xFF")), 0)
    lut_ctrl = (
        1
        | ((op_shift & 0x3F) << 1)
        | ((op_mask & 0xFF) << 7)
        | ((mode_val & 0xFF) << 15)
        | ((mode_mask & 0xFF) << 23)
    )
    parse_labels = {str(ins["label"]): i for i, ins in enumerate(raw["parsevm_program"]) if "label" in ins}
    tpl_ids = {k: int(v["id"]) for k, v in raw["emitter_templates"].items()}

    lut_rows = {}
    for ent in sram_lut["entries"]:
        tier = str(ent.get("delegate_tier", "emit"))
        if tier in ("cam", "trap"):
            continue
        opc = int(str(ent["opcode"]), 0)
        ilen = int(ent["insn_len"])
        tid = tpl_ids[str(ent["template"])]
        to_vm = 1 if tier == "parsevm" else 0
        vm_pc = parse_labels[str(ent["parse_entry"])] if to_vm else 0
        sw0 = (
            1
            | ((ilen & 0x1F) << 1)
            | ((tid & 0x3F) << 6)
            | ((to_vm & 1) << 12)
            | ((vm_pc & 0xFF) << 13)
            | (1 << 21)
            | (3 << 22)
        )
        sw2 = (tid & 0xFF) | (1 << 8)
        lut_rows[opc] = (sw0, sw2)

    cam_rows = []
    for c in cp.cam_entries:
        ctrl_hw = (
            1
            | ((c.mode_val & 0xFF) << 1)
            | ((c.mode_mask & 0xFF) << 9)
            | ((c.insn_len & 0x1F) << 17)
            | ((c.tpl_id & 0x3F) << 22)
            | (1 << 28)
            | (3 << 29)
        )
        imm_hw = (c.tpl_id & 0xFF) | (1 << 8)
        cam_rows.append((c.index, c.mask, c.pattern, ctrl_hw, c.descs, imm_hw))

    b = bytes.fromhex(insn_hex)
    v_ok, s_ok = _trace_visited_pcs(cp, lut_rows, cam_rows, op_shift, op_mask, mode_key, mode_key, b)
    v_wm, s_wm = _trace_visited_pcs(cp, lut_rows, cam_rows, op_shift, op_mask, mode_key, 0xFF, b)
    visited = v_ok | v_wm
    run_steps = max(s_ok, s_wm, 6)
    union_pairs = [(p, cp.parse_prog[p]) for p in sorted(visited)]
    return lut_ctrl, lut_rows, cam_rows, union_pairs, run_steps, tpl_ids


def _emit_prog_funcs(union_pairs: list[tuple[int, int]], run_steps: int):
    total_len = len(union_pairs)
    yield f"localparam [6:0] PROG_LEN = 7'd{total_len};"
    yield f"localparam [6:0] RUN_BUDGET = 7'd{run_steps};"
    yield "function automatic [7:0] prog_pc(input [6:0] k); case (k)"
    for k_idx, (pc, _) in enumerate(union_pairs):
        yield f"    7'd{k_idx}: prog_pc = 8'd{pc};"
    yield "    default: prog_pc = 8'd0; endcase endfunction"
    yield "function automatic [63:0] prog_val(input [6:0] k); case (k)"
    for k_idx, (_, w) in enumerate(union_pairs):
        yield f"    7'd{k_idx}: prog_val = 64'h{w:016x};"
    yield "    default: prog_val = 64'h0000000100000009; endcase endfunction"


def generate_x86(sel: int = 1):
    lut_ctrl, lut_rows, _, union_pairs, run_steps, tpl_ids = _load_case("x86_64_modern_v1", X86_HEX[sel], 0x0A)
    yield f"localparam [2:0] CASE_SEL = 3'd{sel};"
    yield f"localparam [63:0] PACK_LUT_CTRL = 64'h{lut_ctrl:016x};"
    yield "localparam [7:0] PACK_MODE = 8'h0a;"
    yield f"localparam [7:0] TPL_NOP = 8'd{tpl_ids['T_X86_NOP']};"
    yield f"localparam [7:0] TPL_BSR32 = 8'd{tpl_ids['T_X86_BSR32']};"
    yield f"localparam [7:0] TPL_BSR64 = 8'd{tpl_ids['T_X86_BSR64']};"
    yield f"localparam [7:0] TPL_LZCNT32 = 8'd{tpl_ids['T_X86_LZCNT32']};"
    nop_sw0, nop_sw2 = lut_rows[0x90]
    yield f"localparam [63:0] LUT_NOP_SW0 = 64'h{nop_sw0:016x};"
    yield f"localparam [63:0] LUT_NOP_SW2 = 64'h{nop_sw2:016x};"
    yield from _emit_prog_funcs(union_pairs, run_steps)


def generate_a64(sel: int = 1):
    lut_ctrl, lut_rows, cam_rows, union_pairs, run_steps, tpl_ids = _load_case("aarch64_v82a_v1", A64_HEX[sel], 0x0B)
    yield f"localparam [2:0] CASE_SEL = 3'd{sel};"
    yield f"localparam [63:0] PACK_LUT_CTRL = 64'h{lut_ctrl:016x};"
    yield "localparam [7:0] PACK_MODE = 8'h0b;"
    yield f"localparam [7:0] TPL_A64_NOP = 8'd{tpl_ids['T_A64_NOP']};"
    yield f"localparam [7:0] TPL_A64_ADD_X = 8'd{tpl_ids['T_A64_ADD_X']};"
    yield f"localparam [7:0] TPL_A64_ADDI_X = 8'd{tpl_ids['T_A64_ADDI_X']};"
    yield f"localparam [7:0] TPL_A64_SUBSI_X = 8'd{tpl_ids['T_A64_SUBSI_X']};"
    nop_cam = cam_rows[0]
    yield f"localparam [4:0] NOP_CAM_IDX = 5'd{nop_cam[0]};"
    for sw_i, val in enumerate(nop_cam[1:]):
        yield f"localparam [63:0] NOP_CAM_SW{sw_i} = 64'h{val:016x};"
    for tag, opc in (("8B", 0x8B), ("91", 0x91), ("F1", 0xF1)):
        sw0, sw2 = lut_rows[opc]
        yield f"localparam [63:0] LUT_{tag}_SW0 = 64'h{sw0:016x};"
        yield f"localparam [63:0] LUT_{tag}_SW2 = 64'h{sw2:016x};"
    yield from _emit_prog_funcs(union_pairs, run_steps)


if __name__ == "__main__":
    for s in range(5):
        lines = list(generate_x86(s))
        print("x86", s, [l for l in lines if "PROG_LEN" in l or "RUN_BUDGET" in l])
    for s in range(6):
        lines = list(generate_a64(s))
        print("a64", s, [l for l in lines if "PROG_LEN" in l or "RUN_BUDGET" in l])
