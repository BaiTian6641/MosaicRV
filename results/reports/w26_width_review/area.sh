#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Run from the project root with a generated review directory as argument.
set -eu
out=$1
p=products/w4_chimera_mpu
SRAM=${SRAM:-/Users/flare/mosaic-ref/pdk/ics55_ecos_sram/macros}
models=()
for id in 64x128_m4 256x128_m4 256x64_m4_ww 128x64_m4_vt2 128x32_m4_ww; do
    n=ics55_ecos_sram_$id
    models+=("$SRAM/$n/$n/verilog/$n.v")
done
mkdir -p "$out/area"
# These exploratory configurations are intentionally outside the locked production SKU.
verilator --json-only --timing -Wno-fatal -Wno-lint -Wno-SPECIFYIGN -Wno-BLKSEQ \
    -Wno-WIDTH -Wno-UNOPTFLAT -Wno-INITIALDLY -Wno-SYNCASYNCNET -Wno-MULTIDRIVEN \
    -Wno-TIMESCALEMOD -Wno-DECLFILENAME -Wno-VARHIDDEN -DNO_MESSAGE -DW4_DEFAULT_SKU_STD_PROD \
    -GUSE_ICS55_HARD_SRAM=1 -GENABLE_TILE_L0=1 -I"$out/sku/rtl" -Irtl/common -Irtl/core \
    -I"$p/rtl" -I"$p/nodes/icsprout55" -y rtl/core -y rtl/common -y "$p/nodes/icsprout55" \
    "$p/verify/mosaic_core_lint.vlt" --top-module w4_chimera_mpu_top --Mdir "$out/area" \
    "${models[@]}" rtl/core/mosaic_pkg.sv rtl/core/mosaic_uop_pkg.sv "$p/rtl/w4_chimera_mpu_pkg.sv" \
    "$p/nodes/icsprout55/w4_sram_1rw_ics55.sv" "$p/nodes/icsprout55/w4_chimera_sram_ics55.sv" \
    "$p/nodes/icsprout55/w4_tile_l0_data_ics55.sv" rtl/core/mosaic_ztso_snoop.sv \
    rtl/core/mosaic_core.sv "$p/rtl/w4_chimera_mpu_top.sv"

python3 -B - "$out" "$p/pnr/icsprout55_w4_prod/prod_core_macro_manifest.json" <<'PY'
from collections import Counter, defaultdict
import json
from pathlib import Path
import re
import sys

out = Path(sys.argv[1])
manifest = json.loads(Path(sys.argv[2]).read_text())
area = {m["macro_cell"]: m["bare_area_um2"] for m in manifest["hard_sram_proof"]["instances"]}
mods, cells, counts = {}, defaultdict(list), defaultdict(Counter)
# Stream Verilator 5.052 module/cell records, expanding each instance per parent.
with (out / "area/Vw4_chimera_mpu_top.tree.json").open() as f:
    for line in f:
        if '"type":"MODULE"' in line:
            module = re.search(r'^  \{"type":"MODULE","name":"([^"]+)".*?"origName":"([^"]+)"', line)
            if module:
                mod = module[1]
                mods[mod] = module[2]
        elif '"type":"CELL"' in line:
            cell = re.search(r'"type":"CELL","name":"([^"]+)".*?"modName":"([^"]+)"', line)
            if cell:
                cells[mod].append((cell[1], cell[2]))


def visit(module, path):
    name = mods.get(module, module)
    if name.startswith("ics55_ecos_sram_"):
        group = next((g for g in ("u_icache_path", "u_dcache_path", "u_cvm_fe") if g in path), "other")
        counts[group][name] += 1
        return
    for child, unit in cells[module]:
        visit(unit, path + "." + child)


visit("w4_chimera_mpu_top", "")
geom = json.loads((out / "sku/manifest.json").read_text())["geometry"]
# CORE_MCU_HP changes Tile-L0 to a different (non-macro) implementation.
expected_tile = 16 if geom["rob"]["entries"] > 64 else 0
if counts["u_cvm_fe"].total() != 20 or counts["other"].total() != expected_tile:
    raise RuntimeError("Unexpected non-L1 hierarchy, check tool version and elaboration")
n_l1 = counts["u_icache_path"] + counts["u_dcache_path"]
result = {"by_hierarchy": counts, "total_macros": sum(c.total() for c in counts.values()),
          "l1_macros": n_l1.total(),
          "l1_hard_mm2": sum(area[k] * n for k, n in n_l1.items()) / 1e6 if n_l1 else None}
(out / "macros.json").write_text(json.dumps(result, indent=2) + "\n")
print(json.dumps(result))
PY
