#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Wave 25 Phase 2 Whole-Core `W4_STD_PROD` (`w4_chimera_mpu_top`) Live Re-Sizing:
  1. 55 nm `ICsprout55 v2` (`USE_ICS55_HARD_SRAM=1`, `ENABLE_TILE_L0=1`, `SYNC_PRED_SRAM=1`,
     `OMNI_EN=1`, `-DSYNTH_ICSPROUT55`) — proving `116 + 13 = 129` bound official hard SRAM
     macros (`0` `$dlatch/$div/$mod`), measuring exact stdcells, FFs, stdcell `mm^2` / `kGE`,
     `u_cvm_fe` hierarchical delta, and honest 55 nm die re-sizing vs Wave 24 (`0aa384cc` /
     `prod_core_macro_manifest.json`, `43.56 mm^2` baseline).
  2. AWS EC2 F2 `XCVU47P` (`yosys synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl` +
     `abc -lut 6`, recursive whitebox leaf counting) — measuring live whole-core LUT6, LUTRAM,
     FF, BRAM36, URAM288, and DSP48E2 delta vs Wave 24's `1,688,784` core LUT6 (`129.54%`) /
     `1,693,557` core+shell LUT6 (`129.91%` of `1,303,680` VU47P LUT6).

Runs strictly on host Yosys `read_slang` with `OMP_NUM_THREADS=1` (zero Docker containers).
"""

from __future__ import annotations

import argparse
import json
import lzma
import math
import os
import re
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path

MODULE_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(MODULE_DIR))
import common_ics55 as c  # noqa: E402

WORK_DIR = c.BUILD_ROOT / "core_resizing"
OUT_DIR = MODULE_DIR / "core_resizing"

EXPECTED_129_MACROS = {
    "ics55_ecos_sram_64x128_m4": 16,      # Tile-L0: 4 banks x 4 slices (16 KiB)
    "ics55_ecos_sram_256x128_m4": 24,     # L1I Data (16) + Chimera-DuC-512 (8)
    "ics55_ecos_sram_256x64_m4_ww": 9,    # L1I Tag (4) + Chimera ParseVM (3) + Emitter (2)
    "ics55_ecos_sram_128x64_m4_vt2": 64,  # L1D Data: 2 banks x 4 ways x 8 words (64 KiB)
    "ics55_ecos_sram_128x32_m4_ww": 16,   # L1D Tag:  2 banks x 4 ways x 2x32b (6.25 KiB)
}

VU47P_BUDGET = {
    "device": "XCVU47P (AWS EC2 F2 UltraScale+ xcup)",
    "part": "xcvu47p-fsvh2892-2-e",
    "lut6": 1_303_680,
    "ff": 2_607_360,
    "bram36": 2_016,
    "uram288": 960,
    "dsp48e2": 9_024,
    "cl_shell_lut6_measured": 4_773,
    "cl_shell_ff_measured": 3_744,
    "cl_shell_bram36_measured": 0,
}


def run_yosys_script(ys_text: str, tag: str, timeout_s: int = 3600) -> tuple[str, float]:
    WORK_DIR.mkdir(parents=True, exist_ok=True)
    ys_path = WORK_DIR / f"{tag}.ys"
    log_path = WORK_DIR / f"{tag}.log"
    ys_path.write_text(ys_text)
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"
    t0 = time.monotonic()
    proc = subprocess.run(
        ["yosys", "-m", c.SLANG_SO, "-l", str(log_path), "-q", "-s", str(ys_path)],
        cwd=str(c.REPO_ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=timeout_s,
    )
    dt = round(time.monotonic() - t0, 2)
    log_txt = log_path.read_text(errors="replace") if log_path.is_file() else proc.stdout
    if proc.returncode != 0:
        tail = "\n".join((log_txt or proc.stdout).splitlines()[-50:])
        raise RuntimeError(f"Yosys [{tag}] failed (rc={proc.returncode}, {dt}s):\n{tail}")
    return log_txt, dt


def run_whole_core_55nm(reuse_synth: bool = False) -> dict:
    print("=== [1/2] WHOLE-CORE W4_STD_PROD 55nm ICsprout55 v2 (129 HARD MACROS) SYNTHESIS ===", flush=True)
    sku_rtl = c.ensure_sku_manifest("W4_STD_PROD")
    ylib = c.ensure_yosys_filtered_lib()
    prod_macros = sorted(EXPECTED_129_MACROS.keys())
    macro_libs = [str(c.sram_host_paths(m)["lib_tt"]) for m in prod_macros]

    elab_json = WORK_DIR / "w4_prod_129m_elab.json"
    stat_json = WORK_DIR / "w4_prod_129m_stat.json"
    synth_v = WORK_DIR / "w4_prod_129m_synth.v"

    read_libs_str = (
        f"read_liberty -lib {c.HOST_SC_LIB_TT}\n"
        f"read_liberty -lib {ylib}\n"
        + "\n".join(f"read_liberty -lib {ml}" for ml in macro_libs)
    )
    lib_stat_args = f"-liberty {c.HOST_SC_LIB_TT} " + " ".join(f"-liberty {ml}" for ml in macro_libs)

    ys = f"""{read_libs_str}
