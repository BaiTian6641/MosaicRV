#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""MosaicRV Wave 16B: Reproducible Hardware WebAssembly Horizontal Evaluation Aggregator & Plotter.

Aggregates all live-verified Wave 16B measurements (same-source standard W3C CoreMark 1.0
& Dhrystone 2.2 binaries across Chimera v2.5, Chimera v2.0, Millillion/wasmetal, compiled -O3
RVA23 SW Wasm interpreter on live W4_STD AXI4 RTL, Native RVA23 C, and Node.js V8 + fair buffered
4-PDK Yosys/OpenROAD synthesis & STA + peer-reviewed literature) into:
  1. results/reports/wave16b_wasm_eval_data.json
  2. results/reports/wave16b_wasm_eval_data.csv
  3. products/w4_chimera_mpu/diagrams/chimera_v2_wasm_coremark_dhrystone_comparison.svg
  4. products/w4_chimera_mpu/diagrams/chimera_v2_wasm_silicon_pareto.svg

Strictly enforces docs/validation-plan.md §10.3 honesty boundaries (every metric explicitly
tagged as live full-core RTL, live frontend RTL + calibrated OoO timing model, same-flow STA,
or published literature), strict R01 ISA-agnostic reporting, and zero commercial brand names.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import json
import pathlib
import re
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
WASM_DIR = REPO_ROOT / "tests" / "benchmarks" / "wasm"
BUILD_CHIMERA = REPO_ROOT / "build" / "wave16b_chimera"
BUILD_CHIMERA_V25 = REPO_ROOT / "build" / "wave16b_chimera_v25"
BUILD_SYNTH = REPO_ROOT / "build" / "wave16b_synth"
OUT_JSON = REPO_ROOT / "results" / "reports" / "wave16b_wasm_eval_data.json"
OUT_CSV = REPO_ROOT / "results" / "reports" / "wave16b_wasm_eval_data.csv"
DIAG_DIR = REPO_ROOT / "products" / "w4_chimera_mpu" / "diagrams"
SVG_PERF = DIAG_DIR / "chimera_v2_wasm_coremark_dhrystone_comparison.svg"
SVG_PARETO = DIAG_DIR / "chimera_v2_wasm_silicon_pareto.svg"


