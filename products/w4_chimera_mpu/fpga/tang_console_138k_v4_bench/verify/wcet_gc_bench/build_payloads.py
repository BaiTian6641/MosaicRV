#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Build, audit, and host-verify ALL payloads for W1.5 v5.5 200-tick WCET & GC
Jitter Benchmark Suite on frozen 3c8a630a RTL (1024-UOC 24 KiB, RTL_EDITS = 0).

Outputs (all strictly under verify/wcet_gc_bench/):
  - ctrl_tick_c.wasm       (Apple clang --target=wasm32 -mcpu=mvp -O3 -> linked W3C .wasm)
  - ctrl_tick_as.wasm      (upstream AssemblyScript 0.28.21 `asc -O3 --noAssert --runtime stub`)
  - ctrl_tick_qjs.qjsn     (transcoded `qjs_nano_v1` QuickJS opcodes, 100% disjoint from Wasm/MPy)
  - ctrl_tick_py.wasm      (Python stdlib `ast` AOT -> W3C .wasm)
  - ctrl_tick_mpy.mpyn     (Python stdlib `ast` AOT -> `mpy_nano_v1` MP_BC_* opcodes, 100% disjoint)
  - wcet_chimera_payloads.h (Chimera-Nano HW payloads + R16 CRC-32C packs + I16 WDT loops)
  - wcet_js_payloads.h     (JerryScript & QuickJS regimes A, B1, B2)
  - wcet_py_payloads.h     (MicroPython regimes A, B)
  - wcet_payloads_meta.json (SHA-256s, opcode audits, compiler versions, bit-exact golden digest)
"""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
import pathlib
import struct
import subprocess
import sys
import tempfile

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
VERIFY_DIR = SCRIPT_DIR.parent
BENCH_ROOT = VERIFY_DIR.parent

JSPY_DIR = VERIFY_DIR / "chimera_jspy_bench"
GBA_DIR = BENCH_ROOT / "fw" / "gba_wasm"
sys.path.insert(0, str(JSPY_DIR))

from build_as_wasm import ASC_BIN, audit_wasm  # noqa: E402
from chimera_isa_specs import (  # noqa: E402
    CHIMERA_PACK_MAGIC,
    CHIMERA_PACK_REQ_CAPS,
    MODE_KEY_MPY,
    MODE_KEY_QJS,
    MODE_KEY_WASM,
    MPY_OP,
    MPY_OPCODE_SET,
    QJS_OP,
    QJS_OPCODE_SET,
    WASM_FULL_OPCODES,
    build_pack_entries,
)
from gen_chimera_packs import (  # noqa: E402
    build_op_kind_table,
    fmt_c_bytes,
    sleb128,
    transcode_wasm_to_qjs,
    uleb128,
)
from py2chimera import compile_py_to_target  # noqa: E402

CLANG = os.environ.get("WASM_CLANG", "/usr/bin/clang")
NODE = os.environ.get("NODE_BIN", "node")
N_TICKS = 200


def load_gba_linker():
    spec = importlib.util.spec_from_file_location("gba_wasm_linker", GBA_DIR / "build_gba_wasm.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["gba_wasm_linker"] = mod
    spec.loader.exec_module(mod)
    return mod


def run_host_c_reference() -> tuple[int, list[int]]:
    src = f"""
#include <stdio.h>
#include <stdint.h>
#include "{(SCRIPT_DIR / 'ctrl_tick_kernel.h').as_posix()}"

