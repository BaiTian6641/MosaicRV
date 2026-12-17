#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parse real Verilator UART log + ELF section sizes + MicroPython git metadata
into verify/py_bench/v55_micropython_results.json (zero mocked or extrapolated values)."""
from __future__ import annotations

import hashlib
import json
import pathlib
import re
import subprocess
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
BENCH_DIR = SCRIPT_DIR.parents[1]
REPO_ROOT = BENCH_DIR.parents[3]


def pct(hits: int, misses: int) -> float | None:
    tot = hits + misses
    return round((100.0 * hits) / tot, 4) if tot > 0 else None


def parse_elf_sections(elf_path: pathlib.Path) -> dict[str, int]:
    out = subprocess.check_output(["riscv64-elf-size", "-A", str(elf_path)], text=True)
    secs: dict[str, int] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 2 and parts[0].startswith("."):
            try:
                secs[parts[0]] = int(parts[1])
            except ValueError:
                pass
    return secs


def count_fp64_insns(elf_path: pathlib.Path) -> int:
    out = subprocess.check_output(["riscv64-elf-objdump", "-d", str(elf_path)], text=True)
    pat = re.compile(
        r"\b(fld|fsd|c\.fld|c\.fsd|c\.fldsp|c\.fsdsp|"
        r"fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|"
        r"fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|"
        r"fsgnj\w*\.d|fmin\.d|fmax\.d|feq\.d|flt\.d|fle\.d|fclass\.d|"
        r"fcvt\.d\.|fcvt\.\w+\.d|fmv\.x\.d|fmv\.d\.x)\b"
    )
    return sum(1 for line in out.splitlines() if pat.search(line))


def main() -> int:
    log_path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("/tmp/w15_py_src/build_v55/sim_v55_py_bench.log")
    elf_path = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else pathlib.Path("/tmp/w15_py_src/build_v55/fw_v55_py_bench.elf")
    mp_repo = pathlib.Path(sys.argv[3]) if len(sys.argv) > 3 else pathlib.Path("/tmp/w15_py_src/micropython")
    out_json = pathlib.Path(sys.argv[4]) if len(sys.argv) > 4 else (SCRIPT_DIR / "v55_micropython_results.json")

    log_txt = log_path.read_text(encoding="utf-8")
    secs = parse_elf_sections(elf_path)
    fp64_count = count_fp64_insns(elf_path)
    assert fp64_count == 0, f"ISA audit failed: {fp64_count} FP64 insns found!"

    mp_sha_full = subprocess.check_output(["git", "-C", str(mp_repo), "rev-parse", "HEAD"], text=True).strip()
    mp_sha_short = subprocess.check_output(["git", "-C", str(mp_repo), "rev-parse", "--short=10", "HEAD"], text=True).strip()
    mp_subj = subprocess.check_output(["git", "-C", str(mp_repo), "log", "-1", "--format=%s"], text=True).strip()
    mp_ver = "unknown"
    m_ver = re.search(r"MicroPython version:\s*(\S+)", log_txt)
    if m_ver:
        mp_ver = m_ver.group(1)

    rtl_base_sha = subprocess.check_output(["git", "-C", str(REPO_ROOT), "rev-parse", "feat/w15-v5.5-mmu-sram-xip"], text=True).strip()
    gcc_ver = subprocess.check_output(["riscv64-elf-gcc", "--version"], text=True).splitlines()[0].strip()
    verilator_ver = subprocess.check_output(["verilator", "--version"], text=True).splitlines()[0].strip()

    cm_bytes = (SCRIPT_DIR / "coremark.py").read_bytes()
    dh_bytes = (SCRIPT_DIR / "dhrystone.py").read_bytes()
    cm_sha256 = hashlib.sha256(cm_bytes).hexdigest()
    dh_sha256 = hashlib.sha256(dh_bytes).hexdigest()

    rows = []
    for line in log_txt.splitlines():
        if not line.startswith("[V55_PY_ROW]"):
            continue
        kv = {}
        for tok in line.split()[1:]:
            if "=" in tok:
                k, v = tok.split("=", 1)
                kv[k] = v

        bench = kv["bench"]
        n_iters = int(kv["n_iters"])
        exec_cyc = int(kv["exec_cyc"])
        exec_instret = int(kv["exec_instret"])
        compile_cyc = int(kv["compile_cyc"])
        compile_instret = int(kv["compile_instret"])
        setup_cyc = int(kv["setup_cyc"])

        if bench == "coremark":
            score_per_mhz = (n_iters * 1e6) / exec_cyc if exec_cyc else 0.0
            score_unit = "CoreMark/MHz"
        else:
            score_per_mhz = (n_iters * 1e6) / (1757.0 * exec_cyc) if exec_cyc else 0.0
            score_unit = "DMIPS/MHz"

        l0_h, l0_m = int(kv["l0_h"]), int(kv["l0_m"])
        l1d_h, l1d_m = int(kv["l1d_h"]), int(kv["l1d_m"])
        l1i_h, l1i_m = int(kv["l1i_h"]), int(kv["l1i_m"])
        l2_h, l2_m = int(kv["l2_h"]), int(kv["l2_m"])
        xip_h, xip_m = int(kv["xip_h"]), int(kv["xip_m"])
        bpu_p, bpu_mp = int(kv["bpu_p"]), int(kv["bpu_mp"])
        tlb_h, tlb_m, tlb_w = int(kv["tlb_h"]), int(kv["tlb_m"]), int(kv["tlb_w"])

        rows.append({
            "mode": kv["mode"],
            "bench": bench,
            "engine": kv["engine"],
            "n_iters": n_iters,
            "sig": kv["sig"],
            "exp": kv["exp"],
            "status": kv["status"],
            "compile_cyc": compile_cyc,
            "compile_instret": compile_instret,
            "compile_ipc": round(compile_instret / compile_cyc, 4) if compile_cyc else 0.0,
            "setup_cyc": setup_cyc,
            "exec_cyc": exec_cyc,
            "exec_instret": exec_instret,
            "ipc": round(exec_instret / exec_cyc, 4) if exec_cyc else 0.0,
            "score_per_mhz": round(score_per_mhz, 6),
            "score_unit": score_unit,
            "cycles_per_iter": round(exec_cyc / n_iters, 2) if n_iters else 0.0,
            "pmu": {
                "l0_hits": l0_h, "l0_misses": l0_m, "l0_hit_pct": pct(l0_h, l0_m),
                "l1d_hits": l1d_h, "l1d_misses": l1d_m, "l1d_hit_pct": pct(l1d_h, l1d_m),
                "l1i_hits": l1i_h, "l1i_misses": l1i_m, "l1i_hit_pct": pct(l1i_h, l1i_m),
                "l2_hits": l2_h, "l2_misses": l2_m, "l2_hit_pct": pct(l2_h, l2_m),
                "l2_wb_evicts": int(kv["l2_wb"]),
                "ddr_rd_bursts": int(kv["ddr_rd"]),
                "ddr_wr_bursts": int(kv["ddr_wr"]),
                "xip_hits": xip_h, "xip_misses": xip_m, "xip_hit_pct": pct(xip_h, xip_m),
                "xip_pref_issued": int(kv["xip_pi"]),
                "xip_pref_hits": int(kv["xip_ph"]),
                "bpu_preds": bpu_p, "bpu_mispreds": bpu_mp,
                "bpu_acc_pct": round((100.0 * (bpu_p - bpu_mp)) / bpu_p, 4) if bpu_p > 0 else None,
                "tlb_hits": tlb_h, "tlb_misses": tlb_m, "tlb_walks": tlb_w,
                "tlb_hit_pct": pct(tlb_h, tlb_m),
            },
            "gc_heap": {
                "configured_bytes": int(kv["gc_cfg"]),
                "after_compile_gc_bytes": int(kv["gc_compile"]),
                "gc_mem_alloc_after_exec_bytes": int(kv["gc_alloc"]),
                "gc_info_used_after_exec_bytes": int(kv["gc_exec"]),
                "live_post_gc_bytes": int(kv["gc_live"]),
                "all_time_peak_bytes": int(kv["gc_peak"]),
            },
        })

    assert len(rows) == 4, f"Expected 4 benchmark rows, got {len(rows)}"
    assert all(r["status"] == "PASS" for r in rows), "Not all rows PASSED!"

    text_b = secs.get(".text", 0)
    rodata_b = secs.get(".rodata", 0)
    data_b = secs.get(".data", 0)
    bss_b = secs.get(".bss", 0)
    gc_heap_cfg = rows[0]["gc_heap"]["configured_bytes"]
    static_ram_excl_gc = data_b + bss_b - gc_heap_cfg
    py_sources_bytes = len(cm_bytes) + len(dh_bytes) + 2

    max_live_post_gc = max(r["gc_heap"]["live_post_gc_bytes"] for r in rows)
    max_exec_alloc = max(r["gc_heap"]["gc_mem_alloc_after_exec_bytes"] for r in rows)
    max_all_time_peak = max(r["gc_heap"]["all_time_peak_bytes"] for r in rows)

    doc = {
        "schema": "w15_v55_micropython_bench_v1",
        "rtl_frozen_commit": rtl_base_sha,
        "rtl_frozen_short": rtl_base_sha[:8],
        "rtl_edits": 0,
        "soc_config": {
            "top_module": "tang_console_138k_soc_top",
            "bsram_uoc_en": 1,
            "bsram_uoc_entries": 1024,
            "bsram_uoc_kib": 24,
            "opt1_to_opt5": 1,
            "mmu_en": 1,
            "pmp_en": 1,
            "l1d_cache_en": 1,
            "l2_lat_cycles": 5,
            "sim_ddr_latency": 1,
            "ddr_sim_words": 524288,
            "ddr_sim_mib": 4,
            "use_onchip_main_sram": 0,
            "uart_baud_div": 16,
        },
        "toolchain": {
            "gcc": gcc_ver,
            "cflags": "-O3 -march=rv64imac_zba_zbb_zbc_zbs_zicond_zicsr_zifencei -mabi=lp64 -mcmodel=medany -mno-relax -ffreestanding -fno-builtin -DNDEBUG",
            "isa_fp64_instructions_verified": fp64_count,
            "verilator": verilator_ver,
        },
        "micropython": {
            "repo": "https://github.com/micropython/micropython.git",
            "port": "ports/embed (unmodified upstream C source pack)",
            "version": mp_ver,
            "git_sha": mp_sha_full,
            "git_short": mp_sha_short,
            "git_subject": mp_subj,
            "config": {
                "rom_level": "MICROPY_CONFIG_ROM_LEVEL_CORE_FEATURES",
                "float_impl": "MICROPY_FLOAT_IMPL_NONE",
                "longint_impl": "MICROPY_LONGINT_IMPL_MPZ",
                "computed_goto": 1,
                "load_attr_fast_path": 1,
                "map_lookup_cache": 1,
                "enable_compiler": 1,
                "enable_gc": 1,
                "mem_stats": 1,
                "gc_heap_bytes": gc_heap_cfg,
                "gc_heap_kib": round(gc_heap_cfg / 1024.0, 2),
            },
        },
        "payloads": {
            "coremark_py": {
                "path": "verify/py_bench/coremark.py",
                "bytes": len(cm_bytes),
                "sha256": cm_sha256,
                "host_python3_golden": "0xE9F5E7141FD78E3A",
                "params": "seed1=0, seed2=0, seed3=0x66, TOTAL_DATA_SIZE=2000 (blksize=666), iterations=1",
            },
            "dhrystone_py": {
                "path": "verify/py_bench/dhrystone.py",
                "bytes": len(dh_bytes),
                "sha256": dh_sha256,
                "host_python3_golden": "0x6B705F33111484FF",
                "params": "NUMBER_OF_RUNS=200, all 22 architectural integrity checks + FNV-1a 64-bit hash",
            },
        },
        "footprint": {
            "text_bytes": text_b,
            "text_kib": round(text_b / 1024.0, 2),
            "rodata_total_bytes": rodata_b,
            "rodata_total_kib": round(rodata_b / 1024.0, 2),
            "rodata_py_sources_bytes": py_sources_bytes,
            "rodata_vm_only_bytes": rodata_b - py_sources_bytes,
            "rodata_vm_only_kib": round((rodata_b - py_sources_bytes) / 1024.0, 2),
            "xip_flash_total_bytes": text_b + rodata_b + data_b,
            "xip_flash_total_kib": round((text_b + rodata_b + data_b) / 1024.0, 2),
            "data_bytes": data_b,
            "bss_total_bytes": bss_b,
            "bss_gc_heap_bytes": gc_heap_cfg,
            "static_ram_excl_gc_bytes": static_ram_excl_gc,
            "static_ram_excl_gc_kib": round(static_ram_excl_gc / 1024.0, 2),
            "max_gc_live_post_gc_bytes": max_live_post_gc,
            "max_gc_mem_alloc_after_exec_bytes": max_exec_alloc,
            "max_gc_all_time_peak_bytes": max_all_time_peak,
            "sram_fit_analysis": {
                "runtime_live_plus_static_bytes": static_ram_excl_gc + max_live_post_gc,
                "runtime_exec_plus_static_bytes": static_ram_excl_gc + max_exec_alloc,
                "compile_peak_plus_static_bytes": static_ram_excl_gc + max_all_time_peak,
                "fits_64kib_onchip_sram_with_precompiled_mpy_or_gc": (static_ram_excl_gc + max_exec_alloc) < 65536,
                "fits_64kib_onchip_sram_including_source_compiler_peak": (static_ram_excl_gc + max_all_time_peak) < 65536,
                "fits_256kib_onchip_sram_full_source_compiler_and_vm": (static_ram_excl_gc + max_all_time_peak) < 262144,
            },
        },
        "benchmarks": rows,
        "summary": {
            "total_rows": len(rows),
            "pass": sum(1 for r in rows if r["status"] == "PASS"),
            "fail": sum(1 for r in rows if r["status"] != "PASS"),
        },
    }

    out_json.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    print(f"[JSON OK] Wrote {out_json} ({len(rows)}/4 PASS, fp64_insns={fp64_count})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
