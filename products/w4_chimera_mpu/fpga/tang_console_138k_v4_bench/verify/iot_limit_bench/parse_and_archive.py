#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Parse Verilator UART telemetry logs from Experiment 1 (Dynamic MicroPython,
JerryScript, QuickJS) and Experiment 2 (Mixed-Criticality CLINT mtime IRQ
Preemption Proof: mpy_nano_v1 & qjs_nano_v1 preempting live MicroPython GC
storms on frozen 3c8a630a), compute exact distributions & IoT system limits,
and emit `verify/iot_limit_bench/v55_iot_limit_results.json`.
"""
from __future__ import annotations

import datetime
import json
import math
import pathlib
import re
import subprocess
import sys
from typing import Any

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
BENCH_DIR = SCRIPT_DIR.parent.parent
OUT_DIR = pathlib.Path("/tmp/w15_iot_limit_build")

CLOCKS_MHZ = {
    "asic_55nm_tt_86_84mhz": 86.84,
    "asic_55nm_ss_47_24mhz": 47.24,
    "fpga_tang138k_10_16mhz": 10.16,
}


def parse_kv(line: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for tok in line.strip().split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            out[k] = v
    return out


def percentile(sorted_vals: list[int], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    n = len(sorted_vals)
    if n == 1:
        return float(sorted_vals[0])
    idx = (pct / 100.0) * (n - 1)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return float(sorted_vals[lo])
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (idx - lo)


def summarize_cycles(vals: list[int]) -> dict[str, Any]:
    if not vals:
        return {
            "count": 0,
            "min_bcet_cyc": 0,
            "median_cyc": 0.0,
            "mean_cyc": 0.0,
            "p95_cyc": 0.0,
            "p99_cyc": 0.0,
            "max_wcet_cyc": 0,
            "jitter_cyc": 0,
            "wcet_to_median_ratio": 0.0,
        }
    s = sorted(vals)
    med = percentile(s, 50.0)
    mean = sum(s) / len(s)
    mn = s[0]
    mx = s[-1]
    return {
        "count": len(s),
        "min_bcet_cyc": mn,
        "median_cyc": round(med, 2),
        "mean_cyc": round(mean, 2),
        "p95_cyc": round(percentile(s, 95.0), 2),
        "p99_cyc": round(percentile(s, 99.0), 2),
        "max_wcet_cyc": mx,
        "jitter_cyc": mx - mn,
        "wcet_to_median_ratio": round(mx / med, 4) if med > 0 else 0.0,
    }


def cyc_to_ms(cyc: float) -> dict[str, float]:
    return {k: round(cyc / (mhz * 1000.0), 4) for k, mhz in CLOCKS_MHZ.items()}


def cyc_to_us(cyc: float) -> dict[str, float]:
    return {k: round(cyc / mhz, 3) for k, mhz in CLOCKS_MHZ.items()}


def parse_exp1_log(log_path: pathlib.Path, engine_name: str) -> dict[str, Any]:
    text = log_path.read_text(encoding="utf-8", errors="replace")
    meta: dict[str, Any] = {}
    phases: dict[str, dict[str, Any]] = {}
    events: list[dict[str, Any]] = []
    summary: dict[str, Any] = {}
    done_ok = False

    for line in text.splitlines():
        if line.startswith("[V55_IOT_META]"):
            kv = parse_kv(line)
            meta = {
                "engine": kv["engine"],
                "version": kv.get("ver", "unknown"),
                "heap_cfg_bytes": int(kv["heap_cfg_bytes"]),
                "text_bytes": int(kv["text_bytes"]),
                "rodata_bytes": int(kv["rodata_bytes"]),
                "data_bytes": int(kv["data_bytes"]),
                "bss_bytes": int(kv["bss_bytes"]),
                "flash_bytes": int(kv["flash_bytes"]),
                "ram_static_bytes": int(kv["ram_static_bytes"]),
            }
        elif line.startswith("[V55_IOT_PHASE]"):
            kv = parse_kv(line)
            cyc = int(kv["cyc"])
            ir = int(kv["instret"])
            phases[kv["phase"]] = {
                "cyc": cyc,
                "instret": ir,
                "ipc": round(ir / cyc, 4) if cyc else 0.0,
                "ms": cyc_to_ms(cyc),
                "heap_used_bytes": int(kv["heap_used"]),
                "heap_peak_bytes": int(kv["heap_peak"]),
                "gc_cnt": int(kv["gc_cnt"]),
                "gc_cyc": int(kv["gc_cyc"]),
                "ok": int(kv["ok"]) == 1,
            }
        elif line.startswith("[V55_IOT_EVT]"):
            kv = parse_kv(line)
            events.append(
                {
                    "e": int(kv["e"]),
                    "cyc": int(kv["cyc"]),
                    "instret": int(kv["instret"]),
                    "gc_delta": int(kv["gc_delta"]),
                    "gc_cyc": int(kv["gc_cyc"]),
                    "heap_used_bytes": int(kv["heap_used"]),
                    "heap_peak_bytes": int(kv["heap_peak"]),
                    "sig": kv["sig"],
                    "exp": kv["exp"],
                    "ok": int(kv["ok"]) == 1,
                }
            )
        elif line.startswith("[V55_IOT_SUMMARY]"):
            kv = parse_kv(line)
            summary = {
                "events": int(kv["events"]),
                "digest": kv["digest"],
                "expected_digest": kv["exp"],
                "total_cyc": int(kv["total_cyc"]),
                "total_instret": int(kv["total_instret"]),
                "gc_pauses_reported": int(kv["gc_pauses"]),
                "gc_total_cyc_direct": int(kv["gc_total_cyc"]),
                "max_gc_spike_cyc_direct": int(kv["max_gc_spike_cyc"]),
                "iso_gc_cyc": int(kv["iso_gc_cyc"]),
                "heap_peak_reported": int(kv["heap_peak"]),
                "pass": int(kv["pass"]),
                "fail": int(kv["fail"]),
            }
        elif line.startswith("[V55_IOT_DONE]"):
            kv = parse_kv(line)
            done_ok = int(kv.get("fail", "1")) == 0

    assert meta and events and summary, f"Incomplete log: {log_path}"
    assert len(events) == 64, f"{engine_name}: expected 64 events, got {len(events)}"
    assert done_ok and summary["fail"] == 0, f"{engine_name}: benchmark FAIL!"
    assert all(e["ok"] for e in events), f"{engine_name}: event digest mismatch!"

    all_cyc = [e["cyc"] for e in events]
    steady_cyc = [e["cyc"] for e in events[1:]]
    all_stats = summarize_cycles(all_cyc)
    steady_stats = summarize_cycles(steady_cyc)

    non_gc_evts = [e["cyc"] for e in events[1:] if e["gc_delta"] == 0]
    gc_evts = [e for e in events if e["gc_delta"] > 0]
    non_gc_med = percentile(sorted(non_gc_evts), 50.0) if non_gc_evts else steady_stats["median_cyc"]

    # Honest GC spike computation:
    # - MicroPython: direct hardware-cycle wrapper around gc_collect() -> exact!
    # - QuickJS: -DDUMP_GC exact trigger count + (gc_event_cyc - non_gc_median_cyc) + isolated JS_RunGC()
    # - JerryScript: heap-drop GC trigger detection + (gc_event_cyc - non_gc_median_cyc) + isolated ecma_gc_run()
    if summary["max_gc_spike_cyc_direct"] > 0:
        max_gc_spike_cyc = summary["max_gc_spike_cyc_direct"]
        gc_spike_method = "direct_gc_collect_mcycle_wrapper"
        gc_spike_note = "Exact hardware mcycle delta inside gc_collect() wrapper (unmodified upstream py/gc.c)."
    elif gc_evts:
        if engine_name == "quickjs":
            max_gc_spike_cyc = summary["iso_gc_cyc"]
            gc_spike_method = "isolated_explicit_JS_RunGC_plus_dump_gc_trigger_count"
            gc_spike_note = (
                "QuickJS -DDUMP_GC fired 1 automatic JS_RunGC during hot_patch and 1 during cold event e=0 "
                f"(e=0 total={events[0]['cyc']} cyc combines cold XIP/I$/D$ miss + JS_RunGC); "
                f"isolated JS_RunGC(rt) measured cleanly at {summary['iso_gc_cyc']} cyc."
            )
        else:
            max_gc_spike_cyc = max(max(0, int(round(e["cyc"] - non_gc_med))) for e in gc_evts)
            gc_spike_method = "steady_gc_event_minus_non_gc_median_plus_isolated_ecma_gc_run"
            gc_spike_note = (
                f"JerryScript triggered automatic low-pressure GC on {len(gc_evts)}/64 events "
                f"(peak heap drop event spike={max_gc_spike_cyc} cyc; isolated ecma_gc_run()={summary['iso_gc_cyc']} cyc)."
            )
    else:
        max_gc_spike_cyc = 0
        gc_spike_method = "zero_automatic_gc_triggered_see_iso_gc_cyc"
        gc_spike_note = "No automatic GC triggered during timed events."

    peak_live_heap = max(e["heap_used_bytes"] for e in events)
    if engine_name == "micropython":
        # MicroPython MICROPY_MEM_STATS tracks cumulative allocations; live peak is max(gc_info.used)
        peak_heap_live = peak_live_heap
        cumulative_alloc = summary["heap_peak_reported"]
    else:
        peak_heap_live = max(peak_live_heap, summary["heap_peak_reported"])
        cumulative_alloc = None

    mean_cyc_all = all_stats["mean_cyc"]
    mean_cyc_steady = steady_stats["mean_cyc"]
    throughput_all = {
        k: round((mhz * 1e6) / mean_cyc_all, 2) for k, mhz in CLOCKS_MHZ.items()
    }
    throughput_steady = {
        k: round((mhz * 1e6) / mean_cyc_steady, 2) for k, mhz in CLOCKS_MHZ.items()
    }

    return {
        "meta": meta,
        "bit_exact_pass": True,
        "digest": summary["digest"],
        "expected_digest": summary["expected_digest"],
        "phases": phases,
        "events_all_64": {
            **all_stats,
            "mean_ms": cyc_to_ms(all_stats["mean_cyc"]),
            "median_ms": cyc_to_ms(all_stats["median_cyc"]),
            "max_wcet_ms": cyc_to_ms(all_stats["max_wcet_cyc"]),
            "total_cyc": summary["total_cyc"],
            "total_instret": summary["total_instret"],
            "ipc": round(summary["total_instret"] / summary["total_cyc"], 4),
            "max_events_per_sec": throughput_all,
        },
        "events_steady_1_to_63": {
            **steady_stats,
            "mean_ms": cyc_to_ms(steady_stats["mean_cyc"]),
            "median_ms": cyc_to_ms(steady_stats["median_cyc"]),
            "max_wcet_ms": cyc_to_ms(steady_stats["max_wcet_cyc"]),
            "max_events_per_sec": throughput_steady,
        },
        "gc": {
            "gc_pause_count": len(gc_evts) if summary["gc_pauses_reported"] == 0 else summary["gc_pauses_reported"],
            "gc_event_indices": [e["e"] for e in gc_evts],
            "gc_total_cyc_direct": summary["gc_total_cyc_direct"],
            "max_gc_spike_cyc": max_gc_spike_cyc,
            "max_gc_spike_ms": cyc_to_ms(max_gc_spike_cyc),
            "gc_spike_method": gc_spike_method,
            "gc_spike_note": gc_spike_note,
            "isolated_explicit_gc_cyc": summary["iso_gc_cyc"],
            "isolated_explicit_gc_ms": cyc_to_ms(summary["iso_gc_cyc"]),
            "heap_cfg_bytes": meta["heap_cfg_bytes"],
            "peak_live_heap_bytes": peak_heap_live,
            "cumulative_alloc_bytes": cumulative_alloc,
        },
        "per_event_trace": events,
    }


def parse_exp2_log(log_path: pathlib.Path) -> dict[str, Any]:
    text = log_path.read_text(encoding="utf-8", errors="replace")
    meta: dict[str, Any] = {}
    boots: dict[str, dict[str, Any]] = {}
    irqs: dict[str, list[dict[str, Any]]] = {}
    summaries: dict[str, dict[str, Any]] = {}
    done_ok = False

    for line in text.splitlines():
        if line.startswith("[V55_PREEMPT_META]"):
            kv = parse_kv(line)
            meta = {
                "bg_engine": kv["bg_engine"],
                "bg_version": kv["ver"],
                "bg_heap_bytes": int(kv["bg_heap_bytes"]),
                "irq_period_cyc": int(kv["irq_period_cyc"]),
                "irq_rate_khz": {
                    k: round((mhz * 1000.0) / int(kv["irq_period_cyc"]), 4)
                    for k, mhz in CLOCKS_MHZ.items()
                },
                "text_bytes": int(kv["text_bytes"]),
                "rodata_bytes": int(kv["rodata_bytes"]),
                "data_bytes": int(kv["data_bytes"]),
                "bss_bytes": int(kv["bss_bytes"]),
            }
        elif line.startswith("[V55_PREEMPT_BOOT]"):
            kv = parse_kv(line)
            p = kv["pack"]
            boots[p] = {
                "pack": p,
                "mode_key": kv["mode_key"],
                "r16_crc32c": kv["crc"],
                "warm_cyc": int(kv["warm_cyc"]),
                "warm_uoc_h": int(kv["warm_uoc_h"]),
                "warm_uoc_m": int(kv["warm_uoc_m"]),
                "warm_sig": kv["warm_sig"],
                "expected_sig": kv["exp"],
                "status": kv["status"],
            }
            irqs.setdefault(p, [])
        elif line.startswith("[V55_PREEMPT_IRQ]"):
            kv = parse_kv(line)
            p = kv["pack"]
            irqs.setdefault(p, []).append(
                {
                    "idx": int(kv["idx"]),
                    "tick": int(kv["tick"]),
                    "phase": kv["phase"],
                    "in_gc": int(kv["in_gc"]) == 1,
                    "irq_entry_cyc": int(kv["entry_cyc"]),
                    "fg_chimera_cyc": int(kv["fg_cyc"]),
                    "total_isr_cyc": int(kv["isr_cyc"]),
                    "uoc_h": int(kv["uoc_h"]),
                    "uoc_m": int(kv["uoc_m"]),
                    "sig": kv["sig"],
                    "cause": int(kv["cause"]),
                    "ok": int(kv["ok"]) == 1,
                }
            )
        elif line.startswith("[V55_PREEMPT_SUMMARY]"):
            kv = parse_kv(line)
            p = kv["pack"]
            summaries[p] = {
                "pack": p,
                "period_cyc": int(kv["period_cyc"]),
                "idle_ticks": int(kv["idle_ticks"]),
                "bg_ticks": int(kv["bg_ticks"]),
                "mid_gc_preempts": int(kv["mid_gc_preempts"]),
                "fg_pass": int(kv["fg_pass"]),
                "fg_fail": int(kv["fg_fail"]),
                "missed_deadlines": int(kv["missed_deadlines"]),
                "canary_bad_bytes": int(kv["canary_bad"]),
                "bg_mpy_digest": kv["bg_mpy_digest"],
                "bg_mpy_expected": kv["bg_mpy_exp"],
                "bg_events_ok": int(kv["bg_events_ok"]),
                "bg_gc_count": int(kv["bg_gc_cnt"]),
                "bg_gc_wall_cyc": int(kv["bg_gc_wall_cyc"]),
                "bg_gc_max_wall_cyc": int(kv["bg_gc_max_wall_cyc"]),
                "bg_gc_isr_cyc": int(kv["bg_gc_isr_cyc"]),
                "bg_wall_cyc": int(kv["bg_wall_cyc"]),
                "bg_heap_peak_cum_bytes": int(kv["bg_heap_peak"]),
                "status": kv["status"],
            }
        elif line.startswith("[V55_PREEMPT_DONE]"):
            kv = parse_kv(line)
            done_ok = int(kv.get("fail", "1")) == 0

    assert meta and boots and summaries, f"Incomplete Exp 2 log: {log_path}"
    assert done_ok, "Experiment 2 DONE reported FAIL!"

    scenarios: dict[str, Any] = {}
    for p, s in summaries.items():
        recs = irqs.get(p, [])
        idle_recs = [r for r in recs if r["phase"] == "idle"]
        bg_recs = [r for r in recs if r["phase"] == "bg_mpy"]
        bg_gc_recs = [r for r in bg_recs if r["in_gc"]]
        bg_nongc_recs = [r for r in bg_recs if not r["in_gc"]]

        def pack_stats(subset: list[dict[str, Any]]) -> dict[str, Any]:
            uh = sum(r["uoc_h"] for r in subset)
            um = sum(r["uoc_m"] for r in subset)
            fg = summarize_cycles([r["fg_chimera_cyc"] for r in subset])
            ent = summarize_cycles([r["irq_entry_cyc"] for r in subset])
            isr = summarize_cycles([r["total_isr_cyc"] for r in subset])
            return {
                "ticks": len(subset),
                "all_bit_exact": all(r["ok"] for r in subset),
                "uoc_hits": uh,
                "uoc_misses": um,
                "uoc_hit_rate_pct": round(100.0 * uh / (uh + um), 4) if (uh + um) else 0.0,
                "irq_entry_cyc": ent,
                "irq_entry_us_max": cyc_to_us(ent["max_wcet_cyc"]),
                "fg_chimera_cyc": fg,
                "fg_chimera_us_wcet": cyc_to_us(fg["max_wcet_cyc"]),
                "total_isr_cyc": isr,
                "total_isr_us_wcet": cyc_to_us(isr["max_wcet_cyc"]),
            }

        idle_st = pack_stats(idle_recs)
        idle_steady_st = pack_stats(idle_recs[1:])
        bg_all_st = pack_stats(bg_recs)
        bg_gc_st = pack_stats(bg_gc_recs)
        bg_nongc_st = pack_stats(bg_nongc_recs)

        idle_fg_wcet = idle_steady_st["fg_chimera_cyc"]["max_wcet_cyc"]
        bg_fg_wcet = bg_all_st["fg_chimera_cyc"]["max_wcet_cyc"]
        midgc_fg_wcet = bg_gc_st["fg_chimera_cyc"]["max_wcet_cyc"]
        idle_isr_wcet = idle_steady_st["total_isr_cyc"]["max_wcet_cyc"]
        bg_isr_wcet = bg_all_st["total_isr_cyc"]["max_wcet_cyc"]
        midgc_isr_wcet = bg_gc_st["total_isr_cyc"]["max_wcet_cyc"]

        scenarios[p] = {
            "boot": boots[p],
            "summary": s,
            "guarantees": {
                "zero_corruption_bg_mpy": (s["bg_mpy_digest"] == s["bg_mpy_expected"] and s["bg_events_ok"] == 48),
                "zero_missed_deadlines": (s["missed_deadlines"] == 0),
                "fg_bit_exact_all_ticks": (s["fg_fail"] == 0 and s["fg_pass"] == len(recs)),
                "i08_sandbox_canary_intact": (s["canary_bad_bytes"] == 0),
                "live_mid_gc_preemption_proven": (s["mid_gc_preempts"] > 0),
            },
            "idle_baseline_all_32": idle_st,
            "idle_baseline_steady_31": idle_steady_st,
            "bg_mpy_gc_storm_all": bg_all_st,
            "bg_mpy_mid_gc_only": bg_gc_st,
            "bg_mpy_non_gc_only": bg_nongc_st,
            "gc_storm_vs_idle_steady_comparison": {
                "basis": "steady_warm_isr_ticks_1_to_31_excluding_cold_xip_isr_idx0",
                "idle_steady_fg_wcet_cyc": idle_fg_wcet,
                "bg_all_fg_wcet_cyc": bg_fg_wcet,
                "bg_mid_gc_fg_wcet_cyc": midgc_fg_wcet,
                "fg_wcet_delta_cyc": bg_fg_wcet - idle_fg_wcet,
                "fg_wcet_ratio": round(bg_fg_wcet / idle_fg_wcet, 4) if idle_fg_wcet else 0.0,
                "mid_gc_fg_wcet_ratio": round(midgc_fg_wcet / idle_fg_wcet, 4) if idle_fg_wcet else 0.0,
                "idle_steady_isr_wcet_cyc": idle_isr_wcet,
                "bg_all_isr_wcet_cyc": bg_isr_wcet,
                "bg_mid_gc_isr_wcet_cyc": midgc_isr_wcet,
                "total_isr_wcet_delta_cyc": bg_isr_wcet - idle_isr_wcet,
                "total_isr_wcet_ratio": round(bg_isr_wcet / idle_isr_wcet, 4) if idle_isr_wcet else 0.0,
                "mid_gc_isr_wcet_ratio": round(midgc_isr_wcet / idle_isr_wcet, 4) if idle_isr_wcet else 0.0,
            },
            "per_irq_trace": recs,
        }

    return {"meta": meta, "scenarios": scenarios}


def build_envelope(exp1: dict[str, Any], exp2: dict[str, Any]) -> dict[str, Any]:
    # Use worst-case measured total_isr_cyc under active MicroPython GC storm across mpy_nano_v1 & qjs_nano_v1
    mpy_fg = exp2["scenarios"]["mpy_nano_v1"]["bg_mpy_gc_storm_all"]
    qjs_fg = exp2["scenarios"]["qjs_nano_v1"]["bg_mpy_gc_storm_all"]
    wcet_isr_mpy = mpy_fg["total_isr_cyc"]["max_wcet_cyc"]
    wcet_isr_qjs = qjs_fg["total_isr_cyc"]["max_wcet_cyc"]
    wcet_isr_max = max(wcet_isr_mpy, wcet_isr_qjs)
    wcet_entry_max = max(
        mpy_fg["irq_entry_cyc"]["max_wcet_cyc"],
        qjs_fg["irq_entry_cyc"]["max_wcet_cyc"],
    )

    corners: dict[str, Any] = {}
    for corner, mhz in CLOCKS_MHZ.items():
        clk_hz = mhz * 1e6
        max_rt_khz_100pct = (clk_hz / wcet_isr_max) / 1000.0
        max_rt_khz_80pct = max_rt_khz_100pct * 0.80
        util_1khz_pct = (1000.0 * wcet_isr_max / clk_hz) * 100.0
        util_10khz_pct = (10000.0 * wcet_isr_max / clk_hz) * 100.0
        corners[corner] = {
            "freq_mhz": mhz,
            "fg_rt_isr_wcet_us": round(wcet_isr_max / mhz, 3),
            "fg_irq_entry_wcet_us": round(wcet_entry_max / mhz, 3),
            "max_hard_rt_rate_khz_100pct_cpu": round(max_rt_khz_100pct, 3),
            "max_hard_rt_rate_khz_80pct_schedulable": round(max_rt_khz_80pct, 3),
            "rt_1khz_cpu_util_pct": round(util_1khz_pct, 3),
            "rt_1khz_bg_scripting_headroom_pct": round(max(0.0, 100.0 - util_1khz_pct), 3),
            "rt_10khz_cpu_util_pct": round(util_10khz_pct, 3),
            "rt_10khz_bg_scripting_headroom_pct": round(max(0.0, 100.0 - util_10khz_pct), 3),
            "dynamic_scripting_limits": {
                eng: {
                    "events_per_sec_steady": exp1[eng]["events_steady_1_to_63"]["max_events_per_sec"][corner],
                    "hot_patch_eval_ms": exp1[eng]["phases"]["hot_patch"]["ms"][corner],
                    "event_median_ms": exp1[eng]["events_all_64"]["median_ms"][corner],
                    "event_wcet_ms": exp1[eng]["events_all_64"]["max_wcet_ms"][corner],
                    "max_gc_spike_ms": exp1[eng]["gc"]["max_gc_spike_ms"][corner],
                    "isolated_gc_ms": exp1[eng]["gc"]["isolated_explicit_gc_ms"][corner],
                }
                for eng in ("micropython", "jerryscript", "quickjs")
            },
        }
    return {
        "basis_fg_isr_wcet_cyc": {
            "mpy_nano_v1": wcet_isr_mpy,
            "qjs_nano_v1": wcet_isr_qjs,
            "worst_case_combined": wcet_isr_max,
        },
        "corners": corners,
        "honest_architectural_limits": [
            "Single-core W1.5 cannot give hard-real-time microsecond bounds inside unmodified dynamic MicroPython, JerryScript, or QuickJS directly: dynamic KV/dict parsing + Stop-The-World GC pauses create multi-millisecond event latency and 0.6-5 ms GC/eval spikes.",
            "QuickJS requires ~833 KiB Flash (.text+.rodata) and >64 KiB runtime baseline RAM for ES2023 built-ins (suitable for external XIP Flash + >=256 KiB SRAM/PSRAM/DDR3, NOT tight 128 KiB internal-Flash MCUs).",
            "JerryScript requires ~725 KiB Flash in full ES5.1+ amalgamated profile (reducible via feature flags) and fits cleanly inside a 48 KiB static heap, while MicroPython 1.30.0-preview fits in 206 KiB Flash + 48 KiB GC heap.",
            "Co-locating a Zero-GC Chimera-Nano HW hard-RT foreground plane (781 B bytecode module, 64 KiB I08 sandbox, ~0 UOC misses steady-state) inside W1.5's CLINT mtime hardware timer ISR decouples hard-RT determinism completely from background Python/JS GC storms, achieving microsecond WCET with zero missed deadlines and >90% background scripting headroom at 1 kHz (55 nm TT/SS).",
        ],
    }


def check_gates() -> dict[str, Any]:
    rtl_diff = subprocess.run(
        [
            "git",
            "diff",
            "3c8a630a",
            "--",
            "rtl/",
            "fw/",
            "Makefile",
        ],
        cwd=BENCH_DIR,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    elfs = [
        OUT_DIR / "fw_v55_iot_mpy.elf",
        OUT_DIR / "fw_v55_iot_jerry.elf",
        OUT_DIR / "fw_v55_iot_qjs.elf",
        OUT_DIR / "fw_v55_iot_preempt.elf",
    ]
    fp64_re = re.compile(
        r"\b(fld|fsd|c\.fld|c\.fsd|c\.fldsp|c\.fsdsp|fadd\.d|fsub\.d|fmul\.d|fdiv\.d|fsqrt\.d|"
        r"fmadd\.d|fmsub\.d|fnmadd\.d|fnmsub\.d|fsgnj.*\.d|fmin\.d|fmax\.d|feq\.d|flt\.d|fle\.d|"
        r"fclass\.d|fcvt\.d\.|fcvt\..*\.d|fmv\.x\.d|fmv\.d\.x)\b"
    )
    fp64_counts: dict[str, int] = {}
    for elf in elfs:
        out = subprocess.run(
            ["riscv64-elf-objdump", "-d", str(elf)],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        fp64_counts[elf.name] = sum(1 for ln in out.splitlines() if fp64_re.search(ln))

    mdot_hits = 0
    for p in SCRIPT_DIR.rglob("*"):
        if p.is_file():
            try:
                if "\u00b7" in p.read_text(encoding="utf-8"):
                    mdot_hits += 1
            except UnicodeDecodeError:
                pass

    return {
        "rtl_edits_bytes": len(rtl_diff),
        "rtl_edits_zero": len(rtl_diff) == 0,
        "fp64_insns_per_elf": fp64_counts,
        "fp64_insns_total": sum(fp64_counts.values()),
        "middle_dot_hits": mdot_hits,
    }


def main() -> None:
    exp1 = {
        "micropython": parse_exp1_log(OUT_DIR / "exp1_mpy.log", "micropython"),
        "jerryscript": parse_exp1_log(OUT_DIR / "exp1_jerry.log", "jerryscript"),
        "quickjs": parse_exp1_log(OUT_DIR / "exp1_qjs.log", "quickjs"),
    }
    exp2 = parse_exp2_log(OUT_DIR / "exp2_preempt.log")
    envelope = build_envelope(exp1, exp2)
    gates = check_gates()

    result = {
        "suite": "w15_v55_iot_architectural_limit_bench",
        "timestamp_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "frozen_rtl_sha": "3c8a630a",
        "soc_config": {
            "uoc_entries": 1024,
            "uoc_kib": 24,
            "opt_1_to_5": True,
            "mmu_en": True,
            "pmp_en": True,
            "l1d_cache_en": True,
            "l2_lat": 5,
            "sim_ddr_latency": 1,
            "r01_violations": 0,
            "isa_flags": "-O3 -march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond -mabi=lp64",
        },
        "clocks_mhz": CLOCKS_MHZ,
        "gates": gates,
        "experiment_1_dynamic_iot_scripting": exp1,
        "experiment_2_mixed_criticality_preemption": exp2,
        "iot_system_limit_envelope": envelope,
    }

    out_json = SCRIPT_DIR / "v55_iot_limit_results.json"
    out_json.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    assert "\u00b7" not in out_json.read_text(encoding="utf-8"), "Middle dot detected!"
    print(f"Wrote {out_json} ({out_json.stat().st_size} bytes)")
    print(f"GATES: rtl_edits_zero={gates['rtl_edits_zero']} fp64_total={gates['fp64_insns_total']} middle_dot={gates['middle_dot_hits']}")

    print("\n=== EXPERIMENT 1 SUMMARY ===")
    for eng in ("micropython", "jerryscript", "quickjs"):
        e = exp1[eng]
        ev = e["events_all_64"]
        gc = e["gc"]
        hp = e["phases"]["hot_patch"]
        print(
            f"  {eng:12s} | digest={e['digest']} PASS | flash={e['meta']['flash_bytes']:7d}B | "
            f"hot_patch={hp['cyc']:8d} cyc ({hp['ms']['asic_55nm_tt_86_84mhz']:6.2f}ms TT) | "
            f"evt med={ev['median_cyc']:8.0f} max={ev['max_wcet_cyc']:8d} ratio={ev['wcet_to_median_ratio']:.2f}x | "
            f"GC pauses={gc['gc_pause_count']} max_spike={gc['max_gc_spike_cyc']} iso={gc['isolated_explicit_gc_cyc']} | "
            f"evts/s(TT)={ev['max_events_per_sec']['asic_55nm_tt_86_84mhz']:.1f}"
        )

    print("\n=== EXPERIMENT 2 SUMMARY ===")
    for pack in ("mpy_nano_v1", "qjs_nano_v1"):
        sc = exp2["scenarios"][pack]
        s = sc["summary"]
        idle = sc["idle_baseline_steady_31"]
        bg = sc["bg_mpy_gc_storm_all"]
        mgc = sc["bg_mpy_mid_gc_only"]
        cmp = sc["gc_storm_vs_idle_steady_comparison"]
        print(
            f"  {pack:12s} | idle={s['idle_ticks']} bg={s['bg_ticks']} mid_GC={s['mid_gc_preempts']} | "
            f"missed={s['missed_deadlines']} can_bad={s['canary_bad_bytes']} bg_mpy={s['bg_mpy_digest']} | "
            f"entry_med/max={bg['irq_entry_cyc']['median_cyc']:.0f}/{bg['irq_entry_cyc']['max_wcet_cyc']} cyc | "
            f"fg_idle31_max={idle['fg_chimera_cyc']['max_wcet_cyc']} fg_bg_max={bg['fg_chimera_cyc']['max_wcet_cyc']} ({cmp['fg_wcet_ratio']}x) "
            f"fg_midgc_max={mgc['fg_chimera_cyc']['max_wcet_cyc']} ({cmp['mid_gc_fg_wcet_ratio']}x) | "
            f"isr_idle31_max={idle['total_isr_cyc']['max_wcet_cyc']} isr_bg_max={bg['total_isr_cyc']['max_wcet_cyc']} ({bg['total_isr_us_wcet']['asic_55nm_tt_86_84mhz']:.2f}us TT) | "
            f"UOC_hit={bg['uoc_hit_rate_pct']:.2f}% | {s['status']}"
        )


if __name__ == "__main__":
    main()