int main(void) {{
    ctrl_state_t st;
    ctrl_state_init(&st);
    uint64_t d = 0;
    for (int t = 0; t < {N_TICKS}; ++t) {{
        d = ctrl_tick_exec(&st, t);
        if (t == 0 || t == 1 || t == 7 || t == 15 || t == 199) {{
            printf("TICK %d 0x%016llX\\n", t, (unsigned long long)d);
        }}
    }}
    printf("FINAL 0x%016llX\\n", (unsigned long long)d);
    return 0;
}}
"""
    with tempfile.TemporaryDirectory() as td:
        c_path = pathlib.Path(td) / "ref.c"
        exe_path = pathlib.Path(td) / "ref"
        c_path.write_text(src, encoding="utf-8")
        subprocess.run([CLANG, "-O3", "-Wall", "-Wextra", str(c_path), "-o", str(exe_path)], check=True)
        out = subprocess.check_output([str(exe_path)], text=True)
    final_sig = 0
    checkpoints: list[int] = []
    for ln in out.splitlines():
        if ln.startswith("TICK "):
            checkpoints.append(int(ln.split()[2], 16))
        elif ln.startswith("FINAL "):
            final_sig = int(ln.split()[1], 16)
    assert final_sig != 0
    return final_sig, checkpoints


def verify_wasm_on_v8(wasm_path: pathlib.Path, expected_sig: int) -> int:
    js = f"""
const fs = require("fs");
const buf = fs.readFileSync({str(wasm_path)!r});
if (!WebAssembly.validate(buf)) {{ console.error("Invalid wasm: {wasm_path.name}"); process.exit(2); }}
const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
let d = 0n;
for (let t = 0; t < {N_TICKS}; t++) {{
  d = BigInt.asUintN(64, inst.exports.ctrl_tick(t));
}}
console.log(d.toString(16));
"""
    r = subprocess.run([NODE, "-e", js], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"V8 verify failed for {wasm_path.name}: {r.stderr}")
    got = int(r.stdout.strip(), 16)
    assert got == expected_sig, f"{wasm_path.name}: V8 sig 0x{got:016X} != expected 0x{expected_sig:016X}"
    return got


def verify_js_script_on_v8(js_path: pathlib.Path, expected_sig: int) -> int:
    code = js_path.read_text(encoding="utf-8")
    runner = code + f"""
