#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compile real AssemblyScript (coremark_as.ts, dhrystone_as.ts) with upstream
`asc -O3 --noAssert --runtime stub --exportRuntime=false`, audit every emitted
Wasm opcode / local count / global count / memory limit against unmodified
Chimera-Nano HW (`wasm_core_v1`), and verify bit-exact golden signatures live
against Node.js V8!
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import subprocess
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
ASC_BIN = pathlib.Path(
    os.environ.get("ASC_BIN", "/tmp/w15_chimera_jspy_tools/node_modules/.bin/asc")
)

EXPECTED_CM_SIG = 0xE9F5E7141FD78E3A
EXPECTED_DH_SIG = 0x6B705F33111484FF

# Exact opcode set implemented by frozen `wasm_core_v1` pack on Chimera-Nano HW
WASM_CORE_V1_OPCODES = {
    0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11,
    0x1A, 0x1B, 0x20, 0x21, 0x22, 0x23, 0x24,
    0x28, 0x29, 0x2A, 0x2C, 0x2D, 0x2E, 0x2F,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35,
    0x36, 0x37, 0x38, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E,
    0x3F, 0x40, 0x41, 0x42, 0x43,
    0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F,
    0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A,
    0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60,
    0x67, 0x68, 0x69, 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70,
    0x71, 0x72, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78,
    0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88,
    0x8B, 0x8C, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98,
    0xA7, 0xA8, 0xA9, 0xAC, 0xAD, 0xB2, 0xB3, 0xBC, 0xBE, 0xC0, 0xC1, 0xFD,
}


def read_uleb(buf: bytes, pos: int) -> tuple[int, int]:
    res = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        res |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return res, pos
        shift += 7


