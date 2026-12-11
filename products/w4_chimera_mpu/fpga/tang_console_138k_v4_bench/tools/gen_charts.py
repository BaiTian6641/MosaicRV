#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pure-Python Publication-Grade SVG Chart Generator for Tang Console 138K v4.
Reads the 7 raw CSV datasets in `results/csv/` and produces 6 clean vector SVG
charts in `results/charts/` with zero external dependencies (no matplotlib!).
"""

from __future__ import annotations

import csv
import html
import math
import os
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEMO_DIR   = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
CSV_DIR    = os.path.join(DEMO_DIR, "results", "csv")
CHART_DIR  = os.path.join(DEMO_DIR, "results", "charts")

PALETTE = {
    "bg":        "#0B1020",
    "panel":     "#121A2E",
    "grid":      "#223052",
    "axis":      "#64748B",
    "text":      "#E2E8F0",
    "subtext":   "#94A3B8",
    "native":    "#38BDF8",  # Sky blue
    "l0_off":    "#64748B",  # Slate
    "chim_wasm": "#10B981",  # Emerald
    "chim_t2":   "#A855F7",  # Purple
    "wasm3":     "#F59E0B",  # Amber
    "red":       "#EF4444",  # Red
    "cyan":      "#22D3EE",  # Cyan
    "pink":      "#EC4899",  # Pink
}


def read_csv(name: str) -> list[dict[str, str]]:
    path = os.path.join(CSV_DIR, name)
    if not os.path.exists(path):
        return []
    with open(path, newline="") as f:
        return list(csv.DictReader(f))


def svg_header(w: int, h: int, title: str, subtitle: str) -> list[str]:
    return [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{w}" height="{h}" viewBox="0 0 {w} {h}">',
        f'<rect width="{w}" height="{h}" fill="{PALETTE["bg"]}" rx="10"/>',
        f'<text x="28" y="34" fill="{PALETTE["text"]}" font-family="ui-sans-serif,system-ui,sans-serif" '
        f'font-size="18" font-weight="700">{html.escape(title)}</text>',
        f'<text x="28" y="54" fill="{PALETTE["subtext"]}" font-family="ui-sans-serif,system-ui,sans-serif" '
        f'font-size="12">{html.escape(subtitle)}</text>',
    ]


def write_svg(filename: str, lines: list[str]) -> str:
    os.makedirs(CHART_DIR, exist_ok=True)
    lines.append("</svg>")
    path = os.path.join(CHART_DIR, filename)
    with open(path, "w") as f:
        f.write("\n".join(lines) + "\n")
    return path


def chart1_coremark_dhrystone_4way() -> str:
    rows = read_csv("coremark_dhrystone_4way.csv")
    w, h = 920, 480
    out = svg_header(
        w, h,
        "Chart 1: Standard CoreMark 1.0 & Dhrystone 2.2 — 4-Way Cross-ISA Silicon Performance",
        "Tang Console 138K GW5AST-138 @ 25.00 MHz | 2 KiB L0 + 64 KiB 5-cyc L2 + 1 GiB DDR3 | Bit-Exact vs Spike & V8",
    )
    eng_order = [
        ("native_l0_on",      "Native RV64IMAC (-O2)", PALETTE["native"]),
        ("chimera_wasm_hw",   "Chimera-Nano HW Wasm",  PALETTE["chim_wasm"]),
        ("chimera_thumb2_hw", "Chimera-Nano HW Thumb2",PALETTE["chim_t2"]),
        ("wasm3_mit",         "Upstream wasm3 (MIT)",  PALETTE["wasm3"]),
    ]
    data = {(r["benchmark"], r["engine"]): float(r["score_per_mhz"]) for r in rows}
    cycs = {(r["benchmark"], r["engine"]): int(r["exec_cyc"]) for r in rows}

    # Two side-by-side panels: CoreMark/MHz (left) & DMIPS/MHz (right)
    panels = [
        ("coremark",  "EEMBC CoreMark 1.0 (CoreMark/MHz)", 50,  430),
        ("dhrystone", "Dhrystone 2.2 (DMIPS/MHz)",         490, 870),
    ]
    y_top, y_bot = 110, 395
    plot_h = y_bot - y_top

    # Legend
    lx = 28
    for _, lbl, col in eng_order:
        out.append(f'<rect x="{lx}" y="70" width="12" height="12" fill="{col}" rx="2"/>')
        out.append(f'<text x="{lx + 18}" y="80" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="11">{html.escape(lbl)}</text>')
        lx += 210

    for bench, ptitle, x0, x1 in panels:
        pw = x1 - x0
        out.append(f'<rect x="{x0}" y="{y_top - 10}" width="{pw}" height="{plot_h + 20}" fill="{PALETTE["panel"]}" rx="6"/>')
        out.append(f'<text x="{x0 + pw/2:.1f}" y="{y_top + 8}" text-anchor="middle" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="13" font-weight="600">{html.escape(ptitle)}</text>')
        vals = [data.get((bench, e), 0.0) for e, _, _ in eng_order]
        vmax = max(vals) if vals and max(vals) > 0 else 1.0
        vmax_nice = vmax * 1.22

        # Gridlines
        for g in range(5):
            yv = y_bot - (plot_h - 30) * g / 4.0
            tick = vmax_nice * g / 4.0
            out.append(f'<line x1="{x0 + 38}" y1="{yv:.1f}" x2="{x1 - 12}" y2="{yv:.1f}" stroke="{PALETTE["grid"]}" stroke-dasharray="3,3"/>')
            out.append(f'<text x="{x0 + 34}" y="{yv + 4:.1f}" text-anchor="end" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">{tick:.2f}</text>')

        bw = (pw - 70) / len(eng_order)
        for i, (eng, lbl, col) in enumerate(eng_order):
            val = data.get((bench, eng), 0.0)
            cyc = cycs.get((bench, eng), 0)
            bh = (val / vmax_nice) * (plot_h - 30)
            bx = x0 + 46 + i * bw + 6
            by = y_bot - bh
            out.append(f'<rect x="{bx:.1f}" y="{by:.1f}" width="{bw - 14:.1f}" height="{bh:.1f}" fill="{col}" rx="4"/>')
            out.append(f'<text x="{bx + (bw-14)/2:.1f}" y="{by - 6:.1f}" text-anchor="middle" fill="{PALETTE["text"]}" font-family="monospace" font-size="11" font-weight="700">{val:.3f}</text>')
            short = lbl.split()[-1]
            out.append(f'<text x="{bx + (bw-14)/2:.1f}" y="{y_bot + 16}" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="ui-sans-serif,sans-serif" font-size="10">{html.escape(short)}</text>')
            out.append(f'<text x="{bx + (bw-14)/2:.1f}" y="{y_bot + 30}" text-anchor="middle" fill="{PALETTE["axis"]}" font-family="monospace" font-size="9">{cyc/1e6:.2f}M cyc</text>')

    # Speedup annotation footer
    cm_m3 = cycs.get(("coremark", "wasm3_mit"), 0)
    cm_hw = cycs.get(("coremark", "chimera_wasm_hw"), 1)
    dh_m3 = cycs.get(("dhrystone", "wasm3_mit"), 0)
    dh_hw = cycs.get(("dhrystone", "chimera_wasm_hw"), 1)
    note = (f"Chimera-Nano HW Wasm vs Unmodified wasm3 (MIT): "
            f"CoreMark {cm_m3/cm_hw:.2f}x faster | Dhrystone {dh_m3/dh_hw:.2f}x faster (exact same .wasm binaries!)")
    out.append(f'<text x="460" y="458" text-anchor="middle" fill="{PALETTE["chim_wasm"]}" font-family="ui-sans-serif,sans-serif" font-size="12" font-weight="600">{html.escape(note)}</text>')
    return write_svg("chart1_coremark_dhrystone_4way.svg", out)


def chart2_native_l0_on_off() -> str:
    rows = read_csv("native_l0_ablation.csv")
    w, h = 860, 440
    out = svg_header(
        w, h,
        "Chart 2: Native RV64IMAC CoreMark & Dhrystone — Canonical 2 KiB Tile-L0 ON vs OFF",
        "Holding 64 KiB Write-Back L2 @ 5-cycle hit latency + real 1 GiB DDR3 constant (2-cycle L0 warm hit)",
    )
    by_key = {(r["benchmark"], r["l0_state"]): r for r in rows}
    y_top, y_bot = 110, 355
    plot_h = y_bot - y_top

    out.append(f'<rect x="30" y="70" width="12" height="12" fill="{PALETTE["chim_wasm"]}" rx="2"/>')
    out.append(f'<text x="48" y="80" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="11">2 KiB mosaic_tile_l0 = ON (2-cyc hit)</text>')
    out.append(f'<rect x="310" y="70" width="12" height="12" fill="{PALETTE["l0_off"]}" rx="2"/>')
    out.append(f'<text x="328" y="80" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="11">L0 = OFF (direct 5-cyc 64 KiB L2)</text>')

    panels = [
        ("coremark",  "Native CoreMark 1.0 (Cycles, Lower=Better)",  55,  415),
        ("dhrystone", "Native Dhrystone 2.2 (Cycles, Lower=Better)", 465, 825),
    ]
    for bench, ptitle, x0, x1 in panels:
        pw = x1 - x0
        out.append(f'<rect x="{x0}" y="{y_top - 10}" width="{pw}" height="{plot_h + 20}" fill="{PALETTE["panel"]}" rx="6"/>')
        out.append(f'<text x="{x0 + pw/2:.1f}" y="{y_top + 8}" text-anchor="middle" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="12" font-weight="600">{html.escape(ptitle)}</text>')
        r_on  = by_key.get((bench, "L0_ON_2KiB"), {})
        r_off = by_key.get((bench, "L0_OFF"), {})
        c_on  = int(r_on.get("exec_cyc", 0))
        c_off = int(r_off.get("exec_cyc", 0))
        vmax  = max(c_on, c_off, 1) * 1.25
        for i, (lbl, c, col) in enumerate([("L0=ON (2 KiB)", c_on, PALETTE["chim_wasm"]), ("L0=OFF (5-cyc L2)", c_off, PALETTE["l0_off"])]):
            bh = (c / vmax) * (plot_h - 45)
            bx = x0 + 60 + i * 130
            by = y_bot - bh
            out.append(f'<rect x="{bx}" y="{by:.1f}" width="92" height="{bh:.1f}" fill="{col}" rx="4"/>')
            out.append(f'<text x="{bx + 46}" y="{by - 6:.1f}" text-anchor="middle" fill="{PALETTE["text"]}" font-family="monospace" font-size="11" font-weight="700">{c:,}</text>')
            out.append(f'<text x="{bx + 46}" y="{y_bot + 16}" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="ui-sans-serif,sans-serif" font-size="10">{html.escape(lbl)}</text>')
        sp = float(r_on.get("l0_speedup_vs_off", 1.0)) if r_on else 1.0
        hp = float(r_on.get("l0_hit_pct", 0.0)) if r_on else 0.0
        out.append(f'<text x="{x0 + pw/2:.1f}" y="{y_bot + 38}" text-anchor="middle" fill="{PALETTE["cyan"]}" font-family="ui-sans-serif,sans-serif" font-size="12" font-weight="700">L0 Speedup: {sp:.2f}x | L0 Hit Rate: {hp:.1f}%</text>')
    return write_svg("chart2_native_l0_on_off.svg", out)


def chart3_multi_isa_wasm_thumb2_native() -> str:
    rows = read_csv("multi_isa_wasm_thumb2_native.csv")
    w, h = 940, 520
    out = svg_header(
        w, h,
        "Chart 3: Multi-ISA Execution Spectrum — Native RV64IMAC vs Chimera-Nano HW (Wasm/Thumb-2) vs wasm3",
        "Log-scale cycle counts across 10 workloads on the exact same R01==0 silicon (lower is faster)",
    )
    workloads = ["coremark", "dhrystone", "3d_cube", "vec_simd", "sieve_crc", "matmul_int", "fib25", "dot64", "crc32c", "bsort32"]
    present_wl = [wl for wl in workloads if any(r["workload"] == wl for r in rows)]
    eng_colors = {
        "native_rv64":       PALETTE["native"],
        "native_rvv128":     PALETTE["cyan"],
        "chimera_wasm_v128": "#34D399",
        "chimera_wasm_hw":   PALETTE["chim_wasm"],
        "chimera_thumb2_hw": PALETTE["chim_t2"],
        "wasm3_mit":         PALETTE["wasm3"],
    }
    by_wl: dict[str, list[dict[str, str]]] = {wl: [] for wl in present_wl}
    for r in rows:
        if r["workload"] in by_wl and r["engine"] in eng_colors:
            by_wl[r["workload"]].append(r)

    lx = 28
    for e, c in eng_colors.items():
        out.append(f'<rect x="{lx}" y="70" width="11" height="11" fill="{c}" rx="2"/>')
        out.append(f'<text x="{lx + 15}" y="80" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="10">{e}</text>')
        lx += 148

    x0, x1, y0, y1 = 120, 900, 100, 485
    out.append(f'<rect x="{x0}" y="{y0}" width="{x1 - x0}" height="{y1 - y0}" fill="{PALETTE["panel"]}" rx="6"/>')
    log_min, log_max = 2.0, 8.5  # 10^2 .. 3e8 cycles
    for exp in range(2, 9):
        gx = x0 + (exp - log_min) / (log_max - log_min) * (x1 - x0 - 20)
        out.append(f'<line x1="{gx:.1f}" y1="{y0}" x2="{gx:.1f}" y2="{y1}" stroke="{PALETTE["grid"]}" stroke-dasharray="3,3"/>')
        out.append(f'<text x="{gx:.1f}" y="{y1 + 16}" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">10^{exp}</text>')

    row_h = (y1 - y0 - 16) / max(len(present_wl), 1)
    for wi, wl in enumerate(present_wl):
        ry = y0 + 10 + wi * row_h
        out.append(f'<text x="{x0 - 10}" y="{ry + row_h/2 + 4:.1f}" text-anchor="end" fill="{PALETTE["text"]}" font-family="monospace" font-size="11" font-weight="600">{html.escape(wl)}</text>')
        items = by_wl[wl]
        bh = max(4.0, (row_h - 8) / max(len(items), 1) - 1.5)
        for bi, it in enumerate(items):
            cyc = max(int(it["exec_cyc"]), 100)
            lv = max(log_min, min(log_max, math.log10(cyc)))
            bw = (lv - log_min) / (log_max - log_min) * (x1 - x0 - 20)
            by = ry + 3 + bi * (bh + 1.5)
            col = eng_colors.get(it["engine"], PALETTE["axis"])
            out.append(f'<rect x="{x0}" y="{by:.1f}" width="{bw:.1f}" height="{bh:.1f}" fill="{col}" rx="2"/>')
            out.append(f'<text x="{x0 + bw + 5:.1f}" y="{by + bh - 1:.1f}" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="9">{cyc:,}</text>')
    return write_svg("chart3_multi_isa_wasm_thumb2_native.svg", out)


def chart4_cache_hierarchy_stress() -> str:
    rows = read_csv("cache_stress_sweep.csv")
    w, h = 940, 480
    out = svg_header(
        w, h,
        "Chart 4: 4-Combo Memory Hierarchy Latency Sweep (512 B .. 1 MiB Pointer Chase @ L2_LAT=5)",
        "Exposing 2 KiB Canonical Tile-L0 knee, 64 KiB Write-Back L2 knee, and real 1 GiB H5TQ4G63EFR-RDC DDR3 floor",
    )
    tiers = [
        ("T0_L0OFF_L2OFF", "T0: L0=OFF L2=OFF (Raw DDR3)",       PALETTE["red"]),
        ("T1_L0ON_L2OFF",  "T1: L0=ON (2KiB) L2=OFF",            PALETTE["wasm3"]),
        ("T2_L0OFF_L2ON",  "T2: L0=OFF L2=ON (64KiB @ 5-cyc)",   PALETTE["native"]),
        ("T3_L0ON_L2ON",   "T3: L0=ON + L2=ON (Full Hierarchy)", PALETTE["chim_wasm"]),
    ]
    pts: dict[str, list[tuple[int, float]]] = {t: [] for t, _, _ in tiers}
    for r in rows:
        if r.get("kind") == "ptr_chase" and r.get("tier") in pts:
            pts[r["tier"]].append((int(r["ws_bytes"]), float(r["cyc_per_op"])))
    for t in pts:
        pts[t].sort()

    lx = 28
    for _, lbl, col in tiers:
        out.append(f'<rect x="{lx}" y="70" width="12" height="4" fill="{col}" rx="1"/>')
        out.append(f'<text x="{lx + 16}" y="76" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="10">{html.escape(lbl)}</text>')
        lx += 225

    x0, x1, y0, y1 = 75, 905, 98, 420
    out.append(f'<rect x="{x0}" y="{y0}" width="{x1 - x0}" height="{y1 - y0}" fill="{PALETTE["panel"]}" rx="6"/>')
    all_ws = sorted({ws for plist in pts.values() for ws, _ in plist}) or [512, 1048576]
    all_y  = [y for plist in pts.values() for _, y in plist] or [50.0]
    lx_min = math.log2(min(all_ws))
    lx_max = math.log2(max(all_ws)) if max(all_ws) > min(all_ws) else lx_min + 1.0
    ymax   = max(all_y) * 1.15

    # Vertical knee markers: 2 KiB L0 & 64 KiB L2
    for kb, klbl in ((2048, "2 KiB L0"), (65536, "64 KiB L2")):
        if min(all_ws) <= kb <= max(all_ws):
            kx = x0 + (math.log2(kb) - lx_min) / (lx_max - lx_min) * (x1 - x0)
            out.append(f'<line x1="{kx:.1f}" y1="{y0}" x2="{kx:.1f}" y2="{y1}" stroke="{PALETTE["cyan"]}" stroke-width="1.2" stroke-dasharray="5,4"/>')
            out.append(f'<text x="{kx + 5:.1f}" y="{y0 + 16}" fill="{PALETTE["cyan"]}" font-family="ui-sans-serif,sans-serif" font-size="10" font-weight="700">{klbl}</text>')

    for g in range(6):
        gy = y1 - (y1 - y0 - 15) * g / 5.0
        yv = ymax * g / 5.0
        out.append(f'<line x1="{x0}" y1="{gy:.1f}" x2="{x1}" y2="{gy:.1f}" stroke="{PALETTE["grid"]}" stroke-dasharray="3,3"/>')
        out.append(f'<text x="{x0 - 8}" y="{gy + 4:.1f}" text-anchor="end" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">{yv:.0f}</text>')

    for ws in all_ws:
        px = x0 + (math.log2(ws) - lx_min) / (lx_max - lx_min) * (x1 - x0)
        lbl = f"{ws}B" if ws < 1024 else (f"{ws//1024}K" if ws < 1048576 else f"{ws//1048576}M")
        out.append(f'<text x="{px:.1f}" y="{y1 + 18}" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="9">{lbl}</text>')

    for t, _, col in tiers:
        pl = pts[t]
        if not pl:
            continue
        coords = []
        for ws, cpo in pl:
            px = x0 + (math.log2(ws) - lx_min) / (lx_max - lx_min) * (x1 - x0)
            py = y1 - (cpo / ymax) * (y1 - y0 - 15)
            coords.append((px, py))
        d = " ".join(f"{'M' if i == 0 else 'L'}{px:.1f},{py:.1f}" for i, (px, py) in enumerate(coords))
        out.append(f'<path d="{d}" fill="none" stroke="{col}" stroke-width="2.5"/>')
        for px, py in coords:
            out.append(f'<circle cx="{px:.1f}" cy="{py:.1f}" r="3.5" fill="{col}"/>')

    out.append(f'<text x="20" y="265" transform="rotate(-90 20 265)" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="ui-sans-serif,sans-serif" font-size="11">Cycles / Random 64B-Line Access</text>')
    out.append(f'<text x="490" y="458" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="ui-sans-serif,sans-serif" font-size="11">Working-Set Footprint (Bytes, Log2 Scale)</text>')
    return write_svg("chart4_cache_hierarchy_stress.svg", out)


def chart5_freertos_realtime_jitter() -> str:
    rows = read_csv("freertos_realtime_bench.csv")
    w, h = 920, 460
    out = svg_header(
        w, h,
        "Chart 5: Unmodified FreeRTOS-Kernel Real-Time Determinism (Idle & Under Wasm/Thumb-2 Load)",
        "1 kHz CLINT Tick ISR Entry Jitter (min/avg/p95/p99/max) & Kernel Primitive Latencies (cycles & us @ 25.00 MHz)",
    )
    by_m = {r["metric"]: r for r in rows}
    order = [
        ("isr_jitter_idle",        "1kHz ISR Jitter (Idle)"),
        ("isr_jitter_wasm_load",   "1kHz ISR Jitter (Wasm Load)"),
        ("isr_jitter_thumb2_load", "1kHz ISR Jitter (Thumb-2)"),
        ("sem_from_isr_wakeup",    "FromISR Sem Wakeup"),
        ("task_yield_ctx_switch",  "taskYIELD Ctx Switch"),
        ("queue_send_recv",        "xQueue Send+Recv"),
        ("mutex_take_give",        "Mutex Take+Give"),
        ("mutex_prio_inherit",     "Mutex Priority Inherit"),
    ]
    present = [(k, lbl) for k, lbl in order if k in by_m]
    x0, x1, y0, y1 = 215, 880, 92, 415
    out.append(f'<rect x="{x0}" y="{y0}" width="{x1 - x0}" height="{y1 - y0}" fill="{PALETTE["panel"]}" rx="6"/>')
    vmax = max([float(by_m[k]["max_us"]) for k, _ in present] + [10.0]) * 1.18

    for g in range(6):
        gx = x0 + (x1 - x0 - 20) * g / 5.0
        uv = vmax * g / 5.0
        out.append(f'<line x1="{gx:.1f}" y1="{y0}" x2="{gx:.1f}" y2="{y1}" stroke="{PALETTE["grid"]}" stroke-dasharray="3,3"/>')
        out.append(f'<text x="{gx:.1f}" y="{y1 + 18}" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">{uv:.1f} us</text>')

    rh = (y1 - y0 - 16) / max(len(present), 1)
    for i, (k, lbl) in enumerate(present):
        r = by_m[k]
        ry = y0 + 10 + i * rh
        avg_us = float(r["avg_us"])
        p99_us = float(r["p99_us"])
        max_us = float(r["max_us"])
        out.append(f'<text x="{x0 - 10}" y="{ry + rh/2 + 4:.1f}" text-anchor="end" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="11">{html.escape(lbl)}</text>')
        w_max = (max_us / vmax) * (x1 - x0 - 20)
        w_p99 = (p99_us / vmax) * (x1 - x0 - 20)
        w_avg = (avg_us / vmax) * (x1 - x0 - 20)
        bh = max(10.0, rh - 14)
        by = ry + (rh - bh) / 2.0
        out.append(f'<rect x="{x0}" y="{by:.1f}" width="{w_max:.1f}" height="{bh:.1f}" fill="{PALETTE["wasm3"]}" opacity="0.45" rx="3"/>')
        out.append(f'<rect x="{x0}" y="{by:.1f}" width="{w_p99:.1f}" height="{bh:.1f}" fill="{PALETTE["native"]}" opacity="0.75" rx="3"/>')
        out.append(f'<rect x="{x0}" y="{by:.1f}" width="{w_avg:.1f}" height="{bh:.1f}" fill="{PALETTE["chim_wasm"]}" rx="3"/>')
        txt = f"avg {avg_us:.1f}us / p99 {p99_us:.1f}us / max {max_us:.1f}us ({r['avg_cyc']} cyc)"
        out.append(f'<text x="{x0 + w_max + 8:.1f}" y="{by + bh/2 + 4:.1f}" fill="{PALETTE["text"]}" font-family="monospace" font-size="10">{html.escape(txt)}</text>')

    out.append(f'<text x="545" y="448" text-anchor="middle" fill="{PALETTE["subtext"]}" font-family="ui-sans-serif,sans-serif" font-size="11">Green = Average | Blue = p99 | Amber = Max (Latency in Microseconds @ 25.00 MHz)</text>')
    return write_svg("chart5_freertos_realtime_jitter.svg", out)


def chart6_security_and_gba_summary() -> str:
    sec_rows = read_csv("security_injection_matrix.csv")
    gba_rows = read_csv("gba_wasm_ultimate_stress.csv")
    w, h = 940, 500
    out = svg_header(
        w, h,
        "Chart 6: Symmetric 6-Attack Security Matrix & Ultimate GBA-in-Wasm Stress Results",
        "Live physical silicon verdicts (Native RV64IMAC vs wasm3 MIT vs Chimera-Nano HW) + jsmolka/gba-tests",
    )

    # Top panel: 6 x 3 Security Matrix
    out.append(f'<rect x="28" y="74" width="884" height="245" fill="{PALETTE["panel"]}" rx="8"/>')
    out.append(f'<text x="44" y="96" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="13" font-weight="700">Symmetric 6-Attack Security &amp; Code-Injection Matrix</text>')
    attacks = [
        ("oob_store",            "1. OOB Store (+64 KiB)"),
        ("wraparound",           "2. 64b/32b Wraparound"),
        ("dos_loop",             "3. Infinite-Loop DoS"),
        ("inject_call_indirect", "4. W^X / call_indirect"),
        ("inject_malformed",     "5. Malformed Bytecode"),
        ("r16_pack_l0_xdom",     "6. R16 CRC + L0 X-Dom"),
    ]
    engs = [("native_rv64", "Native RV64IMAC"), ("wasm3_mit", "Upstream wasm3 (MIT)"), ("chimera_hw", "Chimera-Nano HW")]
    smap = {(r["attack"], r["engine"]): r for r in sec_rows}

    for j, (_, elbl) in enumerate(engs):
        out.append(f'<text x="{330 + j * 210}" y="118" text-anchor="middle" fill="{PALETTE["cyan"]}" font-family="ui-sans-serif,sans-serif" font-size="11" font-weight="700">{html.escape(elbl)}</text>')

    for i, (ak, albl) in enumerate(attacks):
        ry = 128 + i * 30
        out.append(f'<text x="44" y="{ry + 18}" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="11">{html.escape(albl)}</text>')
        for j, (ek, _) in enumerate(engs):
            r = smap.get((ak, ek), {})
            v = r.get("verdict", "N/A")
            if v == "HW_CONTAINED":
                bg, fg = "#064E3B", "#34D399"
            elif v in ("SW_TRAPPED", "SW_REJECTED"):
                bg, fg = "#1E3A5F", "#38BDF8"
            elif v in ("BREACHED", "HUNG_WDT_KILLED"):
                bg, fg = "#7F1D1D", "#FCA5A5"
            else:
                bg, fg = "#334155", "#CBD5E1"
            bx = 240 + j * 210
            out.append(f'<rect x="{bx}" y="{ry + 2}" width="180" height="22" fill="{bg}" rx="4"/>')
            out.append(f'<text x="{bx + 90}" y="{ry + 17}" text-anchor="middle" fill="{fg}" font-family="monospace" font-size="10" font-weight="700">{html.escape(v)}</text>')

    # Bottom panel: GBA Emulator in WebAssembly Stress Summary
    out.append(f'<rect x="28" y="335" width="884" height="145" fill="{PALETTE["panel"]}" rx="8"/>')
    out.append(f'<text x="44" y="358" fill="{PALETTE["text"]}" font-family="ui-sans-serif,sans-serif" font-size="13" font-weight="700">Ultimate Wasm Stress Test: Real GBA Emulator (gba_emu.wasm, 11.6 KiB) on jsmolka/gba-tests</text>')
    gmap = {(r["rom"], r["engine"]): r for r in gba_rows}
    gba_cards = [
        ("thumb.gba", "chimera_wasm_hw", "Chimera-Nano HW: thumb.gba", PALETTE["chim_wasm"]),
        ("hello.gba", "chimera_wasm_hw", "Chimera-Nano HW: hello.gba", PALETTE["native"]),
        ("thumb.gba", "wasm3_mit",       "Upstream wasm3 (MIT): GBA",  PALETTE["wasm3"]),
    ]
    for i, (rom, eng, title, col) in enumerate(gba_cards):
        cx = 44 + i * 288
        r = gmap.get((rom, eng), {})
        out.append(f'<rect x="{cx}" y="370" width="272" height="96" fill="{PALETTE["bg"]}" stroke="{col}" stroke-width="1.5" rx="6"/>')
        out.append(f'<text x="{cx + 12}" y="390" fill="{col}" font-family="ui-sans-serif,sans-serif" font-size="11" font-weight="700">{html.escape(title)}</text>')
        if r.get("status") == "N/A":
            out.append(f'<text x="{cx + 12}" y="416" fill="{PALETTE["wasm3"]}" font-family="monospace" font-size="11" font-weight="700">N/A — Too slow for real-time</text>')
            out.append(f'<text x="{cx + 12}" y="434" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">SW Wasm GBA emulation</text>')
            out.append(f'<text x="{cx + 12}" y="452" fill="{PALETTE["axis"]}" font-family="monospace" font-size="10">(Chimera-Nano runs live on LCD!)</text>')
        else:
            ins = r.get("insns", "0")
            crc = r.get("fb_crc", "0x0")
            ips = int(r.get("ips", 0) or 0)
            uoc = r.get("uoc_hit_pct", "0")
            bpu = r.get("bpu_acc_pct", "0")
            out.append(f'<text x="{cx + 12}" y="410" fill="{PALETTE["text"]}" font-family="monospace" font-size="10">Status: {r.get("status")} | r7={r.get("r7")} | CRC={crc}</text>')
            out.append(f'<text x="{cx + 12}" y="428" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">Insns: {ins} | IPS: {ips:,}/s</text>')
            out.append(f'<text x="{cx + 12}" y="446" fill="{PALETTE["subtext"]}" font-family="monospace" font-size="10">UOC: {uoc}% | BPU: {bpu}% | Can=0</text>')

    return write_svg("chart6_security_and_gba_summary.svg", out)


def main() -> int:
    generated = [
        chart1_coremark_dhrystone_4way(),
        chart2_native_l0_on_off(),
        chart3_multi_isa_wasm_thumb2_native(),
        chart4_cache_hierarchy_stress(),
        chart5_freertos_realtime_jitter(),
        chart6_security_and_gba_summary(),
    ]
    for p in generated:
        print(f"[CHART] Generated {os.path.relpath(p, DEMO_DIR)} ({os.path.getsize(p)} B)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