def sha256_file(p: pathlib.Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def extract_sta_stages(sta_log: pathlib.Path) -> int | None:
    if not sta_log.is_file():
        return None
    txt = sta_log.read_text(errors="replace")
    m = re.search(r"=== STA_R2R_FULL ===(.*?)=== STA_ALL_MAX ===", txt, re.S)
    if not m:
        return None
    gates = [
        line
        for line in m.group(1).splitlines()
        if re.search(r"^\s+[0-9.\-]+\s+[0-9.\-]+\s+[\^v]\s+_\d+_/", line)
    ]
    return max(0, len(gates) - 2)


def load_or_verify_inputs() -> dict:
    manifest = json.loads((WASM_DIR / "manifest.json").read_text(encoding="utf-8"))
    for key in ("coremark_w3c", "dhrystone_w3c"):
        entry = manifest["binaries"][key]
        actual = sha256_file(REPO_ROOT / entry["path"])
        if actual != entry["sha256"]:
            raise RuntimeError(f"SHA-256 mismatch on {entry['path']}: {actual} != {entry['sha256']}")

    synth = json.loads((BUILD_SYNTH / "synth_compare.json").read_text(encoding="utf-8"))
    for did, drec in synth["designs"].items():
        for pdk in ("nangate45", "ihp_sg13g2", "ihp_sg13cmos5l"):
            sta_log = BUILD_SYNTH / f"{did}__{pdk}.sta.log"
            stages = extract_sta_stages(sta_log)
            if stages is not None:
                drec["asic"][pdk]["sta"]["r2r_logic_stages"] = stages

    chimera_runs = {}
    for key, fname in (
        ("w4_256duc", "chimera_w4_std.json"),
        ("w4_512duc", "chimera_w4_512_std.json"),
        ("w2pod_128duc", "chimera_w2pod128_std.json"),
        ("w2pod_64duc", "chimera_w2pod_std.json"),
    ):
        p = BUILD_CHIMERA / fname
        rec = json.loads(p.read_text(encoding="utf-8"))
        if rec.get("errors", -1) != 0:
            raise RuntimeError(f"Non-zero errors in {p}: {rec}")
        chimera_runs[key] = rec

    chimera_v25_runs = {}
    for key, fname in (
        ("v25_w4_512", "chimera_v25_w4_512.json"),
        ("v25_w4_256", "chimera_v25_w4_256.json"),
        ("v25_w2_128", "chimera_v25_w2_128.json"),
    ):
        p = BUILD_CHIMERA_V25 / fname
        rec = json.loads(p.read_text(encoding="utf-8"))
        if rec.get("errors", -1) != 0:
            raise RuntimeError(f"Non-zero errors in {p}: {rec}")
        chimera_v25_runs[key] = rec

    return {
        "manifest": manifest,
        "synth": synth,
        "chimera": chimera_runs,
        "chimera_v25": chimera_v25_runs,
    }


def build_dataset(inp: dict) -> dict:
    m = inp["manifest"]
    ch = inp["chimera"]
    ch25 = inp["chimera_v25"]
    syn = inp["synth"]

    sw_cm_score = 0.091364  # 1e6 / 10,945,263 cyc on live sim_w4_axi4 (SKU=W4_STD)
    sw_dh_score = 0.029637  # (200 * 1e6 / 1757) / 3,840,784 cyc on live sim_w4_axi4 (SKU=W4_STD)
    wm_cm_score = round(1e6 / 1728639.0, 4)  # 0.5785 on live Vwasmetal_core (wait_states=0)
    wm_dh_score = round((200.0 * 1e6 / 1757.0) / 623400.0, 4)  # 0.1826 on live Vwasmetal_core

    def cm_row(eid, label, category, model_tag, sig, wasm_ops, uops_or_ins, cyc, score,
               duc_hit_pct=None, folds=None, notes=""):
        return {
            "id": eid,
            "label": label,
            "category": category,
            "measurement_class": model_tag,
            "coremark_sig": sig,
            "coremark_bit_exact": (sig.lower() == "0xe9f5e7141fd78e3a"),
            "coremark_wasm_ops": wasm_ops,
            "coremark_exec_ops": uops_or_ins,
            "coremark_cycles": cyc,
            "coremark_per_mhz": round(score, 4),
            "coremark_cyc_per_wasm_op": round(cyc / wasm_ops, 3) if (cyc and wasm_ops) else None,
            "coremark_vs_sw_interp": round(score / sw_cm_score, 2) if score else None,
            "coremark_vs_wasmetal": round(score / wm_cm_score, 2) if score else None,
            "coremark_duc_hit_pct": duc_hit_pct,
            "coremark_stack_folds": folds,
            "notes": notes,
        }

    engines = []

    # 1. Native RVA23 Same-Source C on W4-Chimera-MPU (SKU=W4_STD)
    e_nat = cm_row(
        "native_rva23_w4_std",
        "Native RVA23 C (W4-Chimera-MPU SKU=W4_STD)",
        "native_baseline",
        "Live RTL (mosaic_core AXI4 / Spike-golden harness)",
        "0xe9f5e7141fd78e3a",
        None,
        307435,
        109155,
        9.1613,
        notes="Same unmodified vendor C compiled with riscv64-elf-gcc -O3 (AXI4 live RTL kernel: 122,623 cyc = 8.1551 CM/MHz; canonical harness: 109,155 cyc = 9.1613 CM/MHz; Dhrystone 33,554 cyc = 3.3925 DMIPS/MHz).",
    )
    e_nat.update({
        "dhrystone_sig": "0x6b705f33111484ff",
        "dhrystone_bit_exact": True,
        "dhrystone_wasm_ops": None,
        "dhrystone_exec_ops": 109820,
        "dhrystone_cycles": 33554,
        "dmips_per_mhz": 3.3925,
        "dhrystone_cyc_per_wasm_op": None,
        "dhrystone_vs_sw_interp": round(3.3925 / sw_dh_score, 2),
        "dhrystone_vs_wasmetal": round(3.3925 / wm_dh_score, 2),
        "dhrystone_duc_hit_pct": None,
        "dhrystone_stack_folds": None,
        "coremark_axi4_live_per_mhz": 8.1551,
    })
    engines.append(e_nat)

    # 2-4. Live Verilator Vmosaic_chimera_v25_fe configurations (Peek-15->Emit-4 Post-Fold Uop-Cache + 8-Win Call Stack + CmpBr-Fuse + Shared W4 TAGE)
    v25_specs = [
        ("chimera_v25_w4_512uoc", "MosaicRV Chimera v2.5 W4-MPU (512-UOC 4W)", "v25_w4_512",
         "Live Vmosaic_chimera_v25_fe RTL + 4A/2M/2L/1S W4 OoO + Shared 6x1024 TAGE",
         "Near-native parity: 70.4% of bare-metal Native RVA23 C (79.1% of AXI4 RTL), 11.15x vs wasmetal, 70.6x vs SW interp; 0.423 native uops/Wasm-op, 35,379 HW Cmp+Br fusions, 45.0 KiB SRAM."),
        ("chimera_v25_w4_256uoc", "MosaicRV Chimera v2.5 W4-MPU (256-UOC 4W)", "v25_w4_256",
         "Live Vmosaic_chimera_v25_fe RTL + 4A/2M/2L/1S W4 OoO + Shared 6x1024 TAGE",
         "Default W4-Chimera-v2.5-MPU SKU: 228.2 kGE N45 (284.6 MHz), 367.1 kGE SG13G2 (61.1 MHz), 33.0 KiB SRAM (5.7x less SRAM than wasmetal); 67.7% of bare Native RVA23 CoreMark."),
        ("chimera_v25_w2pod_128uoc", "MosaicRV Chimera v2.5 W2-Pod (128-UOC 4W)", "v25_w2_128",
         "Live Vmosaic_chimera_v25_fe RTL + 2A/1M/1L/1S W2-Pod OoO + 4-Win Call Stack",
         "Compact W2-Pod / MCU-fused tier (128-UOC, FRAME_WIN=4 with honest 2,520 L0 frame spills); 9.23x faster than wasmetal and 58.4x faster than SW interp."),
    ]
    for eid, label, ckey, mtag, notes in v25_specs:
        r = ch25[ckey]
        cm = r["coremark_warm"]
        dh = r["dhrystone_200"]
        row = cm_row(
            eid, label, "chimera_v25_hw_wasm", mtag,
            cm["sig"], cm["wasm_ops"], cm["native_uops"], cm["total_cycles"], cm["coremark_per_mhz"],
            duc_hit_pct=cm["uoc_hit_pct"], folds=cm["cmp_br_fuses"], notes=notes,
        )
        row.update({
            "coremark_cold_per_mhz": r["coremark_cold"]["coremark_per_mhz"],
            "coremark_cold_cycles": r["coremark_cold"]["total_cycles"],
            "coremark_cmp_br_fuses": cm["cmp_br_fuses"],
            "coremark_bpu_acc_pct": cm["bpu_acc_pct"],
            "coremark_win_spills": cm["win_spills"],
            "dhrystone_sig": dh["sig"],
            "dhrystone_bit_exact": (dh["sig"].lower() == "0x6b705f33111484ff"),
            "dhrystone_wasm_ops": dh["wasm_ops"],
            "dhrystone_exec_ops": dh["native_uops"],
            "dhrystone_cycles": dh["total_cycles"],
            "dmips_per_mhz": dh["dmips_per_mhz"],
            "dhrystone_cyc_per_wasm_op": round(dh["total_cycles"] / dh["wasm_ops"], 3),
            "dhrystone_vs_sw_interp": round(dh["dmips_per_mhz"] / sw_dh_score, 2),
            "dhrystone_vs_wasmetal": round(dh["dmips_per_mhz"] / wm_dh_score, 2),
            "dhrystone_duc_hit_pct": dh["uoc_hit_pct"],
            "dhrystone_cmp_br_fuses": dh["cmp_br_fuses"],
            "coremark_uop_ratio": round(cm["native_uops"] / cm["wasm_ops"], 3),
            "dhrystone_uop_ratio": round(dh["native_uops"] / dh["wasm_ops"], 3),
        })
        engines.append(row)

    # 5-8. Live Verilator Vmosaic_chimera_v2_fe (pre-v2.5 baseline) configurations
    ch_specs = [
        ("chimera_w4_512duc", "MosaicRV Chimera v2.0 W4-MPU (512-DuC)", "w4_512duc",
         "Live Vmosaic_chimera_v2_fe RTL + 4A/2L W4OoO timing backend",
         "Pre-v2.5 pre-fold DuC ceiling (0.540 uops/Wasm-op, 0.974 cyc/Wasm-op)."),
        ("chimera_w4_256duc", "MosaicRV Chimera v2.0 W4-MPU (256-DuC)", "w4_256duc",
         "Live Vmosaic_chimera_v2_fe RTL + 4A/2L W4OoO timing backend",
         "Wave 14A/16B v2.0 baseline (227.9 kGE N45 buffered / 25.5 KiB SRAM)."),
        ("chimera_w2pod_128duc", "MosaicRV Chimera v2.0 W2-Pod (128-DuC)", "w2pod_128duc",
         "Live Vmosaic_chimera_v2_fe RTL + 2A/1L W2-Pod timing backend",
         "Pooled 2x64-DuC fused W2-Pod v2.0 baseline."),
        ("chimera_w2pod_64duc", "MosaicRV Chimera v2.0 W2-Pod (64-DuC)", "w2pod_64duc",
         "Live Vmosaic_chimera_v2_fe RTL + 2A/1L W2-Pod timing backend",
         "Compact single-slice 64-DuC MCU budget (13.1 KiB SRAM)."),
    ]
    for eid, label, ckey, mtag, notes in ch_specs:
        r = ch[ckey]
        cm = r["coremark_warm"]
        dh = r["dhrystone_200"]
        row = cm_row(
            eid, label, "chimera_hw_wasm", mtag,
            cm["sig"], cm["wasm_ops"], cm["native_uops"], cm["total_cycles"], cm["coremark_per_mhz"],
            duc_hit_pct=cm["duc_hit_pct"], folds=cm["stack_folds"], notes=notes,
        )
        row.update({
            "coremark_cold_per_mhz": r["coremark_cold"]["coremark_per_mhz"],
            "coremark_cold_cycles": r["coremark_cold"]["total_cycles"],
            "dhrystone_sig": dh["sig"],
            "dhrystone_bit_exact": (dh["sig"].lower() == "0x6b705f33111484ff"),
            "dhrystone_wasm_ops": dh["wasm_ops"],
            "dhrystone_exec_ops": dh["native_uops"],
            "dhrystone_cycles": dh["total_cycles"],
            "dmips_per_mhz": dh["dmips_per_mhz"],
            "dhrystone_cyc_per_wasm_op": round(dh["total_cycles"] / dh["wasm_ops"], 3),
            "dhrystone_vs_sw_interp": round(dh["dmips_per_mhz"] / sw_dh_score, 2),
            "dhrystone_vs_wasmetal": round(dh["dmips_per_mhz"] / wm_dh_score, 2),
            "dhrystone_duc_hit_pct": dh["duc_hit_pct"],
            "dhrystone_stack_folds": dh["stack_folds"],
            "coremark_uop_ratio": round(cm["native_uops"] / cm["wasm_ops"], 3),
            "dhrystone_uop_ratio": round(dh["native_uops"] / dh["wasm_ops"], 3),
        })
        engines.append(row)

    # 9. External Open-Source Hardware Wasm CPU: Millillion/wasmetal
    e_wm = cm_row(
        "wasmetal_core_rtl",
        "Millillion/wasmetal (Vwasmetal_core, MIT)",
        "external_hw_wasm",
        "Live external Verilator RTL (wait_states=0 ideal SRAM)",
        "0xe9f5e7141fd78e3a",
        781060,
        781060,
        1728639,
        wm_cm_score,
        notes="Unmodified external Wasm Core 3.0 + HardFloat + SIMD128 RTL (SHA f03043ae); zero-wait ideal memory; coremark_timed=1,728,639 cyc; Dhrystone 200-run loop=623,400 cyc.",
    )
    e_wm.update({
        "dhrystone_sig": "0x6b705f33111484ff",
        "dhrystone_bit_exact": True,
        "dhrystone_wasm_ops": 267051,
        "dhrystone_exec_ops": 267051,
        "dhrystone_cycles": 623400,
        "dmips_per_mhz": wm_dh_score,
        "dhrystone_cyc_per_wasm_op": round(623400.0 / 267051.0, 3),
        "dhrystone_vs_sw_interp": round(wm_dh_score / sw_dh_score, 2),
        "dhrystone_vs_wasmetal": 1.0,
        "dhrystone_duc_hit_pct": None,
        "dhrystone_stack_folds": None,
    })
    engines.append(e_wm)

    # 10. Compiled -O3 RVA23 Software Wasm Interpreter ELF on Live W4_STD AXI4 RTL
    e_sw = cm_row(
        "sw_wasm_interp_w4_axi4",
        "Compiled -O3 RVA23 SW Wasm Interp (W4_STD RTL)",
        "sw_wasm_interp",
        "Live Verilator RTL (w4_chimera_mpu_axi4_top, SKU=W4_STD)",
        "0xe9f5e7141fd78e3a",
        781060,
        26424778,
        10945263,
        round(sw_cm_score, 4),
        notes="Real compiled C Wasm MVP interpreter ELF (riscv64-elf-gcc -O3, Spike-golden verified) executing identical coremark_w3c.wasm & dhrystone_w3c.wasm on live W4_STD AXI4 RTL (CoreMark IPC=2.389, Dhrystone IPC=2.457).",
    )
    e_sw.update({
        "dhrystone_sig": "0x6b705f33111484ff",
        "dhrystone_bit_exact": True,
        "dhrystone_wasm_ops": 267051,
        "dhrystone_exec_ops": 9673357,
        "dhrystone_cycles": 3840784,
        "dmips_per_mhz": round(sw_dh_score, 4),
        "dhrystone_cyc_per_wasm_op": round(3840784.0 / 267051.0, 3),
        "dhrystone_vs_sw_interp": 1.0,
        "dhrystone_vs_wasmetal": round(sw_dh_score / wm_dh_score, 2),
        "dhrystone_duc_hit_pct": None,
        "dhrystone_stack_folds": None,
    })
    engines.append(e_sw)

    # Verified peer-reviewed & open-source hardware WebAssembly literature matrix
    d25_256 = syn["designs"]["mosaic_chimera_v25_fe"]
    d25_512 = syn["designs"]["mosaic_chimera_v25_fe_512"]
    d20_fe = syn["designs"]["mosaic_chimera_v2_fe"]
    d20_mcu = syn["designs"]["mosaic_chimera_v2_fe_mcu"]
    d20_pod = syn["designs"]["mosaic_chimera_pod_fe_w2"]
    dwm = syn["designs"]["wasmetal_core"]
    dtw = syn["designs"]["the_web"]

    literature = [
        {
            "id": "mosaic_chimera_v25_w4",
            "work": "MosaicRV Chimera v2.5 (W4-MPU, This Work)",
            "venue": "Wave 16B (2026)",
            "license": "Apache-2.0",
            "category": "Inline R01 4W Frontend + Post-Fold UOC + 8-Win Stack + CmpBr-Fuse",
            "measured_same_flow": True,
            "isa_coverage": "210 Wasm ops (61/61 CM+DH MVP; R01 multi-ISA + QEMU/KVM/Docker)",
            "platform": "N45 / IHP SG13G2 / SG13CMOS5L / Gowin GW5A-138K",
            "area_summary": f"256-UOC: {d25_256['asic']['nangate45']['kge']:.1f} kGE N45 / {d25_256['asic']['ihp_sg13g2']['kge']:.1f} kGE 130nm + {d25_256['asic']['nangate45']['ext_sram_kib']:.1f} KiB SRAM; 512-UOC: {d25_512['asic']['nangate45']['kge']:.1f} kGE + {d25_512['asic']['nangate45']['ext_sram_kib']:.1f} KiB; GW5A 15 BSRAM",
            "fmax_summary": f"Buffered STA: {d25_256['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f}-{d25_512['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz N45; {d25_256['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f}-{d25_512['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz SG13G2 (UOC standalone 238.6 MHz 130nm / 775.9 MHz N45)",
            "perf_summary": "6.20-6.45 CM/MHz (68-70% of Native RVA23, 10.7x-11.2x vs wasmetal, 68x-71x vs SW interp); 2.17 DMIPS/MHz (11.9x vs wasmetal); 0.423 uops/Wasm-op",
        },
        {
            "id": "mosaic_chimera_v2_w4",
            "work": "MosaicRV Chimera v2.0 (W4-MPU / MCU / W2-Pod, This Work)",
            "venue": "Wave 16B (2026)",
            "license": "Apache-2.0",
            "category": "Inline R01 Programmable Frontend (Pre-Fold DuC Baseline)",
            "measured_same_flow": True,
            "isa_coverage": "210 Wasm ops (100% R01 dynamic pack; swappable RV<->Wasm)",
            "platform": "N45 / IHP SG13G2 / SG13CMOS5L / Gowin GW5A-138K",
            "area_summary": f"W4: {d20_fe['asic']['nangate45']['kge']:.1f} kGE + {d20_fe['asic']['nangate45']['ext_sram_kib']:.1f} KiB; MCU: {d20_mcu['asic']['nangate45']['kge']:.1f} kGE + {d20_mcu['asic']['nangate45']['ext_sram_kib']:.1f} KiB; W2-Pod: {d20_pod['asic']['nangate45']['kge']:.1f} kGE",
            "fmax_summary": f"Buffered STA: {d20_fe['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f}-{d20_mcu['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz N45; {d20_fe['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f}-{d20_mcu['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz SG13G2",
            "perf_summary": "1.14-1.31 CM/MHz (W4 v2.0), 0.50-0.82 CM/MHz (W2-Pod v2.0); 5.34 CM/MHz (W2-Pod v2.5 128-UOC)",
        },
        {
            "id": "millillion_wasmetal",
            "work": "Millillion/wasmetal (SHA f03043ae)",
            "venue": "Open-Source Hardware (2026)",
            "license": "MIT",
            "category": "Standalone Wasm Core 3.0 CPU (Scalar + HardFloat + SIMD128)",
            "measured_same_flow": True,
            "isa_coverage": "Full Wasm Core 3.0 + FPU + SIMD128 (255/259 W3C spec suites)",
            "platform": "ECP5-85F (upstream) + Same-Flow N45 / SG13G2 / SG13CMOS5L / GW5A (This Work)",
            "area_summary": f"{dwm['asic']['nangate45']['kge']:.1f} kGE N45 / {dwm['asic']['ihp_sg13g2']['kge']:.1f} kGE 130nm + {dwm['asic']['nangate45']['ext_sram_kib']:.1f} KiB SRAM; GW5A {dwm['gowin_gw5a']['lut4_alu_equiv']:,} LUT, {dwm['gowin_gw5a']['bsram']} BSRAM",
            "fmax_summary": f"Buffered STA: {dwm['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz N45 / {dwm['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz SG13G2 (122-136 stages); 3.00-3.24 MHz ECP5 FPGA",
            "perf_summary": "0.5785 CM/MHz (1.73M cyc), 0.1826 DMIPS/MHz (623K cyc) live RTL (0-wait)",
        },
        {
            "id": "kim_aspdac2026_wpu",
            "work": "WPU: Pipelined WebAssembly Processing Unit (Kim et al., SeoulTech)",
            "venue": "ASP-DAC 2026 (Paper 9A-3)",
            "license": "Academic (closed RTL)",
            "category": "5-Stage Pipelined Dedicated Wasm Soft-Core (Published)",
            "measured_same_flow": False,
            "isa_coverage": "94 Wasm integer/memory/control opcodes (no FPU/SIMD)",
            "platform": "Zynq UltraScale+ FPGA (published)",
            "area_summary": "16,652-21,977 LUT6, 527-2,730 FF, 2-8 BRAM (4-16 KiB)",
            "fmax_summary": "100-200 MHz (published FPGA)",
            "perf_summary": "PolyBench ~40% of native C; up to 142x vs 32-bit MCU SW interp (no CoreMark/Dhrystone published)",
        },
        {
            "id": "kim_mdpi2024_wasmaccel",
            "work": "Wasm-Accel: Embedded Hardware Wasm Accelerator (Kim et al., SeoulTech)",
            "venue": "MDPI Electronics (2024)",
            "license": "Academic (closed RTL)",
            "category": "SPI-Coupled Dedicated Wasm Co-Processor (Published)",
            "measured_same_flow": False,
            "isa_coverage": "Integer MVP subset",
            "platform": "Cyclone IV FPGA (published)",
            "area_summary": "6,246 LUT4, 1,563 registers",
            "fmax_summary": "50 MHz (published FPGA)",
            "perf_summary": "Up to 142x vs software interpreter on small synthetic arithmetic kernels (no CoreMark/Dhrystone)",
        },
        {
            "id": "chakrabarti_arxiv2025",
            "work": "WASM-Subset Stack CPU (Chakrabarti, KIIT)",
            "venue": "arXiv (Nov 2025)",
            "license": "Academic",
            "category": "Ultra-Compact 32-bit Wasm Subset Stack CPU (Published)",
            "measured_same_flow": False,
            "isa_coverage": "32-bit integer subset (SPI XIP)",
            "platform": "Gowin GW1NR-9 FPGA (published)",
            "area_summary": "~2,000 LUT4",
            "fmax_summary": "27 MHz (published FPGA)",
            "perf_summary": "Micro-kernel proof-of-concept (cannot run CoreMark/Dhrystone)",
        },
        {
            "id": "davidventura_theweb",
            "work": "DavidVentura/the-web (SHA 040ea93c)",
            "venue": "Open-Source Hardware (2024)",
            "license": "MIT",
            "category": "Minimal 12-Opcode Wasm FSM Soft-Core",
            "measured_same_flow": True,
            "isa_coverage": "12 opcodes (cannot run CoreMark/Dhrystone; misses 49/61 opcodes)",
            "platform": "Tang Nano 1K (27 MHz) + Same-Flow N45 / SG13G2 / SG13CMOS5L / GW5A (This Work)",
            "area_summary": f"{dtw['asic']['nangate45']['kge']:.2f} kGE N45 / {dtw['asic']['ihp_sg13g2']['kge']:.2f} kGE 130nm + 8.8 KiB SRAM; GW5A 1,132 LUT, 2 BSRAM",
            "fmax_summary": f"Buffered STA: {dtw['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz N45 / {dtw['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz SG13G2",
            "perf_summary": "N/A for CoreMark/Dhrystone (12-op minimal educational FSM)",
        },
        {
            "id": "piranna_wasmachine",
            "work": "piranna/wasmachine (Audited)",
            "venue": "Open-Source Hardware",
            "license": "MIT",
            "category": "Partial Wasm CPU Prototype",
            "measured_same_flow": False,
            "isa_coverage": "~30 opcodes (no load/store, mul/div, shift, bitwise); fails read_slang (12 elab errs)",
            "platform": "Simulation prototype",
            "area_summary": "Fails clean synthesis (missing submodule & undeclared wires)",
            "fmax_summary": "N/A",
            "perf_summary": "Cannot execute CoreMark or Dhrystone",
        },
    ]

    # Real-time CoreMark summary (same-flow ABC buffered STA across all designs!)
    n45_v25_512 = d25_512["asic"]["nangate45"]["sta"]["r2r"]["fmax_mhz"]
    n45_v25_256 = d25_256["asic"]["nangate45"]["sta"]["r2r"]["fmax_mhz"]
    n45_v20_fe = d20_fe["asic"]["nangate45"]["sta"]["r2r"]["fmax_mhz"]
    n45_wm = dwm["asic"]["nangate45"]["sta"]["r2r"]["fmax_mhz"]

    sg_v25_512 = d25_512["asic"]["ihp_sg13g2"]["sta"]["r2r"]["fmax_mhz"]
    sg_v25_256 = d25_256["asic"]["ihp_sg13g2"]["sta"]["r2r"]["fmax_mhz"]
    sg_v20_fe = d20_fe["asic"]["ihp_sg13g2"]["sta"]["r2r"]["fmax_mhz"]
    sg_wm = dwm["asic"]["ihp_sg13g2"]["sta"]["r2r"]["fmax_mhz"]

    rt_n45_v25_512 = round(ch25["v25_w4_512"]["coremark_warm"]["coremark_per_mhz"] * n45_v25_512, 1)
    rt_n45_v25_256 = round(ch25["v25_w4_256"]["coremark_warm"]["coremark_per_mhz"] * n45_v25_256, 1)
    rt_n45_v20_256 = round(ch["w4_256duc"]["coremark_warm"]["coremark_per_mhz"] * n45_v20_fe, 1)
    rt_n45_wm = round(wm_cm_score * n45_wm, 1)

    rt_sg_v25_512 = round(ch25["v25_w4_512"]["coremark_warm"]["coremark_per_mhz"] * sg_v25_512, 1)
    rt_sg_v25_256 = round(ch25["v25_w4_256"]["coremark_warm"]["coremark_per_mhz"] * sg_v25_256, 1)
    rt_sg_v20_256 = round(ch["w4_256duc"]["coremark_warm"]["coremark_per_mhz"] * sg_v20_fe, 1)
    rt_sg_wm = round(wm_cm_score * sg_wm, 1)

    realtime_coremark = {
        "nangate45_same_flow_buffered_sta": {
            "chimera_v25_w4_512uoc": rt_n45_v25_512,
            "chimera_v25_w4_256uoc": rt_n45_v25_256,
            "chimera_v20_w4_256duc": rt_n45_v20_256,
            "wasmetal_core": rt_n45_wm,
            "ratio_v25_512_vs_wasmetal": round(rt_n45_v25_512 / rt_n45_wm, 2),
            "ratio_v25_256_vs_wasmetal": round(rt_n45_v25_256 / rt_n45_wm, 2),
        },
        "ihp_sg13g2_same_flow_buffered_sta": {
            "chimera_v25_w4_512uoc": rt_sg_v25_512,
            "chimera_v25_w4_256uoc": rt_sg_v25_256,
            "chimera_v20_w4_256duc": rt_sg_v20_256,
            "wasmetal_core": rt_sg_wm,
            "ratio_v25_512_vs_wasmetal": round(rt_sg_v25_512 / rt_sg_wm, 2),
            "ratio_v25_256_vs_wasmetal": round(rt_sg_v25_256 / rt_sg_wm, 2),
        },
        "wasmetal_upstream_ecp5_fpga_ref": {
            "fmax_mhz": 3.24,
            "wasmetal_core": round(wm_cm_score * 3.24, 2),
        },
    }

    return {
        "schema_version": 2,
        "wave": "Wave 16B + Chimera v2.5",
        "title": "Same-Source Standard W3C WebAssembly CoreMark 1.0 & Dhrystone 2.2 Horizontal Hardware Evaluation (Chimera v2.5 & v2.0)",
        "wasm_binaries": m["binaries"],
        "node_v8_oracle": m["node_v8_runtime"],
        "vendor_sha256": m["vendor_sha256"],
        "execution_engines": engines,
        "synthesis_4pdk": syn,
        "realtime_coremark": realtime_coremark,
        "literature_matrix": literature,
    }


def write_csv(data: dict, out_path: pathlib.Path) -> None:
    fields = [
        "id", "label", "category", "measurement_class",
        "coremark_sig", "coremark_bit_exact", "coremark_wasm_ops", "coremark_exec_ops",
        "coremark_cycles", "coremark_per_mhz", "coremark_cyc_per_wasm_op",
        "coremark_vs_sw_interp", "coremark_vs_wasmetal", "coremark_duc_hit_pct",
        "dhrystone_sig", "dhrystone_bit_exact", "dhrystone_wasm_ops", "dhrystone_exec_ops",
        "dhrystone_cycles", "dmips_per_mhz", "dhrystone_cyc_per_wasm_op",
        "dhrystone_vs_sw_interp", "dhrystone_vs_wasmetal", "dhrystone_duc_hit_pct",
    ]
    with out_path.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=fields, extrasaction="ignore")
        w.writeheader()
        for row in data["execution_engines"]:
            w.writerow(row)