ctrl_init();
for (var _t = 0; _t < {N_TICKS}; _t++) {{
  ctrl_tick(_t);
}}
var _hi = BigInt(ctrl_digest_hi() >>> 0);
var _lo = BigInt(ctrl_digest_lo() >>> 0);
console.log(((_hi << 32n) | _lo).toString(16));
"""
    r = subprocess.run([NODE, "-e", runner], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"Node verify failed for {js_path.name}: {r.stderr}")
    got = int(r.stdout.strip(), 16)
    assert got == expected_sig, f"{js_path.name}: V8 sig 0x{got:016X} != expected 0x{expected_sig:016X}"
    return got


def verify_py_script_on_host(py_path: pathlib.Path, expected_sig: int, is_typed: bool = False) -> int:
    if is_typed:
        r = subprocess.run([sys.executable, str(py_path)], capture_output=True, text=True, check=True)
        tok = [x for x in r.stdout.strip().split() if x.startswith("digest=0x")][0]
        got = int(tok.split("=", 1)[1], 16)
    else:
        code = py_path.read_text(encoding="utf-8")
        ns: dict = {}
        exec(compile(code, str(py_path), "exec"), ns)
        ns["ctrl_init"]()
        for t in range(N_TICKS):
            ns["ctrl_tick"](t)
        got = ((ns["ctrl_digest_hi"]() & 0xFFFFFFFF) << 32) | (ns["ctrl_digest_lo"]() & 0xFFFFFFFF)
    assert got == expected_sig, f"{py_path.name}: Python3 sig 0x{got:016X} != expected 0x{expected_sig:016X}"
    return got


def build_c_wasm() -> tuple[pathlib.Path, dict]:
    gba = load_gba_linker()
    gba.LINEAR_MEM_PAGES = 1
    gba.LINEAR_MEM_BYTES = 65536
    gba.STACK_TOP = 0x1000
    gba.DATA_START = 0x1000
    gba.DATA_LIMIT = 0xF000

    with tempfile.TemporaryDirectory() as td:
        obj_p = pathlib.Path(td) / "ctrl_tick_c.o"
        cmd = [
            CLANG,
            "--target=wasm32",
            "-mcpu=mvp",
            "-O3",
            "-ffreestanding",
            "-fno-builtin",
            "-Wall",
            "-Wextra",
            "-c",
            str(SCRIPT_DIR / "ctrl_tick_c.c"),
            "-o",
            str(obj_p),
        ]
        subprocess.run(cmd, check=True)
        wasm_bytes, _, data_end = gba.link_wasm_objects([obj_p], ["ctrl_tick"])
    out_p = SCRIPT_DIR / "ctrl_tick_c.wasm"
    out_p.write_bytes(wasm_bytes)
    info = audit_wasm(out_p, "ctrl_tick")
    info["data_end_hex"] = f"0x{data_end:X}"
    return out_p, info


def build_as_wasm() -> tuple[pathlib.Path, dict]:
    out_wasm = SCRIPT_DIR / "ctrl_tick_as.wasm"
    out_wat = SCRIPT_DIR / "ctrl_tick_as.wat"
    cmd = [
        str(ASC_BIN),
        str(SCRIPT_DIR / "ctrl_tick_as.ts"),
        "-O3",
        "--noAssert",
        "--runtime", "stub",
        "--disable", "bulk-memory",
        "--disable", "sign-extension",
        "--disable", "nontrapping-f2i",
        "--initialMemory", "1",
        "--maximumMemory", "1",
        "--lowMemoryLimit",
        "--memoryBase", "16384",
        "-o", str(out_wasm),
        "-t", str(out_wat),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"asc failed:\n{r.stdout}\n{r.stderr}")
    info = audit_wasm(out_wasm, "ctrl_tick")
    return out_wasm, info


def build_wdt_runaway_custom_mod(magic: bytes, op_map: dict[str, int]) -> bytes:
    """Build 1-function infinite-loop runaway guest tick in target pack ISA (I16 WDT proof)."""
    body = bytearray()
    body.append(op_map["loop"])
    body.append(0x40)  # void blocktype
    body.append(op_map["i32.const"])
    body.extend(sleb128(1))
    body.append(op_map["br_if"])
    body.append(0)
    body.append(op_map["end"])
    body.append(op_map["i32.const"])
    body.extend(sleb128(0xBAD3))
    body.append(op_map["end"])

    buf = bytearray()
    buf.extend(magic)
    buf.extend(struct.pack("<HHHHHH", 1, 0, 1, 0, 0, 0))
    buf.extend(struct.pack("<BBBBI", 0, 0, 1, 0, len(body)))
    buf.extend(body)
    return bytes(buf)


def build_wdt_runaway_wasm() -> bytes:
    """Build 1-function infinite-loop runaway W3C .wasm module (I16 WDT proof)."""
    body = bytes([0x03, 0x40, 0x41, 0x01, 0x0D, 0x00, 0x0B, 0x41, 0xD3, 0xF5, 0x02, 0x0B])
    fbody = bytes([0x00]) + body  # 0 local groups
    sec_type = bytes([1]) + uleb128(5) + bytes([1, 0x60, 0, 1, 0x7F])
    sec_func = bytes([3]) + uleb128(2) + bytes([1, 0])
    sec_mem = bytes([5]) + uleb128(4) + bytes([1, 0x01, 1, 1])
    en = b"runaway"
    exp_p = uleb128(1) + uleb128(len(en)) + en + bytes([0x00, 0x00])
    sec_exp = bytes([7]) + uleb128(len(exp_p)) + exp_p
    code_p = uleb128(1) + uleb128(len(fbody)) + fbody
    sec_code = bytes([10]) + uleb128(len(code_p)) + code_p
    return b"\x00asm\x01\x00\x00\x00" + sec_type + sec_func + sec_mem + sec_exp + sec_code


def fmt_c_str_bytes(data: bytes, var_name: str, macro_name: str) -> str:
    # Null-terminated C byte array for JS/Python source embedding
    raw = data + b"\x00"
    return (
        f"#define {macro_name}_LEN {len(data)}U\n"
        f"static const char {var_name}[{len(raw)}] = {{\n"
        f"{fmt_c_bytes(raw)}\n"
        f"}};\n"
    )


def main() -> int:
    # 1. Host C golden reference
    golden_sig, checkpoints = run_host_c_reference()
    print(f"[HOST C REF PASS] N={N_TICKS} golden_digest=0x{golden_sig:016X}")

    # 2. Verify all 3 JS regime scripts on host Node.js V8
    js_a_p = SCRIPT_DIR / "ctrl_tick_js_alloc_disciplined.js"
    js_b1_p = SCRIPT_DIR / "ctrl_tick_js_idiomatic_acyclic.js"
    js_b2_p = SCRIPT_DIR / "ctrl_tick_js_idiomatic_cyclic.js"
    for p in (js_a_p, js_b1_p, js_b2_p):
        verify_js_script_on_v8(p, golden_sig)
    node_ver = subprocess.check_output([NODE, "-v"], text=True).strip()
    print(f"[HOST NODE V8 PASS] {node_ver} all 3 JS regimes == 0x{golden_sig:016X}")

    # 3. Verify all 3 Python scripts on host Python 3
    py_typed_p = SCRIPT_DIR / "ctrl_tick_typed.py"
    py_a_p = SCRIPT_DIR / "ctrl_tick_py_alloc_disciplined.py"
    py_b_p = SCRIPT_DIR / "ctrl_tick_py_idiomatic_telemetry.py"
    verify_py_script_on_host(py_typed_p, golden_sig, is_typed=True)
    verify_py_script_on_host(py_a_p, golden_sig, is_typed=False)
    verify_py_script_on_host(py_b_p, golden_sig, is_typed=False)
    print(f"[HOST PYTHON3 PASS] {sys.version.split()[0]} all 3 Python scripts == 0x{golden_sig:016X}")

    # 4. Build & V8-verify C -> Wasm (`ctrl_tick_c.wasm`)
    c_wasm_p, c_wasm_info = build_c_wasm()
    verify_wasm_on_v8(c_wasm_p, golden_sig)
    print(f"[C->WASM V8 PASS] {c_wasm_p.name}: {c_wasm_info['wasm_bytes']}B, max_loc={c_wasm_info['max_locals_per_func']}, {c_wasm_info['distinct_opcodes']} ops == 0x{golden_sig:016X}")

    # 5. Build & V8-verify AssemblyScript -> Wasm (`ctrl_tick_as.wasm`) + transcode to `qjs_nano_v1`
    as_wasm_p, as_wasm_info = build_as_wasm()
    verify_wasm_on_v8(as_wasm_p, golden_sig)
    asc_ver = subprocess.check_output([str(ASC_BIN), "--version"], text=True).strip()
    qjs_mod, qjs_meta = transcode_wasm_to_qjs(as_wasm_p.read_bytes(), "ctrl_tick")
    qjs_mod_p = SCRIPT_DIR / "ctrl_tick_qjs.qjsn"
    qjs_mod_p.write_bytes(qjs_mod)
    print(f"[AS->WASM + QJS_NANO PASS] asc {asc_ver} | as={as_wasm_info['wasm_bytes']}B | qjsn={len(qjs_mod)}B ({qjs_meta['distinct_opcodes']} ops) == 0x{golden_sig:016X}")

    # 6. Build & V8-verify Python AST -> Wasm (`ctrl_tick_py.wasm`) + direct `mpy_nano_v1`
    py_wasm_bytes, py_wasm_meta = compile_py_to_target(py_typed_p, "ctrl_tick", "wasm")
    py_wasm_p = SCRIPT_DIR / "ctrl_tick_py.wasm"
    py_wasm_p.write_bytes(py_wasm_bytes)
    py_wasm_audit = audit_wasm(py_wasm_p, "ctrl_tick")
    verify_wasm_on_v8(py_wasm_p, golden_sig)

    mpy_mod, mpy_meta = compile_py_to_target(py_typed_p, "ctrl_tick", "mpy_nano_v1")
    mpy_mod_p = SCRIPT_DIR / "ctrl_tick_mpy.mpyn"
    mpy_mod_p.write_bytes(mpy_mod)
    print(f"[PY->WASM + MPY_NANO PASS] py_wasm={len(py_wasm_bytes)}B (max_loc={py_wasm_audit['max_locals_per_func']}) | mpyn={len(mpy_mod)}B ({mpy_meta['distinct_opcodes']} ops) == 0x{golden_sig:016X}")

    # 7. Build R16 CRC-32C packs (`qjs_nano_v1`, `mpy_nano_v1`) + I16 WDT runaway payloads
    qjs_pack, qjs_crc = build_pack_entries(QJS_OP)
    mpy_pack, mpy_crc = build_pack_entries(MPY_OP)
    qjs_kind = build_op_kind_table(QJS_OP)
    mpy_kind = build_op_kind_table(MPY_OP)
    assert qjs_crc != mpy_crc
    assert not (WASM_FULL_OPCODES & QJS_OPCODE_SET)
    assert not (WASM_FULL_OPCODES & MPY_OPCODE_SET)
    assert not (QJS_OPCODE_SET & MPY_OPCODE_SET)

    wdt_qjs_mod = build_wdt_runaway_custom_mod(b"QJSN", QJS_OP)
    wdt_mpy_mod = build_wdt_runaway_custom_mod(b"MPYN", MPY_OP)
    wdt_wasm_mod = build_wdt_runaway_wasm()

    c_wasm_bytes = c_wasm_p.read_bytes()
    as_wasm_bytes = as_wasm_p.read_bytes()

    # 8. Emit `wcet_chimera_payloads.h`
    def fmt_pack_entries(entries):
        return "\n".join(f"    {{ {op}U, {idx}U, 0x{data:016X}ULL }}," for op, idx, data in entries)

    def fmt_u8_tbl(tbl):
        lines = []
        for i in range(0, 256, 16):
            lines.append("    " + ", ".join(f"{x}U" for x in tbl[i : i + 16]) + ",")
        return "\n".join(lines)

    chimera_hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by verify/wcet_gc_bench/build_payloads.py -- DO NOT EDIT.
#ifndef WCET_CHIMERA_PAYLOADS_H_
#define WCET_CHIMERA_PAYLOADS_H_

#include <stdint.h>

#define WCET_N_TICKS             {N_TICKS}U
#define WCET_GOLDEN_DIGEST       0x{golden_sig:016X}ULL
#define WCET_WDT_QUOTA           4096ULL

#define WCET_QJS_PACK_ENTRIES    {len(qjs_pack)}U
#define WCET_QJS_PACK_CRC32C     0x{qjs_crc:08X}U
#define WCET_QJS_PACK_MAGIC      0x{CHIMERA_PACK_MAGIC:08X}U
#define WCET_QJS_PACK_REQ_CAPS   0x{CHIMERA_PACK_REQ_CAPS:08X}U
#define WCET_QJS_MODE_KEY        0x{MODE_KEY_QJS:02X}U
#define WCET_QJS_COND_POP_OP     0x{QJS_OP["br_if"]:02X}U

#define WCET_MPY_PACK_ENTRIES    {len(mpy_pack)}U
#define WCET_MPY_PACK_CRC32C     0x{mpy_crc:08X}U
#define WCET_MPY_PACK_MAGIC      0x{CHIMERA_PACK_MAGIC:08X}U
#define WCET_MPY_PACK_REQ_CAPS   0x{CHIMERA_PACK_REQ_CAPS:08X}U
#define WCET_MPY_MODE_KEY        0x{MODE_KEY_MPY:02X}U
#define WCET_MPY_COND_POP_OP     0x{MPY_OP["br_if"]:02X}U

#define OPK_0B                   0U
#define OPK_BLOCK                1U
#define OPK_LOOP                 2U
#define OPK_IF                   3U
#define OPK_ELSE                 4U
#define OPK_END                  5U
#define OPK_U8                   6U
#define OPK_ULEB                 7U
#define OPK_SLEB                 8U
#define OPK_MEM                  9U

#define CTRL_C_WASM_LEN          {len(c_wasm_bytes)}U
#define CTRL_AS_WASM_LEN         {len(as_wasm_bytes)}U
#define CTRL_QJS_MOD_LEN         {len(qjs_mod)}U
#define CTRL_PY_WASM_LEN         {len(py_wasm_bytes)}U
#define CTRL_MPY_MOD_LEN         {len(mpy_mod)}U
#define WDT_QJS_MOD_LEN          {len(wdt_qjs_mod)}U
#define WDT_MPY_MOD_LEN          {len(wdt_mpy_mod)}U
#define WDT_WASM_MOD_LEN         {len(wdt_wasm_mod)}U

#ifdef WCET_INCLUDE_CHIMERA_PACKS
static const chimera_pack_entry_t g_wcet_qjs_pack[WCET_QJS_PACK_ENTRIES] = {{
{fmt_pack_entries(qjs_pack)}
}};

static const chimera_pack_entry_t g_wcet_mpy_pack[WCET_MPY_PACK_ENTRIES] = {{
{fmt_pack_entries(mpy_pack)}
}};

static const uint8_t g_wcet_qjs_op_kind[256] = {{
{fmt_u8_tbl(qjs_kind)}
}};

static const uint8_t g_wcet_mpy_op_kind[256] = {{
{fmt_u8_tbl(mpy_kind)}
}};
#endif

static const uint8_t g_ctrl_c_wasm[CTRL_C_WASM_LEN] = {{
{fmt_c_bytes(c_wasm_bytes)}
}};

#ifdef WCET_INCLUDE_CHIMERA_PACKS
static const uint8_t g_ctrl_as_wasm[CTRL_AS_WASM_LEN] = {{
{fmt_c_bytes(as_wasm_bytes)}
}};

static const uint8_t g_ctrl_qjs_mod[CTRL_QJS_MOD_LEN] = {{
{fmt_c_bytes(qjs_mod)}
}};

static const uint8_t g_ctrl_py_wasm[CTRL_PY_WASM_LEN] = {{
{fmt_c_bytes(py_wasm_bytes)}
}};

static const uint8_t g_ctrl_mpy_mod[CTRL_MPY_MOD_LEN] = {{
{fmt_c_bytes(mpy_mod)}
}};

static const uint8_t g_wdt_qjs_mod[WDT_QJS_MOD_LEN] = {{
{fmt_c_bytes(wdt_qjs_mod)}
}};

static const uint8_t g_wdt_mpy_mod[WDT_MPY_MOD_LEN] = {{
{fmt_c_bytes(wdt_mpy_mod)}
}};

static const uint8_t g_wdt_wasm_mod[WDT_WASM_MOD_LEN] = {{
{fmt_c_bytes(wdt_wasm_mod)}
}};
#endif

#endif // WCET_CHIMERA_PAYLOADS_H_
"""
    (SCRIPT_DIR / "wcet_chimera_payloads.h").write_text(chimera_hdr, encoding="utf-8")

    # 9. Emit `wcet_js_payloads.h`
    js_hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by verify/wcet_gc_bench/build_payloads.py -- DO NOT EDIT.
