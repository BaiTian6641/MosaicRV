#!/usr/bin/env python3
"""Elaborate the production W4 NC sequencer and shared AXI arbitration in SBY."""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLUSTER = "products/w4_chimera_mpu/cluster/w4_cluster_top.sv"
BRIDGE = "products/w4_chimera_mpu/fpga/aws_f2/cl_mosaicrv_axi_bridge.sv"
BEFORE = "64980d82e2977e9d36cb69155e6a059e210c0848"
TASKS = ("prove", "cover", "lanes", "old_read", "old_write", "flight",
         "flight_cover", "flight_mutant", "bridge", "bridge_cover", "bridge_old")


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def block(src, start, stop, *, inclusive=False):
    if src.count(start) != 1:
        raise ValueError(f"Expected one anchor {start!r}")
    a = src.index(start)
    b = src.index(stop, a + len(start))
    return src[a:b + (len(stop) if inclusive else 0)] + "\n"


def extract(src):
    # No replacements inside the scheduler, state transitions or AXI wiring.
    # Cut at the core request/response, CMO ready, L2 bank and SBA interfaces.
    def section(first, last):
        return block(src, first, last, inclusive=True)

    ports = re.findall(r"^\s*(input|output)\s+(logic\s+.*?\bm_axi_\w+),", src, re.M)
    if len(ports) != 37:
        raise ValueError(f"Review AXI interface ({len(ports)} pins)")
    parts = ["  " + ("(* anyseq *) " if mode == "input" else "") + decl + ";\n"
             for mode, decl in ports]
    parts.extend([
        block(src, "  function automatic logic [NUM_CORES-1:0] rr_pick_core_oh",
              "  function automatic logic pa_is_ram"),
        section("  logic        cm_sba_axi_rd_req_c;", "  logic        nc_axi_rsp_clr_c;"),
        section("  // Wave 24 P0-18: Independent Svpbmt", "  logic [NUM_CORES-1:0]   nc_rr_ptr_q;"),
        section("  logic [NUM_CORES-1:0]   nc_core_req_valid_c;", "   nc_core_rsp_fault_w;"),
        section("  logic [NUM_CORES-1:0] nc_pick_oh_c;", "core_oh_to_idx(nc_pick_oh_c);"),
        block(src, "  logic nc_l2_cmo_v_c;", "  logic cm_l2_cmo_v_c;"),
        section("  assign nc_l2_cmo_v_c =", ";"),
        section("  always_comb begin : comb_nc_core_io", "&& nc_axi_rsp_v_c;"),
        section("  logic [NUM_BANKS-1:0]       l2_axi_arvalid;", "l2_axi_bresp;"),
        "  always_ff @(posedge clk_i) begin\n    if (sys_rst_sync_c) begin\n",
        block(src, "      nc_state_q           <= NC_IDLE;", "      core_snoop_busy_q    <="),
        section("      case (nc_state_q)", "      endcase"),
        "    end\n  end\n",
        block(src, "  localparam logic [1:0] AX_SRC_L2", "  assign mm_sba_ret_c ="),
        block(src, "  assign nc_axi_ack_c =", "  // Connect SBA ready"),
        section("  always_ff @(posedge clk_i) begin : ff_axi_rd",
                "      m_axi_bready_o = 1'b0;\n    end\n  end"),
    ])
    # Externally driven nets only. Any newly undriven wire fails prep -check.
    inputs = ("nc_core_req_valid_c nc_core_rsp_ready_c cm_sba_axi_rd_req_c cm_sba_axi_wr_req_c "
              "cm_sba_axi_addr_c cm_sba_axi_wstrb_c cm_sba_axi_wdata_c cm_sba_axi_rsp_clr_c "
              "l2_axi_arvalid l2_axi_araddr l2_axi_arlen l2_axi_arsize l2_axi_arburst "
              "l2_axi_rready l2_axi_awvalid l2_axi_awaddr l2_axi_awlen l2_axi_awsize "
              "l2_axi_awburst l2_axi_wvalid l2_axi_wdata l2_axi_wstrb l2_axi_wlast l2_axi_bready")
    data = "".join(parts)
    for name in inputs.split():
        data, n = re.subn(r"^  (logic .*?\b" + name + r";)$", r"  (* anyseq *) \1", data, flags=re.M)
        if n != 1:
            raise ValueError(f"Review input {name}")
    return data


