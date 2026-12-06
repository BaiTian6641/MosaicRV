#!/usr/bin/env python3
"""Compare the narrow Lean fixtures with production pack inputs and real compiler outputs.

Run at the repository root: python3 -B path/to/check_pack_fixtures.py
Use --print to emit the projection without writing to the repository.
"""

import argparse
import json
from pathlib import Path
import sys


BEGIN = "-- BEGIN checked pack fixtures"
END = "-- END checked pack fixtures"


def encode(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return json.dumps(value, ensure_ascii=False)
    if isinstance(value, int):
        return hex(value)
    if isinstance(value, tuple):
        return "(" + ", ".join(encode(item) for item in value) + ")"
    raise TypeError(value)


def projection(root):
    chimera = root / "tools/chimera"
    sys.path.insert(0, str(chimera))
    sys.dont_write_bytecode = True
    import pack_compiler
    from emit_wasm_std_chimera_header import lower_pack_with_std_fixes

    spec = json.loads((root / "spec/chimera_idl.json").read_text())

    def load(name):
        source = chimera / "packs" / (name + ".json")
        data = json.loads(source.read_text())
        compiled = pack_compiler.compile_pack(data, spec, verify_signature=True)
        if compiled.signature_verified is not True:
            raise ValueError(f"{name}: missing embedded integrity digests")
        return data, compiled, source

    wasm, wasm_compiled, _ = load("wasm_core_v1")
    cisc, _, _ = load("cisc_varlen_reg_v2")
    risc, _, _ = load("risc64_fixed32_v2")
    x86, _, _ = load("x86_64_modern_v1")
    a64, _, _ = load("aarch64_v82a_v1")

    def lookup(raw, opcode):
        return next((row for row in raw["sram_lut"]["entries"]
                     if int(row["opcode"], 0) == opcode), None)

    def desc(raw, opcode):
        row = lookup(raw, opcode)
        if row is None:
            return ("absent", "", "", 0)
        name = row.get("template", "")
        ops = raw["emitter_templates"][name]["ops"] if name else []
        return (row["delegate_tier"], name, ops[0]["rva23_op"] if ops else "", row["insn_len"])

    def cam(raw, name):
        return next(rule for rule in raw["cam_rules"] if rule["name"] == name)

    def manifest_leb(label):
        index = wasm_compiled.parse_entry_points[label]
        assert wasm["parsevm_program"][index]["op"] == "CONSUME"
        assert wasm["parsevm_program"][index + 1]["op"] in {"DECODE_ULEB128", "DECODE_SLEB128"}
        return wasm_compiled.parse_prog[index + 1]

    dedicated = lower_pack_with_std_fixes()

    def benchmark_leb(opcode):
        meta = next(row[1] for row in dedicated["lut_entries"] if row[0] == opcode)
        assert (meta >> 12) & 1 == 1
        pc = (meta >> 13) & 255
        return dedicated["parsevm_prog"][pc]

    def cam_needs_within_length(raw):
        return sum(int(rule["mask"], 0) >> (8 * rule["insn_len"]) != 0
                   for rule in raw["cam_rules"])

    bsr = cam(cisc, "CISC_CLZ_0FBD")
    vconst = cam(wasm, "fd_v128_const")
    vconst_hw = next(row for row in dedicated["cam_entries"] if row[1:3] == (0xFFFF, 0x0CFD))
    bsr_op = cisc["emitter_templates"][bsr["template"]]["ops"][0]

    x86_bsr32_tpl = x86["emitter_templates"]["T_X86_BSR32"]
    x86_bsr32 = x86_bsr32_tpl["ops"][0]
    x86_add32_tpl = x86["emitter_templates"]["T_X86_ADD32"]
    x86_add32 = x86_add32_tpl["ops"][0]
    a64_nop_cam = cam(a64, "A64_EXACT_NOP_D503201F")
    a64_nop_op = a64["emitter_templates"][a64_nop_cam["template"]]["ops"][0]

    decls = []

    def add(name, signature, value):
        decls.append("def " + name + " : " + signature + " := " + encode(value))

    add("riscShift", "Nat", risc["sram_lut"]["op_shift"])
    add("riscMask", "BitVec 8", int(risc["sram_lut"]["op_mask"], 0))
    add("riscMode", "Nat", int(risc["sram_lut"]["mode_val"], 0))
    sample_type = "String × String × String × Nat"
    for key in (0x00, 0xD5, 0x8B, 0x91):
        add(f"risc{key:02X}", sample_type, desc(risc, key))
    add("riscFallback", "String × Nat", (risc["parsevm_program"][0]["op"], len(risc["cam_rules"])))
    add("cisc90", sample_type, desc(cisc, 0x90))
    add("cisc0F", sample_type, desc(cisc, 0x0F))
    add("ciscBsrCamMask", "BitVec 64", int(bsr["mask"], 0))
    add("ciscBsrCamPattern", "BitVec 64", int(bsr["pattern"], 0))
    add("ciscBsrCamLen", "Nat", bsr["insn_len"])
    add("ciscBsrCamTarget", "String × String × String", (bsr["template"], bsr_op["rva23_op"], bsr_op["width"]))
    add("wasm01", sample_type, desc(wasm, 0x01))
    add("wasm6A", sample_type, desc(wasm, 0x6A))
    add("wasmConstCam", "Nat × Nat × Bool × String",
        (int(vconst["pattern"], 0), vconst["insn_len"], bool((vconst_hw[3] >> 31) & 1), vconst["parse_entry"]))
    add("genericU32", "Nat", manifest_leb("p_uleb32"))
    add("genericS32", "Nat", manifest_leb("p_sleb32"))
    add("genericS64", "Nat", manifest_leb("p_sleb64"))
    add("dedicatedS32", "Nat", benchmark_leb(0x41))
    add("dedicatedS64", "Nat", benchmark_leb(0x42))
    add("x86Mode", "Nat", int(x86["sram_lut"]["mode_val"], 0))
    add("x86Nop90", sample_type, desc(x86, 0x90))
    add("x86Evex62", sample_type, desc(x86, 0x62))
    add("x86Bsr32Spec", "String × String × Bool",
        (x86_bsr32["rva23_op"], x86_bsr32["width"], bool(x86_bsr32_tpl.get("msb_index_invert", False))))
    add("x86Add32Spec", "String × String × Bool",
        (x86_add32["rva23_op"], x86_add32["width"], bool(x86_add32_tpl.get("zext32", False))))
    add("a64Mode", "Nat", int(a64["sram_lut"]["mode_val"], 0))
    add("a64NopCam", "BitVec 64 × BitVec 64 × String × String × Nat",
        (int(a64_nop_cam["mask"], 0), int(a64_nop_cam["pattern"], 0),
         a64_nop_cam["template"], a64_nop_op["rva23_op"], a64_nop_cam["insn_len"]))
    add("a64Add8B", sample_type, desc(a64, 0x8B))
    add("a64Addi91", sample_type, desc(a64, 0x91))
    add("outsideCamMasks", "Nat × Nat × Nat × Nat × Nat",
        tuple(cam_needs_within_length(raw) for raw in (wasm, risc, cisc, x86, a64)))
    return "\n".join([BEGIN, *decls, END])


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("repo", type=Path, nargs="?", default=Path.cwd())
    ap.add_argument("--print", action="store_true", dest="display")
    args = ap.parse_args()
    expected = projection(args.repo.resolve())
    if args.display:
        print(expected)
        return
    lean = Path(__file__).with_name("ChimeraFrontend.lean").read_text()
    if lean.count(BEGIN) != 1 or lean.count(END) != 1:
        raise SystemExit("Expected one checked fixture block in ChimeraFrontend.lean")
    actual = lean[lean.index(BEGIN):lean.index(END) + len(END)]
    if actual != expected:
        import difflib
        print("\n".join(difflib.unified_diff(actual.splitlines(), expected.splitlines(),
                                             fromfile="Lean", tofile="compiled/source packs")))
        raise SystemExit("Pack evidence has changed; review each affected theorem.")
    print("PASS: all projected fields match five manifests with verified embedded digests and both Wasm compiler paths.")


if __name__ == "__main__":
    main()
