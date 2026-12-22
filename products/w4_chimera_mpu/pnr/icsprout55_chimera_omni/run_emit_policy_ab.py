"""Compare four-lane emit policy cones at identical IO load and floorplan."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

import common_ics55 as c


def run(args, work, log):
    with (work / log).open("w") as output:
        subprocess.run(args, cwd=work, stdout=output, stderr=subprocess.STDOUT, check=True)


def experiment(work, top, source, lib):
    work.mkdir(parents=True, exist_ok=True)
    (work / "map.ys").write_text(f"""read_verilog -sv {source}
synth -top {top} -flatten -noabc
abc -liberty {lib}
clean
stat -liberty {lib}
write_verilog -noattr -noexpr -nodec mapped.v
""")
    run(["yosys", "-s", "map.ys"], work, "map.log")
    area = float(re.search(r"Chip area for module.*?:\s*([\d.]+)",
                           (work / "map.log").read_text()).group(1))
    (work / "io.sdc").write_text("""create_clock -name boundary -period 10
set_input_delay -clock boundary 0 [all_inputs]
set_output_delay -clock boundary 0 [all_outputs]
set_input_transition 0.10 [all_inputs]
set_load 0.010 [all_outputs]
""")
    (work / "route.tcl").write_text(f"""set_thread_count 2
read_lef {c.C_TECH_LEF}
read_lef {c.C_SC_LEF}
read_liberty {c.C_SC_LIB_TT}
read_verilog /work/mapped.v
link_design {top}
read_sdc /work/io.sdc
{c.ICS55_RC_ONLY_TCL}
initialize_floorplan -die_area {{0 0 100 100}} -core_area {{5 5 95 95}} -site SC9T_site
make_tracks
place_pins -hor_layers MET3 -ver_layers MET2
global_placement -density 0.60
detailed_placement
set_routing_layers -signal MET2-MET5
global_route
estimate_parasitics -global_routing -spef_file /tmp/policy.spef
write_db /tmp/policy.odb
""")
    corners = ("tt", "ss", "ff")
    for corner in corners:
        (work / (corner + ".tcl")).write_text(f"""read_liberty {c.std_container_lib("SVT", corner)}
read_db /tmp/policy.odb
read_sdc /work/io.sdc
read_spef /tmp/policy.spef
report_checks -path_delay max -to [get_ports store_auth_o*] -digits 4
puts [format "POLICY_ALL_%s %.4f" {corner} [expr {{10.0 - [sta::worst_slack -max]}}]]
""")
    oro = "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad"
    scripts = ["route", *corners]
    run(c.docker_prefix() + ["run", "--rm", "--network", "none", "--platform=linux/amd64",
        "-v", f"{work}:/work:ro", "-v", f"{c.PDK_HOST}:/pdk:ro", c.ORFS_IMAGE, "sh", "-ec",
        "\n".join(f"echo POLICY_STAGE_{stage}; {oro} -exit /work/{stage}.tcl" for stage in scripts)],
        work, "route.log")
    result = {}
    log = (work / "route.log").read_text()
    for corner in corners:
        stage = log.split("POLICY_STAGE_" + corner + "\n", 1)[1].split("POLICY_STAGE_", 1)[0]
        result[corner] = {
            "max_all_outputs_ns": float(re.search(r"POLICY_ALL_\w+ ([\d.]+)", stage).group(1)),
            "max_store_auth_ns": float(re.search(r"^\s+([\d.]+)\s+data arrival time", stage, re.M).group(1)),
        }
    return {"source_sha256": hashlib.sha256(source.read_bytes()).hexdigest(),
            "mapped_cell_area_um2": area, "corners": result}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=c.REPO_ROOT / "build/w26_emit_policy")
    work = parser.parse_args().out.resolve()
    lib = c.ensure_yosys_filtered_lib(work / "cache")
    sources = {
        "baseline": ("chimera_emit_policy_reference", "formal/chimera_emit_policy_reference.sv"),
        "candidate": ("mosaic_chimera_emit_policy", "archive/rtl_legacy_chimera/mosaic_chimera_emit_policy.svh"),
    }
    result = {variant: experiment(work / variant, top, c.REPO_ROOT / src, lib)
              for variant, (top, src) in sources.items()}
    result["method"] = "W4 standalone IO-to-IO, 9T SVT, OpenROAD global route, estimated_lef_rc"
    result["constraints"] = {"floorplan_um": [100, 100], "slew_ns": 0.10, "output_load_pf": 0.010}
    result["liberty_sha256"] = {corner: hashlib.sha256(c.std_host_lib("SVT", corner).read_bytes()).hexdigest()
                                for corner in ("tt", "ss", "ff")}
    result["yosys_version"] = subprocess.check_output(["yosys", "-V"], text=True).strip()
    result["image_id"] = subprocess.check_output(
        c.docker_prefix() + ["image", "inspect", "--format", "{{.Id}}", c.ORFS_IMAGE], text=True).strip()
    (work / "metrics.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