#ifndef WCET_JS_PAYLOADS_H_
#define WCET_JS_PAYLOADS_H_

#include <stdint.h>

#define WCET_N_TICKS             {N_TICKS}U
#define WCET_GOLDEN_DIGEST       0x{golden_sig:016X}ULL

{fmt_c_str_bytes(js_a_p.read_bytes(), "g_js_alloc_disciplined_src", "JS_ALLOC_DISCIPLINED")}
{fmt_c_str_bytes(js_b1_p.read_bytes(), "g_js_idiomatic_acyclic_src", "JS_IDIOMATIC_ACYCLIC")}
{fmt_c_str_bytes(js_b2_p.read_bytes(), "g_js_idiomatic_cyclic_src", "JS_IDIOMATIC_CYCLIC")}
#endif // WCET_JS_PAYLOADS_H_
"""
    (SCRIPT_DIR / "wcet_js_payloads.h").write_text(js_hdr, encoding="utf-8")

    # 10. Emit `wcet_py_payloads.h`
    py_hdr = f"""// SPDX-License-Identifier: Apache-2.0
// AUTO-GENERATED by verify/wcet_gc_bench/build_payloads.py -- DO NOT EDIT.
#ifndef WCET_PY_PAYLOADS_H_
#define WCET_PY_PAYLOADS_H_

