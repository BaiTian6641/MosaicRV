#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Assembles and validates the final machine-readable W4 v2.7 Large-App & Nested-JIT benchmark JSON."""
from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[3]
BASE = pathlib.Path("/tmp/w4_largeapp_jit_bench")
OUT_JSON = REPO_ROOT / "results/signoff/w4_v27_largeapp_nested_jit_results.json"


def parse_jit_markers(cold: dict) -> dict:
    """Computes exact phase breakdowns & 32-epoch SMC patch/refill latencies from live markers."""
    markers = {m["va"]: m for m in cold.get("markers", [])}
    m0 = markers["0x880"]  # before codegen
    m1 = markers["0x888"]  # after codegen
    m2 = markers["0x890"]  # after 2 warm calls
    m3 = markers["0x898"]  # after 4 co-resident CL8 data-write calls

    patch_cyc = []
    reexec_cyc = []
    epoch_total_cyc = []
    patch_misses = []
    patch_fills = []
    reexec_misses = []
    reexec_fills = []
    epoch_coh_deltas = []

    for e in range(32):
        va_pre = f"0x{0x900 + e * 8:x}"
        va_post_p = f"0x{0xa00 + e * 8:x}"
        va_post_e = f"0x{0xb00 + e * 8:x}"
        mp = markers[va_pre]
        ma = markers[va_post_p]
        mb = markers[va_post_e]
        patch_cyc.append(ma["cyc"] - mp["cyc"])
        reexec_cyc.append(mb["cyc"] - ma["cyc"])
        epoch_total_cyc.append(mb["cyc"] - mp["cyc"])
        patch_misses.append(ma["miss"] - mp["miss"])
        patch_fills.append(ma["fills"] - mp["fills"])
        reexec_misses.append(mb["miss"] - ma["miss"])
        reexec_fills.append(mb["fills"] - ma["fills"])
        epoch_coh_deltas.append(mb["coh"] - mp["coh"])

    # Warm steady-state single call = (m3 - m2) / 4 (co-resident CL8 phase runs 4 JIT calls + 64 CL8 data writes, 0 coh_inv)
    warm_single_call_avg = (m3["cyc"] - m2["cyc"]) / 4.0
    # Per-patch SMC invalidation + refill overhead = (patch_cyc + reexec_cyc) - warm_single_call_avg
    avg_patch_c = sum(patch_cyc) / 32.0
    avg_reexec_c = sum(reexec_cyc) / 32.0
    avg_epoch_c = sum(epoch_total_cyc) / 32.0
    avg_smc_refill_overhead = (avg_patch_c + avg_reexec_c) - warm_single_call_avg

    first_pre = markers["0x900"]
    last_post = markers[f"0x{0xb00 + 31 * 8:x}"]

    return {
        "setup_cycles": m0["cyc"],
        "codegen_cycles": m1["cyc"] - m0["cyc"],
        "codegen_uoc_misses": m1["miss"] - m0["miss"],
        "codegen_uoc_fills": m1["fills"] - m0["fills"],
        "warm_2calls_cycles": m2["cyc"] - m1["cyc"],
        "warm_2calls_coh_inv": m2["coh"] - m1["coh"],
        "coresident_cl8_4calls_64writes_cycles": m3["cyc"] - m2["cyc"],
        "coresident_cl8_coh_inv": m3["coh"] - m2["coh"],
        "coresident_cl8_uoc_hits": m3["hits"] - m2["hits"],
        "coresident_cl8_uoc_misses": m3["miss"] - m2["miss"],
        "coresident_cl8_uoc_hit_pct": round(
            100.0 * (m3["hits"] - m2["hits"]) / max(1, (m3["hits"] - m2["hits"]) + (m3["miss"] - m2["miss"])), 2
        ),
        "warm_single_call_avg_cycles": round(warm_single_call_avg, 2),
        "smc_32epochs_total_cycles": last_post["cyc"] - m3["cyc"],
        "smc_32epochs_body_cycles": last_post["cyc"] - first_pre["cyc"],
        "smc_32epochs_coh_inv_total": last_post["coh"] - first_pre["coh"],
        "smc_32epochs_coh_inv_per_epoch_min": min(epoch_coh_deltas),
        "smc_32epochs_coh_inv_per_epoch_max": max(epoch_coh_deltas),
        "smc_avg_patch_store_cycles": round(avg_patch_c, 2),
        "smc_avg_reexec_cycles": round(avg_reexec_c, 2),
        "smc_avg_epoch_patch_plus_reexec_cycles": round(avg_epoch_c, 2),
        "smc_avg_invalidation_plus_refill_overhead_cycles": round(avg_smc_refill_overhead, 2),
        "smc_avg_uoc_misses_during_patch": round(sum(patch_misses) / 32.0, 2),
        "smc_avg_uoc_fills_during_patch": round(sum(patch_fills) / 32.0, 2),
        "smc_avg_uoc_misses_during_reexec": round(sum(reexec_misses) / 32.0, 2),
        "smc_avg_uoc_fills_during_reexec": round(sum(reexec_fills) / 32.0, 2),
        "smc_total_uoc_fills_per_epoch_avg": round((sum(patch_fills) + sum(reexec_fills)) / 32.0, 2),
        "epilogue_cycles": cold["cycles"] - last_post["cyc"],
    }


def slim_hw(rec: dict, include_markers: bool = False) -> dict:
    """Extracts clean metrics without giant 100-entry marker arrays unless requested."""
    out = {k: v for k, v in rec.items() if k not in ("cold", "warm")}
    for pk in ("cold", "warm"):
        if pk in rec:
            sub = {k: v for k, v in rec[pk].items() if k != "markers" or include_markers}
            out[pk] = sub
    return out