read_slang --std 1800-2017 --single-unit --libraries-inherit-macros --keep-hierarchy --no-implicit-memories --unroll-limit=65536 \\
  -DSYNTHESIS -DSYNTH_ICSPROUT55 -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \\
  -GUSE_ICS55_HARD_SRAM=1 -GENABLE_TILE_L0=1 -GSYNC_PRED_SRAM=1 -GOMNI_EN=1 -GTPL_XOR_COMPACT=0 -GICG_EN=0 \\
  -I{sku_rtl} -Irtl/common -Irtl/core -Iproducts/w4_chimera_mpu/rtl -Iproducts/w4_chimera_mpu/nodes/icsprout55 \\
  -Y .sv -y rtl/core -y rtl/common -y products/w4_chimera_mpu/nodes/icsprout55 \\
  --top w4_chimera_mpu_top \\
  rtl/core/mosaic_pkg.sv rtl/core/mosaic_uop_pkg.sv \\
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv \\
  products/w4_chimera_mpu/nodes/icsprout55/w4_sram_1rw_ics55.sv \\
  products/w4_chimera_mpu/nodes/icsprout55/w4_tile_l0_data_ics55.sv \\
  products/w4_chimera_mpu/nodes/icsprout55/w4_chimera_sram_ics55.sv \\
  rtl/core/mosaic_ztso_snoop.sv rtl/core/mosaic_core.sv \\
  products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv
hierarchy -check -top w4_chimera_mpu_top
proc
opt -fast
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
memory -nomap
opt_clean
write_json {elab_json}

