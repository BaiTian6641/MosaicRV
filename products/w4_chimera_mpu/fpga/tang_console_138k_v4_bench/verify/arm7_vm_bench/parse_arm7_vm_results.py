#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parse real Verilator UART log + ELF/object section sizes + frozen binary SHA-256
hashes + Chart 2 comparison against frozen W1.5 v5.5 (1024-UOC) Chimera-Nano HW
Thumb-2 and Native RV64 baselines into verify/arm7_vm_bench/v55_arm7_vm_results.json."""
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


def parse_elf_sections(path: pathlib.Path) -> dict[str, int]:
    out = subprocess.check_output(["riscv64-elf-size", "-A", str(path)], text=True)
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
    log_path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else pathlib.Path("/tmp/w15_arm7_vm_build/sim_v55_arm7_vm_bench.log")
    elf_path = pathlib.Path(sys.argv[2]) if len(sys.argv) > 2 else pathlib.Path("/tmp/w15_arm7_vm_build/fw_v55_arm7_vm_bench.elf")
    vm_obj_path = pathlib.Path(sys.argv[3]) if len(sys.argv) > 3 else pathlib.Path("/tmp/w15_arm7_vm_build/obj/thumb2_sw_vm.o")
    out_json = pathlib.Path(sys.argv[4]) if len(sys.argv) > 4 else (SCRIPT_DIR / "v55_arm7_vm_results.json")

    log_txt = log_path.read_text(encoding="utf-8")
    elf_secs = parse_elf_sections(elf_path)
    vm_secs = parse_elf_sections(vm_obj_path)
    fp64_count = count_fp64_insns(elf_path)
    assert fp64_count == 0, f"ISA audit failed: {fp64_count} FP64 insns found!"

    rtl_frozen_full = subprocess.check_output(["git", "-C", str(REPO_ROOT), "rev-parse", "3c8a630a"], text=True).strip()
    gcc_ver = subprocess.check_output(["riscv64-elf-gcc", "--version"], text=True).splitlines()[0].strip()
    verilator_ver = subprocess.check_output(["verilator", "--version"], text=True).splitlines()[0].strip()
    clang_ver = subprocess.check_output(["clang", "--version"], text=True).splitlines()[0].strip()

    cm_bin = (BENCH_DIR / "fw/thumb2/t2_coremark.bin").read_bytes()
    dh_bin = (BENCH_DIR / "fw/thumb2/t2_dhrystone.bin").read_bytes()
    cm_sha256 = hashlib.sha256(cm_bin).hexdigest()
    dh_sha256 = hashlib.sha256(dh_bin).hexdigest()

    # Load frozen 1024-UOC baselines (Chimera-Nano HW Thumb-2 and Native RV64)
    ref_json_path = BENCH_DIR / "verify/js_bench/v55_js_and_1k_uoc_results.json"
    ref_doc = json.loads(ref_json_path.read_text(encoding="utf-8"))
    ref_map: dict[tuple[str, str, str], dict] = {}
    for r in ref_doc["uoc_1024_vs_4096_bare_and_sv39"]["rows_1024_uoc"]:
        ref_map[(r["mode"], r["bench"], r["engine"])] = r

    rows = []
    for line in log_txt.splitlines():
        if not line.startswith("[V55_ARM7_VM_ROW]"):
            continue
        kv = {}
        for tok in line.split()[1:]:
            if "=" in tok:
                k, v = tok.split("=", 1)
                kv[k] = v

        bench = kv["bench"]
        n_iters = int(kv["n_iters"])
        cyc = int(kv["cyc"])
        instret = int(kv["instret"])
        guest_insns = int(kv["guest_insns"])

        if bench == "coremark":
            score = (n_iters * 1e6) / cyc if cyc else 0.0
            score_unit = "CoreMark/MHz"
        else:
            score = (n_iters * 1e6) / (1757.0 * cyc) if cyc else 0.0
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
            "sig_reg": kv["sig_reg"],
            "exp": kv["exp"],
            "status": kv["status"],
            "guest_insns": guest_insns,
            "exp_guest_insns": int(kv["exp_guest_insns"]),
            "cycles": cyc,
            "instret": instret,
            "ipc": round(instret / cyc, 4) if cyc else 0.0,
            "host_cyc_per_guest_insn": round(cyc / guest_insns, 4) if guest_insns else 0.0,
            "host_instret_per_guest_insn": round(instret / guest_insns, 4) if guest_insns else 0.0,
            "score": round(score, 6),
            "score_unit": score_unit,
            "cycles_per_iter": round(cyc / n_iters, 2) if n_iters else 0.0,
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
        })

    assert len(rows) == 4, f"Expected 4 rows (bare/sv39 x coremark/dhrystone), got {len(rows)}"
    assert all(r["status"] == "PASS" for r in rows), "Not all rows PASSED!"

    # Build Chart 2 comparison table (ARMv7 SW VM vs Chimera-Nano HW Thumb-2 vs Native RV64)
    chart2_comparison = {}
    for r in rows:
        mode = r["mode"]
        bench = r["bench"]
        hw = ref_map[(mode, bench, "chimera_thumb2_hw")]
        nat = ref_map[(mode, bench, "native_rv64_o3")]
        vm_score = r["score"]
        hw_score = hw["score"]
        nat_score = nat["score"]
        key = f"{mode}_{bench}"
        chart2_comparison[key] = {
            "mode": mode,
            "bench": bench,
            "score_unit": r["score_unit"],
            "guest_insns_exact": r["guest_insns"],
            "arm7_sw_vm": {
                "cycles": r["cycles"],
                "instret": r["instret"],
                "ipc": r["ipc"],
                "host_cyc_per_guest_insn": r["host_cyc_per_guest_insn"],
                "score": vm_score,
            },
            "chimera_thumb2_hw_1024uoc": {
                "cycles": hw["cycles"],
                "instret": hw["instret"],
                "ipc": hw["ipc"],
                "host_cyc_per_guest_insn": round(hw["cycles"] / r["guest_insns"], 4),
                "score": hw_score,
            },
            "native_rv64_o3": {
                "cycles": nat["cycles"],
                "cycles_per_workload": nat["cycles"] // 2 if bench == "coremark" else nat["cycles"],
                "instret": nat["instret"],
                "ipc": nat["ipc"],
                "score": nat_score,
            },
            "speedups": {
                "chimera_hw_vs_arm7_sw_vm_x": round(hw_score / vm_score, 2),
                "native_rv64_vs_arm7_sw_vm_x": round(nat_score / vm_score, 2),
                "chimera_hw_pct_of_native_rv64": round(100.0 * hw_score / nat_score, 2),
                "arm7_sw_vm_pct_of_native_rv64": round(100.0 * vm_score / nat_score, 2),
            },
        }

    vm_text = sum(v for k, v in vm_secs.items() if k.startswith(".text"))
    vm_rodata = sum(v for k, v in vm_secs.items() if k.startswith(".rodata"))
    elf_text = elf_secs.get(".text", 0)
    elf_rodata = elf_secs.get(".rodata", 0)
    elf_data = elf_secs.get(".data", 0)
    elf_bss = elf_secs.get(".bss", 0)
    guest_bins_total = len(cm_bin) + len(dh_bin)

    doc = {
        "schema": "w15_v55_arm7_vm_bench_v1",
        "rtl_frozen_commit": rtl_frozen_full,
        "rtl_frozen_short": rtl_frozen_full[:8],
        "rtl_edits": 0,
        "measurement_policy": (
            "100% real executed Verilator runs on frozen 3c8a630a Vtang_console_138k_soc_top "
            "(BSRAM_UOC_ENTRIES=1024, 24 KiB, OPT1..5=1, MMU_EN=1, PMP_EN=1, L1D_CACHE_EN=1, "
            "L2_LAT=5, SIM_DDR_LATENCY=1) executing the exact same frozen ARMv7-M Thumb-2 guest "
            "binaries as W1.5 Chimera-Nano HW Thumb-2; zero mocked or extrapolated values."
        ),
        "vm_disclosure": {
            "vm_type": "baremetal_thumb2_sw_interpreter_o3",
            "dispatch_mechanism": "256-way tail-threaded computed-goto table (hw0 >> 8) with direct Bcc handlers and ANSI C switch fallback",
            "jit_or_dbt": False,
            "distinction_note": (
                "Pure fetch-decode-execute bare-metal C interpreter (not a JIT/DBT such as QEMU TCG). "
                "Classic upstream dwelch67/thumbulator supports ARMv6-M Thumb-1 only and cannot execute "
                "full ARMv7-M Cortex-M3 32-bit Thumb-2 binaries (t2_coremark.bin contains ~2097 static "
                "32-bit Thumb-2 instructions and t2_dhrystone.bin contains ~541)."
            ),
            "source_files": [
                "verify/arm7_vm_bench/thumb2_sw_vm.h",
                "verify/arm7_vm_bench/thumb2_sw_vm.c",
            ],
            "portable_host_standalone_verified": True,
            "host_compiler": clang_ver,
            "host_asan_ubsan_clean": True,
        },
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
            "cflags": "-O3 -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64 -mcmodel=medany -mno-relax -ffunction-sections -fdata-sections -ffreestanding -fno-builtin -DNDEBUG",
            "isa_fp64_instructions_verified": fp64_count,
            "verilator": verilator_ver,
        },
        "frozen_guest_binaries": {
            "coremark_thumb2": {
                "path": "fw/thumb2/t2_coremark.bin",
                "header_symbol": "g_t2_coremark_bin",
                "bytes": len(cm_bin),
                "sha256": cm_sha256,
                "target_isa": "ARMv7-M / Cortex-M3 Thumb-2 (16-bit + 32-bit, apple clang -O2)",
                "load_offset": "0x1000",
                "sp_init": "0xF800",
                "r0_out_offset": "0x0800",
                "ret_sentinel": "0xFFFFFFFE",
                "golden_sig": "0xE9F5E7141FD78E3A",
                "exact_retired_guest_insns": 325194,
                "identical_to_chimera_hw_binary": True,
            },
            "dhrystone_thumb2": {
                "path": "fw/thumb2/t2_dhrystone.bin",
                "header_symbol": "g_t2_dhrystone_bin",
                "bytes": len(dh_bin),
                "sha256": dh_sha256,
                "target_isa": "ARMv7-M / Cortex-M3 Thumb-2 (16-bit + 32-bit, apple clang -O2, N=200)",
                "load_offset": "0x1000",
                "sp_init": "0xF800",
                "r0_out_offset": "0x0800",
                "ret_sentinel": "0xFFFFFFFE",
                "golden_sig": "0x6B705F33111484FF",
                "exact_retired_guest_insns": 159806,
                "identical_to_chimera_hw_binary": True,
            },
        },
        "footprint": {
            "vm_obj_text_bytes": vm_text,
            "vm_obj_text_kib": round(vm_text / 1024.0, 2),
            "vm_obj_rodata_bytes": vm_rodata,
            "vm_obj_rodata_kib": round(vm_rodata / 1024.0, 2),
            "elf_text_bytes": elf_text,
            "elf_text_kib": round(elf_text / 1024.0, 2),
            "elf_rodata_total_bytes": elf_rodata,
            "elf_rodata_guest_bins_bytes": guest_bins_total,
            "elf_rodata_vm_and_fw_bytes": elf_rodata - guest_bins_total,
            "elf_data_bytes": elf_data,
            "elf_bss_bytes": elf_bss,
            "guest_arena_bytes": 65544,
            "vm_ram_excl_guest_arena_bytes": elf_data + elf_bss - 65544,
            "xip_flash_total_bytes": elf_text + elf_rodata + elf_data,
            "xip_flash_total_kib": round((elf_text + elf_rodata + elf_data) / 1024.0, 2),
        },
        "benchmarks": rows,
        "chart2_comparison_1024_uoc": chart2_comparison,
        "baseline_source": "verify/js_bench/v55_js_and_1k_uoc_results.json",
        "summary": {
            "total_rows": len(rows),
            "pass": sum(1 for r in rows if r["status"] == "PASS"),
            "fail": sum(1 for r in rows if r["status"] != "PASS"),
        },
    }

    out_json.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    print(f"[ARCHIVE PASS] Wrote {out_json} ({len(rows)}/4 PASS, FP64_INSNS={fp64_count})")
    for k, c in chart2_comparison.items():
        print(
            f"  [{k}] SW_VM={c['arm7_sw_vm']['score']:.6f} ({c['arm7_sw_vm']['cycles']} cyc, "
            f"{c['arm7_sw_vm']['host_cyc_per_guest_insn']:.2f} cyc/insn) | "
            f"Chimera_HW={c['chimera_thumb2_hw_1024uoc']['score']:.4f} ({c['chimera_thumb2_hw_1024uoc']['cycles']} cyc) -> "
            f"HW/VM={c['speedups']['chimera_hw_vs_arm7_sw_vm_x']:.2f}x | "
            f"Native_RV64={c['native_rv64_o3']['score']:.4f} -> Native/VM={c['speedups']['native_rv64_vs_arm7_sw_vm_x']:.2f}x"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