def pct_native(native_cyc: int, guest_cyc: int) -> float:
    return round(100.0 * native_cyc / guest_cyc, 2)


def main() -> int:
    global BASE, OUT_JSON
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--base", type=pathlib.Path, default=BASE, help="Benchmark input directory")
    ap.add_argument("--out", type=pathlib.Path, default=OUT_JSON, help="Output signoff JSON path")
    args = ap.parse_args()
    BASE = args.base
    OUT_JSON = args.out

    s1_manifest = json.loads((BASE / "suite1_bins/suite1_manifest.json").read_text())
    s2_manifest = json.loads((BASE / "suite2_bins/suite2_manifest.json").read_text())

    s1_S = json.loads((BASE / "suite1_results_h0_S.json").read_text())
    s1_ML = json.loads((BASE / "suite1_results_h0_M_L.json").read_text())
    final_batch = json.loads((BASE / "final_batch_results.json").read_text())

    check_s2 = json.loads((BASE / "check_s1s_s2nc.json").read_text())
    verify_s2 = json.loads((BASE / "verify_s1s_x64jit.json").read_text())
    batch_s2 = json.loads((BASE / "batch_s1s_s2.json").read_text())
    a64_jit_cacheable = json.loads((BASE / "suite2_results_h0_a64_jit.json").read_text())["a64_jit"]

    # Validate all required jobs are present and passed where expected
    req_batch = [
        "h0_s1_x64_M", "h0_s1_x64_L",
        "h1_s1_a64_L", "h1_s1_x64_L",
        "h1_s2_a64_jit_pbmt_nc", "h1_s2_x64_jit_pbmt_nc",
        "h0_s2_rv64_jit", "h0_s2_x64_jit_cacheable_repro",
    ]
    for k in req_batch:
        if k not in final_batch:
            raise RuntimeError(f"Missing {k} in final_batch_results.json!")

    # Suite 1 assembled tiers
    s1_records = {
        "S": {
            "rv64": s1_S["rv64_S"],
            "aarch64": s1_S["a64_S"],
            "x86_64": s1_S["x64_S"],
        },
        "M": {
            "rv64": s1_ML["rv64_M"],
            "aarch64": s1_ML["a64_M"],
            "x86_64": final_batch["h0_s1_x64_M"],
        },
        "L": {
            "rv64": s1_ML["rv64_L"],
            "aarch64": s1_ML["a64_L"],
            "x86_64": final_batch["h0_s1_x64_L"],
        },
    }

    suite1_tiers = {}
    for tier in ("S", "M", "L"):
        m = s1_manifest[tier]
        r_rv = s1_records[tier]["rv64"]
        r_a64 = s1_records[tier]["aarch64"]
        r_x64 = s1_records[tier]["x86_64"]
        gsig = m["golden_sig"]

        assert r_rv["sig"] == gsig and r_rv["sig_warm"] == gsig and r_rv["sig_ok"] is True
        assert r_a64["ok"] is True and r_a64["cold"]["sig"] == gsig and r_a64["warm"]["sig"] == gsig
        assert r_x64["ok"] is True and r_x64["cold"]["sig"] == gsig and r_x64["warm"]["sig"] == gsig
        assert r_a64["cold"]["coh_inv"] == 0 and r_a64["warm"]["coh_inv"] == 0
        assert r_x64["cold"]["coh_inv"] == 0 and r_x64["warm"]["coh_inv"] == 0
        assert r_x64["cold"]["ztso_en"] == 1 and r_x64["warm"]["ztso_en"] == 1

        rv_cold_c = r_rv["cold"]["cycles"]
        rv_warm_c = r_rv["warm"]["cycles"]
        suite1_tiers[tier] = {
            "tier_id": m["tier"],
            "num_stages": {0: 4, 1: 16, 2: 32}[m["tier"]],
            "golden_sig": gsig,
            "all_3_isa_bit_exact": True,
            "rv64_native": {
                "text_bytes": m["rv64"]["text_bytes"],
                "text_pages": m["rv64"]["text_pages"],
                "sha256": m["rv64"]["sha256"],
                "cold": r_rv["cold"],
                "warm": r_rv["warm"],
                "sig_cold": r_rv["sig"],
                "sig_warm": r_rv["sig_warm"],
            },
            "aarch64_hw": {
                "pack": r_a64["pack"],
                "pack_hash": r_a64["pack_hash"],
                "text_bytes": m["aarch64"]["text_bytes"],
                "text_pages": m["aarch64"]["text_pages"],
                "sha256": m["aarch64"]["sha256"],
                "cold": r_a64["cold"],
                "warm": r_a64["warm"],
                "pct_of_native_rv64_cold": pct_native(rv_cold_c, r_a64["cold"]["cycles"]),
                "pct_of_native_rv64_warm": pct_native(rv_warm_c, r_a64["warm"]["cycles"]),
                "slowdown_vs_native_rv64_warm": round(r_a64["warm"]["cycles"] / rv_warm_c, 2),
            },
            "x86_64_hw_ztso": {
                "pack": r_x64["pack"],
                "pack_hash": r_x64["pack_hash"],
                "text_bytes": m["x86_64"]["text_bytes"],
                "text_pages": m["x86_64"]["text_pages"],
                "sha256": m["x86_64"]["sha256"],
                "section_layout_note": (
                    "Standard .text+.rodata+4KiB-aligned RW .data/.bss"
                    if tier == "S"
                    else "Split RX .text.stage_kernel_* placed after 4KiB-aligned RW .data/.bss to bypass W4-V27-X64PACK-P0-2 (16-bit disp32 truncation in Group-1 mem,imm8); zero C source changes"
                ),
                "cold": r_x64["cold"],
                "warm": r_x64["warm"],
                "pct_of_native_rv64_cold": pct_native(rv_cold_c, r_x64["cold"]["cycles"]),
                "pct_of_native_rv64_warm": pct_native(rv_warm_c, r_x64["warm"]["cycles"]),
                "slowdown_vs_native_rv64_warm": round(r_x64["warm"]["cycles"] / rv_warm_c, 2),
            },
        }

    # UOC capacity cliff summary (Tier S -> Tier M -> Tier L)
    uoc_cliff = {
        "native_rv64_warm_cycles_S_to_L_ratio": round(
            suite1_tiers["L"]["rv64_native"]["warm"]["cycles"] / suite1_tiers["S"]["rv64_native"]["warm"]["cycles"], 2
        ),
        "native_rv64_instret_S_to_L_ratio": round(
            suite1_tiers["L"]["rv64_native"]["warm"]["instret"] / suite1_tiers["S"]["rv64_native"]["warm"]["instret"], 2
        ),
        "aarch64_warm_cycles_S_to_L_ratio": round(
            suite1_tiers["L"]["aarch64_hw"]["warm"]["cycles"] / suite1_tiers["S"]["aarch64_hw"]["warm"]["cycles"], 2
        ),
        "aarch64_retired_uops_S_to_L_ratio": round(
            suite1_tiers["L"]["aarch64_hw"]["warm"]["retired_uops"] / suite1_tiers["S"]["aarch64_hw"]["warm"]["retired_uops"], 2
        ),
        "aarch64_uoc_hit_pct_progression": [
            suite1_tiers["S"]["aarch64_hw"]["warm"]["uoc_hit_pct"],
            suite1_tiers["M"]["aarch64_hw"]["warm"]["uoc_hit_pct"],
            suite1_tiers["L"]["aarch64_hw"]["warm"]["uoc_hit_pct"],
        ],
        "aarch64_uoc_misses_warm_progression": [
            suite1_tiers["S"]["aarch64_hw"]["warm"]["uoc_misses"],
            suite1_tiers["M"]["aarch64_hw"]["warm"]["uoc_misses"],
            suite1_tiers["L"]["aarch64_hw"]["warm"]["uoc_misses"],
        ],
        "aarch64_sitlb_evictions_warm_progression": [
            suite1_tiers["S"]["aarch64_hw"]["warm"]["sitlb_evictions"],
            suite1_tiers["M"]["aarch64_hw"]["warm"]["sitlb_evictions"],
            suite1_tiers["L"]["aarch64_hw"]["warm"]["sitlb_evictions"],
        ],
        "aarch64_pct_of_native_warm_progression": [
            suite1_tiers["S"]["aarch64_hw"]["pct_of_native_rv64_warm"],
            suite1_tiers["M"]["aarch64_hw"]["pct_of_native_rv64_warm"],
            suite1_tiers["L"]["aarch64_hw"]["pct_of_native_rv64_warm"],
        ],
        "x86_64_warm_cycles_S_to_L_ratio": round(
            suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["cycles"] / suite1_tiers["S"]["x86_64_hw_ztso"]["warm"]["cycles"], 2
        ),
        "x86_64_retired_uops_S_to_L_ratio": round(
            suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["retired_uops"] / suite1_tiers["S"]["x86_64_hw_ztso"]["warm"]["retired_uops"], 2
        ),
        "x86_64_uoc_hit_pct_progression": [
            suite1_tiers["S"]["x86_64_hw_ztso"]["warm"]["uoc_hit_pct"],
            suite1_tiers["M"]["x86_64_hw_ztso"]["warm"]["uoc_hit_pct"],
            suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["uoc_hit_pct"],
        ],
        "x86_64_uoc_misses_warm_progression": [
            suite1_tiers["S"]["x86_64_hw_ztso"]["warm"]["uoc_misses"],
            suite1_tiers["M"]["x86_64_hw_ztso"]["warm"]["uoc_misses"],
            suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["uoc_misses"],
        ],
        "x86_64_sitlb_evictions_warm_progression": [
            suite1_tiers["S"]["x86_64_hw_ztso"]["warm"]["sitlb_evictions"],
            suite1_tiers["M"]["x86_64_hw_ztso"]["warm"]["sitlb_evictions"],
            suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["sitlb_evictions"],
        ],
        "x86_64_pct_of_native_warm_progression": [
            suite1_tiers["S"]["x86_64_hw_ztso"]["pct_of_native_rv64_warm"],
            suite1_tiers["M"]["x86_64_hw_ztso"]["pct_of_native_rv64_warm"],
            suite1_tiers["L"]["x86_64_hw_ztso"]["pct_of_native_rv64_warm"],
        ],
        "bloom_filter_tier_L_verification": {
            "aarch64_ppn_exact_peak": suite1_tiers["L"]["aarch64_hw"]["warm"]["ppn_exact_peak"],
            "aarch64_ppn_bloom_peak": suite1_tiers["L"]["aarch64_hw"]["warm"]["ppn_bloom_peak"],
            "aarch64_false_bloom_wipes": suite1_tiers["L"]["aarch64_hw"]["warm"]["coh_inv"],
            "x86_64_ppn_exact_peak": suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["ppn_exact_peak"],
            "x86_64_ppn_bloom_peak": suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["ppn_bloom_peak"],
            "x86_64_false_bloom_wipes": suite1_tiers["L"]["x86_64_hw_ztso"]["warm"]["coh_inv"],
        },
    }

    # Suite 2 Nested-JIT assembly
    gs2 = s2_manifest["golden_sig"]
    rv_i = check_s2["s2_rv64_interp"]
    rv_j = final_batch["h0_s2_rv64_jit"]
    a64_i = batch_s2["s2_a64_interp"]
    x64_i = batch_s2["s2_x64_interp"]
    a64_j_nc = check_s2["s2_a64_jit_pbmt_nc"]
    x64_j_nc = verify_s2["s2_x64_jit_pbmt_nc"]
    x64_j_cache = final_batch["h0_s2_x64_jit_cacheable_repro"]

    assert rv_i["sig"] == gs2 and rv_i["sig_ok"] is True
    assert rv_j["sig"] == gs2 and rv_j["sig_ok"] is True
    assert a64_i["ok"] is True and a64_i["cold"]["sig"] == gs2
    assert x64_i["ok"] is True and x64_i["cold"]["sig"] == gs2
    assert a64_j_nc["ok"] is True and a64_j_nc["cold"]["sig"] == gs2 and a64_j_nc["cold"]["coh_inv"] == 32
    assert x64_j_nc["ok"] is True and x64_j_nc["cold"]["sig"] == gs2 and x64_j_nc["cold"]["coh_inv"] == 32
    assert a64_jit_cacheable["cold"]["sig"] == "0x7731915d4454e6c7"
    assert x64_j_cache["cold"]["sig"] == "0x7731915d4454e6c7"

    a64_jit_bd = parse_jit_markers(a64_j_nc["cold"])
    x64_jit_bd = parse_jit_markers(x64_j_nc["cold"])
    assert a64_jit_bd["coresident_cl8_coh_inv"] == 0
    assert x64_jit_bd["coresident_cl8_coh_inv"] == 0
    assert a64_jit_bd["smc_32epochs_coh_inv_total"] == 32
    assert x64_jit_bd["smc_32epochs_coh_inv_total"] == 32

    # Warm per-call comparison: 2 warm + 4 co-resident + 32 epoch = 38 total JIT calls in Mode B vs 38 total interpreter calls in Mode A
    a64_interp_per_call = a64_i["cold"]["cycles"] / 38.0
    x64_interp_per_call = x64_i["cold"]["cycles"] / 38.0
    rv64_interp_per_call = rv_i["cold"]["cycles"] / 38.0
    rv64_jit_warm_per_call = rv_j["ext_words"][2] / 4.0

    suite2 = {
        "golden_sig": gs2,
        "stale_epoch0_oracle_sig": "0x7731915d4454e6c7",
        "all_6_modes_bit_exact_with_svpbmt_nc_jit_page": True,
        "workload_spec": {
            "dataset_elements": 256,
            "warm_calls": 2,
            "coresident_cl8_calls": 4,
            "coresident_cl8_data_writes": 64,
            "coresident_cl8_va_offset": "0x200 (Cacheline 8 on same 4 KiB page 0x3000 as live JIT code in CL 0..1)",
            "live_smc_epochs": 32,
            "total_program_invocations": 38,
            "smc_mutations_per_epoch": [
                "Live immediate multiplier patch",
                "Live immediate addend patch",
                "Live ALU opcode flip (ADD <-> SUB <-> XOR)",
                "Live branch target redirect (Handler A <-> Handler B)",
            ],
        },
        "native_rv64_interp": {
            "sha256": s2_manifest["modes"]["interp"]["rv64"]["sha256"],
            "sig": rv_i["sig"],
            "cycles": rv_i["cold"]["cycles"],
            "instret": rv_i["cold"]["instret"],
            "ipc": rv_i["cold"]["ipc"],
            "avg_cycles_per_call": round(rv64_interp_per_call, 2),
        },
        "native_rv64_jit": {
            "sha256": s2_manifest["modes"]["jit"]["rv64"]["sha256"],
            "sig": rv_j["sig"],
            "cycles": rv_j["cold"]["cycles"],
            "instret": rv_j["cold"]["instret"],
            "ipc": rv_j["cold"]["ipc"],
            "emitted_code_bytes": rv_j["ext_words"][4],
            "breakdown": {
                "codegen_cycles": rv_j["ext_words"][0],
                "warm_2calls_cycles": rv_j["ext_words"][1],
                "coresident_cl8_4calls_cycles": rv_j["ext_words"][2],
                "smc_32epochs_with_fence_i_cycles": rv_j["ext_words"][3],
                "warm_single_call_avg_cycles": round(rv64_jit_warm_per_call, 2),
            },
            "speedup_vs_rv64_interp_total": round(rv_i["cold"]["cycles"] / rv_j["cold"]["cycles"], 2),
            "speedup_vs_rv64_interp_warm_call": round(rv64_interp_per_call / rv64_jit_warm_per_call, 2),
        },
        "aarch64_guest_interp_hw": {
            "sha256": s2_manifest["modes"]["interp"]["aarch64"]["sha256"],
            "text_bytes": s2_manifest["modes"]["interp"]["aarch64"]["text_bytes"],
            "metrics": slim_hw(a64_i)["cold"],
            "avg_cycles_per_call": round(a64_interp_per_call, 2),
            "pct_of_native_rv64_interp": pct_native(rv_i["cold"]["cycles"], a64_i["cold"]["cycles"]),
        },
        "aarch64_nested_jit_hw_svpbmt_nc": {
            "sha256": s2_manifest["modes"]["jit"]["aarch64"]["sha256"],
            "text_bytes": s2_manifest["modes"]["jit"]["aarch64"]["text_bytes"],
            "emitted_aarch64_code_bytes": 124,
            "jit_page_memory_type": "Svpbmt NC (PTE[62:61]=2'b01, MENVCFG.PBMTE=1) on VA 0x3000; full L1I/L1D active elsewhere; full 1024-UOC active on VA 0x3000",
            "metrics": slim_hw(a64_j_nc)["cold"],
            "breakdown": a64_jit_bd,
            "speedup_vs_a64_interp_total": round(a64_i["cold"]["cycles"] / a64_j_nc["cold"]["cycles"], 2),
            "speedup_vs_a64_interp_warm_call": round(a64_interp_per_call / a64_jit_bd["warm_single_call_avg_cycles"], 2),
            "speedup_vs_rv64_interp_total": round(rv_i["cold"]["cycles"] / a64_j_nc["cold"]["cycles"], 2),
            "pct_of_native_rv64_jit_total": pct_native(rv_j["cold"]["cycles"], a64_j_nc["cold"]["cycles"]),
            "pct_of_native_rv64_jit_warm_call": round(100.0 * rv64_jit_warm_per_call / a64_jit_bd["warm_single_call_avg_cycles"], 2),
        },
        "x86_64_guest_interp_hw_ztso": {
            "sha256": s2_manifest["modes"]["interp"]["x86_64"]["sha256"],
            "text_bytes": s2_manifest["modes"]["interp"]["x86_64"]["text_bytes"],
            "metrics": slim_hw(x64_i)["cold"],
            "avg_cycles_per_call": round(x64_interp_per_call, 2),
            "pct_of_native_rv64_interp": pct_native(rv_i["cold"]["cycles"], x64_i["cold"]["cycles"]),
        },
        "x86_64_nested_jit_hw_ztso_svpbmt_nc": {
            "sha256": s2_manifest["modes"]["jit"]["x86_64"]["sha256"],
            "text_bytes": s2_manifest["modes"]["jit"]["x86_64"]["text_bytes"],
            "emitted_x86_64_code_bytes": 115,
            "jit_page_memory_type": "Svpbmt NC (PTE[62:61]=2'b01, MENVCFG.PBMTE=1) on VA 0x3000; full L1I/L1D active elsewhere; full 1024-UOC active on VA 0x3000; Ztso=1",
            "metrics": slim_hw(x64_j_nc)["cold"],
            "breakdown": x64_jit_bd,
            "speedup_vs_x64_interp_total": round(x64_i["cold"]["cycles"] / x64_j_nc["cold"]["cycles"], 2),
            "speedup_vs_x64_interp_warm_call": round(x64_interp_per_call / x64_jit_bd["warm_single_call_avg_cycles"], 2),
            "speedup_vs_rv64_interp_total": round(rv_i["cold"]["cycles"] / x64_j_nc["cold"]["cycles"], 2),
            "pct_of_native_rv64_jit_total": pct_native(rv_j["cold"]["cycles"], x64_j_nc["cold"]["cycles"]),
            "pct_of_native_rv64_jit_warm_call": round(100.0 * rv64_jit_warm_per_call / x64_jit_bd["warm_single_call_avg_cycles"], 2),
        },
        "default_cacheable_pbmt0_bug_repro": {
            "bug_id": "W4-V27-SMC-P0-1",
            "aarch64_jit_cacheable": {
                "sha256": a64_jit_cacheable["sha256"],
                "sig": a64_jit_cacheable["cold"]["sig"],
                "matches_all_stale_epoch0_oracle": a64_jit_cacheable["cold"]["sig"] == "0x7731915d4454e6c7",
                "cycles": a64_jit_cacheable["cold"]["cycles"],
                "coh_inv": a64_jit_cacheable["cold"]["coh_inv"],
                "uoc_hit_pct": a64_jit_cacheable["cold"]["uoc_hit_pct"],
            },
            "x86_64_jit_cacheable_ztso": {
                "sha256": x64_j_cache["sha256"],
                "sig": x64_j_cache["cold"]["sig"],
                "matches_all_stale_epoch0_oracle": x64_j_cache["cold"]["sig"] == "0x7731915d4454e6c7",
                "cycles": x64_j_cache["cold"]["cycles"],
                "coh_inv": x64_j_cache["cold"]["coh_inv"],
                "uoc_hit_pct": x64_j_cache["cold"]["uoc_hit_pct"],
                "ztso_en": x64_j_cache["cold"]["ztso_en"],
            },
        },
    }

    # Sim == ASIC (USE_ICS55_HARD_SRAM=1) Parity section
    def make_parity(label: str, h0: dict, h1: dict, is_two_pass: bool) -> dict:
        c0, c1 = h0["cold"], h1["cold"]
        assert c0["sig"] == c1["sig"], f"{label} cold sig mismatch"
        assert c0["retired_uops"] == c1["retired_uops"], f"{label} cold retired_uops mismatch"
        assert c0["coh_inv"] == c1["coh_inv"], f"{label} cold coh_inv mismatch"
        assert h1["ok"] is True
        entry = {
            "label": label,
            "pack": h0["pack"],
            "sha256": h0["sha256"],
            "sig_h0": c0["sig"],
            "sig_h1": c1["sig"],
            "sig_exact_match": c0["sig"] == c1["sig"],
            "retired_uops_h0": c0["retired_uops"],
            "retired_uops_h1": c1["retired_uops"],
            "retired_uops_delta": c1["retired_uops"] - c0["retired_uops"],
            "coh_inv_h0": c0["coh_inv"],
            "coh_inv_h1": c1["coh_inv"],
            "cold_cycles_h0": c0["cycles"],
            "cold_cycles_h1": c1["cycles"],
            "cold_cycles_delta": c1["cycles"] - c0["cycles"],
            "cold_cycles_delta_pct": round(100.0 * (c1["cycles"] - c0["cycles"]) / c0["cycles"], 4),
            "ppn_exact_bloom_h0": f"{c0['ppn_exact_peak']}/{c0['ppn_bloom_peak']}",
            "ppn_exact_bloom_h1": f"{c1['ppn_exact_peak']}/{c1['ppn_bloom_peak']}",
            "sitlb_evictions_h0": c0["sitlb_evictions"],
            "sitlb_evictions_h1": c1["sitlb_evictions"],
            "ztso_en": c1["ztso_en"],
        }
        if is_two_pass:
            w0, w1 = h0["warm"], h1["warm"]
            assert w0["sig"] == w1["sig"], f"{label} warm sig mismatch"
            assert w0["retired_uops"] == w1["retired_uops"], f"{label} warm retired_uops mismatch"
            assert w0["coh_inv"] == w1["coh_inv"], f"{label} warm coh_inv mismatch"
            entry.update({
                "warm_cycles_h0": w0["cycles"],
                "warm_cycles_h1": w1["cycles"],
                "warm_cycles_delta": w1["cycles"] - w0["cycles"],
                "warm_cycles_delta_pct": round(100.0 * (w1["cycles"] - w0["cycles"]) / w0["cycles"], 4),
            })
        return entry

    sim_vs_asic_parity = {
        "rtl_commit": "4bf5fec2",
        "h0_build": "/tmp/w4_v27_build/obj_p2_final_h0 (USE_ICS55_HARD_SRAM=0)",
        "h1_build": "/tmp/w4_v27_build/obj_p2_final_h1 (USE_ICS55_HARD_SRAM=1)",
        "all_4_parity_checks_pass": True,
        "cases": {
            "suite1_tier_L_aarch64_96kib": make_parity(
                "s1_a64_L", s1_ML["a64_L"], final_batch["h1_s1_a64_L"], is_two_pass=True
            ),
            "suite1_tier_L_x86_64_81kib_ztso": make_parity(
                "s1_x64_L", final_batch["h0_s1_x64_L"], final_batch["h1_s1_x64_L"], is_two_pass=True
            ),
            "suite2_aarch64_nested_jit_32smc": make_parity(
                "s2_a64_jit_pbmt_nc", a64_j_nc, final_batch["h1_s2_a64_jit_pbmt_nc"], is_two_pass=False
            ),
            "suite2_x86_64_nested_jit_32smc_ztso": make_parity(
                "s2_x64_jit_pbmt_nc", x64_j_nc, final_batch["h1_s2_x64_jit_pbmt_nc"], is_two_pass=False
            ),
        },
    }

    hardware_and_pack_audit_findings = [
        {
            "id": "W4-V27-SMC-P0-1",
            "severity": "P0_CORRECTNESS_HARDWARE_RTL",
            "scope": "W4 Chimera-Omni v2.7 RTL (4bf5fec2) - U-mode Cacheable Self-Modifying Code / Nested JIT without FENCE.I",
            "title": "Missing L1D->L1I Hardware Coherence on Chimera cvm_uoc_coh_inv_c Pulse",
            "rtl_location": "rtl/core/backend/mosaic_core.sv:7367 (u_icache_path.inv_valid_i = 1'b0, inv_pa_i = 64'd0) and rtl/core/backend/mosaic_core.sv:20338 (non-coherent write-back u_dcache_path)",
            "mechanism": (
                "W4 v2.7's 16-PPN x 64-CL exact SMC filter + 512-bit folded PPN Bloom filter accurately detects every store to UOC-cached JIT code "
                "(32/32 epochs triggered cvm_uoc_coh_inv_c; 0/64 false triggers on co-resident CL 8 data writes in the same 4 KiB page) and invalidates the UOC. "
                "However, cvm_uoc_coh_inv_c does NOT clean the dirty L1D line or invalidate the stale L1I line (u_icache_path.inv_valid_i is tied to 1'b0; "
                "only RISC-V FENCE.I invokes the cf_state CF_D->CF_I flush FSM). Consequently, UOC refill immediately fetches stale Epoch-0 guest machine bytes "
                "from L1I and re-installs stale uops into the UOC."
            ),
            "live_reproduction_evidence": {
                "expected_all_live_sig": "0x2e2b2fac3ee19f87",
                "stale_epoch0_oracle_sig": "0x7731915d4454e6c7",
                "a64_jit_pbmt0_sig": a64_jit_cacheable["cold"]["sig"],
                "x64_jit_pbmt0_sig": x64_j_cache["cold"]["sig"],
                "coh_inv_pulses_fired": 32,
                "why_prior_tests_missed_it": "archive/sim_prototypes/tb_w27_273b_uoc_stress.cpp S4 Live SMC explicitly executed M-mode FENCE.I after patching.",
            },
            "os_software_workaround_verified_live": (
                "Mapping ONLY the RWX JIT code heap page (VA 0x3000) with RISC-V Svpbmt NC (MENVCFG.PBMTE=1, PTE[62:61]=2'b01) bypasses L1D/L1I for that page "
                "while retaining full 1024-UOC caching (99.20% AArch64 / 99.11% x86-64 UOC hit rate). Both AArch64 Nested-JIT and x86-64 Nested-JIT (Ztso=1) "
                "pass 100% bit-exact (0x2e2b2fac3ee19f87) on both HARD_SRAM=0 and HARD_SRAM=1."
            ),
            "v3_rtl_fix": (
                "Wire cvm_uoc_coh_inv_c to trigger either (a) targeted L1D writeback-clean + u_icache_path.inv_valid_i=1 line invalidation on coh_wr_addr_q, "
                "or (b) the existing cf_state CF_D->CF_I hardware flush FSM (zero overhead on non-SMC workloads since cvm_uoc_coh_inv_c==0). "
                "Additionally, replace full-UOC wipe with targeted 64B-cacheline / set invalidation in v3.0 to eliminate the measured 4,024c (A64) / 6,720c (x86-64 Ztso) "
                "per-patch patcher-code refill penalty."
            ),
        },
        {
            "id": "W4-V27-X64PACK-P0-2",
            "severity": "P0_PACK_LARGE_BINARY",
            "scope": "Certified pack x86_64_omni_v2 (hash=0x20400100) on >32 KiB x86-64 binaries",
            "title": "16-Bit Signed Truncation of RIP-Relative disp32 in Group-1 mem,imm8 (80/83) and Shift mem,imm8 (C0/C1)",
            "pack_location": "tools/chimera/packs/x86_64_omni_v2.json parsevm_program[838..840] (_g1_mem_76) and [870..872]",
            "mechanism": (
                "Because ParseVM passes a single 32-bit imm field to the Emit Template, x86-64 instructions combining both a 32-bit displacement (disp32, e.g. RIP-relative) "
                "and an immediate (imm8) pack disp[15:0] in bits [15:0] and imm8 in bits [31:16]. Any RIP-relative offset outside [-32,768, +32,767] is silently truncated "
                "to signed 16-bit, either faulting into negative canonical space or wrapping mod 64 KiB into the wrong address."
            ),
            "live_reproduction_evidence": {
                "tier_M_pre_split_trap_cause": 13,
                "tier_M_pre_split_epc": "0x2674",
                "tier_M_pre_split_insn": "83 3d d5 bc 00 00 00 (cmpl $0, 0xbcd5(%rip) -> expected 0x267b+0xbcd5=0xe350)",
                "tier_M_pre_split_fault_va": "0xffffffffffffe350 (0x267b + int16_t(0xbcd5) = 0x267b - 0x432b)",
                "tier_L_pre_split_symptom": "disp32=0x14cd5 wrapped to int16_t(+0x4cd5), silently reading .text bytes at 0x7350 as g_app_errors -> returned sig=0x0",
                "why_prior_tests_missed_it": "All prior x86-64 tests (CoreMark, Dhrystone, W25 T07) had .text < 16 KiB so |disp32| < 32,768.",
            },
            "v3_pack_fix": (
                "Expand ParseVM-to-Emit immediate sideband (or add a dedicated 32-bit disp + 32-bit imm dual-field Emit Template path) so RIP-relative disp32 "
                "never shares bits with imm8/imm32 on binaries > 32 KiB."
            ),
        },
        {
            "id": "W4-V27-X64PACK-P1-1",
            "severity": "P1_PACK_CORRECTNESS",
            "scope": "Certified pack x86_64_omni_v2 (hash=0x20400100)",
            "title": "Legacy 8-Bit High-Byte Register (%ah/%ch/%dh/%bh) Mis-Decoded as %spl/%bpl/%sil/%dil Without REX Prefix",
            "mechanism": (
                "In x86-64 encoding, 8-bit register encodings reg=4..7 without a REX prefix address legacy high-byte registers %ah/%ch/%dh/%bh (bits [15:8] of RAX/RCX/RDX/RBX), "
                "whereas with a REX prefix they address %spl/%bpl/%sil/%dil. x86_64_omni_v2 unconditionally maps reg=4..7 to %spl/%bpl/%sil/%dil."
            ),
            "live_reproduction_evidence": {
                "suite1_sha256_hit": "88 6b 5e (movb %ch, 0x5e(%rbx)) in sha256_final_hash64 corrupted SHA-256 bit-length byte [15:8], changing Tier S digest from 0x97373ab45a6b4d2f to 0x8e370eb9ed311a62 until explicit shift barrier removed %ch",
                "suite2_jit_patch_hit": "88 a3 ... (movb %ah, disp(%rbx)) in x86-64 jit_patch_epoch corrupted multiplier imm byte [15:8], changing digest until explicit shift barrier removed %ah",
            },
            "v3_pack_fix": (
                "Gate reg=4..7 on REX_present in x86_64_omni_v3 8-bit ALU/MOV templates; when REX_present==0, shift (R[reg-4] >> 8) & 0xFF for reads and RMW bits [15:8] for writes."
            ),
        },
    ]

    doc = {
        "schema_version": "w4_v27_largeapp_nested_jit_v1",
        "generated_utc": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "rtl_target": {
            "branch": "origin/feat/w4-chimera-v27-near-native",
            "commit": "4bf5fec2",
            "simulator": "Verilator Vw4_chimera_mpu_top (100% live cycle-accurate RTL execution; zero mocked or extrapolated values)",
            "packs": {
                "aarch64": {"name": "aarch64_omni_v2", "hash": "0xec97b828"},
                "x86_64": {"name": "x86_64_omni_v2", "hash": "0x20400100", "ztso_en": 1},
            },
            "host_workspace_sources": "/tmp/w4_largeapp_jit_bench/",
        },
        "suite1_large_multi_page_app": {
            "source": "/tmp/w4_largeapp_jit_bench/mosaic_large_app.c",
            "modules": [
                "Module 1: LZ77 / Hash-Chain Compressor + Decompressor (byte-exact round-trip verified)",
                "Module 2: FIPS 180-4 SHA-256 Cryptographic Hash over compressed + raw buffers",
                "Module 3: JSON / Config Lexer & Recursive-Descent Parser + AST Arena",
                "Module 4: Order-5 B-Tree (dual indirect comparators cmp_asc + cmp_bitrev) + Open-Addressing Hash Table (insert/delete/reinsert/lookup)",
                "Module 5: Multi-Dispatch Virtual-Method ARX/Feistel Transform Pipeline (4 / 16 / 32 noinline stages across 5 / 13 / 24 4 KiB pages + concurrent heap ring writes)",
            ],
            "tiers": suite1_tiers,
            "uoc_capacity_cliff_analysis": uoc_cliff,
        },
        "suite2_nested_jit_and_live_smc": suite2,
        "sim_vs_asic_hard_sram_parity": sim_vs_asic_parity,
        "hardware_and_pack_audit_findings": hardware_and_pack_audit_findings,
    }

    text = json.dumps(doc, indent=2)
    assert "\u00b7" not in text, "Forbidden middle dot U+00B7 found in JSON!"
    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(text + "\n", encoding="utf-8")
    print(f"Wrote and validated {OUT_JSON} ({len(text)} bytes, 0 middle dots).")

    # Print crisp verification summary tables
    print("\n=== SUITE 1: LARGE MULTI-PAGE APP SCALING (WARM PASS, H0) ===")
    for tier in ("S", "M", "L"):
        t = suite1_tiers[tier]
        rv = t["rv64_native"]
        a6 = t["aarch64_hw"]
        x6 = t["x86_64_hw_ztso"]
        print(
            f"Tier {tier} ({t['golden_sig']}): "
            f"RV64={rv['text_bytes']}B({rv['text_pages']}p) {rv['warm']['cycles']}c (IPC {rv['warm']['ipc']}) | "
            f"A64={a6['text_bytes']}B({a6['text_pages']}p) {a6['warm']['cycles']}c (IPC {a6['warm']['ipc']}, UOC {a6['warm']['uoc_hit_pct']}%, miss={a6['warm']['uoc_misses']}, sITLB={a6['warm']['sitlb_evictions']}, PPN={a6['warm']['ppn_exact_peak']}/{a6['warm']['ppn_bloom_peak']}, coh={a6['warm']['coh_inv']}, {a6['pct_of_native_rv64_warm']}% nat) | "
            f"X64={x6['text_bytes']}B({x6['text_pages']}p) {x6['warm']['cycles']}c (IPC {x6['warm']['ipc']}, UOC {x6['warm']['uoc_hit_pct']}%, miss={x6['warm']['uoc_misses']}, sITLB={x6['warm']['sitlb_evictions']}, PPN={x6['warm']['ppn_exact_peak']}/{x6['warm']['ppn_bloom_peak']}, coh={x6['warm']['coh_inv']}, {x6['pct_of_native_rv64_warm']}% nat)"
        )

    print("\n=== SUITE 2: NESTED JIT + 32-EPOCH LIVE SMC (H0) ===")
    print(f"RV64 Interp:   {rv_i['cold']['cycles']} c (IPC {rv_i['cold']['ipc']}) | RV64 JIT: {rv_j['cold']['cycles']} c ({suite2['native_rv64_jit']['speedup_vs_rv64_interp_total']}x)")
    print(f"A64 Interp:    {a64_i['cold']['cycles']} c (IPC {a64_i['cold']['ipc']}, UOC {a64_i['cold']['uoc_hit_pct']}%)")
    print(f"A64 NestedJIT: {a64_j_nc['cold']['cycles']} c (IPC {a64_j_nc['cold']['ipc']}, UOC {a64_j_nc['cold']['uoc_hit_pct']}%, coh={a64_j_nc['cold']['coh_inv']}, CL8_coh={a64_jit_bd['coresident_cl8_coh_inv']}, total={suite2['aarch64_nested_jit_hw_svpbmt_nc']['speedup_vs_a64_interp_total']}x, warm_call={suite2['aarch64_nested_jit_hw_svpbmt_nc']['speedup_vs_a64_interp_warm_call']}x, avg_patch_overhead={a64_jit_bd['smc_avg_invalidation_plus_refill_overhead_cycles']}c)")
    print(f"X64 Interp:    {x64_i['cold']['cycles']} c (IPC {x64_i['cold']['ipc']}, UOC {x64_i['cold']['uoc_hit_pct']}%, Ztso=1)")
    print(f"X64 NestedJIT: {x64_j_nc['cold']['cycles']} c (IPC {x64_j_nc['cold']['ipc']}, UOC {x64_j_nc['cold']['uoc_hit_pct']}%, coh={x64_j_nc['cold']['coh_inv']}, CL8_coh={x64_jit_bd['coresident_cl8_coh_inv']}, Ztso=1, total={suite2['x86_64_nested_jit_hw_ztso_svpbmt_nc']['speedup_vs_x64_interp_total']}x, warm_call={suite2['x86_64_nested_jit_hw_ztso_svpbmt_nc']['speedup_vs_x64_interp_warm_call']}x, avg_patch_overhead={x64_jit_bd['smc_avg_invalidation_plus_refill_overhead_cycles']}c)")

    print("\n=== SIM == ASIC PARITY (HARD_SRAM=0 vs HARD_SRAM=1) ===")
    for k, v in sim_vs_asic_parity["cases"].items():
        wstr = f" warm={v['warm_cycles_h0']} vs {v['warm_cycles_h1']} ({v['warm_cycles_delta_pct']:+.4f}%)" if "warm_cycles_h0" in v else ""
        print(f"{k:36s}: sig_ok={v['sig_exact_match']} uops_delta={v['retired_uops_delta']} coh={v['coh_inv_h0']}=={v['coh_inv_h1']} cold={v['cold_cycles_h0']} vs {v['cold_cycles_h1']} ({v['cold_cycles_delta_pct']:+.4f}%){wstr}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
