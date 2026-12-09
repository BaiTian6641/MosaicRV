#!/usr/bin/env python3
"""Place the two verified frontend netlists and retain independent physical checkpoints."""

import argparse
import gzip
import hashlib
import inspect
import json
import re
import shutil
import subprocess
import tarfile
import tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import common_ics55 as c
from run_chimera_omni_top_pnr import (
    PROFILES,
    build_cold_mcp2_sdc_block,
    build_top_pnr_tcl,
    compute_macro_floorplan,
)

PROFILE = PROFILES["mainline"]
TOP = PROFILE["top"]
IMAGE = "sha256:b7be8a1b7be792eface91b4df4a737bee93ec15136a77a03ed0bdf1416905510"
OPENROAD = "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad"
STAGES = ("place", "cts", "grt")
CORNERS = ("tt", "ss", "ff")
LEF_SET_SHA256 = "b72c2810042e0c311be1dcfe97cdc18491ae2938b8b6a7a9ece97f55171c9aac"
LIBERTY_SET_SHA256 = "b456f9cbfd4449955d0819bd996720c329d8954b728a75664edf9f4fcdb4fe55"


def save_view_hashes(path, hashes):
    data = json.dumps(hashes, indent=2) + "\n"
    if path.is_file() and path.read_text() == data:
        return
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as file:
        file.write(data)
    Path(file.name).replace(path)


def normalized_hash(path):
    # Yosys can emit equivalent module-level continuous assignments in a different order.
    other = hashlib.sha256()
    assigns = []
    with path.open("rb") as src:
        for line in src:
            if line.startswith(b"  assign "):
                if not line.rstrip().endswith(b";"):
                    raise ValueError(
                        "Unexpected multiline assign in the archived netlist format"
                    )
                assigns.append(line)
            else:
                other.update(line)
    for line in sorted(assigns):
        other.update(line)
    return other.hexdigest()


