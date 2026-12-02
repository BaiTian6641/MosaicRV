#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Decode standard W3C coremark_w3c.wasm & dhrystone_w3c.wasm into a compact
C header (tests/benchmarks/port/wasm_std_sw_payloads.h) so the bare-metal
compiled RV64 software Wasm interpreter (wasm_std_sw_interp.c) executes the
EXACT SAME unmodified W3C bytecode streams as Node.js V8, Millillion/wasmetal,
and MosaicRV Chimera v2.
"""
from __future__ import annotations

import pathlib
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "tools" / "chimera"))
import build_wasm_std_benchmarks as m  # noqa: E402

WASM_DIR = REPO_ROOT / "tests" / "benchmarks" / "wasm"
OUT_HDR = REPO_ROOT / "tests" / "benchmarks" / "port" / "wasm_std_sw_payloads.h"


def parse_wasm_module(path: pathlib.Path) -> dict:
    raw = path.read_bytes()
    assert raw[:8] == b"\x00asm\x01\x00\x00\x00"
    r = m.Reader(raw, 8)
    types: list[tuple[list[int], list[int]]] = []
    ftypes: list[int] = []
    globals_init: list[int] = []
    exports: dict[str, int] = {}
    funcs: list[dict] = []
    data_segs: list[tuple[int, bytes]] = []

    while r.remaining() > 0:
        sid = r.read_u8()
        slen = r.read_uleb()
        sr = m.Reader(r.read_bytes(slen))
        if sid == 1:
            for _ in range(sr.read_uleb()):
                assert sr.read_u8() == 0x60
                ps = [sr.read_u8() for _ in range(sr.read_uleb())]
                rs = [sr.read_u8() for _ in range(sr.read_uleb())]
                types.append((ps, rs))
        elif sid == 3:
            ftypes = [sr.read_uleb() for _ in range(sr.read_uleb())]
        elif sid == 6:
            for _ in range(sr.read_uleb()):
                _vt = sr.read_u8()
                _mut = sr.read_u8()
                op = sr.read_u8()
                assert op == 0x41
                val = sr.read_sleb() & 0xFFFFFFFF
                assert sr.read_u8() == 0x0B
                globals_init.append(val)
        elif sid == 7:
            for _ in range(sr.read_uleb()):
                name = sr.read_str()
                kind = sr.read_u8()
                idx = sr.read_uleb()
                if kind == 0:
                    exports[name] = idx
        elif sid == 10:
            nf = sr.read_uleb()
            for fi in range(nf):
                blen = sr.read_uleb()
                br = m.Reader(sr.read_bytes(blen))
                n_params = len(types[ftypes[fi]][0])
                n_results = len(types[ftypes[fi]][1])
                n_decl_locals = 0
                for _ in range(br.read_uleb()):
                    cnt = br.read_uleb()
                    _vt = br.read_u8()
                    n_decl_locals += cnt
                code = br.data[br.pos :]
                # Precompute end_of / else_of jump tables for structured CF
                end_of = [0] * len(code)
                else_of = [0] * len(code)
                cf_stack: list[int] = []
                cr = m.Reader(code)
                while cr.remaining() > 0:
                    pc = cr.pos
                    op = cr.read_u8()
                    if op in (0x02, 0x03, 0x04):
                        _bt = cr.read_sleb()
                        cf_stack.append(pc)
                    elif op == 0x05:
                        else_of[cf_stack[-1]] = pc
                    elif op == 0x0B:
                        if cf_stack:
                            st = cf_stack.pop()
                            end_of[st] = pc
                    elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24):
                        _ = cr.read_uleb()
                    elif op == 0x0E:
                        nt = cr.read_uleb()
                        for _ in range(nt + 1):
                            _ = cr.read_uleb()
                    elif op == 0x11:
                        _ = cr.read_uleb()
                        _ = cr.read_uleb()
                    elif 0x28 <= op <= 0x3E:
                        _ = cr.read_uleb()
                        _ = cr.read_uleb()
                    elif op in (0x3F, 0x40):
                        _ = cr.read_u8()
                    elif op in (0x41, 0x42):
                        _ = cr.read_sleb()
                    elif op == 0x43:
                        cr.pos += 4
                    elif op == 0x44:
                        cr.pos += 8
                funcs.append({
                    "n_params": n_params,
                    "n_results": n_results,
                    "n_locals": n_params + n_decl_locals,
                    "code": code,
                    "end_of": end_of,
                    "else_of": else_of,
                })
        elif sid == 11:
            for _ in range(sr.read_uleb()):
                flags = sr.read_uleb()
                assert flags == 0
                assert sr.read_u8() == 0x41
                addr = sr.read_sleb()
                assert sr.read_u8() == 0x0B
                dlen = sr.read_uleb()
                data_segs.append((addr, sr.read_bytes(dlen)))

    return {
        "types": types,
        "globals_init": globals_init,
        "exports": exports,
        "funcs": funcs,
        "data_segs": data_segs,
    }


def fmt_u8_array(name: str, b: bytes) -> str:
    lines = [f"static const uint8_t {name}[{len(b)}] = {{"]
    for i in range(0, len(b), 16):
        chunk = ", ".join(f"0x{x:02x}" for x in b[i : i + 16])
        lines.append(f"  {chunk},")
    lines.append("};")
    return "\n".join(lines)


def fmt_u16_array(name: str, arr: list[int]) -> str:
    lines = [f"static const uint16_t {name}[{len(arr)}] = {{"]
    for i in range(0, len(arr), 16):
        chunk = ", ".join(str(x) for x in arr[i : i + 16])
        lines.append(f"  {chunk},")
    lines.append("};")
    return "\n".join(lines)


def emit_module(prefix: str, mod: dict) -> str:
    out: list[str] = []
    # Concatenate all function bytecodes & jump tables into flat arrays to save ELF space
    code_flat = bytearray()
    end_flat: list[int] = []
    else_flat: list[int] = []
    fn_descs: list[str] = []
    for f in mod["funcs"]:
        off = len(code_flat)
        clen = len(f["code"])
        code_flat.extend(f["code"])
        end_flat.extend(f["end_of"])
        else_flat.extend(f["else_of"])
        fn_descs.append(
            f"  {{ {off}u, {clen}u, {f['n_params']}u, {f['n_locals']}u, {f['n_results']}u }},"
        )
    out.append(fmt_u8_array(f"{prefix}_code_blob", bytes(code_flat)))
    out.append(fmt_u16_array(f"{prefix}_end_blob", end_flat))
    out.append(fmt_u16_array(f"{prefix}_else_blob", else_flat))
    out.append(f"static const wasm_std_func_t {prefix}_funcs[{len(mod['funcs'])}] = {{")
    out.extend(fn_descs)
    out.append("};")

    data_flat = bytearray()
    seg_descs: list[str] = []
    for addr, chunk in mod["data_segs"]:
        off = len(data_flat)
        data_flat.extend(chunk)
        seg_descs.append(f"  {{ {addr}u, {off}u, {len(chunk)}u }},")
    out.append(fmt_u8_array(f"{prefix}_data_blob", bytes(data_flat)))
    out.append(f"static const wasm_std_dseg_t {prefix}_dsegs[{len(mod['data_segs'])}] = {{")
    out.extend(seg_descs)
    out.append("};")

    g0 = mod["globals_init"][0] if mod["globals_init"] else 0x4000
    out.append(f"static const wasm_std_mod_t {prefix}_mod = {{")
    out.append(f"  {prefix}_code_blob, {prefix}_end_blob, {prefix}_else_blob,")
    out.append(f"  {prefix}_funcs, {len(mod['funcs'])}u,")
    out.append(f"  {prefix}_data_blob, {prefix}_dsegs, {len(mod['data_segs'])}u,")
    out.append(f"  {g0}u,")
    out.append("};")
    for ename, eidx in sorted(mod["exports"].items()):
        out.append(f"#define {prefix.upper()}_FN_{ename.upper()} {eidx}u")
    return "\n".join(out)


def main() -> int:
    cm = parse_wasm_module(WASM_DIR / "coremark_w3c.wasm")
    dh = parse_wasm_module(WASM_DIR / "dhrystone_w3c.wasm")
    parts = [
        "// SPDX-License-Identifier: Apache-2.0",
        "// AUTO-GENERATED by tools/chimera/emit_wasm_std_sw_header.py from",
        "// tests/benchmarks/wasm/{coremark_w3c.wasm, dhrystone_w3c.wasm}.",
        "#ifndef MOSAIC_WASM_STD_SW_PAYLOADS_H_",
        "#define MOSAIC_WASM_STD_SW_PAYLOADS_H_",
        "#include <stdint.h>",
        "",
        "typedef struct {",
        "  uint32_t code_off;",
        "  uint16_t code_len;",
        "  uint8_t  n_params;",
        "  uint8_t  n_locals;",
        "  uint8_t  n_results;",
        "} wasm_std_func_t;",
        "",
        "typedef struct {",
        "  uint32_t mem_addr;",
        "  uint32_t blob_off;",
        "  uint32_t len;",
        "} wasm_std_dseg_t;",
        "",
        "typedef struct {",
        "  const uint8_t         *code_blob;",
        "  const uint16_t        *end_blob;",
        "  const uint16_t        *else_blob;",
        "  const wasm_std_func_t *funcs;",
        "  uint32_t               n_funcs;",
        "  const uint8_t         *data_blob;",
        "  const wasm_std_dseg_t *dsegs;",
        "  uint32_t               n_dsegs;",
        "  uint32_t               global0_init;",
        "} wasm_std_mod_t;",
        "",
        emit_module("cm_w3c", cm),
        "",
        emit_module("dh_w3c", dh),
        "",
        "#endif",
        "",
    ]
    OUT_HDR.write_text("\n".join(parts), encoding="utf-8")
    print(f"Wrote {OUT_HDR} ({OUT_HDR.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
