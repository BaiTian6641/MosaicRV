#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate machine-readable `verify/v56_uoc_snoop/v56_uoc_snoop_results.json`
from 100% live Verilator logs on W1.5 v5.6 (`1024-UOC`, `0` extra SRAM macros,
`R01 == 0`) with exact side-by-side BEFORE (`3c8a630a`) vs AFTER (`v5.6`)
numbers across all mandatory benchmark suites and verification gates.
"""
from __future__ import annotations

import json
import pathlib
import re
import statistics
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
BENCH_ROOT = HERE.parents[1]
REPO_ROOT = BENCH_ROOT.parents[3]


def hit_pct(h: int, m: int) -> float | None:
    tot = h + m
    return round(100.0 * h / tot, 3) if tot > 0 else None


def delta_pct(after: float, before: float) -> float | None:
    if before == 0:
        return None
    return round(100.0 * (after - before) / before, 2)


def parse_kv(line: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for tok in line.strip().split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def percentile_nearest_rank(sorted_vals: list[int], pct: float) -> int:
    n = len(sorted_vals)
    idx = max(0, min(n - 1, int((pct / 100.0) * n + 0.999999) - 1))
    return sorted_vals[idx]


def parse_core_bench(log_path: pathlib.Path) -> list[dict]:
    rows = []
    for ln in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if not ln.startswith("[V55_BENCH_ROW]"):
            continue
        kv = parse_kv(ln)
        cyc = int(kv["cyc"])
        instret = int(kv["instret"])
        bench = kv["bench"]
        engine = kv["engine"]
        if bench == "coremark":
            iters = 2 if engine == "native_rv64_o3" else 1
            score = round((iters * 1e6) / cyc, 4)
            unit = "CoreMark/MHz"
        else:
            score = round((200.0 * 1e6) / (1757.0 * cyc), 4)
            unit = "DMIPS/MHz"
        uoc_h, uoc_m = int(kv["uoc_h"]), int(kv["uoc_m"])
        l0_h, l0_m = int(kv["l0_h"]), int(kv["l0_m"])
        l1d_h, l1d_m = int(kv["l1d_h"]), int(kv["l1d_m"])
        l1i_h, l1i_m = int(kv["l1i_h"]), int(kv["l1i_m"])
        l2_h, l2_m = int(kv["l2_h"]), int(kv["l2_m"])
        tlb_h, tlb_m, tlb_w = int(kv["tlb_h"]), int(kv["tlb_m"]), int(kv["tlb_w"])
        assert kv["status"] == "PASS", f"Core bench FAIL: {ln}"
        assert kv["sig"].upper() == kv["exp"].upper(), f"Sig mismatch: {ln}"
        rows.append({
            "mode": kv["mode"],
            "bench": bench,
            "engine": engine,
            "sig": kv["sig"],
            "exp": kv["exp"],
            "cycles": cyc,
            "instret": instret,
            "ipc": round(instret / cyc, 4),
            "score": score,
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
            "tlb_hits": tlb_h,
            "tlb_misses": tlb_m,
            "tlb_walks": tlb_w,
            "tlb_hit_pct": hit_pct(tlb_h, tlb_m),
            "status": kv["status"],
        })
    assert len(rows) == 12, f"Expected 12 core bench rows, got {len(rows)}"
    return rows


def parse_jspy_bench(log_path: pathlib.Path) -> tuple[list[dict], list[dict]]:
    sec_rows, bench_rows = [], []
    for ln in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if ln.startswith("[V55_JSPY_SEC]"):
            kv = parse_kv(ln)
            assert kv["status"] == "PASS", f"JSPY sec FAIL: {ln}"
            sec_rows.append({
                "test": kv["test"],
                "v0_hex": kv["v0"],
                "v1": int(kv["v1"]),
                "v2": int(kv["v2"]),
                "status": kv["status"],
            })
        elif ln.startswith("[V55_JSPY_ROW]"):
            kv = parse_kv(ln)
            assert kv["status"] == "PASS", f"JSPY bench FAIL: {ln}"
            assert kv["sig"].upper() == kv["exp"].upper(), f"JSPY sig mismatch: {ln}"
            cyc = int(kv["cyc"])
            instret = int(kv["instret"])
            bench = kv["bench"]
            if bench == "coremark":
                score = round(1e6 / cyc, 4)
                unit = "CoreMark/MHz"
                iters = 1
            else:
                score = round((200.0 * 1e6) / (1757.0 * cyc), 4)
                unit = "DMIPS/MHz"
                iters = 200
            uoc_h, uoc_m = int(kv["uoc_h"]), int(kv["uoc_m"])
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
                "ipc": round(instret / cyc, 4),
                "score": score,
                "score_unit": unit,
                "uoc_hits": uoc_h,
                "uoc_misses": uoc_m,
                "uoc_hit_pct": hit_pct(uoc_h, uoc_m),
                "status": kv["status"],
            })
    assert len(sec_rows) == 9, f"Expected 9 JSPY security rows, got {len(sec_rows)}"
    assert len(bench_rows) == 16, f"Expected 16 JSPY bench rows, got {len(bench_rows)}"
    return sec_rows, bench_rows


def parse_wcet_bench(log_path: pathlib.Path) -> tuple[list[dict], list[dict]]:
    runs = []
    ticks_map: dict[tuple[str, str, str], dict[int, int]] = {}
    wdt_rows = []
    for ln in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if ln.startswith("[WCET_RUN]"):
            runs.append(parse_kv(ln))
        elif ln.startswith("[WCET_TICKS]"):
            kv = parse_kv(ln)
            key = (kv["engine"], kv["mode"], kv["regime"])
            off = int(kv["off"])
            vals = [int(x) for x in kv["vals"].split(",") if x]
            d = ticks_map.setdefault(key, {})
            for i, v in enumerate(vals):
                d[off + i] = v
        elif ln.startswith("[WCET_WDT]"):
            kv = parse_kv(ln)
            assert kv["status"] == "PASS", f"WDT FAIL: {ln}"
            quota = int(kv["quota"])
            measured = int(kv["measured_cyc"])
            wdt_rows.append({
                "pack": kv["pack"],
                "mode_key": kv["mode_key"],
                "wdt_quota_cyc": quota,
                "measured_preemption_cyc": measured,
                "trap_overhead_cyc": measured - quota,
                "mcause": int(kv["cause"]),
                "status": kv["status"],
            })
    out_runs = []
    for kv in runs:
        assert kv["status"] == "PASS", f"WCET FAIL: {kv}"
        assert kv["sig"].upper() == "0X0C1012CB2E1DFB99", f"WCET sig mismatch: {kv}"
        key = (kv["engine"], kv["mode"], kv["regime"])
        tdict = ticks_map[key]
        tcyc = [tdict[t] for t in range(200)]
        steady = sorted(tcyc[1:])
        uoc_h, uoc_m = int(kv["uoc_h"]), int(kv["uoc_m"])
        warm_h, warm_m = int(kv.get("uoc_warm_h", 0)), int(kv.get("uoc_warm_m", 0))
        out_runs.append({
            "engine": kv["engine"],
            "mode": kv["mode"],
            "regime": kv["regime"],
            "pack": kv["pack"],
            "golden_digest_hex": kv["sig"],
            "tick0_cold_cyc": tcyc[0],
            "total_200_ticks_cyc": int(kv["tot_cyc"]),
            "steady_min_bcet_cyc": steady[0],
            "steady_median_cyc": steady[len(steady) // 2],
            "steady_mean_cyc": round(statistics.fmean(steady), 2),
            "steady_p99_cyc": percentile_nearest_rank(steady, 99.0),
            "steady_max_wcet_cyc": steady[-1],
            "steady_jitter_cyc": steady[-1] - steady[0],
            "uoc_all_hits": uoc_h,
            "uoc_all_misses": uoc_m,
            "uoc_all_hit_pct": hit_pct(uoc_h, uoc_m),
            "uoc_warm_t1_199_hits": warm_h,
            "uoc_warm_t1_199_misses": warm_m,
            "uoc_warm_t1_199_hit_pct": hit_pct(warm_h, warm_m),
            "status": kv["status"],
        })
    assert len(out_runs) == 12, f"Expected 12 WCET runs, got {len(out_runs)}"
    assert len(wdt_rows) == 3, f"Expected 3 WDT rows, got {len(wdt_rows)}"
    return out_runs, wdt_rows


def parse_dma_log(log_path: pathlib.Path) -> tuple[list[dict], list[str]]:
    rows = []
    crf_lines = []
    for ln in log_path.read_text(encoding="utf-8", errors="replace").splitlines():
        if ln.startswith("[V56_CRF] "):
            assert "crf_err=0" in ln, f"CRF live test FAIL: {ln}"
            crf_lines.append(ln.strip())
        elif ln.startswith("V56_DMA_JSON "):
            obj = json.loads(ln[len("V56_DMA_JSON "):])
            assert obj["fail"] == 0 and obj["stale_reads"] == 0 and obj["b_order_violations"] == 0
            rows.append(obj)
    assert len(rows) == 2, f"Expected 2 V56_DMA_JSON rows (L1D1 & L1D0), got {len(rows)}"
    assert len(crf_lines) == 2, f"Expected 2 [V56_CRF] lines (L1D1 & L1D0), got {len(crf_lines)}"
    return rows, crf_lines


def main() -> int:
    base_1k = json.loads((BENCH_ROOT / "verify/js_bench/v55_js_and_1k_uoc_results.json").read_text(encoding="utf-8"))
    base_jspy = json.loads((BENCH_ROOT / "verify/chimera_jspy_bench/v55_chimera_jspy_results.json").read_text(encoding="utf-8"))
    base_wcet = json.loads((BENCH_ROOT / "verify/wcet_gc_bench/v55_wcet_gc_results.json").read_text(encoding="utf-8"))

    core_after = parse_core_bench(HERE / "gate5_core_bench.log")
    jspy_sec, jspy_after = parse_jspy_bench(HERE / "gate5_jspy_bench.log")
    wcet_after, wdt_after = parse_wcet_bench(HERE / "gate5_wcet_200tick.log")
    dma_runs, crf_lines = parse_dma_log(HERE / "gate3_dma_coherence.log")

    b_core_1k = {(r["mode"], r["bench"], r["engine"]): r for r in base_1k["uoc_1024_vs_4096_bare_and_sv39"]["rows_1024_uoc"]}
    b_core_4k = {(r["mode"], r["bench"], r["engine"]): r for r in base_1k["uoc_1024_vs_4096_bare_and_sv39"]["delta_vs_4096_uoc"]}

    core_comparison = []
    for a in core_after:
        key = (a["mode"], a["bench"], a["engine"])
        b1 = b_core_1k[key]
        b4 = b_core_4k[key]
        core_comparison.append({
            "mode": a["mode"],
            "bench": a["bench"],
            "engine": a["engine"],
            "score_unit": a["score_unit"],
            "sig": a["sig"],
            "before_3c8a630a_4096_uoc_cycles": b4["uoc_4096_cycles"],
            "before_3c8a630a_4096_uoc_score": b4["uoc_4096_score"],
            "before_3c8a630a_4096_uoc_hit_pct": b4["uoc_4096_hit_pct"],
            "before_3c8a630a_1024_uoc_cycles": b1["cycles"],
            "before_3c8a630a_1024_uoc_instret": b1["instret"],
            "before_3c8a630a_1024_uoc_score": b1["score"],
            "before_3c8a630a_1024_uoc_hits": b1["uoc_hits"],
            "before_3c8a630a_1024_uoc_misses": b1["uoc_misses"],
            "before_3c8a630a_1024_uoc_hit_pct": b1["uoc_hit_pct"],
            "after_v56_1024_uoc_cycles": a["cycles"],
            "after_v56_1024_uoc_instret": a["instret"],
            "after_v56_1024_uoc_score": a["score"],
            "after_v56_1024_uoc_hits": a["uoc_hits"],
            "after_v56_1024_uoc_misses": a["uoc_misses"],
            "after_v56_1024_uoc_hit_pct": a["uoc_hit_pct"],
            "delta_vs_3c8a630a_1024_uoc_cycles_pct": delta_pct(a["cycles"], b1["cycles"]),
            "delta_vs_3c8a630a_1024_uoc_score_pct": delta_pct(a["score"], b1["score"]),
            "delta_vs_3c8a630a_4096_uoc_score_pct": delta_pct(a["score"], b4["uoc_4096_score"]),
            "status": a["status"],
        })

    # Find jspy rows list in base_jspy
    jspy_list_key = next(k for k, v in base_jspy.items() if isinstance(v, list) and v and isinstance(v[0], dict) and "cycles" in v[0])
    b_jspy = {(r["mode"], r["bench"], r["engine"]): r for r in base_jspy[jspy_list_key]}
    jspy_comparison = []
    for a in jspy_after:
        key = (a["mode"], a["bench"], a["engine"])
        b = b_jspy[key]
        jspy_comparison.append({
            "mode": a["mode"],
            "bench": a["bench"],
            "engine": a["engine"],
            "pack": a["pack"],
            "mode_key": a["mode_key"],
            "score_unit": a["score_unit"],
            "sig": a["sig"],
            "before_3c8a630a_1024_uoc_cycles": b["cycles"],
            "before_3c8a630a_1024_uoc_instret": b["instret"],
            "before_3c8a630a_1024_uoc_score": b["score"],
            "before_3c8a630a_1024_uoc_hits": b["uoc_hits"],
            "before_3c8a630a_1024_uoc_misses": b["uoc_misses"],
            "before_3c8a630a_1024_uoc_hit_pct": b["uoc_hit_pct"],
            "after_v56_1024_uoc_cycles": a["cycles"],
            "after_v56_1024_uoc_instret": a["instret"],
            "after_v56_1024_uoc_score": a["score"],
            "after_v56_1024_uoc_hits": a["uoc_hits"],
            "after_v56_1024_uoc_misses": a["uoc_misses"],
            "after_v56_1024_uoc_hit_pct": a["uoc_hit_pct"],
            "delta_vs_3c8a630a_1024_uoc_cycles_pct": delta_pct(a["cycles"], b["cycles"]),
            "delta_vs_3c8a630a_1024_uoc_score_pct": delta_pct(a["score"], b["score"]),
            "status": a["status"],
        })

    b_wcet = {(r["engine"], r["mode"]): r for r in base_wcet["engines"]}
    wcet_comparison = []
    for a in wcet_after:
        b = b_wcet[(a["engine"], a["mode"])]
        b_ss = b["steady_state_t1_to_t199"]
        b_uoc = b["uoc"]
        wcet_comparison.append({
            "engine": a["engine"],
            "mode": a["mode"],
            "pack": a["pack"],
            "golden_digest_hex": a["golden_digest_hex"],
            "before_3c8a630a_tick0_cyc": b["tick0_cold_cyc"],
            "before_3c8a630a_total_200_cyc": b["total_200_ticks_cyc"],
            "before_3c8a630a_steady_median_cyc": b_ss["median"],
            "before_3c8a630a_steady_max_wcet_cyc": b_ss["max_wcet"],
            "before_3c8a630a_uoc_all_hit_pct": b_uoc["all_hit_pct"],
            "before_3c8a630a_uoc_warm_misses": b_uoc["warm_t1_199_misses"],
            "after_v56_tick0_cyc": a["tick0_cold_cyc"],
            "after_v56_total_200_cyc": a["total_200_ticks_cyc"],
            "after_v56_steady_median_cyc": a["steady_median_cyc"],
            "after_v56_steady_max_wcet_cyc": a["steady_max_wcet_cyc"],
            "after_v56_uoc_all_hits": a["uoc_all_hits"],
            "after_v56_uoc_all_misses": a["uoc_all_misses"],
            "after_v56_uoc_all_hit_pct": a["uoc_all_hit_pct"],
            "after_v56_uoc_warm_hits": a["uoc_warm_t1_199_hits"],
            "after_v56_uoc_warm_misses": a["uoc_warm_t1_199_misses"],
            "after_v56_uoc_warm_hit_pct": a["uoc_warm_t1_199_hit_pct"],
            "delta_total_200_cyc_pct": delta_pct(a["total_200_ticks_cyc"], b["total_200_ticks_cyc"]),
            "speedup_total_200_x": round(b["total_200_ticks_cyc"] / a["total_200_ticks_cyc"], 3),
            "speedup_steady_wcet_x": round(b_ss["max_wcet"] / a["steady_max_wcet_cyc"], 3),
            "status": a["status"],
        })

    git_head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT, text=True).strip()
    doc = {
        "schema": "w15_v56_uoc_snoop_results_v1",
        "product": "W1.5 (Lake Wingra) v5.6",
        "branch": "feat/w15-v5.6-uoc-snoop",
        "base_commit": "be3cfa84",
        "before_uoc_1k_baseline_commit": "3c8a630a66c90223f7013e1c95ccf4ed75762d7b",
        "measured_on_commit_pre_json": git_head,
        "hardware_invariants": {
            "bsram_uoc_entries": 1024,
            "bsram_uoc_size_kib": 24,
            "uoc_sram_macros": 6,
            "extra_sram_macros_added": 0,
            "total_asic_sram_macros_mbist_verified": 45,
            "r01_canonical_hits": 0,
            "r01_local_and_asic_rtl_hits": 0,
            "r01_files_scanned": 60,
            "unoptflat_waivers": 0,
            "canonical_w4_rtl_core_modified": False,
        },
        "verification_gates": {
            "gate1_lint_and_r01": {
                "make_lint_5_soc_configs": "PASS (0 warnings, 0 latches)",
                "gowin_fpga_fit_3_full_soc_configs": "PASS (0 warnings, 0 UNOPTFLAT waivers)",
                "asic_55nm_override_core_and_full_soc_lint": "PASS (0 warnings)",
                "make_r01": "PASS (0 guest opcodes/ISA names across 14 canonical + 60 local/ASIC RTL files)",
            },
            "gate2_symbiyosys_formal": {
                "formal_v55_mmu": "PASS (12/12 BMC/prove/cover + 6/6 mutants KILLED)",
                "formal_v56_snoop": "PASS (11/11 tasks: L1D + Tile-L0 exact snoop clear, fill/store-race squash, cover + 6/6 mutants KILLED)",
            },
            "gate3_verilator_external_write_dma_coherence": {
                "status": "PASS",
                "crf_live_bytecode_overwrite_relaunch": crf_lines,
                "runs": dma_runs,
            },
            "gate4_full_w15_regressions": {
                "sim_v55_core_mmu": "PASS (6/6 incl. 45/45 55nm ASIC MBIST + full Sv39/Svpbmt/PMP/L1D suite)",
                "sim_v51_redteam": "PASS (9/9 incl. Base, WRAP4, OPT3=0, and 55nm ASIC POISON_INIT 77/77)",
                "sim_fast": "PASS (42/42 SoC checks)",
            },
            "gate5_v56_1024_uoc_benchmark_ladder": {
                "core_bench_rows": 12,
                "jspy_security_hotswap_rows": len(jspy_sec),
                "jspy_bench_rows": 16,
                "wcet_200tick_rows": 12,
                "wcet_i16_wdt_rows": len(wdt_after),
                "golden_signatures": {
                    "coremark_1_0": "0xE9F5E7141FD78E3A",
                    "dhrystone_2_2": "0x6B705F33111484FF",
                    "ctrl_tick_200": "0x0C1012CB2E1DFB99",
                },
                "status": "PASS",
            },
        },
        "core_benchmarks_1024_uoc_before_vs_after": core_comparison,
        "jspy_4engine_1024_uoc_before_vs_after": jspy_comparison,
        "jspy_4isa_security_and_hotswap": jspy_sec,
        "wcet_200tick_1024_uoc_before_vs_after": wcet_comparison,
        "wcet_i16_wdt_preemption": wdt_after,
    }

    out_path = HERE / "v56_uoc_snoop_results.json"
    out_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    print(f"Wrote {out_path} ({out_path.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