def prepare(side, netlist, directory, reference, threads):
    verified = normalized_hash(netlist)
    if (
        verified
        != reference["measured"][side][
            "netlist_sha256_with_continuous_assignments_sorted"
        ]
    ):
        raise ValueError(f"Input differs from the reviewed {side} mapping")
    directory.mkdir(parents=True, exist_ok=True)
    dest = directory / "mapped.v"
    if not dest.exists() or c.sha256_file(dest) != c.sha256_file(netlist):
        shutil.copyfile(netlist, dest)
    macro_names = c.parse_netlist_macros(dest)
    by_master = {
        m: [n for n, t in macro_names.items() if t == m]
        for m in PROFILE["expected_macros"]
    }
    placements = compute_macro_floorplan("mainline", by_master)
    historic, _ = c.parse_openroad_macro_signoff(
        c.MODULE_DIR / "top_mainline/macro_signoff.rpt"
    )
    for n, master, x, y, orientation in placements:
        old = historic[n]
        if (old["master"], old["x_um"], old["y_um"], old["orient"]) != (
            master,
            x,
            y,
            orientation,
        ):
            raise ValueError(f"Macro {n} differs from the archived floorplan")
    template = build_top_pnr_tcl(
        profile_key="mainline",
        synth_v_name="mapped.v",
        placed_macros=placements,
        threads=threads,
    )
    archive_sdc = (c.MODULE_DIR / "top_mainline" / f"{TOP}.sdc").read_text()
    main_sdc = (
        archive_sdc.split("# Formally proved COLD_MCP2_EN=", 1)[0].rstrip() + "\n"
    )
    sdc = main_sdc + build_cold_mcp2_sdc_block(dest)
    if side == "before" and sdc != archive_sdc:
        raise ValueError(
            "Generated baseline multicycle endpoints differ from the archived SDC"
        )
    (directory / f"{TOP}.sdc").write_text(sdc)
    macro_audit = (
        template.split('puts "=== STAGE: MACRO_SIGNOFF_AUDIT ==="\n', 1)[1].split(
            "close $fp_m", 1
        )[0]
        + "close $fp_m\n"
    )
    lib_setup = template[
        template.index("read_liberty ") : template.index("read_verilog /work/")
    ]
    place_mark = 'puts "=== STAGE: CTS ==="'
    cts_mark = 'puts "=== STAGE: MULTI_CORNER_POST_CTS_REPAIR ==="'
    prefix = template.split(place_mark, 1)[0]
    cts = place_mark + template.split(place_mark, 1)[1].split(cts_mark, 1)[0]
    first_global = (
        cts_mark + template.split(cts_mark, 1)[1].split("for {set grt_it 1}", 1)[0]
    )

    def resume(previous):
        return (
            f"set_thread_count {threads}\n"
            + lib_setup
            + f"read_db /work/{previous}/{previous}.odb\n"
            + f"read_sdc /work/{TOP}.sdc\n"
            + c.ICS55_RC_ONLY_TCL
            + f"\nset_dont_use {{{c.OPENROAD_DONT_USE}}}\n"
        )

    stages = {
        "place": prefix,
        "cts": resume("place") + cts,
        "grt": resume("cts") + "set_propagated_clock [all_clocks]\n" + first_global,
    }
    for stage, commands in stages.items():
        if stage != "grt":
            commands += "\nestimate_parasitics -placement\n"
        else:
            commands += (
                "\nestimate_parasitics -global_routing -spef_file /tmp/out/grt.spef\n"
            )
        commands += (
            "\ncheck_placement -verbose\n" + macro_audit + "\nreport_design_area\n"
        )
        commands += """set block [ord::get_db_block]
set dbu [$block getDbUnitsPerMicron]
array set area {sram 0.0 stdcell 0.0 tap 0.0 filler 0.0}
array set count {sram 0 stdcell 0 tap 0 filler 0}
foreach inst [$block getInsts] {
  set master [$inst getMaster]
  set name [$master getName]
  if {[$master getType] eq "BLOCK"} { set kind sram } elseif {[string match TAP* $name]} { set kind tap } elseif {[string match FILL* $name]} { set kind filler } else { set kind stdcell }
  incr count($kind)
  set area($kind) [expr {$area($kind) + double([$master getWidth])*[$master getHeight]/($dbu*$dbu)}]
}
foreach kind {sram stdcell tap filler} {puts [format "FE_AREA %s %d %.5f" $kind $count($kind) $area($kind)]}
"""
        commands += (
            f'write_db /tmp/out/{stage}.odb\nputs "FE_STAGE_COMPLETED {stage}"\n'
        )
        (directory / f"{stage}.tcl").write_text(commands)
    (directory / "prepared.json").write_text(
        json.dumps(
            {
                "verified_netlist": verified,
                "sdc_sha256": c.sha256_file(directory / f"{TOP}.sdc"),
                "mapped_sha256": c.sha256_file(dest),
                "ciso_multicycle_ff_count": int(
                    re.search(r"(\d+) ciso_\*_q FFs", sdc)[1]
                ),
                "macro_placements": placements,
            },
            indent=2,
        )
        + "\n"
    )