# Identical apples-to-apples sync-$mem_v2 cut as Wave 24 prod_core_macro_manifest.json:
select -count t:$mem_v2
delete t:$mem_v2 r:RD_CLK_ENABLE=1'b1 %i
select -count t:$mem_v2
opt_clean
memory_map
opt -fast
techmap
opt -fast
dfflibmap -liberty {ylib}
abc -liberty {ylib} -script +strash;map
opt_clean
tee -q -o {stat_json} stat -json -top w4_chimera_mpu_top {lib_stat_args}
write_verilog -noattr -noexpr {synth_v}
"""
    existing_log = WORK_DIR / "w4_prod_55nm_129m.log"
    if reuse_synth and elab_json.is_file() and stat_json.is_file() and existing_log.is_file():
        log_txt = existing_log.read_text(encoding="utf-8", errors="replace")
        m_dt = re.search(r"time:\s*([0-9.]+)s", log_txt)
        dt = round(float(m_dt.group(1)), 2) if m_dt else 0.0
    else:
        log_txt, dt = run_yosys_script(ys, "w4_prod_55nm_129m", timeout_s=3600)

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    compact_55 = [
        ln for ln in log_txt.splitlines()
        if any(tok in ln for tok in ("Executing ", "Mapping memory ", "Number of ", "Chip area ", "ics55_", "CKGT", "End of script", "Time spent:", "select -assert-none", "Counted "))
    ]
    (OUT_DIR / "w4_prod_55nm_129m_yosys_summary.log.xz").write_bytes(
        lzma.compress(("\n".join(compact_55) + "\n").encode("utf-8"), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
    )

    elab = json.loads(elab_json.read_text())
    modules = elab["modules"]
    macro_instances = []

    def walk(mod_name: str, hier_prefix: str) -> None:
        mod = modules.get(mod_name)
        if not mod:
            return
        for cname, cdata in sorted(mod.get("cells", {}).items()):
            ctype = cdata.get("type", "")
            full_path = f"{hier_prefix}.{cname.lstrip(chr(92))}"
            if ctype.startswith("ics55_ecos_sram_"):
                sp = c.MACRO_SPECS[ctype]
                macro_instances.append({
                    "instance_path": full_path,
                    "macro_cell": ctype,
                    "bare_area_um2": round(sp["w"] * sp["h"], 3),
                })
            elif ctype in modules:
                walk(ctype, full_path)

    walk("w4_chimera_mpu_top", "w4_chimera_mpu_top")
    elab_macro_counts = dict(Counter(m["macro_cell"] for m in macro_instances))

    raw_stat = stat_json.read_text()
    stat_data = json.loads(raw_stat[raw_stat.find("{") : raw_stat.rfind("}") + 1])
    design_stat = stat_data["design"]
    design_cells = design_stat.get("num_cells_by_type", {})
    stat_macro_counts = {k: v for k, v in design_cells.items() if k.startswith("ics55_ecos_sram_")}

    if elab_macro_counts != EXPECTED_129_MACROS or stat_macro_counts != EXPECTED_129_MACROS:
        raise RuntimeError(
            f"129-macro verification failed! elab={elab_macro_counts} stat={stat_macro_counts} exp={EXPECTED_129_MACROS}"
        )

    icg_count = int(design_cells.get("CKGTX2_9TSVT", 0))
    total_chip_area_um2 = float(design_stat.get("area", 0.0))
    bound_sram_bare_um2 = sum(
        cnt * (c.MACRO_SPECS[m]["w"] * c.MACRO_SPECS[m]["h"]) for m, cnt in EXPECTED_129_MACROS.items()
    )
    bound_stdcell_um2 = max(0.0, total_chip_area_um2 - bound_sram_bare_um2)
    bound_stdcell_mm2 = round(bound_stdcell_um2 / 1e6, 4)
    bound_stdcell_kge = round(bound_stdcell_um2 / (c.NAND2_UM2 * 1000.0), 2)
    total_ffs = sum(v for k, v in design_cells.items() if k.startswith(("DFF", "SDFF")))
    total_stdcells = sum(v for k, v in design_cells.items() if not k.startswith("ics55_ecos_sram_"))

    # Recursive u_cvm_fe breakdown inside w4_chimera_mpu_top
    mod_stats = {k.lstrip("\\"): v for k, v in stat_data.get("modules", {}).items()}
    mod_cache: dict[str, dict] = {}

    def compute_mod(mname: str) -> dict:
        if mname in mod_cache:
            return mod_cache[mname]
        ms = mod_stats.get(mname, {})
        cbt = ms.get("num_cells_by_type", {})
        stdcells = ffs = macros = 0
        m_area = 0.0
        for ct, cnt in cbt.items():
            if ct.startswith("ics55_ecos_sram_"):
                macros += cnt
                m_area += cnt * (c.MACRO_SPECS[ct]["w"] * c.MACRO_SPECS[ct]["h"])
            elif ct in mod_stats:
                ch = compute_mod(ct)
                stdcells += cnt * ch["stdcells"]
                ffs += cnt * ch["ffs"]
                macros += cnt * ch["macros"]
                m_area += cnt * ch["macro_area_um2"]
            else:
                stdcells += cnt
                if ct.startswith(("DFF", "SDFF")):
                    ffs += cnt
        tot_area = float(ms.get("area", 0.0))
        sc_area = max(0.0, tot_area - m_area)
        res = {
            "stdcells": stdcells,
            "ffs": ffs,
            "macros": macros,
            "macro_area_um2": round(m_area, 2),
            "stdcell_area_um2": round(sc_area, 2),
            "stdcell_mm2": round(sc_area / 1e6, 4),
            "stdcell_kge": round(sc_area / (c.NAND2_UM2 * 1000.0), 2),
        }
        mod_cache[mname] = res
        return res

    cvm_fe_stats = {}
    for mname in mod_stats:
        if mname.startswith("mosaic_chimera_v25_fe$"):
            cvm_fe_stats = compute_mod(mname)
            break

    # Baseline from Wave 24 prod_core_macro_manifest.json (0aa384cc)
    w24_manifest = json.loads(
        (c.REPO_ROOT / "products/w4_chimera_mpu/pnr/icsprout55_w4_prod/prod_core_macro_manifest.json").read_text()
    )
    w24_top = w24_manifest["bound_stdcell_census_55nm"]["top25_hierarchical_modules"][0]
    w24_cvm = next(
        x for x in w24_manifest["bound_stdcell_census_55nm"]["top25_hierarchical_modules"]
        if x["base_module"] == "mosaic_chimera_v25_fe"
    )

    # Honest 55nm die re-sizing at 60% stdcell utilization (matching Wave 24 methodology):
    # Note: Wave 24 had 3.2327 mm^2 bare across 188 macros (incl. 0.1329 mm^2 placeholder for 4 ParseVM macros);
    # Wave 25 binds 13 real Chimera macros (0.3533 mm^2 bare, replacing the 0.1329 mm^2 placeholder -> +0.2204 mm^2 bare).
    new_total_sram_bare_mm2 = round(3.2327 - 0.1329 + 0.35327, 4)  # 3.4531 mm^2 across 197 macros
    new_sram_with_halos_mm2 = round(new_total_sram_bare_mm2 * 1.45, 4)
    req_stdcell_core_60_mm2 = round(bound_stdcell_mm2 / 0.60, 4)
    req_total_core_60_mm2 = round(req_stdcell_core_60_mm2 + new_sram_with_halos_mm2, 4)
    req_core_side_mm = math.sqrt(req_total_core_60_mm2)
    # 180 um IO pad ring per side (+0.36 mm), rounded up to 0.05 mm step
    new_die_side_mm = round(math.ceil((req_core_side_mm + 0.36) * 20.0) / 20.0, 2)
    new_die_area_mm2 = round(new_die_side_mm * new_die_side_mm, 4)
    util_on_existing_43p56_die_pct = round(
        100.0 * bound_stdcell_mm2 / (38.9376 - new_sram_with_halos_mm2), 2
    )

    res = {
        "synth_wall_s": dt,
        "zero_dlatch_div_mod": True,
        "ckgtx2_9tsvt_icg_count": icg_count,
        "before_w24_0aa384cc": {
            "bound_hard_macros": 116,
            "bound_sram_bare_mm2": 1.8406,
            "total_stdcells": w24_top["total_stdcells"],
            "total_ffs": w24_top["total_ffs"],
            "stdcell_mm2": w24_top["total_stdcell_mm2"],
            "stdcell_kge": w24_top["total_stdcell_kge"],
            "u_cvm_fe": {
                "stdcells": w24_cvm["total_stdcells"],
                "ffs": w24_cvm["total_ffs"],
                "macros": 0,
                "stdcell_mm2": w24_cvm["total_stdcell_mm2"],
                "stdcell_kge": w24_cvm["total_stdcell_kge"],
            },
            "die_60pct_mm": "6.60 x 6.60",
            "die_60pct_mm2": 43.56,
        },
        "after_git_sha": subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], cwd=str(c.REPO_ROOT), text=True).strip(),
        "after_w25_omni": {
            "bound_hard_macros": 129,
            "bound_macro_counts": EXPECTED_129_MACROS,
            "bound_sram_bare_mm2": round(bound_sram_bare_um2 / 1e6, 4),
            "total_stdcells": total_stdcells,
            "total_ffs": total_ffs,
            "stdcell_mm2": bound_stdcell_mm2,
            "stdcell_kge": bound_stdcell_kge,
            "u_cvm_fe": cvm_fe_stats,
            "die_60pct_resized_mm": f"{new_die_side_mm:.2f} x {new_die_side_mm:.2f}",
            "die_60pct_resized_mm2": new_die_area_mm2,
            "stdcell_util_on_43p56mm2_die_pct": util_on_existing_43p56_die_pct,
            "u_cvm_fe_total_bare_pct_of_43p56mm2_die": round(
                100.0 * (cvm_fe_stats.get("stdcell_mm2", 0.0) + cvm_fe_stats.get("macro_area_um2", 0.0) / 1e6) / 43.56, 3
            ),
        },
        "deltas": {
            "bound_hard_macros_delta": +13,
            "total_stdcells_delta": total_stdcells - w24_top["total_stdcells"],
            "total_stdcells_pct": round(100.0 * (total_stdcells - w24_top["total_stdcells"]) / w24_top["total_stdcells"], 2),
            "total_ffs_delta": total_ffs - w24_top["total_ffs"],
            "total_ffs_pct": round(100.0 * (total_ffs - w24_top["total_ffs"]) / w24_top["total_ffs"], 2),
            "stdcell_mm2_delta": round(bound_stdcell_mm2 - w24_top["total_stdcell_mm2"], 4),
            "stdcell_kge_delta": round(bound_stdcell_kge - w24_top["total_stdcell_kge"], 2),
            "stdcell_area_pct": round(100.0 * (bound_stdcell_mm2 - w24_top["total_stdcell_mm2"]) / w24_top["total_stdcell_mm2"], 2),
            "die_60pct_mm2_delta": round(new_die_area_mm2 - 43.56, 4),
            "die_60pct_mm2_pct": round(100.0 * (new_die_area_mm2 - 43.56) / 43.56, 2),
        },
    }
    print(json.dumps(res["deltas"], indent=2), flush=True)
    return res


def parse_xilinx_stat_json(stat_json_path: Path, top_name: str) -> dict:
    raw_txt = stat_json_path.read_text(encoding="utf-8")
    raw = json.loads(raw_txt[raw_txt.find("{") : raw_txt.rfind("}") + 1])
    modules = raw.get("modules", {})
    top_key = f"\\{top_name}" if f"\\{top_name}" in modules else top_name

    def walk_cells(mname: str) -> dict[str, int]:
        acc: dict[str, int] = {}
        md = modules.get(mname, {})
        for cname, cnt in md.get("num_cells_by_type", {}).items():
            ci = int(cnt)
            sub_key = cname if cname in modules else (f"\\{cname}" if f"\\{cname}" in modules else None)
            if sub_key:
                for sk, sv in walk_cells(sub_key).items():
                    acc[sk] = acc.get(sk, 0) + sv * ci
            else:
                acc[cname] = acc.get(cname, 0) + ci
        return acc

    def bucket_cells(cell_map: dict[str, int]) -> dict:
        lut_logic = lutram = srl = ff = latch = carry8 = dsp48e2 = ramb36 = ramb18 = uram288 = 0
        for cname, cnt in cell_map.items():
            ci = int(cnt)
            u = cname.upper()
            if u in ("LUT1", "LUT2", "LUT3", "LUT4", "LUT5", "LUT6", "INV"):
                lut_logic += ci
            elif u.startswith(("RAM32", "RAM64", "RAM128", "RAM256")):
                if u in ("RAM64M8", "RAM32M16"):
                    lutram += ci * 8
                elif "M" in u or u == "RAM128X1D":
                    lutram += ci * 4
                elif "X1D" in u or u == "RAM128X1S":
                    lutram += ci * 2
                elif u == "RAM256X1S":
                    lutram += ci * 4
                elif u == "RAM256X1D":
                    lutram += ci * 8
                else:
                    lutram += ci
            elif u.startswith("SRL"):
                srl += ci
            elif u in ("FDRE", "FDSE", "FDCE", "FDPE", "FDRE_1", "FDSE_1", "FDCE_1", "FDPE_1"):
                ff += ci
            elif u.startswith("LD"):
                latch += ci
            elif u in ("CARRY8", "CARRY4"):
                carry8 += ci
            elif u.startswith("DSP48"):
                dsp48e2 += ci
            elif u.startswith("RAMB36"):
                ramb36 += ci
            elif u.startswith("RAMB18"):
                ramb18 += ci
            elif u.startswith("URAM288"):
                uram288 += ci
        return {
            "lut6_total": lut_logic + lutram + srl,
            "lut_logic": lut_logic,
            "lutram_luts": lutram,
            "srl_luts": srl,
            "ff": ff,
            "latch": latch,
            "carry8": carry8,
            "dsp48e2": dsp48e2,
            "ramb36e2": ramb36,
            "ramb18e2": ramb18,
            "bram36_equiv": ramb36 + math.ceil(ramb18 / 2.0),
            "uram288": uram288,
        }

    res = bucket_cells(walk_cells(top_key))
    # Extract u_cvm_fe cumulative Xilinx resources
    for mname in modules:
        if "mosaic_chimera_v25_fe$" in mname:
            res["u_cvm_fe_cumulative"] = bucket_cells(walk_cells(mname))
            break
    return res


def run_whole_core_vu47p() -> dict:
    print("=== [2/2] WHOLE-CORE W4_STD_PROD AWS EC2 F2 XCVU47P (xcup -uram) SYNTHESIS ===", flush=True)
    sku_rtl = c.ensure_sku_manifest("W4_STD_PROD")
    step1_il = WORK_DIR / "w4_prod_xcup_stepA.il"
    stat_json = WORK_DIR / "w4_prod_xcup_stat.json"
    abc_lut6_fast = WORK_DIR / "abc_lut6_fast.script"
    WORK_DIR.mkdir(parents=True, exist_ok=True)
    abc_lut6_fast.write_text("strash; &get -n; &st; &if -K 6; &put\n")

    core_svs = sorted(
        str(p.relative_to(c.REPO_ROOT))
        for p in (c.REPO_ROOT / "rtl" / "core").glob("*.sv")
        if p.name not in ("mosaic_pkg.sv", "mosaic_uop_pkg.sv")
    )
    common_svs = sorted(str(p.relative_to(c.REPO_ROOT)) for p in (c.REPO_ROOT / "rtl" / "common").glob("*.sv"))
    srcs = [
        "rtl/core/mosaic_pkg.sv",
        "rtl/core/mosaic_uop_pkg.sv",
        "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
    ] + common_svs + core_svs + ["products/w4_chimera_mpu/rtl/w4_chimera_mpu_top.sv"]
    seen = set()
    ordered_srcs = [x for x in srcs if not (x in seen or seen.add(x))]

    step_a = f"""read_slang --std 1800-2017 --single-unit --keep-hierarchy --no-implicit-memories --unroll-limit=65536 \\
  -DSYNTHESIS -DW4_ENFORCE_SKU_GEOM -DW4_DEFAULT_SKU_STD_PROD \\
  -GSYNC_PRED_SRAM=1 -GENABLE_TILE_L0=0 -GOMNI_EN=1 -GICG_EN=0 \\
  -I{sku_rtl} -Irtl/common -Irtl/core -Iproducts/w4_chimera_mpu/rtl -Iproducts/w4_chimera_mpu/bus \\
  --top w4_chimera_mpu_top {" ".join(ordered_srcs)}
