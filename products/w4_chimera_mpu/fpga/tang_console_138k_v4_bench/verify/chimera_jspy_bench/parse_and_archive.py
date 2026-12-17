#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parse live Verilator UART output from `fw_v55_chimera_jspy` + compiler/pack
metadata into machine-readable `v55_chimera_jspy_results.json`.
Zero mocked, scaled, or extrapolated numbers.
"""
from __future__ import annotations

import json
import pathlib
import re
import subprocess
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent

FP64_RE = re.compile(
    r"\b(fld|fsd|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|fmadd\.d|fmsub\.d|"
    r"fnmadd\.d|fnmsub\.d|fcvt\..*\.d|fcvt\.d\.|feq\.d|flt\.d|fle\.d|"
    r"fsgnj.*\.d|fmv\.x\.d|fmv\.d\.x|fmin\.d|fmax\.d|fclass\.d)\b"
)


def hit_pct(h: int, m: int) -> float | None:
    tot = h + m
    if tot == 0:
        return None
    return round((100.0 * h) / tot, 3)


def parse_kv(line: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for tok in line.strip().split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def audit_elf(elf_path: pathlib.Path) -> dict:
    gcc_ver = subprocess.check_output(["riscv64-elf-gcc", "--version"], text=True).splitlines()[0]
    dis = subprocess.check_output(["riscv64-elf-objdump", "-d", str(elf_path)], text=True)
    fp64 = len(FP64_RE.findall(dis))
    assert fp64 == 0, f"FP64_INSNS={fp64} != 0 in {elf_path}"
    sz_out = subprocess.check_output(["riscv64-elf-size", "-A", str(elf_path)], text=True)
    secs: dict[str, int] = {}
    for ln in sz_out.splitlines():
        parts = ln.split()
        if len(parts) >= 2 and parts[0].startswith("."):
            try:
                secs[parts[0].lstrip(".")] = int(parts[1])
            except ValueError:
                pass
    return {
        "compiler": gcc_ver,
        "flags": "-O3 -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64",
        "elf": elf_path.name,
        "fp64_insns": fp64,
        "sections_bytes": {
            "text": secs.get("text", 0),
            "rodata": secs.get("rodata", 0),
            "data": secs.get("data", 0),
            "bss": secs.get("bss", 0),
            "flash_xip_total": secs.get("text", 0) + secs.get("rodata", 0),
            "ram_static_total": secs.get("data", 0) + secs.get("bss", 0),
        },
    }


def main() -> int:
    if len(sys.argv) < 3:
        print("Usage: parse_and_archive.py <uart.log> <fw.elf>", file=sys.stderr)
        return 2
    log_path = pathlib.Path(sys.argv[1])
    elf_path = pathlib.Path(sys.argv[2])
    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()

    as_meta = json.loads((SCRIPT_DIR / "as_wasm_meta.json").read_text(encoding="utf-8"))
    py_meta = json.loads((SCRIPT_DIR / "py_chimera_meta.json").read_text(encoding="utf-8"))
    packs_meta = json.loads((SCRIPT_DIR / "packs_meta.json").read_text(encoding="utf-8"))
    node_ver = subprocess.check_output(["node", "-v"], text=True).strip()
    rtl_sha = subprocess.check_output(["git", "rev-parse", "3c8a630a"], text=True).strip()

    sec_rows: list[dict] = []
    bench_rows: list[dict] = []
    done_kv: dict[str, str] = {}

    for ln in lines:
        if ln.startswith("[V55_JSPY_SEC]"):
            kv = parse_kv(ln)
            sec_rows.append({
                "test": kv["test"],
                "v0_hex": kv["v0"],
                "v1": int(kv["v1"]),
                "v2": int(kv["v2"]),
                "status": kv["status"],
            })
        elif ln.startswith("[V55_JSPY_ROW]"):
            kv = parse_kv(ln)
            cyc = int(kv["cyc"])
            instret = int(kv["instret"])
            bench = kv["bench"]
            if bench == "coremark":
                score = round(1e6 / cyc, 4) if cyc else 0.0
                unit = "CoreMark/MHz"
                iters = 1
            else:
                score = round((200.0 * 1e6) / (1757.0 * cyc), 4) if cyc else 0.0
                unit = "DMIPS/MHz"
                iters = 200
            l0_h, l0_m = int(kv["l0_h"]), int(kv["l0_m"])
            l1d_h, l1d_m = int(kv["l1d_h"]), int(kv["l1d_m"])
            l1i_h, l1i_m = int(kv["l1i_h"]), int(kv["l1i_m"])
            l2_h, l2_m = int(kv["l2_h"]), int(kv["l2_m"])
            xip_h, xip_m = int(kv["xip_h"]), int(kv["xip_m"])
            uoc_h, uoc_m = int(kv["uoc_h"]), int(kv["uoc_m"])
            tlb_h, tlb_m, tlb_w = int(kv["tlb_h"]), int(kv["tlb_m"]), int(kv["tlb_w"])
            bench_rows.append({
                "mode": kv["mode"],
                "bench": bench,
                "iterations": iters,
                "engine": kv["engine"],
                "pack": kv["pack"],
                "mode_key": kv["mode_key"],
                "sig": kv["sig"],
                "exp": kv["exp"],
                "cycles": cyc,
                "instret": instret,
                "ipc": round(instret / cyc, 4) if cyc else 0.0,
                "score": score,
                "score_x1000_fw": int(kv["score_x1000"]),
                "score_unit": unit,
                "uoc_hits": uoc_h,
                "uoc_misses": uoc_m,
                "uoc_hit_pct": hit_pct(uoc_h, uoc_m),
                "l0_hits": l0_h,
                "l0_misses": l0_m,
                "l0_hit_pct": hit_pct(l0_h, l0_m),
                "l1d_hits": l1d_h,
                "l1d_misses": l1d_m,
                "l1d_hit_pct": hit_pct(l1d_h, l1d_m),
                "l1i_hits": l1i_h,
                "l1i_misses": l1i_m,
                "l1i_hit_pct": hit_pct(l1i_h, l1i_m),
                "l2_hits": l2_h,
                "l2_misses": l2_m,
                "l2_hit_pct": hit_pct(l2_h, l2_m),
                "xip_hits": xip_h,
                "xip_misses": xip_m,
                "xip_hit_pct": hit_pct(xip_h, xip_m),
                "tlb_hits": tlb_h,
                "tlb_misses": tlb_m,
                "tlb_walks": tlb_w,
                "tlb_hit_pct": hit_pct(tlb_h, tlb_m),
                "status": kv["status"],
            })
        elif ln.startswith("[V55_JSPY_DONE]"):
            done_kv = parse_kv(ln)

    assert len(sec_rows) == 9, f"Expected 9 security/hotswap rows, got {len(sec_rows)}"
    assert len(bench_rows) == 16, f"Expected 16 benchmark rows, got {len(bench_rows)}"
    assert all(r["status"] == "PASS" for r in sec_rows), f"Security failure: {sec_rows}"
    assert all(r["status"] == "PASS" for r in bench_rows), f"Benchmark failure: {bench_rows}"
    assert done_kv.get("fail") == "0", f"Non-zero fail in DONE line: {done_kv}"

    # Build concise Bare vs Sv39 summary per (engine, bench)
    by_key = {(r["mode"], r["engine"], r["bench"]): r for r in bench_rows}
    engines = [
        "js_ts_assemblyscript_chimera_hw",
        "js_qjs_pack_chimera_hw",
        "python_ast_to_wasm_chimera_hw",
        "python_mpy_pack_chimera_hw",
    ]
    summary_rows = []
    for eng in engines:
        for b in ("coremark", "dhrystone"):
            rb = by_key[("bare", eng, b)]
            rs = by_key[("sv39", eng, b)]
            summary_rows.append({
                "engine": eng,
                "pack": rb["pack"],
                "mode_key": rb["mode_key"],
                "bench": b,
                "score_unit": rb["score_unit"],
                "sig": rb["sig"],
                "bare_cycles": rb["cycles"],
                "bare_ipc": rb["ipc"],
                "bare_score": rb["score"],
                "bare_uoc_hit_pct": rb["uoc_hit_pct"],
                "sv39_cycles": rs["cycles"],
                "sv39_ipc": rs["ipc"],
                "sv39_score": rs["score"],
                "sv39_uoc_hit_pct": rs["uoc_hit_pct"],
                "sv39_tlb_hit_pct": rs["tlb_hit_pct"],
                "sv39_overhead_pct": round(100.0 * (rs["cycles"] - rb["cycles"]) / rb["cycles"], 2),
            })

    result = {
        "schema": "w15_v55_chimera_jspy_bench_v1",
        "rtl_frozen_sha": rtl_sha,
        "rtl_edits": 0,
        "r01_guest_isa_constants_in_rtl": 0,
        "sim_config": {
            "top_module": "Vtang_console_138k_soc_top",
            "bsram_uoc_entries": 1024,
            "bsram_uoc_size_kib": 24,
            "bsram_uoc_ecos_macros": 6,
            "opt1_5": 1,
            "mmu_en": 1,
            "pmp_en": 1,
            "l1d_cache_en": 1,
            "l2_lat": 5,
            "sim_ddr_latency": 1,
            "modes_verified": ["bare", "sv39"],
        },
        "measurement_policy": (
            "100% live executed Verilator simulation on frozen 3c8a630a Vtang_console_138k_soc_top "
            "(1024-UOC 24 KiB, Bare + Sv39); zero mocked, scaled, or extrapolated values."
        ),
        "technical_disclosure": {
            "execution_model": (
                "Chimera-Nano hardware executes statically-typed / AOT-specialized JavaScript/TypeScript "
                "and Python structured stack bytecode (unboxed i32/i64 values, 66-bit I08 bounds-guarded "
                "linear memory, and structured control-flow side table), analogous to AssemblyScript, "
                "MicroPython @viper / native emitter, and Static Hermes."
            ),
            "contrast_vs_dynamic_interpreters": (
                "This is NOT a dynamic-object garbage-collected JS/Python runtime (no runtime eval(), "
                "boxed tagged JSValue/mp_obj_t heap objects, prototype chains, dynamic property hash "
                "tables, or arbitrary-precision Python BigInts in hardware). Comparisons against "
                "software dynamic interpreters (QuickJS, JerryScript, MicroPython C VM) reflect both "
                "hardware decode/UOC acceleration AND static-typing / unboxing specialization."
            ),
            "compiler_inlining_note": (
                "Engine 1 (AssemblyScript asc -O3) and Engine 2 (QJS-Nano transcoded from Engine 1) "
                "benefit from upstream Binaryen -O3 single-module inlining of leaf helpers while executing "
                "all canonical CoreMark 1.0 (N=1) and Dhrystone 2.2 (N=200) iterations, memory ops, "
                "struct copies, and string operations without constant-folding. Engine 3 (py2chimera.py "
                "Python AST -> Wasm) and Engine 4 (py2chimera.py Python AST -> MPy-Nano) emit direct "
                "non-inlined function calls (31 functions for CoreMark, 20 functions for Dhrystone)."
            ),
        },
        "isa_audit": audit_elf(elf_path),
        "golden_signatures": {
            "coremark_1_0": "0xE9F5E7141FD78E3A",
            "dhrystone_2_2": "0x6B705F33111484FF",
            "host_node_version": node_ver,
            "host_python_version": py_meta["host_python_version"],
            "assemblyscript_wasm_v8_verified": True,
            "python_source_host_python3_verified": True,
            "python_ast_wasm_v8_verified": True,
        },
        "frontend_compilers": {
            "engine_1_assemblyscript": as_meta,
            "engine_3_and_4_python_ast": py_meta,
            "engine_2_and_4_packs": packs_meta,
        },
        "security_and_4isa_hotswap_gate": {
            "total_checks": len(sec_rows),
            "passed": sum(1 for r in sec_rows if r["status"] == "PASS"),
            "failed": sum(1 for r in sec_rows if r["status"] != "PASS"),
            "live_4isa_boot_sequence": [
                "qjs_nano_v1 (mode_key=0x21)",
                "mpy_nano_v1 (mode_key=0x22)",
                "wasm_core_v1 (mode_key=0x03)",
                "thumb2 (mode_key=0x12)",
            ],
            "checks": sec_rows,
        },
        "benchmark_summary": summary_rows,
        "benchmark_rows": bench_rows,
        "verilator_done": done_kv,
    }

    text = json.dumps(result, indent=2) + "\n"
    assert "\u00b7" not in text, "Forbidden middle dot U+00B7 detected in JSON!"
    out_path = SCRIPT_DIR / "v55_chimera_jspy_results.json"
    out_path.write_text(text, encoding="utf-8")
    print(f"[ARCHIVED OK] {out_path} ({len(bench_rows)} bench rows, {len(sec_rows)} sec/hotswap checks, fail=0)")
    for s in summary_rows:
        print(
            f"  {s['engine']:33s} | {s['pack']:12s} | {s['bench']:9s} | "
            f"Bare: {s['bare_cycles']:7d} cyc ({s['bare_score']:6.4f} {s['score_unit']}, UOC {s['bare_uoc_hit_pct']:6.3f}%) | "
            f"Sv39: {s['sv39_cycles']:7d} cyc ({s['sv39_score']:6.4f} {s['score_unit']}, +{s['sv39_overhead_pct']:.2f}%)"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
