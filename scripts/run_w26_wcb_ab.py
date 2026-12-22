#!/usr/bin/env python3
"""Run matched ICsprout55 WCB synthesis and post-global-route, three-corner STA."""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
RTL = "rtl/core/lsu_cache/mosaic_wcb.sv"
BASELINE = "65bdea06e56f984a75b541a35bc95cda253a20f3"
PDK = Path.home() / "mosaic-ref/pdk/icsprout55-pdk"
SLANG = Path.home() / "mosaic-ref/eda/yosys-slang/build/slang.so"
CELL = Path("IP/STD_cell/ICsprout55_SC9T_BASIC_SVT")
CORNERS = ("tt_v1p2_25c", "ss_v1p08_125c", "ff_v1p32_-40c")
TECH_LEF = Path("prtech/techLEF/N551P6M_ecos.lef")
CELL_LEF = CELL / "lef/ICsprout55_9TSVT_basic.lef"
LIBS = [CELL / f"liberty/ICsprout55_9TSVT_{corner}_basic_nldm.lib" for corner in CORNERS]

SDC = """create_clock -name core_clk -period 2.5 [get_ports clk]
set_clock_uncertainty -setup 0.15 [get_clocks core_clk]
set_clock_uncertainty -hold 0.05 [get_clocks core_clk]
set_clock_transition 0.10 [get_clocks core_clk]
set_input_delay 0.50 -clock core_clk [get_ports {rst *_i}]
set_input_transition 0.10 [get_ports {rst *_i}]
set_output_delay 0.50 -clock core_clk [all_outputs]
set_load 0.015 [all_outputs]
set_max_transition 0.40 [current_design]
set_max_fanout 16 [current_design]
"""
PLACE = f"""set variant $::env(WCB_VARIANT)
set_thread_count 2
read_lef /pdk/{TECH_LEF}
read_lef /pdk/{CELL_LEF}
read_liberty /pdk/{LIBS[0]}
read_verilog /tmp/${{variant}}_mapped.v
link_design mosaic_wcb
read_sdc /tmp/clocks.sdc
initialize_floorplan -die_area {{0 0 360 360}} -core_area {{10 10 350 350}} -site SC9T_site
make_tracks
set_routing_layers -signal MET2-T4M2 -clock MET3-T4M2
set_wire_rc -signal -layer MET2
set_wire_rc -clock -layer MET3
place_pins -hor_layers MET3 -ver_layers MET4
global_placement -density 0.56
estimate_parasitics -placement
repair_design
repair_timing -setup
detailed_placement
check_placement
global_route -congestion_iterations 40
estimate_parasitics -global_routing -spef_file /tmp/${{variant}}.spef
write_verilog /tmp/${{variant}}_grt.v
report_design_area
"""
STA = """set variant $::env(WCB_VARIANT)
set corner $::env(WCB_CORNER)
""" + f"""read_lef /pdk/{TECH_LEF}
read_lef /pdk/{CELL_LEF}
read_liberty /pdk/{CELL}/liberty/ICsprout55_9TSVT_${{corner}}_basic_nldm.lib
""" + """read_verilog /tmp/${variant}_grt.v
link_design mosaic_wcb
read_sdc /tmp/clocks.sdc
read_spef /tmp/${variant}.spef
foreach type {max min} {
  foreach scope {all reg} {
    puts "WCB_PATH $variant $corner $type $scope"
    if {$scope eq "reg"} {
      report_checks -path_delay $type -from [all_registers] -to [all_registers] -digits 4
    } else {report_checks -path_delay $type -digits 4}
  }
}
"""
RUN = """set -eu
cd /tmp
tar xf -
openroad=/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad
for variant in before after; do
  export WCB_VARIANT="$variant"
  echo "WCB_PLACE $variant"
  "$openroad" -no_init -exit /tmp/place.tcl
  for corner in """ + " ".join(CORNERS) + """; do
    export WCB_CORNER="$corner"
    "$openroad" -no_init -exit /tmp/sta.tcl
  done
done
"""


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def synth(work, variant, source, slang, tt_lib):
    directory = work / variant
    directory.mkdir(exist_ok=True)
    source_copy = directory / "mosaic_wcb.sv"
    source_copy.write_bytes(source)
    frontend = f"""plugin -i "{slang}"
read_slang --single-unit --std 1800-2017 -DSYNTHESIS --top mosaic_wcb mosaic_wcb.sv
"""
    check_cells = "select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor\n"
    (directory / "precheck.ys").write_text(frontend + "proc\n" + check_cells)
    (directory / "map.ys").write_text(frontend + "synth -top mosaic_wcb -flatten -noabc\n" + check_cells + f"""dfflibmap -liberty "{tt_lib}"
abc -D 1500 -liberty "{tt_lib}"
clean
stat -liberty "{tt_lib}"
write_verilog -noattr -noexpr -nohex mapped.v
""")
    with (directory / "precheck.log").open("w") as stream:
        subprocess.run(["yosys", "-Q", "-s", "precheck.ys"], cwd=directory,
                       stdout=stream, stderr=subprocess.STDOUT, check=True)
    log = directory / "synth.log"
    with log.open("w") as stream:
        subprocess.run(["yosys", "-Q", "-s", "map.ys"], cwd=directory,
                       stdout=stream, stderr=subprocess.STDOUT, check=True)
    mapping = log.read_text()
    return {"rtl_sha256": digest(source_copy), "mapped_sha256": digest(directory / "mapped.v"),
            "map_area_um2": float(re.search(r"Chip area for module .*?:\s*([\d.]+)", mapping)[1]),
            "sequential_area_um2": float(re.search(r"used for sequential elements:\s*([\d.]+)", mapping)[1])}