hierarchy -check -top w4_chimera_mpu_top
proc
opt_expr
opt_clean
check -assert
select -assert-none t:\\$dlatch t:\\$mod t:\\$div
opt_dff
opt_clean
opt_mem
opt_mem_priority
opt_mem_feedback
memory_bmux2rom
memory_dff
opt_clean
memory_collect
select -set sync_mems t:\\$mem_v2 r:RD_CLK_ENABLE=1'1 %i t:\\$mem_v2 r:RD_CLK_ENABLE=2'b11 %i %u t:\\$mem_v2 r:RD_CLK_ENABLE=4'b1111 %i %u
select -set async_mems t:\\$mem_v2 @sync_mems %d
setattr -unset ram_style @async_mems
select -clear
setattr -unset ram_style */m:*cam_meta_mem_q */m:*cam_desc_mem_q */m:*cam_imm_mem_q */c:*cam_meta_mem_q */c:*cam_desc_mem_q */c:*cam_imm_mem_q */m:*data_mem_q */c:*data_mem_q
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top w4_chimera_mpu_top -run begin:begin
wreduce
peepopt
opt_clean
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top w4_chimera_mpu_top -run map_dsp:map_dsp
techmap -map +/cmp2lut.v -map +/cmp2lcu.v -D LUT_WIDTH=6
alumacc
opt_expr
opt_clean
synth_xilinx -family xcup -uram -noiopad -noclkbuf -nosrl -top w4_chimera_mpu_top -run map_memory:map_memory
write_rtlil {step1_il}
"""
    log_a, dt_a = run_yosys_script(step_a, "w4_prod_xcup_stepA", timeout_s=3600)

    step_b = f"""read_rtlil {step1_il}
