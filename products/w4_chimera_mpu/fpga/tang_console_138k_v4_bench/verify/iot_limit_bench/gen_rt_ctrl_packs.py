#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compile `rt_ctrl_tick.py` via unmodified `py2chimera.py` + `chimera_isa_specs.py`
into BOTH `mpy_nano_v1` (mode_key=0x22) AND `qjs_nano_v1` (mode_key=0x21) modules,
verify 100% bit-exact parity across 256 consecutive ticks between host Python 3 and
host Node.js V8 WebAssembly, and emit `/tmp/w15_iot_limit_build/rt_ctrl_payloads.h`.
"""
from __future__ import annotations

import importlib.util
import json
import pathlib
import subprocess
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
CHIMERA_DIR = SCRIPT_DIR.parent / "chimera_jspy_bench"
sys.path.insert(0, str(CHIMERA_DIR))

from chimera_isa_specs import (  # noqa: E402
    CHIMERA_PACK_MAGIC,
    CHIMERA_PACK_REQ_CAPS,
    MODE_KEY_MPY,
    MODE_KEY_QJS,
    MPY_OP,
    QJS_OP,
    build_pack_entries,
)
from gen_chimera_packs import (  # noqa: E402
    OPK_0B,
    OPK_BLOCK,
    OPK_ELSE,
    OPK_END,
    OPK_IF,
    OPK_LOOP,
    OPK_MEM,
    OPK_SLEB,
    OPK_U8,
    OPK_ULEB,
    build_op_kind_table,
    transcode_wasm_to_qjs,
)
from py2chimera import compile_py_to_target  # noqa: E402

N_GOLDEN_TICKS = 640


def fmt_u8_array(name: str, data: bytes) -> str:
    lines = [f"static const uint8_t {name}[{len(data)}] = {{"]
    for i in range(0, len(data), 16):
        lines.append("    " + ", ".join(f"0x{b:02X}U" for b in data[i : i + 16]) + ",")
    lines.append("};")
    return "\n".join(lines)


def fmt_pack_entries(name: str, entries: list[tuple[int, int, int]]) -> str:
    lines = [f"static const iot_pack_entry_t {name}[{len(entries)}] = {{"]
    for op, idx, data in entries:
        lines.append(f"    {{ {op}U, {idx}U, 0x{data:016X}ULL }},")
    lines.append("};")
    return "\n".join(lines)


def main() -> None:
    out_h = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("/tmp/w15_iot_limit_build/rt_ctrl_payloads.h")
    out_h.parent.mkdir(parents=True, exist_ok=True)
    tmp_dir = out_h.parent

    rt_py = SCRIPT_DIR / "rt_ctrl_tick.py"

    # 1. Execute rt_ctrl_tick.py directly on host Python 3 for N_GOLDEN_TICKS consecutive ticks
    spec = importlib.util.spec_from_file_location("rt_ctrl_tick", rt_py)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    mod._host_init_mem()
    py_sigs = [int(mod.rt_ctrl_tick()) & 0xFFFFFFFFFFFFFFFF for _ in range(N_GOLDEN_TICKS)]

    # 2. Compile to W3C .wasm and verify ALL 256 ticks live on Node.js V8!
    rt_wasm, wasm_meta = compile_py_to_target(rt_py, "rt_ctrl_tick", "wasm")
    wasm_path = tmp_dir / "rt_ctrl.wasm"
    wasm_path.write_bytes(rt_wasm)

    js = f"""