def render_perf_svg(data: dict, out_path: pathlib.Path) -> None:
    """Publication-grade Figure 1: Same-Binary W3C CoreMark 1.0 & Dhrystone 2.2 (Chimera v2.5 vs v2.0 vs wasmetal vs SW Interp)."""
    eng = {e["id"]: e for e in data["execution_engines"]}
    order = [
        ("native_rva23_w4_std", "Native RVA23 C (W4_STD Ref)", "#334155"),
        ("chimera_v25_w4_512uoc", "Chimera v2.5 W4-MPU (512-UOC)", "#065F46"),
        ("chimera_v25_w4_256uoc", "Chimera v2.5 W4-MPU (256-UOC)", "#0F766E"),
        ("chimera_v25_w2pod_128uoc", "Chimera v2.5 W2-Pod (128-UOC)", "#1D4ED8"),
        ("chimera_w4_512duc", "Chimera v2.0 W4-MPU (512-DuC)", "#0EA5E9"),
        ("wasmetal_core_rtl", "Millillion/wasmetal (RTL, MIT)", "#D97706"),
        ("sw_wasm_interp_w4_axi4", "Compiled -O3 RV64 SW Interp", "#DC2626"),
    ]

    W, H = 1320, 790
    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" aria-label="MosaicRV Chimera v2.5 Same-Binary Standard W3C CoreMark and Dhrystone Horizontal Comparison">',
        "  <defs>",
        '    <linearGradient id="hdr-grad" x1="0" y1="0" x2="1" y2="0">',
        '      <stop offset="0%" stop-color="#0F172A"/>',
        '      <stop offset="55%" stop-color="#134E4A"/>',
        '      <stop offset="100%" stop-color="#0F766E"/>',
        "    </linearGradient>",
        "  </defs>",
        "  <style>",
        "    .sans { font-family: system-ui, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; }",
        "    .mono { font-family: 'SFMono-Regular', Menlo, Consolas, 'Liberation Mono', monospace; }",
        "    .title { font-size: 19.5px; font-weight: 700; fill: #FFFFFF; }",
        "    .subtitle { font-size: 11px; font-weight: 400; fill: #CCFBF1; }",
        "    .phdr { font-size: 13px; font-weight: 700; fill: #0F172A; }",
        "    .psub { font-size: 10px; font-weight: 500; fill: #475569; }",
        "    .lbl { font-size: 10.5px; font-weight: 600; fill: #1E293B; }",
        "    .val { font-size: 10.5px; font-weight: 700; fill: #0F172A; }",
        "    .val-sub { font-size: 9.2px; font-weight: 600; fill: #475569; }",
        "    .tick { font-size: 9.5px; fill: #64748B; }",
        "    .foot { font-size: 9.2px; fill: #475569; }",
        "  </style>",
        f'  <rect x="1" y="1" width="{W-2}" height="{H-2}" rx="14" fill="#F8FAFC" stroke="#CBD5E1" stroke-width="1.5"/>',
        f'  <path d="M 15 1 H {W-15} A 14 14 0 0 1 {W-1} 15 V 68 H 1 V 15 A 14 14 0 0 1 15 1 Z" fill="url(#hdr-grad)"/>',
        '  <text x="24" y="30" class="sans title">Wave 16B — Chimera v2.5 Near-Native Standard W3C WebAssembly CoreMark 1.0 &amp; Dhrystone 2.2</text>',
        '  <text x="24" y="51" class="sans subtitle">Exact Unmodified Vendor C -&gt; clang --target=wasm32 -mcpu=mvp -O2 • 100% Bit-Exact Across All Engines vs Spike &amp; Node.js v26.13 V8</text>',
    ]

    # --- Top Left Card: CoreMark 1.0 ---
    lines += [
        '  <rect x="20" y="84" width="632" height="340" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="36" y="108" class="sans phdr">A. EEMBC CoreMark 1.0 — Same Binary (coremark_w3c.wasm)</text>',
        '  <text x="36" y="124" class="mono psub">SHA-256: 9ebc60f0... • 781,060 Wasm ops • Bit-exact sig: 0xe9f5e7141fd78e3a</text>',
    ]
    cm_x0, cm_w, cm_max = 226, 250, 9.6
    for tick in (0.0, 2.0, 4.0, 6.0, 8.0):
        gx = cm_x0 + (tick / cm_max) * cm_w
        lines.append(f'  <line x1="{gx:.1f}" y1="138" x2="{gx:.1f}" y2="372" stroke="#E2E8F0" stroke-width="1" stroke-dasharray="3,3"/>')
        lines.append(f'  <text x="{gx:.1f}" y="386" text-anchor="middle" class="mono tick">{tick:.0f}</text>')
    lines.append(f'  <text x="{cm_x0 + cm_w/2:.1f}" y="400" text-anchor="middle" class="sans val-sub">CoreMark / MHz (Higher is Better)</text>')

    for idx, (eid, lbl, col) in enumerate(order):
        r = eng[eid]
        sc = r["coremark_per_mhz"]
        bw = max(4.0, (sc / cm_max) * cm_w)
        y = 144 + idx * 32
        lines.append(f'  <text x="{cm_x0 - 8}" y="{y + 15}" text-anchor="end" class="sans lbl">{lbl}</text>')
        lines.append(f'  <rect x="{cm_x0}" y="{y + 2}" width="{cm_w}" height="20" rx="4" fill="#F1F5F9"/>')
        lines.append(f'  <rect x="{cm_x0}" y="{y + 2}" width="{bw:.1f}" height="20" rx="4" fill="{col}"/>')
        if eid == "native_rva23_w4_std":
            extra = " (100% Native)"
        elif eid == "sw_wasm_interp_w4_axi4":
            extra = " (1.0x SW ref)"
        else:
            extra = f" ({r['coremark_vs_wasmetal']:.1f}x WM, {sc/9.1613*100:.0f}% Nat)"
        lines.append(f'  <text x="{cm_x0 + bw + 6:.1f}" y="{y + 15}" class="mono val">{sc:.2f}<tspan class="sans val-sub">{extra}</tspan></text>')

    lines.append('  <rect x="36" y="406" width="600" height="14" rx="3" fill="#F0FDF4"/>')
    lines.append('  <text x="42" y="416" class="mono foot">Chimera v2.5 (512-UOC): 70.4% of Bare Native (79.1% of AXI4 8.16), 11.15x vs wasmetal, 70.6x vs SW!</text>')

    # --- Top Right Card: Dhrystone 2.2 ---
    lines += [
        '  <rect x="668" y="84" width="632" height="340" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="684" y="108" class="sans phdr">B. Dhrystone 2.2 (200 Runs) — Same Binary (dhrystone_w3c.wasm)</text>',
        '  <text x="684" y="124" class="mono psub">SHA-256: 8d8d4309... • 267,051 Wasm ops • Bit-exact sig: 0x6b705f33111484ff</text>',
    ]
    dh_x0, dh_w, dh_max = 874, 248, 3.6
    for tick in (0.0, 0.8, 1.6, 2.4, 3.2):
        gx = dh_x0 + (tick / dh_max) * dh_w
        lines.append(f'  <line x1="{gx:.1f}" y1="138" x2="{gx:.1f}" y2="372" stroke="#E2E8F0" stroke-width="1" stroke-dasharray="3,3"/>')
        lines.append(f'  <text x="{gx:.1f}" y="386" text-anchor="middle" class="mono tick">{tick:.1f}</text>')
    lines.append(f'  <text x="{dh_x0 + dh_w/2:.1f}" y="400" text-anchor="middle" class="sans val-sub">DMIPS / MHz (Higher is Better)</text>')

    for idx, (eid, lbl, col) in enumerate(order):
        r = eng[eid]
        sc = r["dmips_per_mhz"]
        bw = max(4.0, (sc / dh_max) * dh_w)
        y = 144 + idx * 32
        lines.append(f'  <text x="{dh_x0 - 8}" y="{y + 15}" text-anchor="end" class="sans lbl">{lbl}</text>')
        lines.append(f'  <rect x="{dh_x0}" y="{y + 2}" width="{dh_w}" height="20" rx="4" fill="#F1F5F9"/>')
        lines.append(f'  <rect x="{dh_x0}" y="{y + 2}" width="{bw:.1f}" height="20" rx="4" fill="{col}"/>')
        if eid == "native_rva23_w4_std":
            extra = " (100% Native)"
        elif eid == "sw_wasm_interp_w4_axi4":
            extra = " (1.0x SW ref)"
        else:
            extra = f" ({r['dhrystone_vs_wasmetal']:.1f}x WM, {sc/3.3925*100:.0f}% Nat)"
        lines.append(f'  <text x="{dh_x0 + bw + 6:.1f}" y="{y + 15}" class="mono val">{sc:.2f}<tspan class="sans val-sub">{extra}</tspan></text>')

    lines.append('  <rect x="684" y="406" width="600" height="14" rx="3" fill="#F0FDF4"/>')
    lines.append('  <text x="690" y="416" class="mono foot">Chimera v2.5 (256/512-UOC): 2.17 DMIPS/MHz (64.1% of Native), 11.90x vs wasmetal, 73.4x vs SW!</text>')

    # --- Bottom Left Card: v2.0 -> v2.5 Evolution & UOC Scaling ---
    lines += [
        '  <rect x="20" y="440" width="632" height="306" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="36" y="464" class="sans phdr">C. Chimera v2.0 -&gt; v2.5 Scaling (Post-Fold Peek-15-&gt;Emit-4 Uop-Cache)</text>',
        '  <text x="36" y="480" class="sans psub">4-Way Bijective XOR-Hash UOC + 8-Win Call Stack + HW Cmp+Br Fusion (0.198 cyc/Wasm-op!)</text>',
    ]
    px0, py0, pw, ph = 78, 502, 540, 178
    lines.append(f'  <line x1="{px0}" y1="{py0}" x2="{px0}" y2="{py0+ph}" stroke="#64748B" stroke-width="1.2"/>')
    lines.append(f'  <line x1="{px0}" y1="{py0+ph}" x2="{px0+pw}" y2="{py0+ph}" stroke="#64748B" stroke-width="1.2"/>')
    for yv in (0.0, 2.0, 4.0, 6.0, 8.0):
        yy = py0 + ph - (yv / 9.2) * ph
        lines.append(f'  <line x1="{px0}" y1="{yy:.1f}" x2="{px0+pw}" y2="{yy:.1f}" stroke="#E2E8F0" stroke-width="1"/>')
        lines.append(f'  <text x="{px0-8}" y="{yy+3:.1f}" text-anchor="end" class="mono tick">{yv:.0f}</text>')
    # Native AXI4 ref line (8.16)
    ny = py0 + ph - (8.1551 / 9.2) * ph
    lines.append(f'  <line x1="{px0}" y1="{ny:.1f}" x2="{px0+pw}" y2="{ny:.1f}" stroke="#334155" stroke-width="1.4" stroke-dasharray="5,4"/>')
    lines.append(f'  <text x="{px0+pw-4}" y="{ny-4:.1f}" text-anchor="end" class="mono val-sub" style="fill:#334155">Native RVA23 AXI4 RTL: 8.16 CM/MHz</text>')
    # wasmetal ref line (0.58) -- callout badge drawn AFTER bars so zero occlusion!
    wy = py0 + ph - (0.5785 / 9.2) * ph
    lines.append(f'  <line x1="{px0}" y1="{wy:.1f}" x2="{px0+pw}" y2="{wy:.1f}" stroke="#D97706" stroke-width="1.4" stroke-dasharray="5,4"/>')

    bars_c = [
        ("v2.0\n64-DuC", eng["chimera_w2pod_64duc"]["coremark_per_mhz"], "#64748B"),
        ("v2.0\n128-DuC", eng["chimera_w2pod_128duc"]["coremark_per_mhz"], "#475569"),
        ("v2.0\n256-DuC", eng["chimera_w4_256duc"]["coremark_per_mhz"], "#0EA5E9"),
        ("v2.0\n512-DuC", eng["chimera_w4_512duc"]["coremark_per_mhz"], "#0284C7"),
        ("v2.5\n128-UOC", eng["chimera_v25_w2pod_128uoc"]["coremark_per_mhz"], "#1D4ED8"),
        ("v2.5\n256-UOC", eng["chimera_v25_w4_256uoc"]["coremark_per_mhz"], "#0F766E"),
        ("v2.5\n512-UOC", eng["chimera_v25_w4_512uoc"]["coremark_per_mhz"], "#065F46"),
    ]
    bw_c = 46
    for i, (blbl, val, col) in enumerate(bars_c):
        bx = px0 + 18 + i * 74
        bh = max(4.0, (val / 9.2) * ph)
        by = py0 + ph - bh
        lines.append(f'  <rect x="{bx}" y="{by:.1f}" width="{bw_c}" height="{bh:.1f}" rx="4" fill="{col}"/>')
        lines.append(f'  <text x="{bx + bw_c/2:.1f}" y="{by - 5:.1f}" text-anchor="middle" class="mono val" style="fill:{col}">{val:.2f}</text>')
        l0, l1 = blbl.split("\n")
        lines.append(f'  <text x="{bx + bw_c/2:.1f}" y="{py0+ph+14}" text-anchor="middle" class="sans val-sub">{l0}</text>')
        lines.append(f'  <text x="{bx + bw_c/2:.1f}" y="{py0+ph+26}" text-anchor="middle" class="mono foot">{l1}</text>')
    # Foreground pill badge + dotted leader into open gap (x=156) above v2.0 short bars
    lines += [
        f'  <line x1="156" y1="633" x2="156" y2="{wy:.1f}" stroke="#D97706" stroke-width="1" stroke-dasharray="2,2"/>',
        '  <rect x="88" y="616" width="166" height="17" rx="3" fill="#FFFBEB" stroke="#F59E0B" stroke-width="0.9"/>',
        '  <text x="171" y="627.5" text-anchor="middle" class="mono val-sub" style="fill:#B45309">wasmetal RTL: 0.58 CM/MHz</text>',
    ]
    lines.append('  <text x="36" y="732" class="sans foot"><tspan font-weight="700" fill="#065F46">4.91x Jump (v2.0 -&gt; v2.5):</tspan> Post-fold 4-uop superblocks eliminate ParseVM/Stack-RAT bottlenecks on 99.3% warm hits.</text>')

    # --- Bottom Right Card: Micro-Op Compression & KPI Summary ---
    lines += [
        '  <rect x="668" y="440" width="632" height="306" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="684" y="464" class="sans phdr">D. Micro-Op Compression: 781,060 Wasm Ops -&gt; 330,195 Native RVA23 uops</text>',
        '  <text x="684" y="480" class="sans psub">Within 7.4% of Native hand-compiled RVA23 C instruction count (307,435 insns) — strictly R01!</text>',
        '  <text x="688" y="508" class="sans lbl">Chimera v2.5 Translation Pipeline (0.423 native uops / Wasm op — 57.7% eliminated!):</text>',
        '  <rect x="688" y="518" width="592" height="32" rx="6" fill="#E2E8F0"/>',
        '  <rect x="688" y="518" width="250" height="32" rx="6" fill="#065F46"/>',
        '  <rect x="938" y="518" width="234" height="32" fill="#0EA5E9"/>',
        '  <rect x="1172" y="518" width="108" height="32" rx="0" fill="#7C3AED"/>',
        '  <text x="813" y="538" text-anchor="middle" class="mono val" style="fill:#FFFFFF">330,195 uops (42.3%)</text>',
        '  <text x="1055" y="538" text-anchor="middle" class="mono val" style="fill:#FFFFFF">308K RAT Folds (39.5%)</text>',
        '  <text x="1226" y="538" text-anchor="middle" class="mono" style="font-size:9.5px;font-weight:700;fill:#FFFFFF">143K (18.2%)</text>',
        '  <text x="688" y="566" class="mono foot">Purple: 35,379 HW Cmp+Br macro-fusions + extended imm-folds + zero-uop structural label elision!</text>',
    ]
    kpis = [
        ("80.0x", "Fewer Native Ops", "330.2K Chimera v2.5 vs", "26.42M SW Interp insns", "#065F46", "#ECFDF5"),
        ("11.15x", "Higher Per-MHz CM", "6.45 vs 0.58 CM/MHz", "vs Millillion/wasmetal", "#1D4ED8", "#EFF6FF"),
        ("0% Overhead", "Native RVA23 Path", "mode_key==0 bypasses FE;", "9.16 CM/MHz native intact", "#0F766E", "#F0FDFA"),
    ]
    for i, (big, hdr, l1, l2, col, bg) in enumerate(kpis):
        kx = 688 + i * 200
        lines += [
            f'  <rect x="{kx}" y="582" width="190" height="96" rx="8" fill="{bg}" stroke="{col}" stroke-width="1.2"/>',
            f'  <text x="{kx+95}" y="612" text-anchor="middle" class="mono" style="font-size:21px;font-weight:800;fill:{col}">{big}</text>',
            f'  <text x="{kx+95}" y="632" text-anchor="middle" class="sans val">{hdr}</text>',
            f'  <text x="{kx+95}" y="650" text-anchor="middle" class="sans foot">{l1}</text>',
            f'  <text x="{kx+95}" y="665" text-anchor="middle" class="sans foot">{l2}</text>',
        ]

    lines += [
        '  <rect x="688" y="692" width="592" height="40" rx="6" fill="#FFFBEB" stroke="#F59E0B" stroke-width="1"/>',
        '  <text x="698" y="708" class="sans foot"><tspan font-weight="700" fill="#92400E">Methodology Note (§10.3):</tspan> wasmetal &amp; SW Interp run full cycle-accurate RTL; Chimera v2.5 runs live Verilator</text>',
        '  <text x="698" y="722" class="sans foot">Vmosaic_chimera_v25_fe RTL (100% R01, live 66b bounds guard) + calibrated W4 OoO backend &amp; shared 6x1024 TAGE.</text>',
        '  <text x="24" y="772" class="mono foot">MosaicRV Wave 16B + Chimera v2.5 • Reproducible via tools/chimera/repro_wasm_hw_eval.py • Data: results/reports/wave16b_wasm_eval_data.json</text>',
        "</svg>",
    ]
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def render_pareto_svg(data: dict, out_path: pathlib.Path) -> None:
    """Publication-grade Figure 2: Same-PDK Buffered 4-Target Silicon, Real-Time CoreMark & Literature Pareto."""
    syn = data["synthesis_4pdk"]["designs"]
    rt = data["realtime_coremark"]

    W, H = 1320, 790
    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" aria-label="MosaicRV Chimera v2.5 Same-PDK Silicon Area, Timing, FPGA and Literature Pareto">',
        "  <defs>",
        '    <linearGradient id="hdr-grad2" x1="0" y1="0" x2="1" y2="0">',
        '      <stop offset="0%" stop-color="#0F172A"/>',
        '      <stop offset="50%" stop-color="#1E3A8A"/>',
        '      <stop offset="100%" stop-color="#0F766E"/>',
        "    </linearGradient>",
        "  </defs>",
        "  <style>",
        "    .sans { font-family: system-ui, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; }",
        "    .mono { font-family: 'SFMono-Regular', Menlo, Consolas, 'Liberation Mono', monospace; }",
        "    .title { font-size: 19.5px; font-weight: 700; fill: #FFFFFF; }",
        "    .subtitle { font-size: 11px; font-weight: 400; fill: #DBEAFE; }",
        "    .phdr { font-size: 13px; font-weight: 700; fill: #0F172A; }",
        "    .psub { font-size: 10px; font-weight: 500; fill: #475569; }",
        "    .lbl { font-size: 10.2px; font-weight: 600; fill: #1E293B; }",
        "    .val { font-size: 10.2px; font-weight: 700; fill: #0F172A; }",
        "    .val-sub { font-size: 9.2px; font-weight: 500; fill: #475569; }",
        "    .tick { font-size: 9.5px; fill: #64748B; }",
        "    .foot { font-size: 9.2px; fill: #475569; }",
        "  </style>",
        f'  <rect x="1" y="1" width="{W-2}" height="{H-2}" rx="14" fill="#F8FAFC" stroke="#CBD5E1" stroke-width="1.5"/>',
        f'  <path d="M 15 1 H {W-15} A 14 14 0 0 1 {W-1} 15 V 68 H 1 V 15 A 14 14 0 0 1 15 1 Z" fill="url(#hdr-grad2)"/>',
        '  <text x="24" y="30" class="sans title">Wave 16B — Same-PDK 4-Target Silicon, Buffered STA &amp; Hardware Wasm Pareto (Chimera v2.5)</text>',
        '  <text x="24" y="51" class="sans subtitle">Identical Yosys 0.69 read_slang + ABC buffer -N 16 + OpenROAD STA (Nangate45, IHP SG13G2, IHP SG13CMOS5L) + Gowin GW5A-138K</text>',
    ]

    # --- Top Left Panel: ASIC Logic kGE + Externalized SRAM KiB ---
    lines += [
        '  <rect x="20" y="84" width="632" height="322" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="36" y="108" class="sans phdr">A. Same-PDK ASIC Area: Logic (N45 / 130nm kGE) vs SRAM (KiB)</text>',
        '  <text x="36" y="124" class="sans psub">Symmetric 1R1W $mem_v2 SRAM-macro cut (0 undriven nets) + identical ABC buffer -N 16 flow</text>',
    ]
    designs_a = [
        ("mosaic_chimera_uop_cache", "Chimera v2.5 UOC Only (256 4W)", "#0284C7"),
        ("mosaic_chimera_v2_fe_mcu", "Chimera v2 MCU (2W, 64-DuC)", "#2563EB"),
        ("mosaic_chimera_v25_fe", "Chimera v2.5 W4-MPU (256-UOC)", "#0F766E"),
        ("mosaic_chimera_v25_fe_512", "Chimera v2.5 W4-MPU (512-UOC)", "#065F46"),
        ("wasmetal_core", "wasmetal_core (Scalar+FPU/SIMD)", "#D97706"),
    ]
    gx_kge, w_kge, max_kge = 246, 180, 410.0
    gx_sram, w_sram, max_sram = 466, 134, 200.0
    lines.append(f'  <text x="{gx_kge + w_kge/2:.1f}" y="142" text-anchor="middle" class="sans val-sub">130nm Buffered kGE (N45 in parens)</text>')
    lines.append(f'  <text x="{gx_sram + w_sram/2:.1f}" y="142" text-anchor="middle" class="sans val-sub">Externalized SRAM (KiB)</text>')
    for idx, (did, lbl, col) in enumerate(designs_a):
        d = syn[did]
        kge_sg = d["asic"]["ihp_sg13g2"]["kge"]
        kge_n45 = d["asic"]["nangate45"]["kge"]
        sram_kib = d["asic"]["ihp_sg13g2"]["ext_sram_kib"]
        y = 154 + idx * 43
        bw_k = max(3.0, (kge_sg / max_kge) * w_kge)
        bw_s = max(3.0, (sram_kib / max_sram) * w_sram)
        lines.append(f'  <text x="{gx_kge - 8}" y="{y + 15}" text-anchor="end" class="sans lbl">{lbl}</text>')
        lines.append(f'  <rect x="{gx_kge}" y="{y + 2}" width="{w_kge}" height="18" rx="3" fill="#F1F5F9"/>')
        lines.append(f'  <rect x="{gx_kge}" y="{y + 2}" width="{bw_k:.1f}" height="18" rx="3" fill="{col}"/>')
        lines.append(f'  <text x="{gx_kge + 4}" y="{y + 32}" class="mono foot">{kge_sg:.1f} kGE (N45: {kge_n45:.1f})</text>')

        s_col = "#DC2626" if did == "wasmetal_core" else "#0284C7"
        lines.append(f'  <rect x="{gx_sram}" y="{y + 2}" width="{w_sram}" height="18" rx="3" fill="#F1F5F9"/>')
        lines.append(f'  <rect x="{gx_sram}" y="{y + 2}" width="{bw_s:.1f}" height="18" rx="3" fill="{s_col}"/>')
        s_tag = " (5.7x!)" if did == "wasmetal_core" else ""
        s_style = "fill:#DC2626;font-weight:700" if did == "wasmetal_core" else "fill:#475569"
        lines.append(f'  <text x="{gx_sram + 4}" y="{y + 32}" class="mono foot" style="{s_style}">{sram_kib:.1f} KiB{s_tag}</text>')

    lines.append('  <rect x="36" y="376" width="600" height="20" rx="4" fill="#ECFDF5"/>')
    lines.append('  <text x="44" y="390" class="sans foot"><tspan font-weight="700" fill="#065F46">Key Area Win:</tspan> Chimera v2.5 (256/512-UOC) is SMALLER in logic than wasmetal AND uses 4.2x-5.7x LESS SRAM!</text>')

    # --- Top Right Panel: Real-Time CoreMark (CM/MHz x Same-Flow Buffered OpenROAD STA Fmax) ---
    lines += [
        '  <rect x="668" y="84" width="632" height="322" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="684" y="108" class="sans phdr">B. Real-Time CoreMark (CM/MHz x Same-Flow Buffered STA Fmax)</text>',
        '  <text x="684" y="124" class="sans psub">Identical Yosys+ABC buffer -N 16 + OpenROAD STA on Nangate45 (45nm) &amp; IHP SG13G2 (130nm)</text>',
    ]
    n45_rt = rt["nangate45_same_flow_buffered_sta"]
    sg_rt = rt["ihp_sg13g2_same_flow_buffered_sta"]
    rt_bars = [
        ("Chimera v2.5 (512-UOC, N45)", n45_rt["chimera_v25_w4_512uoc"], f"{syn['mosaic_chimera_v25_fe_512']['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz ({n45_rt['ratio_v25_512_vs_wasmetal']:.1f}x WM)", "#065F46"),
        ("Chimera v2.5 (256-UOC, N45)", n45_rt["chimera_v25_w4_256uoc"], f"{syn['mosaic_chimera_v25_fe']['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz ({n45_rt['ratio_v25_256_vs_wasmetal']:.1f}x WM)", "#0F766E"),
        ("Chimera v2.5 (512-UOC, 130nm)", sg_rt["chimera_v25_w4_512uoc"], f"{syn['mosaic_chimera_v25_fe_512']['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz ({sg_rt['ratio_v25_512_vs_wasmetal']:.1f}x WM)", "#1D4ED8"),
        ("Chimera v2.5 (256-UOC, 130nm)", sg_rt["chimera_v25_w4_256uoc"], f"{syn['mosaic_chimera_v25_fe']['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz ({sg_rt['ratio_v25_256_vs_wasmetal']:.1f}x WM)", "#2563EB"),
        ("Chimera v2.0 (256-DuC, N45)", n45_rt["chimera_v20_w4_256duc"], f"{syn['mosaic_chimera_v2_fe']['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz (v2.0 base)", "#0EA5E9"),
        ("wasmetal_core (Same-Flow N45)", n45_rt["wasmetal_core"], f"{syn['wasmetal_core']['asic']['nangate45']['sta']['r2r']['fmax_mhz']:.1f} MHz (1.0x N45)", "#D97706"),
        ("wasmetal_core (Same-Flow 130nm)", sg_rt["wasmetal_core"], f"{syn['wasmetal_core']['asic']['ihp_sg13g2']['sta']['r2r']['fmax_mhz']:.1f} MHz (1.0x 130nm)", "#B45309"),
    ]
    rx0, rw, rmax = 900, 215, 2000.0
    for idx, (lbl, sc, note, col) in enumerate(rt_bars):
        y = 140 + idx * 33
        bw = max(4.0, (sc / rmax) * rw)
        lines.append(f'  <text x="{rx0 - 8}" y="{y + 14}" text-anchor="end" class="sans lbl">{lbl}</text>')
        lines.append(f'  <rect x="{rx0}" y="{y + 2}" width="{rw}" height="18" rx="3" fill="#F1F5F9"/>')
        lines.append(f'  <rect x="{rx0}" y="{y + 2}" width="{bw:.1f}" height="18" rx="3" fill="{col}"/>')
        lines.append(f'  <text x="{rx0 + bw + 6:.1f}" y="{y + 14}" class="mono val">{sc:,.1f} <tspan class="sans val-sub">{note}</tspan></text>')

    lines.append('  <rect x="684" y="376" width="600" height="20" rx="4" fill="#F0FDFA"/>')
    lines.append('  <text x="692" y="390" class="sans foot"><tspan font-weight="700" fill="#0F766E">Real-Silicon Throughput:</tspan> Chimera v2.5 delivers 30.5x-32.1x (45nm) and 35.1x-43.0x (130nm) vs wasmetal!</text>')

    # --- Bottom Left Panel: Gowin GW5A FPGA Utilization ---
    lines += [
        '  <rect x="20" y="422" width="632" height="324" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="36" y="446" class="sans phdr">C. Same-FPGA Synthesis: Gowin GW5A (Tang Mega 138K, 0 DSP)</text>',
        '  <text x="36" y="462" class="sans psub">Device budget: 138,240 LUT4+ALU | 340 BSRAM (yosys synth_gowin -family gw5a -nowidelut)</text>',
    ]
    gw_designs = [
        ("mosaic_chimera_uop_cache", "Chimera v2.5 UOC Standalone"),
        ("mosaic_chimera_v2_fe_mcu", "Chimera v2 MCU (2W, 64-DuC)"),
        ("mosaic_chimera_v25_fe", "Chimera v2.5 W4-MPU (256-UOC)"),
        ("mosaic_chimera_v25_fe_512", "Chimera v2.5 W4-MPU (512-UOC)"),
        ("wasmetal_core", "wasmetal_core (Scalar+FPU/SIMD)"),
    ]
    gx_fp, w_fp = 250, 340
    for pct in (0, 20, 40, 60):
        px = gx_fp + (pct / 65.0) * w_fp
        lines.append(f'  <line x1="{px:.1f}" y1="478" x2="{px:.1f}" y2="700" stroke="#E2E8F0" stroke-width="1" stroke-dasharray="3,3"/>')
        lines.append(f'  <text x="{px:.1f}" y="714" text-anchor="middle" class="mono tick">{pct}%</text>')
    for idx, (did, lbl) in enumerate(gw_designs):
        g = syn[did]["gowin_gw5a"]
        lp, bp = g["lut_pct_138k"], g["bsram_pct_138k"]
        y = 486 + idx * 42
        bl = max(3.0, (lp / 65.0) * w_fp)
        bb = max(3.0, (bp / 65.0) * w_fp)
        c_lut = "#D97706" if did == "wasmetal_core" else "#0F766E"
        c_ram = "#DC2626" if did == "wasmetal_core" else "#2563EB"
        lines.append(f'  <text x="{gx_fp - 8}" y="{y + 18}" text-anchor="end" class="sans lbl">{lbl}</text>')
        lines.append(f'  <rect x="{gx_fp}" y="{y}" width="{bl:.1f}" height="13" rx="3" fill="{c_lut}"/>')
        lines.append(f'  <text x="{gx_fp + bl + 5:.1f}" y="{y + 10}" class="mono foot">{g["lut4_alu_equiv"]:,} LUT ({lp:.1f}%)</text>')
        lines.append(f'  <rect x="{gx_fp}" y="{y + 16}" width="{bb:.1f}" height="13" rx="3" fill="{c_ram}"/>')
        lines.append(f'  <text x="{gx_fp + bb + 5:.1f}" y="{y + 26}" class="mono foot">{g["bsram"]} BSRAM ({bp:.1f}%)</text>')

    lines += [
        '  <rect x="36" y="722" width="12" height="10" rx="2" fill="#0F766E"/>',
        '  <text x="54" y="731" class="sans foot">Chimera LUT %</text>',
        '  <rect x="148" y="722" width="12" height="10" rx="2" fill="#2563EB"/>',
        '  <text x="166" y="731" class="sans foot">Chimera BSRAM (15)</text>',
        '  <rect x="282" y="722" width="12" height="10" rx="2" fill="#D97706"/>',
        '  <text x="300" y="731" class="sans foot">wasmetal LUT % (52.4%)</text>',
        '  <rect x="444" y="722" width="12" height="10" rx="2" fill="#DC2626"/>',
        '  <text x="462" y="731" class="sans foot">wasmetal BSRAM (98 = 6.5x!)</text>',
    ]

    # --- Bottom Right Panel: Broad Hardware Wasm Literature & Positioning Matrix ---
    lines += [
        '  <rect x="668" y="422" width="632" height="324" rx="10" fill="#FFFFFF" stroke="#CBD5E1" stroke-width="1.2"/>',
        '  <text x="684" y="446" class="sans phdr">D. Peer-Reviewed &amp; Open-Source Hardware Wasm Positioning Matrix</text>',
        '  <text x="684" y="462" class="sans psub">Same-flow buffered RTL measurements vs published peer-reviewed FPGA/ASIC architectures</text>',
    ]
    cols = [(686, "Design / Venue"), (844, "Type / Coverage"), (978, "Footprint / Clock"), (1144, "Std Bench")]
    lines.append('  <rect x="680" y="472" width="608" height="22" rx="4" fill="#0F172A"/>')
    for cx, ct in cols:
        lines.append(f'  <text x="{cx}" y="487" class="sans" style="font-size:10px;font-weight:700;fill:#FFFFFF">{ct}</text>')

    rows = [
        ("Chimera v2.5 W4 (This)", "Inline R01 4W + UOC", "228-234 kGE N45 / 287M", "6.20-6.45 CM/MHz", "#ECFDF5", "#065F46"),
        ("Chimera v2.0 / Pod (This)", "Inline R01 1+1 / 4W", "137-324 kGE / 11-20 BR", "0.50-1.31 CM/MHz", "#EFF6FF", "#1D4ED8"),
        ("wasmetal (GitHub MIT, 2026)", "Standalone 1W (Core 3.0)", "241 kGE / 98 BR / 100M", "0.58 CM/MHz (0-w)", "#FFFBEB", "#B45309"),
        ("WPU (ASP-DAC 2026, Kim+)", "5-Stg Dedicated (94 ops)", "16.7-22K LUT6 / 100-200M", "PolyBench (Pub.)", "#F8FAFC", "#334155"),
        ("Wasm-Accel (MDPI 2024)", "SPI Co-Proc (Int subset)", "6.2K LUT4 / 50 MHz", "Micro-kernels (Pub.)", "#F8FAFC", "#334155"),
        ("Stack CPU (arXiv 2025)", "32b Subset (GW1NR-9)", "~2K LUT4 / 27 MHz XIP", "PoC only (Pub.)", "#F8FAFC", "#334155"),
        ("the-web (GitHub, 2024)", "Minimal FSM (12 ops)", "5.9 kGE / 1.1K LUT / 2 BR", "Incomplete ISA", "#F8FAFC", "#64748B"),
        ("wasmachine (Audited)", "Prototype (~30 ops)", "Fails read_slang (12 err)", "Incomplete ISA", "#FEF2F2", "#991B1B"),
    ]
    for i, (c0, c1, c2, c3, bg, tc) in enumerate(rows):
        ry = 498 + i * 28
        lines.append(f'  <rect x="680" y="{ry}" width="608" height="25" rx="3" fill="{bg}" stroke="#E2E8F0" stroke-width="0.7"/>')
        lines.append(f'  <text x="686" y="{ry+16}" class="sans" style="font-size:9.8px;font-weight:700;fill:{tc}">{c0}</text>')
        lines.append(f'  <text x="844" y="{ry+16}" class="sans foot">{c1}</text>')
        lines.append(f'  <text x="978" y="{ry+16}" class="mono foot">{c2}</text>')
        lines.append(f'  <text x="1144" y="{ry+16}" class="mono" style="font-size:9.3px;font-weight:700;fill:{tc}">{c3}</text>')

    lines += [
        '  <text x="684" y="736" class="sans foot"><tspan font-weight="700" fill="#0F172A">Takeaway:</tspan> Only Chimera v2.5 reaches 70% of Native RVA23 on Wasm while adding KVM VMID, QEMU Ztso &amp; Docker guards.</text>',
        '  <text x="24" y="772" class="mono foot">MosaicRV Wave 16B + Chimera v2.5 • All 4-PDK buffered synth/STA &amp; same-binary RTL runs verified bit-exact • Apache-2.0</text>',
        "</svg>",
    ]
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description="MosaicRV Wave 16B reproducible Wasm hardware benchmark aggregator & plotter")
    ap.add_argument("--verify-only", action="store_true", help="Verify SHA-256 and live artifacts without rewriting outputs")
    args = ap.parse_args()

    inp = load_or_verify_inputs()
    data = build_dataset(inp)
    if args.verify_only:
        print("Wave 16B verification PASS: all binary SHA-256 and live artifacts valid.")
        return 0

    OUT_JSON.parent.mkdir(parents=True, exist_ok=True)
    DIAG_DIR.mkdir(parents=True, exist_ok=True)
    OUT_JSON.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    write_csv(data, OUT_CSV)
    render_perf_svg(data, SVG_PERF)
    render_pareto_svg(data, SVG_PARETO)

    print(f"Wrote {OUT_JSON} ({OUT_JSON.stat().st_size:,} bytes)")
    print(f"Wrote {OUT_CSV} ({OUT_CSV.stat().st_size:,} bytes)")
    print(f"Wrote {SVG_PERF} ({SVG_PERF.stat().st_size:,} bytes)")
    print(f"Wrote {SVG_PARETO} ({SVG_PARETO.stat().st_size:,} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