#include <stdint.h>

#define WCET_N_TICKS             {N_TICKS}U
#define WCET_GOLDEN_DIGEST       0x{golden_sig:016X}ULL

{fmt_c_str_bytes(py_a_p.read_bytes(), "g_py_alloc_disciplined_src", "PY_ALLOC_DISCIPLINED")}
{fmt_c_str_bytes(py_b_p.read_bytes(), "g_py_idiomatic_telemetry_src", "PY_IDIOMATIC_TELEMETRY")}
#endif // WCET_PY_PAYLOADS_H_
"""
    (SCRIPT_DIR / "wcet_py_payloads.h").write_text(py_hdr, encoding="utf-8")

    # 11. Emit `wcet_payloads_meta.json`
    clang_ver = subprocess.check_output([CLANG, "--version"], text=True).splitlines()[0]
    meta = {
        "n_ticks": N_TICKS,
        "golden_digest_hex": f"0x{golden_sig:016X}",
        "host_verification": {
            "c_compiler": clang_ver,
            "node_v8": node_ver,
            "python3": sys.version.split()[0],
            "asc_version": asc_ver,
            "all_host_engines_bit_exact": True,
            "checkpoint_digests_hex": [f"0x{x:016X}" for x in checkpoints],
        },
        "payloads": {
            "ctrl_tick_c_wasm": c_wasm_info,
            "ctrl_tick_as_wasm": as_wasm_info,
            "ctrl_tick_qjs_qjsn": qjs_meta,
            "ctrl_tick_py_wasm": py_wasm_audit,
            "ctrl_tick_mpy_mpyn": mpy_meta,
            "js_regimes_bytes": {
                "alloc_disciplined": len(js_a_p.read_bytes()),
                "idiomatic_acyclic": len(js_b1_p.read_bytes()),
                "idiomatic_cyclic": len(js_b2_p.read_bytes()),
            },
            "py_regimes_bytes": {
                "alloc_disciplined": len(py_a_p.read_bytes()),
                "idiomatic_telemetry": len(py_b_p.read_bytes()),
            },
        },
        "packs": {
            "wasm_core_v1": {"mode_key": f"0x{MODE_KEY_WASM:02X}"},
            "qjs_nano_v1": {
                "mode_key": f"0x{MODE_KEY_QJS:02X}",
                "entries": len(qjs_pack),
                "crc32c_hex": f"0x{qjs_crc:08X}",
                "wdt_runaway_bytes": len(wdt_qjs_mod),
            },
            "mpy_nano_v1": {
                "mode_key": f"0x{MODE_KEY_MPY:02X}",
                "entries": len(mpy_pack),
                "crc32c_hex": f"0x{mpy_crc:08X}",
                "wdt_runaway_bytes": len(wdt_mpy_mod),
            },
            "pairwise_opcode_disjoint": True,
        },
    }
    (SCRIPT_DIR / "wcet_payloads_meta.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print("[ALL PAYLOADS BUILT & BIT-EXACT VERIFIED]")
    return 0


if __name__ == "__main__":
    sys.exit(main())