def read_sleb(buf: bytes, pos: int) -> tuple[int, int]:
    res = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        res |= (b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0:
            if b & 0x40:
                res |= -(1 << shift)
            return res, pos


def audit_wasm(path: pathlib.Path, export_name: str) -> dict:
    data = path.read_bytes()
    assert data[:8] == b"\x00asm\x01\x00\x00\x00", f"{path}: bad wasm header"
    pos = 8
    n_imports = 0
    has_start = False
    n_globals = 0
    type_np: list[int] = []
    func_tid: list[int] = []
    mem_pages = 0
    exports: dict[str, tuple[int, int]] = {}
    used_ops: set[int] = set()
    func_locals: list[int] = []
    code_bytes = 0
    max_local_idx = -1
    unsupported: set[int] = set()

    while pos < len(data):
        sid = data[pos]
        pos += 1
        slen, pos = read_uleb(data, pos)
        send = pos + slen
        p = pos
        if sid == 1:
            nt, p = read_uleb(data, p)
            for _ in range(nt):
                assert data[p] == 0x60
                p += 1
                np, p = read_uleb(data, p)
                p += np
                nr, p = read_uleb(data, p)
                p += nr
                type_np.append(np)
        elif sid == 2:
            n_imports, p = read_uleb(data, p)
        elif sid == 3:
            nf, p = read_uleb(data, p)
            for _ in range(nf):
                tid, p = read_uleb(data, p)
                func_tid.append(tid)
        elif sid == 5:
            nm, p = read_uleb(data, p)
            if nm >= 1:
                fl = data[p]
                p += 1
                mem_pages, p = read_uleb(data, p)
        elif sid == 6:
            n_globals, p = read_uleb(data, p)
        elif sid == 7:
            ne, p = read_uleb(data, p)
            for _ in range(ne):
                nl, p = read_uleb(data, p)
                name = data[p : p + nl].decode("utf-8")
                p += nl
                kind = data[p]
                p += 1
                idx, p = read_uleb(data, p)
                exports[name] = (kind, idx)
        elif sid == 8:
            has_start = True
        elif sid == 10:
            nf, p = read_uleb(data, p)
            for fi in range(nf):
                bsz, p = read_uleb(data, p)
                bend = p + bsz
                nlg, p = read_uleb(data, p)
                nloc = type_np[func_tid[fi]]
                for _ in range(nlg):
                    cnt, p = read_uleb(data, p)
                    p += 1
                    nloc += cnt
                func_locals.append(nloc)
                body = data[p:bend]
                code_bytes = (code_bytes + len(body) + 3) & ~3
                q = 0
                while q < len(body):
                    op = body[q]
                    q += 1
                    used_ops.add(op)
                    if op not in WASM_CORE_V1_OPCODES:
                        unsupported.add(op)
                    if op in (0x02, 0x03, 0x04):
                        q += 1
                    elif op in (0x0C, 0x0D, 0x10):
                        _, q = read_uleb(body, q)
                    elif op in (0x20, 0x21, 0x22):
                        lidx, q = read_uleb(body, q)
                        if lidx > max_local_idx:
                            max_local_idx = lidx
                    elif op in (0x23, 0x24):
                        _, q = read_uleb(body, q)
                    elif op == 0x0E:
                        ntgts, q = read_uleb(body, q)
                        for _ in range(ntgts):
                            _, q = read_uleb(body, q)
                        _, q = read_uleb(body, q)
                    elif op == 0x11 or (0x28 <= op <= 0x3E):
                        _, q = read_uleb(body, q)
                        _, q = read_uleb(body, q)
                    elif op in (0x3F, 0x40):
                        q += 1
                    elif op in (0x41, 0x42):
                        _, q = read_sleb(body, q)
                    elif op == 0x43:
                        q += 4
                    elif op == 0x44:
                        q += 8
                    elif op in (0xFC, 0xFD):
                        sub, q = read_uleb(body, q)
                        if op == 0xFC and sub in (10, 11):
                            q += 2 if sub == 10 else 1
                p = bend
        pos = send

    info = {
        "file": path.name,
        "wasm_bytes": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "n_imports": n_imports,
        "has_start": has_start,
        "n_funcs": len(func_tid),
        "n_globals": n_globals,
        "mem_pages": mem_pages,
        "code_bytes": code_bytes,
        "max_locals_per_func": max(func_locals) if func_locals else 0,
        "max_local_idx": max_local_idx,
        "distinct_opcodes": len(used_ops),
        "used_opcodes_hex": [f"0x{x:02X}" for x in sorted(used_ops)],
        "unsupported_opcodes_hex": [f"0x{x:02X}" for x in sorted(unsupported)],
        "has_export": export_name in exports,
    }
    assert n_imports == 0, f"{path}: unexpected imports={n_imports}"
    assert not has_start, f"{path}: unexpected start section"
    assert n_globals <= 8, f"{path}: too many globals={n_globals}"
    assert len(func_tid) <= 128, f"{path}: too many funcs={len(func_tid)}"
    assert mem_pages <= 1, f"{path}: mem_pages={mem_pages} > 1"
    assert code_bytes <= 32768, f"{path}: code_bytes={code_bytes} > 32768"
    assert info["max_locals_per_func"] <= 32, f"{path}: max_locals={info['max_locals_per_func']} > 32 (per-func={func_locals})"
    assert not unsupported, f"{path}: unsupported wasm_core_v1 opcodes={info['unsupported_opcodes_hex']}"
    assert export_name in exports, f"{path}: missing export {export_name}"
    return info


def compile_ts(ts_name: str, out_base: str) -> tuple[pathlib.Path, pathlib.Path]:
    out_wasm = SCRIPT_DIR / f"{out_base}.wasm"
    out_wat = SCRIPT_DIR / f"{out_base}.wat"
    cmd = [
        str(ASC_BIN),
        str(SCRIPT_DIR / ts_name),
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
        print("ASC FAILED:", " ".join(cmd), file=sys.stderr)
        print(r.stdout, file=sys.stderr)
        print(r.stderr, file=sys.stderr)
        sys.exit(1)
    return out_wasm, out_wat


def verify_v8(cm_wasm: pathlib.Path, dh_wasm: pathlib.Path) -> tuple[int, int]:
    js = f"""
const fs = require("fs");
const cm = fs.readFileSync({str(cm_wasm)!r});
const dh = fs.readFileSync({str(dh_wasm)!r});
if (!WebAssembly.validate(cm)) {{ console.error("CM invalid"); process.exit(2); }}
if (!WebAssembly.validate(dh)) {{ console.error("DH invalid"); process.exit(3); }}
const icm = new WebAssembly.Instance(new WebAssembly.Module(cm));
const cmSig = BigInt.asUintN(64, icm.exports.run_coremark());
const idh = new WebAssembly.Instance(new WebAssembly.Module(dh));
const dhSig = BigInt.asUintN(64, idh.exports.run_dhrystone());
console.log(cmSig.toString(16) + " " + dhSig.toString(16));
"""
    r = subprocess.run(["node", "-e", js], capture_output=True, text=True)
    if r.returncode != 0:
        print("V8 VERIFY FAILED:", r.stderr, file=sys.stderr)
        sys.exit(1)
    parts = r.stdout.strip().split()
    return int(parts[0], 16), int(parts[1], 16)


def main() -> int:
    ver = subprocess.check_output([str(ASC_BIN), "--version"], text=True).strip()
    cm_wasm, _ = compile_ts("coremark_as.ts", "coremark_as")
    dh_wasm, _ = compile_ts("dhrystone_as.ts", "dhrystone_as")

    cm_info = audit_wasm(cm_wasm, "run_coremark")
    dh_info = audit_wasm(dh_wasm, "run_dhrystone")
    cm_sig, dh_sig = verify_v8(cm_wasm, dh_wasm)

    assert cm_sig == EXPECTED_CM_SIG, f"CM sig mismatch: 0x{cm_sig:016X}"
    assert dh_sig == EXPECTED_DH_SIG, f"DH sig mismatch: 0x{dh_sig:016X}"

    meta = {
        "compiler": "assemblyscript",
        "compiler_version": ver,
        "flags": "-O3 --noAssert --runtime stub --exportRuntime=false --disable bulk-memory --disable sign-extension --disable nontrapping-f2i --initialMemory 1 --maximumMemory 1 --lowMemoryLimit --memoryBase 16384",
        "coremark": {**cm_info, "v8_sig": f"0x{cm_sig:016X}"},
        "dhrystone": {**dh_info, "v8_sig": f"0x{dh_sig:016X}"},
    }
    (SCRIPT_DIR / "as_wasm_meta.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(
        f"[AS->WASM V8 PASS] asc {ver} | "
        f"CM: {cm_info['wasm_bytes']}B ({cm_info['n_funcs']} fn, max_loc={cm_info['max_locals_per_func']}, {cm_info['distinct_opcodes']} ops, sig=0x{cm_sig:016X}) | "
        f"DH: {dh_info['wasm_bytes']}B ({dh_info['n_funcs']} fn, max_loc={dh_info['max_locals_per_func']}, {dh_info['distinct_opcodes']} ops, sig=0x{dh_sig:016X})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