def docker_stage(directory, step, stage, image, docker):
    out = directory / step
    out.mkdir(exist_ok=True)
    inputs = {
        "image": image,
        "script": c.sha256_file(directory / f"{step}.tcl"),
        "sdc": c.sha256_file(directory / f"{TOP}.sdc"),
    }
    previous = (
        stage if step != stage else {"place": None, "cts": "place", "grt": "cts"}[stage]
    )
    if previous is None:
        inputs["netlist"] = c.sha256_file(directory / "mapped.v")
    else:
        previous_log = (directory / previous / "openroad.log").read_text()
        if f"FE_STAGE_COMPLETED {previous}" not in previous_log:
            raise ValueError(f"Incomplete {previous} checkpoint in {directory}")
        inputs["checkpoint"] = c.sha256_file(directory / previous / f"{previous}.odb")
    if step != stage and stage == "grt":
        spefs = [
            p
            for p in (directory / "grt").glob("grt*.spef.gz")
            if p.name in {"grt_ss.spef.gz", "grt.spef.gz"}
        ]
        if len(spefs) != 1:
            raise ValueError(f"No unique nominal global-route SPEF in {directory}")
        inputs["spef"] = c.sha256_file(spefs[0])
    marker = out / "completed.json"
    if marker.exists():
        saved = json.loads(marker.read_text())
        if saved["inputs"] != inputs:
            raise ValueError(
                f"{step} inputs changed; use a fresh physical output directory"
            )
        if any(
            c.sha256_file(out / name) != digest
            for name, digest in saved["outputs"].items()
        ):
            raise ValueError(f"Completed {step} output changed in {out}")
        print(f"{directory.name} {step}: verified existing checkpoint", flush=True)
        return
    script = f"/work/{step}.tcl"
    command = (
        "set -eu\nmkdir -p /tmp/out\n"
        + f"{OPENROAD} -no_init -exit {script} >&2\n"
        + (
            'for f in /tmp/out/*.spef; do if test -f "$f"; then gzip -1 "$f"; fi; done\n'
            if step == "grt"
            else ""
        )
        + "tar -cf - -C /tmp/out .\n"
    )
    cmd = docker + [
        "run",
        "--rm",
        "--pull",
        "never",
        "--platform",
        "linux/amd64",
        "--network",
        "none",
        "--read-only",
        "--tmpfs",
        "/tmp:rw,exec,size=5g",
        "--volume",
        f"{directory}:/work:ro",
        "--volume",
        f"{c.PDK_HOST}:/pdk:ro",
        "--entrypoint",
        "/bin/sh",
        image,
        "-c",
        command,
    ]
    print(f"{directory.name} {step}: running", flush=True)
    with (
        tempfile.TemporaryFile(dir=out) as raw,
        (out / "openroad.log").open("w") as log,
    ):
        subprocess.run(cmd, stdout=raw, stderr=log, check=True)
        raw.seek(0)
        with tarfile.open(fileobj=raw) as archive:
            archive.extractall(out, filter="data")
    if step == stage:
        if (
            f"FE_STAGE_COMPLETED {stage}" not in (out / "openroad.log").read_text()
            or not (out / f"{stage}.odb").is_file()
        ):
            raise ValueError(f"Missing {stage} physical checkpoint in {out}")
        macros, pdn = c.parse_openroad_macro_signoff(out / "macro_signoff.rpt")
        historical, _ = c.parse_openroad_macro_signoff(
            c.MODULE_DIR / "top_mainline/macro_signoff.rpt"
        )
        if len(macros) != 20 or not all(
            m["vdd_connected"] and m["vss_connected"] and m["status"] == "FIRM"
            for m in macros.values()
        ):
            raise ValueError("Missing macro placement or PDN connection")
        if macros != historical:
            raise ValueError(
                "Macro shapes, placements or supplies differ from the archived floorplan"
            )
        if not (pdn["vdd_swires"] and pdn["vss_swires"]):
            raise ValueError("Missing VDD/VSS special wires")
    elif "_distribution_" in step:
        log = (out / "openroad.log").read_text()
        if not re.search(r"^FE_SS_VIOLATIONS \d+ \d+ ", log, re.MULTILINE):
            raise ValueError(f"Missing endpoint census in {out}")
    elif "_annotation_" in step:
        paths = (out / "unannotated_drivers.rpt").read_text()
        total = int(re.search(r"Found (\d+) unannotated drivers\.", paths)[1])
        detail = (out / "driver_loads.tsv").read_text().splitlines()
        if len(detail) != total:
            raise ValueError(f"Parasitic coverage audit in {out} is incomplete")
    else:
        if (
            f"FE_STA_COMPLETED {stage} {step.split('_')[-1]}"
            not in (out / "openroad.log").read_text()
        ):
            raise ValueError(f"Missing STA completion marker in {out}")
        for check in ("max", "min"):
            for group in ("all", "reg2reg"):
                paths = c.parse_timing_paths(out / f"{check}.rpt", section=group)
                if not paths or any(p["slack_ns"] is None for p in paths):
                    raise ValueError(f"No valid {check}/{group} path in {out}")
    outputs = {
        p.name: c.sha256_file(p)
        for p in sorted(out.iterdir())
        if p.is_file() and p.name not in {"completed.json", "completed.json.tmp"}
    }
    temp_marker = out / "completed.json.tmp"
    temp_marker.write_text(
        json.dumps({"inputs": inputs, "outputs": outputs}, indent=2) + "\n"
    )
    temp_marker.replace(marker)
    print(f"{directory.name} {step}: complete", flush=True)


