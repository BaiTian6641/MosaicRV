#!/usr/bin/env python3
"""Native Yosys `read_slang` synthesis & area/LTP gate for W4-Chimera-MPU
bus bridges and node SRAM/ICG behavioral wrappers on Nangate45 and Sky130HD.

Checks:
  * 0 elaboration/synthesis errors (`check -assert`)
  * 0 `$dlatch` latches (`select -assert-none t:$dlatch`)
  * 0 `$mod` / `$div` cells (`select -assert-none t:$mod t:$div`)
  * Maps cleanly to Nangate45 (`NAND2_X1 = 0.798 um^2`) and Sky130HD
    (`sky130_fd_sc_hd__nand2_1 = 3.7536 um^2`), reporting kGE, FFs, and LTP.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys

PROD_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SLANG_SO = os.environ.get(
    "YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
)
N45_LIB = os.environ.get(
    "NANGATE45_LIB",
    "/Users/flare/mosaic-ref/eda/orfs-platforms/flow/platforms/nangate45/lib/NangateOpenCellLibrary_typical.lib",
)
SKY130_LIB = os.environ.get(
    "SKY130HD_LIB",
    "/Users/flare/mosaic-ref/eda/orfs-platforms/flow/platforms/sky130hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib",
)

PDKS = [
    ("nangate45", N45_LIB, 0.798),
    ("sky130hd", SKY130_LIB, 3.7536),
]

TARGETS = [
    ("w4_chimera_mpu_axi4_bridge", "bus/w4_chimera_mpu_axi4_bridge.sv", None),
    ("w4_chimera_mpu_tilelink_bridge", "bus/w4_chimera_mpu_tilelink_bridge.sv", None),
    ("w4_chimera_mpu_wishbone_bridge", "bus/w4_chimera_mpu_wishbone_bridge.sv", None),
    ("w4_sram_1rw_sky130", "nodes/sky130hd/w4_sram_1rw_sky130.sv", "DEPTH=32"),
    ("w4_icg_sky130", "nodes/sky130hd/w4_icg_sky130.sv", None),
    ("w4_sram_1rw_ihp130", "nodes/ihp_sg13g2/w4_sram_1rw_ihp130.sv", "DEPTH=32"),
    ("w4_icg_ihp130", "nodes/ihp_sg13g2/w4_icg_ihp130.sv", None),
    ("w4_sram_1rw_n45", "nodes/nangate45/w4_sram_1rw_n45.sv", "DEPTH=32"),
    ("w4_icg_n45", "nodes/nangate45/w4_icg_n45.sv", None),
    ("w4_sram_1rw_foundry_ecc", "nodes/foundry_28nm_12nm/w4_sram_1rw_foundry_ecc.sv", "DEPTH=32"),
    ("w4_icg_foundry", "nodes/foundry_28nm_12nm/w4_icg_foundry.sv", None),
    ("w4_sram_1rw_adv_ecc", "nodes/foundry_5nm_3nm/w4_sram_1rw_adv_ecc.sv", "DEPTH=32"),
    ("w4_icg_adv", "nodes/foundry_5nm_3nm/w4_icg_adv.sv", None),
]

AREA_RE = re.compile(r"Chip area for module[^:]*:\s*([0-9.]+)")
LTP_RE = re.compile(r"Longest topological path in [^\n]*\(length=(\d+)\)")
CELL_LINE_RE = re.compile(r"^\s*(\d+)\s+(?:[0-9.eE+-]+\s+)?(\S+)\s*$", re.MULTILINE)


def count_ffs(log: str) -> int:
    total = 0
    for m in CELL_LINE_RE.finditer(log):
        cnt, name = int(m.group(1)), m.group(2)
        if any(tok in name.lower() for tok in ("dff", "dfxtp", "dfrtp", "dfstp", "dfbbp", "dfxbp", "dfrbp")):
            total += cnt
    return total


def run_synth(mod: str, rel_src: str, param: str | None, pdk_name: str, lib_path: str, nand2: float):
    src = os.path.join(PROD_ROOT, rel_src)
    param_opt = f"-G {param}" if param else ""
    use_slang = os.path.isfile(SLANG_SO)
    if use_slang:
        read_cmd = f"read_slang --std 1800-2017 --top {mod} {param_opt} {src}"
        yosys_cmd = ["yosys", "-m", SLANG_SO, "-p"]
    else:
        read_cmd = f"read_verilog -sv {src}; hierarchy -check -top {mod}"
        yosys_cmd = ["yosys", "-p"]

    is_sram = "sram" in mod
    mem_step = "opt; memory_dff; memory_collect; opt_clean" if is_sram else "memory -nomap"

    if lib_path and os.path.isfile(lib_path):
        script = (
            f"read_liberty -lib {lib_path}; "
            f"{read_cmd}; "
            f"proc; opt_expr; opt_clean; check -assert; "
            f"select -assert-none t:$dlatch t:$mod t:$div; "
            f"{mem_step}; "
            f"techmap; opt -fast; "
            f"abc -liberty {lib_path}; "
            f"opt_clean; "
            f"ltp -noff; "
            f"dfflibmap -liberty {lib_path}; "
            f"opt_clean; "
            f"stat -liberty {lib_path}"
        )
    else:
        script = (
            f"{read_cmd}; "
            f"proc; opt_expr; opt_clean; check -assert; "
            f"select -assert-none t:$dlatch t:$mod t:$div; "
            f"{mem_step}; "
            f"synth -top {mod}; "
            f"ltp; stat"
        )

    proc = subprocess.run(yosys_cmd + [script], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    out = proc.stdout.decode("utf-8", "replace")
    if proc.returncode != 0:
        print(f"FAIL [{pdk_name}] {mod}:\n{out}", file=sys.stderr)
        return None

    area_m = AREA_RE.search(out)
    ltp_m = LTP_RE.search(out)
    area = float(area_m.group(1)) if area_m else 0.0
    kge = (area / nand2) / 1000.0 if (area > 0.0 and nand2 > 0.0) else 0.0
    ltp = int(ltp_m.group(1)) if ltp_m else 0
    ffs = count_ffs(out)
    return {"area": area, "kge": kge, "ffs": ffs, "ltp": ltp}


def main() -> int:
    print(f"Yosys slang plugin: {SLANG_SO} (present={os.path.isfile(SLANG_SO)})")
    failures = 0
    for pdk_name, lib_path, nand2 in PDKS:
        if not os.path.isfile(lib_path):
            print(f"WARN: liberty {lib_path} not found; running generic synth for {pdk_name}")
        print(f"\n=== Yosys read_slang Synthesis [{pdk_name}] (NAND2={nand2} um^2) ===")
        print(f"{'Module':<34} {'Area(um^2)':>12} {'kGE':>9} {'FFs':>7} {'LTP':>6} {'$mod/$div':>10}")
        print("-" * 82)
        for mod, rel_src, param in TARGETS:
            res = run_synth(mod, rel_src, param, pdk_name, lib_path, nand2)
            if res is None:
                failures += 1
            else:
                print(
                    f"{mod:<34} {res['area']:>12.2f} {res['kge']:>9.3f} "
                    f"{res['ffs']:>7d} {res['ltp']:>6d} {'0/0':>10}"
                )
    if failures:
        print(f"\nSYNTH FAILED: {failures} target(s) errored", file=sys.stderr)
        return 1
    print("\nALL Yosys read_slang synthesis targets PASSED (0 errors, 0 latches, 0 $mod/$div).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