def lanes():
    # Combinational production LSU paths, specialized to a single scalar beat.
    pkg = (ROOT / "rtl/common/mosaic_pkg.sv").read_text()
    uop = (ROOT / "rtl/common/mosaic_uop_pkg.sv").read_text()
    lsu = (ROOT / "rtl/core/lsu_cache/mosaic_lsu_endpoint.sv").read_text()
    return ("package mosaic_pkg;\n" +
            block(pkg, "  localparam logic [2:0] SZ_BYTE", "SZ_DBL  = 3'd3;", inclusive=True) +
            "endpackage\nmodule nc_lanes;\n  localparam XLEN=64;\n" +
            block(uop, "  function automatic logic [XLEN/8-1:0] expected_wstrb", "endfunction", inclusive=True) +
            (ROOT / "formal/w26_nc_lanes.sv.in").read_text().replace(
                "// LSU_DATAPATH",
                block(lsu, "  logic [XLEN-1:0] shifted_store_c;", "  // -----") +
                block(lsu, "  logic [XLEN-1:0] lane_shifted_c;", "  // The window") +
                block(lsu, "  logic [127:0] split_merged_c;", "\x60else")))


def bridge(src):
    end = "endmodule : cl_mosaicrv_axi_bridge"
    if src.count(end) != 1:
        raise ValueError("Review F2 bridge module")
    return src.replace(end, '`include "w26_nc_bridge.svh"\n' + end)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path, default=ROOT / "build/w26_nc/formal")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("tasks", nargs="*", default=TASKS)
    args = ap.parse_args()
    if set(args.tasks) - set(TASKS) or args.jobs < 1:
        ap.error("Check jobs or tasks " + str(TASKS))
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    current = (ROOT / CLUSTER).read_text()
    original = subprocess.check_output(["git", "show", BEFORE + ":" + CLUSTER], cwd=ROOT, text=True)
    previous = subprocess.check_output(["git", "show", BEFORE + ":" + BRIDGE], cwd=ROOT, text=True)
    files = {"nc_fixed.svh": extract(current), "nc_before.svh": extract(original), "nc_lanes.sv": lanes(),
             "bridge.sv": bridge((ROOT / BRIDGE).read_text()), "bridge_before.sv": bridge(previous)}
    for path, data in files.items():
        (out / path).write_text(data)
    for name in ("w26_nc_axi.sv", "w26_nc_axi.sby", "w26_nc_bridge.svh"):
        shutil.copyfile(ROOT / "formal" / name, out / name)
    cmd = ["sby", "-f", "-j", str(args.jobs), "w26_nc_axi.sby", *args.tasks]
    result = subprocess.run(cmd, cwd=out)
    receipt = {"before": BEFORE, "before_sha256": sha(original), "current_sha256": sha(current),
               "bridge_sha256": sha((ROOT / BRIDGE).read_text()), "bridge_before_sha256": sha(previous),
               "inputs": {p.name: sha(p.read_text()) for p in sorted(out.glob("*.s*")) if p.is_file()},
               "sby": subprocess.check_output(["sby", "--version"], text=True).strip(), "tasks": {}}
    for t in args.tasks:
        work = out / ("w26_nc_axi_" + t)
        status = (work / "status").read_text().split()[0] if (work / "status").exists() else "MISSING"
        logs = (work / "logfile.txt").read_text() if (work / "logfile.txt").exists() else ""
        receipt["tasks"][t] = {"status": status,
                               "covers": logs.count("Reached cover statement"),
                               "induction": "successful proof by k-induction" in logs,
                               "counterexample": [v.split("Assert failed in ")[-1] for v in logs.splitlines()
                                                  if "Assert failed in " in v]}
        want = "FAIL" if t in ("old_read", "old_write", "flight_mutant", "bridge_old") else "PASS"
        if status != want:
            result.returncode = 1
    (out / "formal.json").write_text(json.dumps(receipt, indent=2) + "\n")
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