def write_sta(directory, stage, corner, threads, *, diagnostic=None):
    libs = [c.std_container_lib(vt, corner) for vt in c.VTS]
    libs += [
        c.sram_container_paths(m)["lib_" + corner] for m in PROFILE["expected_macros"]
    ]
    clock = "set_propagated_clock [all_clocks]" if stage != "place" else ""
    census = ""
    if corner == "tt":
        census = """set master_counts [dict create]
foreach inst [[ord::get_db_block] getInsts] {dict incr master_counts [[$inst getMaster] getName]}
set mc [open /tmp/out/leaf_counts.tsv w]
dict for {master count} $master_counts {puts $mc "$master\t$count"}
close $mc
set ports [open /tmp/out/io_pins.tsv w]
foreach term [[ord::get_db_block] getBTerms] {
  if {[$term getSigType] in {POWER GROUND}} {continue}
  foreach pin [$term getBPins] {
    foreach box [$pin getBoxes] {
      puts $ports [format "%s\t%s\t%d\t%d\t%d\t%d" [$term getName] [[$box getTechLayer] getName] [$box xMin] [$box yMin] [$box xMax] [$box yMax]]
    }
  }
}
close $ports"""
    parasitics = "estimate_parasitics -placement"
    if stage == "grt":
        parasitics = """set spefs [glob -nocomplain /work/grt/grt_ss.spef.gz /work/grt/grt.spef.gz]
if {[llength $spefs] != 1} {error "Missing unique global-route SPEF for nominal wire RC"}
read_spef [lindex $spefs 0]
report_parasitic_annotation"""
    headers = "\n".join("read_liberty " + lib for lib in libs)
    sdc_count = json.loads((directory / "prepared.json").read_text())[
        "ciso_multicycle_ff_count"
    ]
    sdc = (directory / f"{TOP}.sdc").read_text()
    iso_names = re.search(
        r"set ciso_cells \[get_cells -quiet \[list ([^\]]+)\]\]", sdc
    )[1]
    tcl = f"""set_thread_count {threads}
{headers}
read_db /work/{stage}/{stage}.odb
{census}
read_sdc /work/{TOP}.sdc
set cold_icg_q [get_pins -quiet *u_icg_cold*/Q]
if {{![llength $cold_icg_q]}} {{set cold_icg_q [get_pins -quiet *u_icg_cold*/GCLK]}}
set cold_cells [get_cells -of_objects [get_fanout -from $cold_icg_q -endpoints_only -flat]]
set ciso_cells [get_cells -quiet [list {iso_names}]]
if {{![llength $cold_cells] || [llength $ciso_cells] != {sdc_count}}} {{error "Cold MCP endpoints missing"}}
puts "FE_CONSTRAINT_ENDPOINTS [llength $cold_icg_q] [llength $cold_cells] [llength $ciso_cells]"
{c.ICS55_RC_ONLY_TCL}
{clock}
{parasitics}
foreach delay {{max min}} {{
  report_checks -path_delay $delay -group_path_count 3 -fields {{slew cap input_pins fanout}} -digits 4 > /tmp/out/$delay.rpt
  set fp [open /tmp/out/$delay.rpt a]
  puts $fp "\\n=== REG2REG ==="
  close $fp
  report_checks -path_delay $delay -from [all_registers] -to [all_registers] -group_path_count 3 -fields {{slew cap input_pins fanout}} -digits 4 >> /tmp/out/$delay.rpt
}}
report_check_types -max_slew -violators -max_count 10 -no_line_splits -digits 4 > /tmp/out/max_slew.rpt
report_check_types -max_capacitance -violators -max_count 3 -no_line_splits -digits 4 > /tmp/out/max_capacitance.rpt
report_check_types -max_fanout -violators -max_count 3 -no_line_splits -digits 4 > /tmp/out/max_fanout.rpt
check_setup -verbose > /tmp/out/timing_coverage.rpt
puts [format "FE_SLACK %.6f %.6f %.6f %.6f" [sta::worst_slack -max] [sta::total_negative_slack -max] [sta::worst_slack -min] [sta::total_negative_slack -min]]
puts [format "FE_DRC_COUNTS %d %d %d" [sta::max_slew_violation_count] [sta::max_capacitance_violation_count] [sta::max_fanout_violation_count]]
puts "FE_STA_COMPLETED {stage} {corner}"
"""
    step = f"{stage}_scene_{corner}"
    if diagnostic == "distribution":
        # Count all negative endpoints once timing has been updated. Native repair
        # logs can instead test a positive setup margin when choosing repair targets.
        tcl = (
            tcl.split("foreach delay {max min}", 1)[0]
            + r"""
set setup_wns [sta::worst_slack -max]
set hold_wns [sta::worst_slack -min]
set setup_bad [sta::endpoint_violation_count max]
set hold_bad [sta::endpoint_violation_count min]
puts [format "FE_SS_VIOLATIONS %d %d %.6f %.6f" $setup_bad $hold_bad $setup_wns $hold_wns]
report_checks -path_delay max -slack_max 0 -group_path_count 32 -endpoint_path_count 1 -format end -digits 4 > /tmp/out/negative_setup.rpt
report_checks -path_delay min -slack_max 0 -group_path_count 32 -endpoint_path_count 1 -format end -digits 4 > /tmp/out/negative_hold.rpt
"""
        )
        step = f"{stage}_distribution_{corner}"
    elif diagnostic == "annotation":
        # Match each OpenSTA driver against the OpenDB network and count actual
        # cell/port loads. Dangling CTS dummy outputs need no wire RC.
        tcl = (
            tcl.split("foreach delay {max min}", 1)[0]
            + r"""
report_parasitic_annotation -report_unannotated > /tmp/out/unannotated_drivers.rpt
set source [open /tmp/out/unannotated_drivers.rpt r]
set census [open /tmp/out/driver_loads.tsv w]
set block [ord::get_db_block]
while {[gets $source line] >= 0} {
  if {[regexp {^Found [0-9]+ partially} $line]} {break}
  if {![regexp {^ (.+)$} $line -> driver]} {continue}
  set driver [string trim $driver]
  set net NULL
  set kind unresolved
  set slash [string last / $driver]
  if {$slash >= 0} {
    set instance_name [string range $driver 0 [expr {$slash-1}]]
    set pin_name [string range $driver [expr {$slash+1}] end]
    set inst [$block findInst $instance_name]
    if {$inst ne "NULL"} {
      set iterm [$inst findITerm $pin_name]
      if {$iterm ne "NULL"} {set kind [[$inst getMaster] getName]; set net [$iterm getNet]}
    }
  } else {
    set term [$block findBTerm $driver]
    if {$term ne "NULL"} {set kind PORT; set net [$term getNet]}
  }
  set sinks 0
  set net_name ""
  if {$net ne "NULL"} {
    set net_name [$net getName]
    foreach iterm [$net getITerms] {
      if {[[$iterm getMTerm] getIoType] in {INPUT INOUT}} {incr sinks}
    }
    foreach term [$net getBTerms] {
      if {[$term getIoType] in {OUTPUT INOUT}} {incr sinks}
    }
  }
  puts $census "$driver\t$kind\t$net_name\t$sinks"
}
close $source
close $census
"""
        )
        step = f"{stage}_annotation_{corner}"
    (directory / f"{step}.tcl").write_text(tcl)
    return step