memory_map
opt_expr
opt_dff
opt_clean
techmap -map +/techmap.v -map +/xilinx/arith_map.v -D _EXPLICIT_CARRY -D LUT_SIZE=6
opt_expr
opt_clean
techmap -map +/techmap.v -map +/xilinx/cells_map.v
opt_clean
dfflegalize -cell $_DFFE_?P?P_ 01 -cell $_SDFFE_?P?P_ 01 -cell $_DLATCH_?P?_ 01
techmap -map +/xilinx/ff_map.v
opt_expr -mux_undef -noclkinv
abc -lut 6 -script {abc_lut6_fast}
opt_clean
techmap -map +/xilinx/lut_map.v -map +/xilinx/cells_map.v -D LUT_WIDTH=6
xilinx_dffopt
opt_lut_ins -tech xilinx
opt_clean
tee -q -o {stat_json} stat -tech xilinx -top w4_chimera_mpu_top -json
"""
    log_b, dt_b = run_yosys_script(step_b, "w4_prod_xcup_stepB", timeout_s=3600)
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    compact_lines = [
        ln for ln in (log_a + "\n" + log_b).splitlines()
        if any(tok in ln for tok in ("Executing ", "mapping memory ", "forced mapping ", "Number of ", "End of script", "Time spent:", "check -assert", "select -assert-none"))
    ]
    (OUT_DIR / "w4_prod_xcup_yosys_summary.log.xz").write_bytes(
        lzma.compress(("\n".join(compact_lines) + "\n").encode("utf-8"), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
    )

    post = parse_xilinx_stat_json(stat_json, "w4_chimera_mpu_top")
    post["synth_time_s"] = round(dt_a + dt_b, 2)

    w24_f2 = json.loads((c.REPO_ROOT / "products/w4_chimera_mpu/fpga/aws_f2/vu47p_post_opt_sizing.json").read_text())
    b_core = w24_f2["fpga_xcup_comparison"]["post_opt_measured"]
    sh_lut = VU47P_BUDGET["cl_shell_lut6_measured"]

    before_core_lut = b_core["lut6_total"]
    before_with_shell_lut = before_core_lut + sh_lut
    after_core_lut = post["lut6_total"]
    after_with_shell_lut = after_core_lut + sh_lut

    res = {
        "vu47p_budget": VU47P_BUDGET,
        "before_w24_0aa384cc": {
            "core_lut6_total": before_core_lut,
            "core_lut_logic": b_core["lut_logic"],
            "core_lutram_luts": b_core["lutram_luts"],
            "core_ff": b_core["ff"],
            "core_bram36_equiv": b_core["bram36_equiv"],
            "core_uram288": b_core["uram288"],
            "core_dsp48e2": b_core["dsp48e2"],
            "core_lut_pct_vu47p": round(100.0 * before_core_lut / VU47P_BUDGET["lut6"], 2),
            "core_plus_cl_shell_lut6": before_with_shell_lut,
            "core_plus_cl_shell_lut_pct_vu47p": round(100.0 * before_with_shell_lut / VU47P_BUDGET["lut6"], 2),
        },
        "after_git_sha": subprocess.check_output(["git", "rev-parse", "--short", "HEAD"], cwd=str(c.REPO_ROOT), text=True).strip(),
        "after_w25_omni": {
            **post,
            "core_lut_pct_vu47p": round(100.0 * after_core_lut / VU47P_BUDGET["lut6"], 2),
            "core_plus_cl_shell_lut6": after_with_shell_lut,
            "core_plus_cl_shell_lut_pct_vu47p": round(100.0 * after_with_shell_lut / VU47P_BUDGET["lut6"], 2),
            "core_ff_pct_vu47p": round(100.0 * post["ff"] / VU47P_BUDGET["ff"], 2),
            "core_bram36_pct_vu47p": round(100.0 * post["bram36_equiv"] / VU47P_BUDGET["bram36"], 2),
            "core_uram288_pct_vu47p": round(100.0 * post["uram288"] / VU47P_BUDGET["uram288"], 2),
        },
        "deltas": {
            "lut6_delta": after_core_lut - before_core_lut,
            "lut6_pct_delta": round(100.0 * (after_core_lut - before_core_lut) / before_core_lut, 2),
            "vu47p_lut_util_pct_points_delta": round(
                100.0 * (after_with_shell_lut - before_with_shell_lut) / VU47P_BUDGET["lut6"], 2
            ),
            "lutram_luts_delta": post["lutram_luts"] - b_core["lutram_luts"],
            "ff_delta": post["ff"] - b_core["ff"],
            "ff_pct_delta": round(100.0 * (post["ff"] - b_core["ff"]) / b_core["ff"], 2),
            "bram36_equiv_delta": post["bram36_equiv"] - b_core["bram36_equiv"],
            "uram288_delta": post["uram288"] - b_core["uram288"],
        },
    }
    print(json.dumps(res["deltas"], indent=2), flush=True)
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--target", choices=["55nm", "vu47p", "all"], default="all")
    ap.add_argument("--reuse-synth", action="store_true")
    args = ap.parse_args()

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    summary_path = OUT_DIR / "core_resizing_summary.json"
    summary = json.loads(summary_path.read_text()) if summary_path.is_file() else {}

    if args.target in ("55nm", "all"):
        summary["w4_std_prod_55nm_icsprout55"] = run_whole_core_55nm(reuse_synth=args.reuse_synth)
        summary_path.write_text(json.dumps(summary, indent=2) + "\n")
    if args.target in ("vu47p", "all"):
        summary["w4_std_prod_aws_f2_vu47p"] = run_whole_core_vu47p()
        summary_path.write_text(json.dumps(summary, indent=2) + "\n")

    print(f"[core-resizing] Wrote {summary_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
