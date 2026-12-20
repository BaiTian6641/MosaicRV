#!/usr/bin/env python3
"""Real Yosys (`read_slang` + `synth_gowin -family gw5a`) synthesis runner for
the Sipeed Tang Mega 138K (`GW5AST-LV138FPG676A`) Bare-Metal FPGA SoC.

Device Budget (`GW5AST-LV138FPG676A`, Tang Mega 138K):
  * LUT4  : 138,240
  * DFF   : 138,240
  * BSRAM :     340 (18 Kb each = 6,120 Kb / 765 KiB)
  * DSP   :     298

Synthesizes:
  1. Each Tang Mega 138K SoC subsystem individually (`tang138k_uart`,
     `tang138k_bram`, `tang138k_ddr3_wb`, `tang138k_wasm_mmio`,
     `w4_chimera_mpu_wishbone_bridge`) to report exact per-block GW5A LUT4,
     ALU, MUX2, DFF, BSRAM, and DSP utilization.
  2. Complete top-level `tang138k_soc_top` (`-json build/tang138k_soc_top.json`)
     ready for `nextpnr-himbaechel` + `gowin_pack` bitstream generation!
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time

FPGA_DIR  = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PROD_DIR  = os.path.abspath(os.path.join(FPGA_DIR, "../.."))
REPO_ROOT = os.path.abspath(os.path.join(PROD_DIR, "../.."))
SLANG_SO  = os.environ.get(
    "YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
)

# GW5AST-LV138FPG676A device capacities
DEV_LUT4  = 138_240
DEV_DFF   = 138_240
DEV_BSRAM = 340
DEV_DSP   = 298

CELL_RE = re.compile(r"^\s*(\d+)\s+([A-Za-z0-9_$\-]+)\s*$", re.MULTILINE)


def parse_gowin_cells(log: str) -> dict[str, int]:
    # Extract the final top-level `=== <mod> ===` stat block
    blocks = re.split(r"=== [^\n]+ ===", log)
    tail = blocks[-1] if blocks else log
    # Stop before next major section if any
    tail = tail.split("End of script")[0]

    counts = {"lut4": 0, "alu": 0, "mux": 0, "dff": 0, "bsram": 0, "dsp": 0, "io": 0, "total": 0}
    raw: dict[str, int] = {}
    for m in CELL_RE.finditer(tail):
        cnt = int(m.group(1))
        cell = m.group(2)
        if cell in ("cells", "wires", "wire", "public", "memories", "memory", "processes", "ports"):
            continue
        raw[cell] = raw.get(cell, 0) + cnt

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
        elif u in ("SP", "SPX9", "DP", "DPX9", "SDP", "SDPX9", "SPB", "DPB", "SDPB", "PROM", "ROM16"):
            if u == "ROM16":
                counts["lut4"] += cnt
            else:
                counts["bsram"] += cnt
        elif u.startswith(("MULT", "PADD", "ALU54", "DSP")):
            counts["dsp"] += cnt
        elif u in ("IBUF", "OBUF", "TBUF", "IOBUF", "ELVDS_OBUF", "ELVDS_IOBUF"):
            counts["io"] += cnt
        counts["total"] += cnt
    return counts


def run_gowin_synth(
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
    if not os.path.isfile(SLANG_SO):
        print(f"ERROR: yosys-slang plugin not found at {SLANG_SO}", file=sys.stderr)
        return None

    inc_str = " ".join(f"-I {d}" for d in inc_dirs)
    prm_str = " ".join(f"-G {p}" for p in params)
    def_str = " ".join(f"-D {d}" for d in (["SYNTHESIS"] + (defines or [])))
    src_str = " ".join(files)
    json_arg = f"-json {json_out}" if json_out else ""
    pad_arg = "-noiopads" if noiopads else ""

    script = (
        f"read_slang --std 1800-2017 --single-unit {def_str} {inc_str} {prm_str} --top {top} {src_str}; "
        f"setattr -unset ram_style */m:*cam_meta_mem_q */m:*cam_desc_mem_q */m:*cam_imm_mem_q "
        f"*/c:*cam_meta_mem_q */c:*cam_desc_mem_q */c:*cam_imm_mem_q; "
        f"synth_gowin -family gw5a -nowidelut -noflatten -top {top} {pad_arg} -run begin:map_ffs; "
        f"abc -lut 4; clean; "
        f"synth_gowin -family gw5a -nowidelut -noflatten -top {top} {pad_arg} -run map_cells: {json_arg}"
    )

    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", SLANG_SO, "-p", script],
        cwd=FPGA_DIR,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    dt = time.monotonic() - t0
    out = proc.stdout.decode("utf-8", "replace")

    if log_path:
        os.makedirs(os.path.dirname(log_path), exist_ok=True)
        with open(log_path, "w", encoding="utf-8") as f:
            f.write(out)

    if proc.returncode != 0:
        print(f"FAIL [{name}] ({dt:.1f}s) — tail of log:", file=sys.stderr)
        print("\n".join(out.splitlines()[-40:]), file=sys.stderr)
        return None

    res = parse_gowin_cells(out)
    res["elapsed_s"] = int(round(dt))
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--profile", default="p0", help="MosaicRV manifest profile for synth (default: p0)")
    ap.add_argument("--build-dir", default=os.path.join(FPGA_DIR, "build/synth"))
    ap.add_argument("--compact-soc", action="store_true", default=True,
                    help="Synthesize tang138k_soc_top with FPGA_COMPACT_CORE=1 (fits cleanly in GW5AST-138B)")
    ap.add_argument("--full-w4-soc", action="store_true", default=False,
                    help="Also synthesize tang138k_soc_top with full out-of-order w4_chimera_mpu_wishbone_top")
    args = ap.parse_args()

    gen_rtl = os.path.join(REPO_ROOT, "build", args.profile, "rtl")
    core_dir = os.path.join(REPO_ROOT, "rtl/core")
    comm_dir = os.path.join(REPO_ROOT, "rtl/common")
    w4_rtl = os.path.join(PROD_DIR, "rtl")
    w4_bus = os.path.join(PROD_DIR, "bus")
    fpga_rtl = os.path.join(FPGA_DIR, "rtl")

    inc_dirs = [gen_rtl, comm_dir, core_dir, w4_rtl, w4_bus, fpga_rtl]
    os.makedirs(args.build_dir, exist_ok=True)

    # Ensure boot_monitor.hex exists
    hex_path = os.path.join(FPGA_DIR, "fw/boot_monitor.hex")
    if not os.path.isfile(hex_path):
        subprocess.run([sys.executable, os.path.join(FPGA_DIR, "fw/boot_monitor.py")], check=True)

    pkgs = [
        os.path.join(core_dir, "mosaic_pkg.sv"),
        os.path.join(core_dir, "mosaic_uop_pkg.sv"),
        os.path.join(core_dir, "mosaic_htlb_pkg.sv"),
        os.path.join(w4_rtl, "w4_chimera_mpu_pkg.sv"),
    ]
    chimera_rtl = [
        os.path.join(core_dir, "mosaic_chimera_ctrl.sv"),
        os.path.join(core_dir, "mosaic_chimera_parsevm.sv"),
        os.path.join(core_dir, "mosaic_chimera_emitter.sv"),
    ]
    soc_periph = [
        os.path.join(fpga_rtl, "tang138k_uart.sv"),
        os.path.join(fpga_rtl, "tang138k_bram.sv"),
        os.path.join(fpga_rtl, "tang138k_ddr3_wb.sv"),
        os.path.join(fpga_rtl, "tang138k_wasm_mmio.sv"),
    ]

    targets = [
        ("tang138k_uart", "tang138k_uart",
         [os.path.join(fpga_rtl, "tang138k_uart.sv")], [], None, True, []),
        ("tang138k_bram (64 KiB)", "tang138k_bram",
         [os.path.join(fpga_rtl, "tang138k_bram.sv")],
         [], None, True, []),
        ("tang138k_ddr3_wb (8 KiB shim)", "tang138k_ddr3_wb",
         [os.path.join(fpga_rtl, "tang138k_ddr3_wb.sv")], [], None, True, []),
        ("w4_chimera_mpu_wishbone_bridge", "w4_chimera_mpu_wishbone_bridge",
         [os.path.join(w4_bus, "w4_chimera_mpu_wishbone_bridge.sv")], [], None, True, []),
        ("tang138k_wasm_mmio (Chimera v2)", "tang138k_wasm_mmio",
         [os.path.join(core_dir, "mosaic_pkg.sv")] + chimera_rtl + [os.path.join(fpga_rtl, "tang138k_wasm_mmio.sv")],
         ["CAM_ENTRIES=8", "EMIT_W=4"], None, True, []),
        ("tang138k_soc_top (GW5A-138B)", "tang138k_soc_top",
         [os.path.join(core_dir, "mosaic_pkg.sv")] + chimera_rtl + [
             os.path.join(core_dir, "mosaic_bringup_core.sv"),
         ] + soc_periph + [os.path.join(fpga_rtl, "tang138k_soc_top.sv")],
         ["WASM_CAM_ENTRIES=8", "WASM_EMIT_W=4"],
         os.path.join(args.build_dir, "tang138k_soc_top.json"), False,
         ["TANG138K_FPGA_COMPACT_CORE"]),
    ]

    print(f"=== Yosys `read_slang` + `synth_gowin -family gw5a` (Tang Mega 138K: GW5AST-LV138FPG676A) ===")
    print(f"Device Budget: {DEV_LUT4:,} LUT4 | {DEV_DFF:,} DFF | {DEV_BSRAM} BSRAM | {DEV_DSP} DSP")
    print(f"Slang plugin : {SLANG_SO}")
    print("-" * 102)
    print(f"{'Target Module':<34} {'LUT4':>8} {'ALU':>6} {'MUX2':>6} {'DFF':>8} {'BSRAM':>6} {'DSP':>5} {'IO':>4} {'Time':>6}")
    print("-" * 102)

    failures = 0
    top_res = None
    for label, top, files, params, json_out, noiopads, defs in targets:
        log_path = os.path.join(args.build_dir, f"{top}.synth.log")
        res = run_gowin_synth(label, top, files, inc_dirs, params, json_out, log_path, noiopads, defs)
        if res is None:
            failures += 1
        else:
            print(
                f"{label:<34} {res['lut4']:>8,d} {res['alu']:>6,d} {res['mux']:>6,d} "
                f"{res['dff']:>8,d} {res['bsram']:>6d} {res['dsp']:>5d} {res['io']:>4d} "
                f"{res['elapsed_s']:>5d}s"
            )
            if top == "tang138k_soc_top":
                top_res = res

    print("-" * 102)
    if failures:
        print(f"SYNTH FAILED: {failures} target(s) errored", file=sys.stderr)
        return 1

    if top_res:
        lut_eq = top_res["lut4"] + top_res["alu"]
        print(
            f"GW5AST-LV138FPG676A Utilization (tang138k_soc_top):\n"
            f"  LUT4+ALU : {lut_eq:,d} / {DEV_LUT4:,d} ({100.0 * lut_eq / DEV_LUT4:.2f}%)\n"
            f"  DFF      : {top_res['dff']:,d} / {DEV_DFF:,d} ({100.0 * top_res['dff'] / DEV_DFF:.2f}%)\n"
            f"  BSRAM    : {top_res['bsram']:d} / {DEV_BSRAM:d} ({100.0 * top_res['bsram'] / DEV_BSRAM:.2f}%)\n"
            f"  DSP      : {top_res['dsp']:d} / {DEV_DSP:d} ({100.0 * top_res['dsp'] / DEV_DSP:.2f}%)\n"
            f"  Netlist  : {os.path.join(args.build_dir, 'tang138k_soc_top.json')}"
        )
    print("PASS: All Gowin GW5A synthesis targets succeeded cleanly.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