const fs = require("fs");
const b = fs.readFileSync({str(wasm_path)!r});
if (!WebAssembly.validate(b)) {{ console.error("Invalid wasm"); process.exit(2); }}
const inst = new WebAssembly.Instance(new WebAssembly.Module(b));
const out = [];
for (let i = 0; i < {N_GOLDEN_TICKS}; i++) {{
  out.push(BigInt.asUintN(64, inst.exports.rt_ctrl_tick()).toString(16));
}}
console.log(JSON.stringify(out));
"""
    rv8 = subprocess.run(["node", "-e", js], capture_output=True, text=True, check=True)
    v8_sigs = [int(x, 16) for x in json.loads(rv8.stdout.strip())]
    if py_sigs != v8_sigs:
        for i, (a, b) in enumerate(zip(py_sigs, v8_sigs)):
            if a != b:
                raise SystemExit(f"RT CTRL MISMATCH at tick {i}: py=0x{a:016X} v8=0x{b:016X}")
        raise SystemExit("RT CTRL length mismatch")

    print(
        f"[RT_CTRL GOLDEN PASS] Python 3 == Node V8 Wasm across all {N_GOLDEN_TICKS} ticks! "
        f"(tick[0]=0x{py_sigs[0]:016X}, tick[63]=0x{py_sigs[63]:016X}, tick[{N_GOLDEN_TICKS - 1}]=0x{py_sigs[-1]:016X})"
    )

    # 3. Compile directly to `mpy_nano_v1` (MPYN) AND transcode Wasm -> `qjs_nano_v1` (QJSN)
    rt_mpy, mpy_meta = compile_py_to_target(rt_py, "rt_ctrl_tick", "mpy_nano_v1")
    rt_qjs, qjs_meta = transcode_wasm_to_qjs(rt_wasm, "rt_ctrl_tick")

    mpy_entries, mpy_crc = build_pack_entries(MPY_OP)
    qjs_entries, qjs_crc = build_pack_entries(QJS_OP)
    mpy_opk = bytes(build_op_kind_table(MPY_OP))
    qjs_opk = bytes(build_op_kind_table(QJS_OP))

    print(
        f"  mpy_nano_v1: mod={len(rt_mpy)}B ({mpy_meta['code_bytes']}B code, max_loc={mpy_meta['max_locals_per_func']}, "
        f"{mpy_meta['distinct_opcodes']} MP_BC ops), pack={len(mpy_entries)} entries crc=0x{mpy_crc:08X}"
    )
    print(
        f"  qjs_nano_v1: mod={len(rt_qjs)}B ({qjs_meta['code_bytes']}B code, {qjs_meta['distinct_opcodes']} QJS ops), "
        f"pack={len(qjs_entries)} entries crc=0x{qjs_crc:08X}"
    )

    hdr = [
        "/* SPDX-License-Identifier: Apache-2.0 */",
        "/* Auto-generated Zero-GC Chimera-Nano HW RT PID+FIR+CRC control tick payloads */",
        "#ifndef RT_CTRL_PAYLOADS_H_",
        "#define RT_CTRL_PAYLOADS_H_",
        "#include <stdint.h>",
        "",
        "typedef struct { uint8_t op; uint8_t idx; uint64_t data; } iot_pack_entry_t;",
        "",
        f"#define IOT_OPK_0B    {OPK_0B}U",
        f"#define IOT_OPK_BLOCK {OPK_BLOCK}U",
        f"#define IOT_OPK_LOOP  {OPK_LOOP}U",
        f"#define IOT_OPK_IF    {OPK_IF}U",
        f"#define IOT_OPK_ELSE  {OPK_ELSE}U",
        f"#define IOT_OPK_END   {OPK_END}U",
        f"#define IOT_OPK_U8    {OPK_U8}U",
        f"#define IOT_OPK_ULEB  {OPK_ULEB}U",
        f"#define IOT_OPK_SLEB  {OPK_SLEB}U",
        f"#define IOT_OPK_MEM   {OPK_MEM}U",
        "",
        f"#define RT_PACK_MAGIC         0x{CHIMERA_PACK_MAGIC:08X}U",
        f"#define RT_PACK_REQ_CAPS      0x{CHIMERA_PACK_REQ_CAPS:08X}U",
        f"#define RT_MPY_MODE_KEY       0x{MODE_KEY_MPY:02X}U",
        f"#define RT_MPY_COND_POP_OP    0x{MPY_OP['br_if']:02X}U",
        f"#define RT_MPY_PACK_ENTRIES   {len(mpy_entries)}U",
        f"#define RT_MPY_PACK_CRC32C    0x{mpy_crc:08X}U",
        f"#define RT_MPY_MOD_LEN        {len(rt_mpy)}U",
        f"#define RT_MPY_CODE_BYTES     {mpy_meta['code_bytes']}U",
        "",
        f"#define RT_QJS_MODE_KEY       0x{MODE_KEY_QJS:02X}U",
        f"#define RT_QJS_COND_POP_OP    0x{QJS_OP['br_if']:02X}U",
        f"#define RT_QJS_PACK_ENTRIES   {len(qjs_entries)}U",
        f"#define RT_QJS_PACK_CRC32C    0x{qjs_crc:08X}U",
        f"#define RT_QJS_MOD_LEN        {len(rt_qjs)}U",
        f"#define RT_QJS_CODE_BYTES     {qjs_meta['code_bytes']}U",
        "",
        f"#define RT_GOLDEN_TICKS       {N_GOLDEN_TICKS}U",
        "",
        fmt_pack_entries("g_rt_mpy_pack", mpy_entries),
        "",
        fmt_pack_entries("g_rt_qjs_pack", qjs_entries),
        "",
        fmt_u8_array("g_rt_mpy_op_kind", mpy_opk),
        "",
        fmt_u8_array("g_rt_qjs_op_kind", qjs_opk),
        "",
        fmt_u8_array("g_rt_ctrl_mpy_mod", rt_mpy),
        "",
        fmt_u8_array("g_rt_ctrl_qjs_mod", rt_qjs),
        "",
        f"static const uint64_t g_rt_ctrl_golden[{N_GOLDEN_TICKS}] = {{",
    ]
    for i in range(0, N_GOLDEN_TICKS, 4):
        hdr.append("    " + ", ".join(f"0x{s:016X}ULL" for s in py_sigs[i : i + 4]) + ",")
    hdr.append("};")
    hdr.append("")
    hdr.append("#endif /* RT_CTRL_PAYLOADS_H_ */")
    out_h.write_text("\n".join(hdr) + "\n", encoding="utf-8")
    print(f"Wrote {out_h} ({out_h.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