def leakage_models(work):
    macros = list(PROFILE["expected_macros"])
    libraries = []
    for corner in c.STD_CORNERS:
        libraries.extend(c.std_host_lib(vt, corner) for vt in c.VTS)
        libraries.extend(
            c.sram_host_paths(master)["lib_" + corner] for master in macros
        )
    hashes = {str(p.relative_to(c.PDK_HOST)): c.sha256_file(p) for p in libraries}
    digest = hashlib.sha256(json.dumps(hashes, sort_keys=True).encode()).hexdigest()
    if digest != LIBERTY_SET_SHA256:
        raise ValueError("Physical Liberty inputs differ from the reviewed A/B")
    parser_hash = hashlib.sha256(
        inspect.getsource(c.parse_liberty_leakage_area).encode()
    ).hexdigest()
    cache = work / "liberty" / digest / parser_hash
    db = c.load_leakage_area_db(macros, cache_dir=cache)
    save_view_hashes(cache / "view_sha256.json", hashes)
    return db, digest


def read_result(directory, stage, db, lib_digest):
    raw = directory / stage
    physical = (raw / "openroad.log").read_text()
    areas = {
        kind: {"count": int(count), "area_um2": float(area)}
        for kind, count, area in re.findall(
            r"^FE_AREA (\w+) (\d+) ([\d.]+)$", physical, re.MULTILINE
        )
    }
    if len(areas) != 4 or areas["sram"]["count"] != 20:
        raise ValueError(f"Missing the OpenDB inventory in {raw}")
    report = {
        "physical_stage": stage,
        "odb_sha256": c.sha256_file(raw / f"{stage}.odb"),
        "placed_inventory": areas,
    }
    census = directory / (stage + "_scene_tt") / "leaf_counts.tsv"
    leaf_counts = Counter(
        {
            name: int(n)
            for name, n in (line.split() for line in census.read_text().splitlines())
        }
    )
    for corner, cells in db.items():
        missing = sorted(set(leaf_counts) - set(cells))
        if missing:
            raise ValueError(f"{corner} has no Liberty data for {missing}")
    leak = c.evaluate_multi_rail_leakage_and_area(leaf_counts, db)
    for kind, count_key, area_key in [
        ("sram", "sram_macro_count", "sram_bare_area_um2"),
        ("stdcell", "stdcells", "stdcell_area_um2"),
        ("tap", "tap_cells", "tap_area_um2"),
        ("filler", "filler_cells", "filler_area_um2"),
    ]:
        if (
            areas[kind]["count"] != leak[count_key]
            or abs(areas[kind]["area_um2"] - leak[area_key]) > 0.02
        ):
            raise ValueError(f"OpenDB and Liberty inventories differ for {kind}")
    report["static_leakage_uw"] = leak["leakage_by_corner"]
    report["cell_vt_counts"] = leak["vt_counts"]
    report["hard_icg_counts"] = {
        n: k for n, k in leaf_counts.items() if n.startswith("CKGT")
    }
    report["liberty_sha256_set"] = lib_digest
    report["dynamic_power_measured"] = False
    port_shapes = sorted(
        (directory / (stage + "_scene_tt") / "io_pins.tsv").read_text().splitlines()
    )
    report["placed_signal_ports"] = len({line.split("\t")[0] for line in port_shapes})
    report["signal_pin_shapes_sha256_sorted"] = hashlib.sha256(
        ("\n".join(port_shapes) + "\n").encode()
    ).hexdigest()
    if stage == "place":
        matches = re.findall(
            r"weighted congestion ([\d.]+) \(target ([\d.]+)\), (\d+) of (\d+) actionable tiles overflowed",
            physical,
        )
        if matches:
            weighted, target, overflowed, total = matches[-1]
            report["last_routability_estimate"] = {
                "passes": len(matches),
                "first_weighted_congestion": float(matches[0][0]),
                "weighted_congestion": float(weighted),
                "target": float(target),
                "overfull_actionable_tiles": int(overflowed),
                "actionable_tiles": int(total),
            }
    if stage == "grt":
        totals = re.findall(
            r"^Total\s+(\d+)\s+(\d+)\s+([\d.]+)%\s+(\d+)\s*/\s*(\d+)\s*/\s*(\d+)",
            physical,
            re.MULTILINE,
        )
        resource, demand, usage, h, v, ov = totals[-1]
        report["first_global_routing"] = {
            "resource": int(resource),
            "demand": int(demand),
            "usage_percent": float(usage),
            "max_horizontal_overflow": int(h),
            "max_vertical_overflow": int(v),
            "total_overflow": int(ov),
            "routed_nets": int(re.findall(r"Routed nets: (\d+)", physical)[-1]),
            "wirelength_um": int(
                re.findall(r"Total wirelength: (\d+) um", physical)[-1]
            ),
        }
        layers = re.findall(
            r"^(MET[1-5]|T4M2)\s+(\d+)\s+(\d+)\s+([\d.]+)%\s+(\d+)\s*/\s*(\d+)\s*/\s*(\d+)",
            physical.split("Final congestion report:")[-1],
            re.MULTILINE,
        )
        if len(layers) != 6:
            raise ValueError(f"Missing per-layer congestion report in {raw}")
        report["first_global_routing"]["layers"] = {
            layer: {
                "resource": int(available),
                "demand": int(used),
                "usage_percent": float(percent),
                "max_horizontal_overflow": int(horizontal),
                "max_vertical_overflow": int(vertical),
                "total_overflow": int(total),
            }
            for layer, available, used, percent, horizontal, vertical, total in layers
        }
        report["post_cts_native_repair"] = {
            "hold_target_margin_ns": 0.15,
            "inserted_hold_buffers": int(
                re.findall(r"Inserted (\d+) hold buffers", physical)[-1]
            ),
        }
        spef_models = {}
        for spef in sorted(raw.glob("grt*.spef.gz")):
            data = hashlib.sha256()
            nets = 0
            with gzip.open(spef, "rb") as src:
                for line in src:
                    if line.startswith(b"*D_NET "):
                        nets += 1
                    if nets:
                        data.update(line)
            if not nets:
                raise ValueError(f"No parasitic networks in {spef}")
            spef_models[spef.name] = {
                "networks": nets,
                "sha256_from_first_d_net": data.hexdigest(),
            }
        report["exported_global_route_spef"] = spef_models
        audit = directory / "grt_annotation_ss"
        if (audit / "completed.json").is_file():
            marker = json.loads((audit / "completed.json").read_text())
            if marker["inputs"]["checkpoint"] != report["odb_sha256"]:
                raise ValueError(f"Stale parasitic census in {audit}")
            classes = Counter()
            ports = Counter()
            loaded = []
            unresolved = []
            for row in (audit / "driver_loads.tsv").read_text().splitlines():
                pin, master, net, sinks = row.split("\t")
                if master == "unresolved":
                    unresolved.append(pin)
                    classes["unresolved"] += 1
                elif pin.startswith("clkload"):
                    classes["cts_dummy_output"] += 1
                elif master == "PORT":
                    classes["top_port"] += 1
                    name = pin.replace("\\", "")
                    ports[re.sub(r"\[\d+\]$", "", name)] += 1
                elif master.startswith("ics55_ecos_sram_"):
                    classes["sram_output"] += 1
                else:
                    classes["other_cell_output"] += 1
                if int(sinks):
                    loaded.append({"driver": pin, "net": net, "sink_count": int(sinks)})
            report["unannotated_driver_odb_audit"] = {
                "count": classes.total(),
                "classes": dict(classes),
                "port_buses": dict(ports),
                "unresolved_drivers": unresolved,
                "drivers_with_cell_or_output_port_loads": loaded,
            }
    mapped = (directory / "mapped.v").read_text()
    reg_q = {}
    for match in re.finditer(
        r"^\s*DFF\S*\s+(\\?\S+)\s*\(([^;]*)\);", mapped, re.MULTILINE
    ):
        pin = re.search(r"\.Q\s*\(\s*([^)]*)\)", match[2])
        if pin:
            reg_q[match[1].lstrip("\\")] = pin[1].strip().lstrip("\\")
    report["corners"] = {}
    for corner in CORNERS:
        p = directory / (stage + "_scene_" + corner)
        log = (p / "openroad.log").read_text()
        if f"FE_STA_COMPLETED {stage} {corner}" not in log:
            raise ValueError(f"Incomplete corner {p}")
        slack = list(
            map(float, re.search(r"^FE_SLACK (.+)$", log, re.MULTILINE)[1].split())
        )
        counts = list(
            map(int, re.search(r"^FE_DRC_COUNTS (.+)$", log, re.MULTILINE)[1].split())
        )
        endpoints = list(
            map(
                int,
                re.search(r"^FE_CONSTRAINT_ENDPOINTS (.+)$", log, re.MULTILINE)[
                    1
                ].split(),
            )
        )
        paths = {}
        for check in ["max", "min"]:
            for group in ["all", "reg2reg"]:
                all_paths = c.parse_timing_paths(p / f"{check}.rpt", section=group)
                if not all_paths:
                    raise ValueError(f"Missing {check}/{group} path in {p}")
                path = all_paths[0]
                for endpoint in ("startpoint", "endpoint"):
                    q_net = reg_q.get(path[endpoint].split()[0])
                    if q_net:
                        path[endpoint + "_mapped_q_net"] = q_net
                paths[f"{check}_{group}"] = path
        if (
            abs(paths["max_all"]["slack_ns"] - slack[0]) > 0.0001
            or abs(paths["min_all"]["slack_ns"] - slack[2]) > 0.0001
        ):
            raise ValueError(
                f"Printed critical paths disagree with OpenSTA slack in {p}"
            )
        worst_slew = None
        slew_report = (p / "max_slew.rpt").read_text()
        row = re.search(
            r"^\s*(\S+)\s+([-\d.]+)\s+([-\d.]+)\s+([-\d.]+)\s+\(VIOLATED\)",
            slew_report,
            re.MULTILINE,
        )
        if row:
            worst_slew = {
                "pin": row[1],
                "limit_ns": float(row[2]),
                "actual_ns": float(row[3]),
                "slack_ns": float(row[4]),
            }
        if counts[0] > 0 and not worst_slew:
            raise ValueError(f"Cannot resolve the reported worst slew in {p}")
        report["corners"][corner] = {
            "setup_wns_ns": slack[0],
            "setup_tns_ns": slack[1],
            "hold_wns_ns": slack[2],
            "hold_tns_ns": slack[3],
            "max_slew_violations": counts[0],
            "worst_slew_violation": worst_slew,
            "max_capacitance_violations": counts[1],
            "max_fanout_violations": counts[2],
            "cold_icg_pins": endpoints[0],
            "cold_clock_fanout_endpoint_cells": endpoints[1],
            "ciso_registers": endpoints[2],
            "worst_paths": paths,
        }
        if stage == "grt":
            annotation = re.search(
                r"Found (\d+) unannotated drivers\.\s*Found (\d+) partially unannotated drivers\.",
                log,
            )
            if not annotation:
                raise ValueError(f"Missing parasitic annotation census in {p}")
            report["corners"][corner]["parasitic_driver_annotation"] = {
                "unannotated": int(annotation[1]),
                "partially_unannotated": int(annotation[2]),
            }
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--mapped", type=Path, default=c.REPO_ROOT / "build/w26_full_fe_map"
    )
    parser.add_argument(
        "--out", type=Path, default=c.REPO_ROOT / "build/w26_full_fe_physical"
    )
    steps = tuple(
        stage + suffix for stage in STAGES for suffix in ("_sta", "_distribution")
    )
    parser.add_argument(
        "--stage",
        choices=("prepare", *STAGES, *steps, "grt_annotation"),
        default="place",
    )
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument(
        "--variant", choices=("both", "before", "after"), default="both"
    )
    parser.add_argument("--lima", default=c.LIMA_VM)
    args = parser.parse_args()
    work = args.out.resolve()
    if not work.is_relative_to(c.REPO_ROOT / "build") or work.is_relative_to(
        args.mapped.resolve()
    ):
        parser.error(
            "Choose a separate directory under build/ for physical checkpoints"
        )
    reference = json.loads(
        (c.REPO_ROOT / "results/reports/w26_ics55_full_fe_synth_ab.json").read_text()
    )
    sides = ("before", "after") if args.variant == "both" else (args.variant,)
    directories = [work / side for side in sides]
    for d in directories:
        if args.stage in ("place", "prepare"):
            prepare(
                d.name,
                args.mapped.resolve() / d.name / f"{TOP}_synth.v",
                d,
                reference,
                args.threads,
            )
        elif (
            json.loads((d / "prepared.json").read_text())["verified_netlist"]
            != reference["measured"][d.name][
                "netlist_sha256_with_continuous_assignments_sorted"
            ]
        ):
            raise ValueError(f"Stale source manifest {d}")
    lef_names = re.findall(
        r"^read_lef /pdk/(\S+)",
        (directories[0] / "place.tcl").read_text(),
        re.MULTILINE,
    )
    lef_hashes = {name: c.sha256_file(c.PDK_HOST / name) for name in lef_names}
    if (
        hashlib.sha256(json.dumps(lef_hashes, sort_keys=True).encode()).hexdigest()
        != LEF_SET_SHA256
    ):
        raise ValueError("Physical LEF inputs differ from the reviewed A/B")
    save_view_hashes(work / "lef_view_sha256.json", lef_hashes)
    if args.stage == "prepare":
        return
    docker = ["limactl", "shell", args.lima, "--", "docker"]
    image = subprocess.check_output(
        docker + ["image", "inspect", "--format", "{{.Id}}", IMAGE], text=True
    ).strip()
    if image != IMAGE:
        raise ValueError(f"Expected pinned OpenROAD image {IMAGE}, found {image}")
    with ThreadPoolExecutor(max_workers=2) as pool:
        if args.stage.endswith(("_distribution", "_annotation")):
            stage, diagnostic = args.stage.split("_")
            pending = []
            for d in directories:
                name = write_sta(
                    d,
                    stage,
                    "ss",
                    args.threads,
                    diagnostic=diagnostic,
                )
                pending.append(pool.submit(docker_stage, d, name, stage, image, docker))
            for future in pending:
                future.result()
        elif args.stage.endswith("_sta"):
            stage = args.stage.removesuffix("_sta")
            for corner in CORNERS:
                for d in directories:
                    write_sta(d, stage, corner, args.threads)
                futures = [
                    pool.submit(
                        docker_stage,
                        d,
                        stage + "_scene_" + corner,
                        stage,
                        image,
                        docker,
                    )
                    for d in directories
                ]
                for f in futures:
                    f.result()
            db, lib_digest = leakage_models(work)
            data = {d.name: read_result(d, stage, db, lib_digest) for d in directories}
            result_name = (
                f"{stage}_metrics.json"
                if args.variant == "both"
                else f"{stage}_{args.variant}_metrics.json"
            )
            (work / result_name).write_text(json.dumps(data, indent=2) + "\n")
        else:
            futures = [
                pool.submit(docker_stage, d, args.stage, args.stage, image, docker)
                for d in directories
            ]
            for f in futures:
                f.result()


if __name__ == "__main__":
    main()