def route(work, args):
    # Stream the two netlists to support Lima even when --out is outside its shared home.
    for name, contents in [("clocks.sdc", SDC), ("place.tcl", PLACE), ("sta.tcl", STA)]:
        (work / name).write_text(contents)
    with tarfile.open(work / "inputs.tar", "w") as archive:
        for name in ("clocks.sdc", "place.tcl", "sta.tcl"):
            archive.add(work / name, arcname=name)
        for variant in ("before", "after"):
            archive.add(work / variant / "mapped.v", arcname=f"{variant}_mapped.v")
    docker = ["docker"]
    if args.lima or not shutil.which("docker"):
        docker = ["limactl", "shell", args.lima or "mosaic-rosetta", "--", "docker"]
    image_id = subprocess.check_output(docker + ["image", "inspect", "--format", "{{.Id}}",
                                                args.image], text=True).strip()
    cmd = docker + ["run", "--rm", "-i", "--pull", "never", "--platform", "linux/amd64",
                    "--network", "none", "--read-only", "--tmpfs", "/tmp:rw,exec,size=2g",
                    "--volume", f"{args.pdk.resolve()}:/pdk:ro", "--entrypoint", "/bin/sh",
                    image_id, "-c", RUN]
    with (work / "inputs.tar").open("rb") as archive, (work / "route.log").open("w") as log:
        subprocess.run(cmd, stdin=archive, stdout=log, stderr=subprocess.STDOUT, check=True)
    return image_id


def read_paths(log, variant):
    section = log.split(f"WCB_PLACE {variant}\n", 1)[1].split("WCB_PLACE ", 1)[0]
    area = int(re.search(r"Design area (\d+) um\^2", section)[1])
    results = {}
    for corner in CORNERS:
        row = {}
        for timing in ("max", "min"):
            for scope in ("all", "reg"):
                block = section.split(f"WCB_PATH {variant} {corner} {timing} {scope}\n", 1)[1]
                path = block.split("WCB_PATH ", 1)[0]
                slack = float(re.search(r"(-?[\d.]+)\s+slack \((?:MET|VIOLATED)\)", path)[1])
                row[f"{timing}_{scope}_slack_ns"] = slack
                if timing == "max":
                    row[f"{scope}_fmax_mhz"] = round(1000 / (2.5 - slack), 2)
        results[corner] = row
    return {"post_grt_cell_area_um2": area, "corners": results}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_wcb_ab")
    parser.add_argument("--baseline", default=BASELINE, help="Git revision used for the before source")
    parser.add_argument("--pdk", type=Path, default=Path(os.environ.get("ICSPROUT55_PDK", PDK)))
    parser.add_argument("--slang", default=os.environ.get("YOSYS_SLANG_SO", str(SLANG) if SLANG.is_file() else "slang"))
    parser.add_argument("--image", default=os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest"))
    parser.add_argument("--lima", default=os.environ.get("MOSAIC_LIMA_VM"), help="Use Docker in this Lima VM")
    args = parser.parse_args()
    slang_file = Path(args.slang).expanduser()
    if slang_file.is_file():
        args.slang = str(slang_file.resolve())
    work = args.out.resolve()
    work.mkdir(parents=True, exist_ok=True)
    base = subprocess.check_output(["git", "rev-parse", "--verify", f"{args.baseline}^{{commit}}"],
                                   cwd=ROOT, text=True).strip()
    sources = {"before": subprocess.check_output(["git", "show", f"{base}:{RTL}"], cwd=ROOT),
               "after": (ROOT / RTL).read_bytes()}
    results = {k: synth(work, k, v, args.slang, args.pdk.resolve() / LIBS[0])
               for k, v in sources.items()}
    image_id = route(work, args)
    log = (work / "route.log").read_text()
    for variant in sources:
        results[variant].update(read_paths(log, variant))
    receipt = {"baseline_commit": base, "yosys": subprocess.check_output(["yosys", "-V"], text=True).strip(),
               "orfs_image_id": image_id, "pdk_sha256": {str(p): digest(args.pdk / p)
                                                         for p in [TECH_LEF, CELL_LEF, *LIBS]},
               "sdc_sha256": digest(work / "clocks.sdc"), "variants": results}
    if Path(args.slang).is_file():
        receipt["slang_plugin_sha256"] = digest(Path(args.slang))
    output = work / "metrics.json"
    output.write_text(json.dumps(receipt, indent=2) + "\n")
    print(output)


if __name__ == "__main__":
    main()
