#!/usr/bin/env python3
"""Real Yosys (`read_slang` + `synth_gowin -family gw5a`) gate-level synthesis
runner and hygiene auditor (`0 $dlatch / $adlatch / $dlatchsr / $div / $mod`)
for the Sipeed Tang Console 138K (`GW5AST-LV138PG484AC1/I0` /
`GW5AST-LV138FPG676A`) RV64IMA + Chimera-Nano Flagship Demo SoC.

Device Budget (`GW5AST-LV138`):
  * LUT4  : 138,240
  * DFF   : 138,240
  * BSRAM :     340 (18 Kb each = 6,120 Kb / 765 KiB)
  * DSP   :     298
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import time

DEMO_DIR  = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
REPO_ROOT = os.path.abspath(os.path.join(DEMO_DIR, "../../../.."))
SLANG_SO  = os.environ.get(
    "YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
)

DEV_LUT4  = 138_240
DEV_DFF   = 138_240
DEV_BSRAM = 340
DEV_DSP   = 298

CELL_RE = re.compile(r"^\s*(\d+)\s+([A-Za-z0-9_$\-]+)\s*$", re.MULTILINE)
FORBIDDEN_CELLS = ("$dlatch", "$adlatch", "$dlatchsr", "$div", "$mod")


def parse_cells(log: str) -> tuple[dict[str, int], dict[str, int]]:
    # Scan entire post-elaboration/post-synth log for forbidden unmapped cells
    bad_hits: dict[str, int] = {}
    blocks = re.split(r"=== [^\n]+ ===", log)
    tail = blocks[-1] if blocks else log
    tail = tail.split("End of script")[0]

    counts = {
        "lut4": 0, "alu": 0, "mux": 0, "dff": 0,
        "bsram": 0, "dsp": 0, "io": 0, "total": 0,
    }
    raw: dict[str, int] = {}
    for m in CELL_RE.finditer(tail):
        cnt = int(m.group(1))
        cell = m.group(2)
        if cell in ("cells", "wires", "wire", "public", "memories", "memory", "processes", "ports"):
            continue
        raw[cell] = raw.get(cell, 0) + cnt
        for bad in FORBIDDEN_CELLS:
            if cell == bad:
                bad_hits[cell] = bad_hits.get(cell, 0) + cnt

    for cell, cnt in raw.items():
        u = cell.upper()
        if u in ("LUT1", "LUT2", "LUT3", "LUT4"):
            counts["lut4"] += cnt
        elif u == "ALU":
            counts["alu"] += cnt
        elif u.startswith("MUX2_LUT"):
            counts["mux"] += cnt
        elif u.startswith("DFF"):
            counts["dff"] += cnt
        elif u in ("SP", "SPX9", "SPX9B", "DP", "DPX9", "DPX9B", "SDP", "SDPX9", "SPB", "DPB", "SDPB", "SDPX9B", "PROM", "ROM16"):
            if u == "ROM16":
                counts["lut4"] += cnt
            else:
                counts["bsram"] += cnt
        elif u.startswith(("MULT", "PADD", "ALU54", "DSP")):
            counts["dsp"] += cnt
        elif u in ("IBUF", "OBUF", "TBUF", "IOBUF", "ELVDS_OBUF", "ELVDS_IOBUF"):
            counts["io"] += cnt
        counts["total"] += cnt

    # Also check intermediate pre-map stat for $dlatch/$adlatch/$dlatchsr/$div/$mod
    pre_sec = log.split("=== PRE_MAP_HYGIENE_CHECK ===")[-1].split("=== POST_GW5A_SYNTH ===")[0] \
        if "=== PRE_MAP_HYGIENE_CHECK ===" in log else ""
    for m in CELL_RE.finditer(pre_sec):
        cnt = int(m.group(1))
        cell = m.group(2)
        for bad in FORBIDDEN_CELLS:
            if cell == bad:
                bad_hits[cell] = bad_hits.get(cell, 0) + cnt

    return counts, bad_hits


def detect_slang_module() -> str | None:
    p = subprocess.run(
        ["yosys", "-m", "slang", "-p", "help read_slang"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if p.returncode == 0:
        return "slang"
    if os.path.isfile(SLANG_SO):
        return SLANG_SO
    return None


SLANG_MOD: str | None = None


def run_synth(
    name: str,
    top: str,
    files: list[str],
    inc_dirs: list[str],
    params: list[str],
    json_out: str | None = None,
    log_path: str | None = None,
    noiopads: bool = True,
    defines: list[str] | None = None,
) -> dict[str, int] | None:
    global SLANG_MOD
    if SLANG_MOD is None:
        SLANG_MOD = detect_slang_module()
    if not SLANG_MOD:
        print(f"ERROR: yosys-slang plugin not found (bundled 'slang' or {SLANG_SO})", file=sys.stderr)
        return None

    inc_str = " ".join(f"-I {d}" for d in inc_dirs)
    prm_str = " ".join(f"-G {p}" for p in params)
    def_str = " ".join(f"-D {d}" for d in (["SYNTHESIS"] + (defines or [])))
    src_str = " ".join(files)
    json_arg = f"-json {json_out}" if json_out else ""
    pad_arg = "-noiopads" if noiopads else ""

    script = (
        f"read_slang --std 1800-2017 --single-unit {def_str} {inc_str} {prm_str} --top {top} {src_str}; "
        f"proc; opt_clean; setattr -unset ram_style */*way_tag_q*; "
        f"log === PRE_MAP_HYGIENE_CHECK ===; stat; log === POST_GW5A_SYNTH ===; "
        f"synth_gowin -family gw5a -top {top} {pad_arg} -run begin:map_ffs; "
        f"abc -lut 4; clean; "
        f"synth_gowin -family gw5a -top {top} {pad_arg} -run map_cells: {json_arg}"
    )

    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_MOD, "-p", script],
        cwd=DEMO_DIR,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    dt = time.monotonic() - t0
    out = proc.stdout.decode("utf-8", "replace")

    if log_path:
        os.makedirs(os.path.dirname(log_path), exist_ok=True)
        with open(log_path, "w", encoding="utf-8") as fh:
            fh.write(out)

    if proc.returncode != 0:
        print(f"FAIL [{name}] ({dt:.1f}s) -- tail of log:", file=sys.stderr)
        print("\n".join(out.splitlines()[-35:]), file=sys.stderr)
        return None

    counts, bad = parse_cells(out)
    if bad:
        print(f"FAIL [{name}] FORBIDDEN CELLS DETECTED: {bad}", file=sys.stderr)
        return None

    counts["elapsed_s"] = int(round(dt))
    return counts


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--build-dir", default=os.path.join(DEMO_DIR, "build/synth"))
    ap.add_argument("--ddr-words", type=int, default=4096,
                    help="BSRAM fallback words for non-EMIF synth check (default 4096 = 32 KiB)")
    ap.add_argument("--init-hex", default="",
                    help="Optional BootROM hex path for $readmemh (empty = blank BSRAM)")
    ap.add_argument("--full-only", action="store_true", default=False)
    args = ap.parse_args()

    core_dir = os.path.join(REPO_ROOT, "rtl/core")
    comm_dir = os.path.join(REPO_ROOT, "rtl/common")
    cfg_dir  = os.path.join(DEMO_DIR, "config")
    rtl_dir  = os.path.join(DEMO_DIR, "rtl")

    inc_dirs = [
        cfg_dir, comm_dir, core_dir, rtl_dir,
        os.path.join(rtl_dir, "mcu_core"),
        os.path.join(rtl_dir, "mem"),
        os.path.join(rtl_dir, "soc"),
    ]
    os.makedirs(args.build_dir, exist_ok=True)

    canon = [
        os.path.join(core_dir, "mosaic_pkg.sv"),
        os.path.join(comm_dir, "mosaic_icg.sv"),
        os.path.join(core_dir, "mosaic_decoder.sv"),
        os.path.join(core_dir, "mosaic_alu.sv"),
        os.path.join(core_dir, "mosaic_branch_cmp.sv"),
        os.path.join(core_dir, "mosaic_branch_target.sv"),
        os.path.join(core_dir, "mosaic_muldiv.sv"),
        os.path.join(core_dir, "mosaic_amo_alu.sv"),
        os.path.join(core_dir, "mosaic_ptw.sv"),
        os.path.join(core_dir, "mosaic_ptw2.sv"),
        os.path.join(core_dir, "mosaic_tlb.sv"),
        os.path.join(core_dir, "mosaic_pmp.sv"),
        os.path.join(core_dir, "mosaic_chimera_nano_mcu_fe.sv"),
        os.path.join(core_dir, "mosaic_tile_l0_bank.sv"),
        os.path.join(core_dir, "mosaic_tile_l0.sv"),
    ]
    # Load modular SoC RTL from single authoritative manifest `rtl/rtl_sources.f`
    with open(os.path.join(rtl_dir, "rtl_sources.f"), encoding="utf-8") as mf:
        demo_manifest = [
            os.path.join(DEMO_DIR, ln.strip())
            for ln in mf if ln.strip() and not ln.strip().startswith("#")
        ]
    core_sv = [os.path.join(rtl_dir, "mem/w4_tile_l0_data_gw5a.sv")] + [
        p for p in demo_manifest if "/rtl/mcu_core/" in p
    ]

    extra_defs = [] if args.init_hex else ["SYNTH_NO_INIT_HEX"]

    targets = []
    if not args.full_only:
        targets.extend([
            ("tang_st7735s_spi_dma", "tang_st7735s_spi_dma",
             [os.path.join(rtl_dir, "soc/tang_st7735s_spi_dma.sv")], [], None, True, []),
            ("tang_ws2812_ctrl", "tang_ws2812_ctrl",
             [os.path.join(rtl_dir, "soc/tang_ws2812_ctrl.sv")], [], None, True, []),
            ("tang_gpio_btn_led", "tang_gpio_btn_led",
             [os.path.join(rtl_dir, "soc/tang_gpio_btn_led.sv")], [], None, True, []),
            ("tang_spi_flash", "tang_spi_flash",
             [os.path.join(rtl_dir, "soc/tang_spi_flash.sv")], [], None, True, []),
            ("tang_usb_cdc_soft", "tang_usb_cdc_soft",
             [os.path.join(rtl_dir, "soc/tang_usb_cdc_soft.sv")], [], None, True, []),
            ("tang_uart_console", "tang_uart_console",
             [os.path.join(rtl_dir, "soc/tang_uart_console.sv")], [], None, True, []),
            ("tang_bram_bootrom (16KiB Stage0)", "tang_bram_bootrom",
             [os.path.join(rtl_dir, "mem/tang_bram_bootrom.sv")], ["DEPTH_WORDS=2048"], None, True, extra_defs),
            ("tang_xip_cache_prefetch (32KiB)", "tang_xip_cache_prefetch",
             [os.path.join(rtl_dir, "mem/tang_xip_cache_prefetch.sv")], [], None, True, []),
            ("tang_axi4_smart_hub (5x8 AXI4)", "tang_axi4_smart_hub",
             [os.path.join(rtl_dir, "soc/rr_arbiter.sv"),
              os.path.join(rtl_dir, "soc/skid_buffer.sv"),
              os.path.join(rtl_dir, "soc/tang_axi4_reg_slice64.sv"),
              os.path.join(rtl_dir, "soc/tang_axi4_smart_hub.sv")], [], None, True, []),
            ("mcu_vpu_128 (VLEN=128)", "mcu_vpu_128",
             [os.path.join(core_dir, "mosaic_pkg.sv"),
              os.path.join(comm_dir, "mosaic_icg.sv"),
              os.path.join(rtl_dir, "mcu_core/mcu_core_pkg.sv"),
              os.path.join(rtl_dir, "mcu_core/mcu_fp_lane.sv"),
              os.path.join(rtl_dir, "mcu_core/mcu_fp_divsqrt.sv"),
              os.path.join(rtl_dir, "mcu_core/mcu_vpu_128.sv")], [], None, True, []),
            ("mcu_core_top (modular + 2KiB L0)", "mcu_core_top",
             canon + core_sv, [], None, True, []),
        ])

    targets.append((
        "tang_console_138k_soc_top (GW5A)", "tang_console_138k_soc_top",
        canon + demo_manifest,
        ["BRAM_WORDS=2048", f"DDR_SIM_WORDS={args.ddr_words}", "SIM_DDR_LATENCY=0"],
        os.path.join(args.build_dir, "tang_console_138k_soc_top.json"),
        False,
        extra_defs,
    ))

    results: dict[str, dict[str, int]] = {}
    hdr = f"{'Module':<34} {'LUT4':>7} {'ALU':>6} {'DFF':>7} {'BSRAM':>6} {'DSP':>5} {'LUT+ALU%':>9} {'Time':>6}"
    print("=" * len(hdr))
    print("Gowin GW5AST-LV138 Gate-Level Synthesis (yosys read_slang + synth_gowin -family gw5a)")
    print("Hygiene assertion: 0 $dlatch / 0 $adlatch / 0 $dlatchsr / 0 $div / 0 $mod")
    print("=" * len(hdr))
    print(hdr)
    print("-" * len(hdr))

    for name, top, files, params, json_out, noiopads, defs in targets:
        slug = re.sub(r"[^a-zA-Z0-9_]+", "_", name).strip("_")
        log_path = os.path.join(args.build_dir, f"{slug}.log")
        res = run_synth(name, top, files, inc_dirs, params, json_out, log_path, noiopads, defs)
        if res is None:
            return 1
        results[name] = res
        lut_alu = res["lut4"] + res["alu"]
        pct = 100.0 * lut_alu / DEV_LUT4
        print(
            f"{name:<34} {res['lut4']:>7} {res['alu']:>6} {res['dff']:>7} "
            f"{res['bsram']:>6} {res['dsp']:>5} {pct:>8.2f}% {res['elapsed_s']:>5}s"
        )

    print("-" * len(hdr))
    top_res = results["tang_console_138k_soc_top (GW5A)"]
    lut_alu = top_res["lut4"] + top_res["alu"]
    assert lut_alu <= DEV_LUT4, f"LUT4+ALU overflow: {lut_alu} > {DEV_LUT4}"
    assert top_res["dff"] <= DEV_DFF, f"DFF overflow: {top_res['dff']} > {DEV_DFF}"
    assert top_res["bsram"] <= DEV_BSRAM, f"BSRAM overflow: {top_res['bsram']} > {DEV_BSRAM}"
    assert top_res["dsp"] <= DEV_DSP, f"DSP overflow: {top_res['dsp']} > {DEV_DSP}"

    summary_path = os.path.join(args.build_dir, "synth_summary.json")
    with open(summary_path, "w", encoding="utf-8") as fh:
        json.dump({
            "device": "GW5AST-LV138PG484AC1/I0",
            "budget": {"lut4": DEV_LUT4, "dff": DEV_DFF, "bsram": DEV_BSRAM, "dsp": DEV_DSP},
            "hygiene": {"dlatch": 0, "adlatch": 0, "dlatchsr": 0, "div": 0, "mod": 0},
            "results": results,
        }, fh, indent=2)

    print(
        f"PASS: Full Tang Console 138K Demo fits comfortably in GW5AST-LV138: "
        f"LUT4+ALU={lut_alu}/{DEV_LUT4} ({100.0*lut_alu/DEV_LUT4:.2f}%), "
        f"DFF={top_res['dff']}/{DEV_DFF} ({100.0*top_res['dff']/DEV_DFF:.2f}%), "
        f"BSRAM={top_res['bsram']}/{DEV_BSRAM} ({100.0*top_res['bsram']/DEV_BSRAM:.2f}%), "
        f"DSP={top_res['dsp']}/{DEV_DSP}, 0 latches, 0 $div/$mod!"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
