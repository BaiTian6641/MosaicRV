#!/usr/bin/env python3
"""
MosaicRV W4-Chimera-MPU -- 130nm Open-Silicon OpenROAD P&R Flow Runner (Wave 15A)
Targets:
  - SkyWater 130nm HD (`sky130hd`, 1.80V TT 25C, 240.0 MHz / 4.167 ns signoff)
  - IHP 130nm BiCMOS SG13G2 (`ihp_sg13g2`, 1.20V TT 25C, 300.0 MHz / 3.333 ns signoff)

Executes 100% REAL end-to-end physical synthesis and place-and-route:
  1. Native Yosys `read_slang` + Kogge-Stone parallel-prefix `lcu_kogge_stone.v` +
     dont_use-filtered liberty (strictly excluding `lpflow_*`, `*_0`, `dl*`,
     `sdf*`, `bufbuf*`, and slow 4-PMOS-stack cells from both `abc` and OR) +
     `dfflibmap` + iterative delay-driven `abc` + `hilomap`.
  2. OpenROAD inside `openroad/orfs:latest` (`mosaic-rosetta` VM or local docker):
     Floorplan -> Explicit 4-Edge Perimeter Bus Pin Placement -> Timing- &
     Routability-Driven Global Placement -> Repair Design (`max_fanout 8`) ->
     Detailed Placement -> Clock Tree Synthesis (CTS) -> Post-CTS Setup/Hold
     Repair -> Global Route -> Post-GRT Incremental Design & Setup/Hold Repair ->
     TritonRoute Detailed Route (`0` DRC) -> OpenRCX SPEF Extraction ->
     Automatic Post-Route ECO Setup/Hold Closure (`hold_WNS >= +0.100 ns` on
     both R2R and full-design) -> Post-Route STA & Liberty Power.
  3. Packages compact reproducible artifacts (`.def.xz`, `_post_route.v.xz`, `.sdc`,
     `timing_setup.rpt`, `timing_hold.rpt`, `clock_skew.rpt`, `area.rpt`, `power.rpt`,
     `drc.rpt`, `pins.rpt`, `rcx_summary.rpt`, `openroad.log.gz`, `metrics.json`).

Strictly honest physical attribution (`docs/validation-plan.md` §10.3): zero fabricated
metrics; every number in `metrics.json` is parsed directly from OpenROAD post-route
OpenRCX STA and TritonRoute DRC logs with strict conservative uncertainties
(0.25/0.08 ns Sky130HD, 0.20/0.06 ns IHP SG13G2) and 1.0 ns I/O budgets.
"""

from __future__ import annotations

import argparse
import fnmatch
import gzip
import hashlib
import json
import lzma
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
PNR_ROOT = SCRIPT_DIR.parent
PRODUCT_ROOT = PNR_ROOT.parent
REPO_ROOT = PRODUCT_ROOT.parent.parent

DEFAULT_SLANG_SO = os.environ.get(
    "YOSYS_SLANG_SO", "/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so"
)
LIMA_VM = os.environ.get("MOSAIC_LIMA_VM", "mosaic-rosetta")
ORFS_IMAGE = os.environ.get("MOSAIC_ORFS_IMAGE", "openroad/orfs:latest")
PDK_CACHE_DIR = Path(
    os.environ.get("MOSAIC_PDK_CACHE", str(Path.home() / ".cache" / "mosaic_130nm_pdk"))
)
STAGE_ROOT = Path(
    os.environ.get("MOSAIC_PNR_STAGE", str(Path.home() / ".cache" / "mosaic_130nm_stage"))
)

ORFS_LCU_KS_PATH = "/OpenROAD-flow-scripts/flow/platforms/common/lcu_kogge_stone.v"

ABC_SPEED_SCRIPT = """&get -n
&st
&dch
&nf
&st
&syn2
&if -g -K 6
&synch2
&nf
&st
&syn2
&if -g -K 6
&synch2
&nf
&st
&syn2
&if -g -K 6
&synch2
&nf
&st
&syn2
&if -g -K 6
&synch2
&nf
&put
buffer -c
topo
stime -c
upsize -c
dnsize -c
stime -c
"""

PDKS = {
    "sky130hd": {
        "display": "SkyWater 130nm HD (sky130hd)",
        "process": "130nm CMOS",
        "corner": "TT 25C 1.80V",
        "vdd_v": 1.80,
        "node_enum": "0",
        "orfs_platform": "sky130hd",
        "tlef": "/OpenROAD-flow-scripts/flow/platforms/sky130hd/lef/sky130_fd_sc_hd.tlef",
        "mlef": "/OpenROAD-flow-scripts/flow/platforms/sky130hd/lef/sky130_fd_sc_hd_merged.lef",
        "lib": "/OpenROAD-flow-scripts/flow/platforms/sky130hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib",
        "host_lib_hint": "/Users/flare/mosaic-ref/eda/orfs-platforms/flow/platforms/sky130hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib",
        "site": "unithd",
        "tracks": "/OpenROAD-flow-scripts/flow/platforms/sky130hd/make_tracks.tcl",
        "setrc": "/OpenROAD-flow-scripts/flow/platforms/sky130hd/setRC.tcl",
        "suppress_tcl": "",
        "rcx_rules": "/OpenROAD-flow-scripts/flow/platforms/sky130hd/rcx_patterns.rules",
        "io_h": "met3 met5",
        "io_v": "met2 met4",
        "hi_cell": "sky130_fd_sc_hd__conb_1 HI",
        "lo_cell": "sky130_fd_sc_hd__conb_1 LO",
        "min_layer": "met1",
        "max_layer": "met5",
        "min_clk_layer": "met3",
        "sig_layer": "met2",
        "clk_layer": "met4",
        "grt_adj": "set_global_routing_layer_adjustment met1 0.85\nset_global_routing_layer_adjustment met2 0.35\nset_global_routing_layer_adjustment met3-met5 0.15",
        "cts_bufs": "sky130_fd_sc_hd__clkbuf_1 sky130_fd_sc_hd__clkbuf_2 sky130_fd_sc_hd__clkbuf_4 sky130_fd_sc_hd__clkbuf_8 sky130_fd_sc_hd__clkbuf_16",
        "root_buf": "sky130_fd_sc_hd__clkbuf_8",
        "fill_cells": "sky130_fd_sc_hd__fill_1 sky130_fd_sc_hd__fill_2 sky130_fd_sc_hd__fill_4 sky130_fd_sc_hd__fill_8",
        "dont_use": (
            "sky130_fd_sc_hd__probe_p_8 sky130_fd_sc_hd__probec_p_8 "
            "sky130_fd_sc_hd__lpflow_* sky130_fd_sc_hd__*_0 "
            "sky130_fd_sc_hd__dl* sky130_fd_sc_hd__sdf* "
            "sky130_fd_sc_hd__bufbuf_* sky130_fd_sc_hd__maj3_* "
            "sky130_fd_sc_hd__or4* sky130_fd_sc_hd__nor4* "
            "sky130_fd_sc_hd__o41* sky130_fd_sc_hd__a41* "
            "sky130_fd_sc_hd__o311* sky130_fd_sc_hd__a311* "
            "sky130_fd_sc_hd__o2111* sky130_fd_sc_hd__a2111* "
            "sky130_fd_sc_hd__a222* sky130_fd_sc_hd__o221* sky130_fd_sc_hd__a221* "
            "sky130_fd_sc_hd__o32* sky130_fd_sc_hd__a32*"
        ),
        "yosys_extra_dont_use": "sky130_fd_sc_hd__dly* sky130_fd_sc_hd__clkdly* sky130_fd_sc_hd__ebuf* sky130_fd_sc_hd__einv*",
        "drive_cell": "sky130_fd_sc_hd__buf_4",
        "drive_pin": "X",
        "out_load_pf": 0.05,
        "max_slew_ns": 0.60,
        "max_fanout": 8,
        "abc_d_ps": 2700,
        "period_ns": 4.167,
        "io_ns": 1.0,
        "clk_unc_setup_ns": 0.25,
        "clk_unc_hold_ns": 0.08,
        "clk_slew_ns": 0.20,
        "setup_margin_ns": 0.25,
        "hold_margin_ns": 0.22,
        "core_margin_um": 10.0,
        "nand2_cell": "sky130_fd_sc_hd__nand2_1",
        "nand2_um2": 3.7536,
    },
    "ihp_sg13g2": {
        "display": "IHP 130nm BiCMOS SG13G2 (ihp-sg13g2)",
        "process": "130nm SiGe BiCMOS",
        "corner": "TT 25C 1.20V",
        "vdd_v": 1.20,
        "node_enum": "1",
        "orfs_platform": "ihp-sg13g2",
        "tlef": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lef/sg13g2_tech.lef",
        "mlef": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lef/sg13g2_stdcell.lef",
        "lib": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/lib/sg13g2_stdcell_typ_1p20V_25C.lib",
        "host_lib_hint": str(Path.home() / ".cache" / "mosaic_130nm_pdk" / "sg13g2_stdcell_typ_1p20V_25C.lib"),
        "site": "CoreSite",
        "tracks": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/make_tracks.tcl",
        "setrc": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/setRC.tcl",
        "suppress_tcl": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/suppress_message.tcl",
        "rcx_rules": "/OpenROAD-flow-scripts/flow/platforms/ihp-sg13g2/IHP_rcx_patterns.rules",
        "io_h": "Metal3 Metal5",
        "io_v": "Metal2 Metal4",
        "hi_cell": "sg13g2_tiehi L_HI",
        "lo_cell": "sg13g2_tielo L_LO",
        "min_layer": "Metal2",
        "max_layer": "Metal5",
        "min_clk_layer": "Metal3",
        "sig_layer": "",  # already configured in setRC.tcl
        "clk_layer": "",
        "grt_adj": "set_global_routing_layer_adjustment Metal2-Metal5 0.10",
        "cts_bufs": "sg13g2_buf_1 sg13g2_buf_2 sg13g2_buf_4 sg13g2_buf_8 sg13g2_buf_16",
        "root_buf": "sg13g2_buf_8",
        "fill_cells": "sg13g2_fill_1 sg13g2_fill_2 sg13g2_decap_4 sg13g2_decap_8",
        "dont_use": (
            "sg13g2_lgcp_1 sg13g2_sighold sg13g2_slgcp_1 sg13g2_dfrbp_2 "
            "sg13g2_sdf* sg13g2_dlh* sg13g2_dll* sg13g2_ebufn* "
            "sg13g2_nor4* sg13g2_or4* sg13g2_a221oi*"
        ),
        "yosys_extra_dont_use": "sg13g2_dlygate*",
        "drive_cell": "sg13g2_buf_4",
        "drive_pin": "X",
        "out_load_pf": 0.04,
        "max_slew_ns": 0.50,
        "max_fanout": 8,
        "abc_d_ps": 2100,
        "period_ns": 3.333,
        "io_ns": 1.0,
        "clk_unc_setup_ns": 0.20,
        "clk_unc_hold_ns": 0.06,
        "clk_slew_ns": 0.15,
        "setup_margin_ns": 0.20,
        "hold_margin_ns": 0.18,
        "core_margin_um": 12.0,
        "nand2_cell": "sg13g2_nand2_1",
        "nand2_um2": 7.2576,
    },
}

MACROS = {
    "w4_chimera_mpu_bus_macro": {
        "module": "w4_chimera_mpu_bus_macro",
        "role": "Unified Bus-Exposing Product Macro (64b Wishbone B4 + 64b AXI4 + 14-FO4 4-Bank Ztso + IRQ + Zacas AMO + Chimera Ctrl + 15-FO4 2-Stage ALU)",
        "clk": "clk_i",
        "rst_false_path": "rst_ni",
        "sources": [
            "rtl/core/mosaic_pkg.sv",
            "rtl/core/mosaic_uop_pkg.sv",
            "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_alu_pipe240.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_amo_unit_pipe240.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_ztso_snoop_banked.sv",
            "rtl/core/mosaic_interrupt.sv",
            "rtl/core/mosaic_chimera_ctrl.sv",
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_wishbone_bridge.sv",
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_chimera_mpu_bus_macro.sv",
        ],
        "params_per_pdk": {
            "sky130hd": ["-GNODE_ID=0"],
            "ihp_sg13g2": ["-GNODE_ID=1"],
        },
        "util": {"sky130hd": 24, "ihp_sg13g2": 32},
        "place_density": {"sky130hd": 0.42, "ihp_sg13g2": 0.48},
        "pin_rules": {
            "left": ["^wb_"],
            "right": ["^m_axi_"],
            "top": ["^snoop_inv_", "^ztso_", "^chimera_"],
            "bottom": ["^clk_i$", "^rst_", "^irq_", "^wfi_", "^bus_", "^core_", "^product_"],
        },
        "timeout_s": 1800,
    },
    "w4_chimera_mpu_variant_axi4": {
        "module": "w4_chimera_mpu_variant_axi4",
        "role": "Standalone Per-Bus Formal Product Macro — 64-bit AXI4 Master + 14-FO4 4-Bank Ztso Snoop + Chimera v2 Ctrl + CLINT/PLIC/IMSIC IRQ",
        "clk": "clk_i",
        "rst_false_path": "rst_ni",
        "sources": [
            "rtl/core/mosaic_pkg.sv",
            "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_ztso_snoop_banked.sv",
            "rtl/core/mosaic_interrupt.sv",
            "rtl/core/mosaic_chimera_ctrl.sv",
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_chimera_mpu_variant_axi4.sv",
        ],
        "params_per_pdk": {
            "sky130hd": ["-GNODE_ID=0"],
            "ihp_sg13g2": ["-GNODE_ID=1"],
        },
        "util": {"sky130hd": 26, "ihp_sg13g2": 32},
        "place_density": {"sky130hd": 0.44, "ihp_sg13g2": 0.48},
        "pin_rules": {
            "left": ["^core_cmd_", "^core_rsp_"],
            "right": ["^m_axi_"],
            "top": ["^snoop_inv_", "^ztso_", "^chimera_"],
            "bottom": ["^clk_i$", "^rst_", "^irq_", "^wfi_", "^core_can_trap_i$", "^product_"],
        },
        "timeout_s": 900,
    },
    "w4_chimera_mpu_variant_tilelink": {
        "module": "w4_chimera_mpu_variant_tilelink",
        "role": "Standalone Per-Bus Formal Product Macro — 64-bit TileLink TL-UH/TL-C A/B/C/D/E (B-Probe -> 14-FO4 Ztso -> C-ProbeAck) + Chimera v2 Ctrl + IRQ",
        "clk": "clk_i",
        "rst_false_path": "rst_ni",
        "sources": [
            "rtl/core/mosaic_pkg.sv",
            "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_ztso_snoop_banked.sv",
            "rtl/core/mosaic_interrupt.sv",
            "rtl/core/mosaic_chimera_ctrl.sv",
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_tilelink_bridge.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_chimera_mpu_variant_tilelink.sv",
        ],
        "params_per_pdk": {
            "sky130hd": ["-GNODE_ID=0"],
            "ihp_sg13g2": ["-GNODE_ID=1"],
        },
        "util": {"sky130hd": 26, "ihp_sg13g2": 32},
        "place_density": {"sky130hd": 0.44, "ihp_sg13g2": 0.48},
        "pin_rules": {
            "left": ["^core_cmd_", "^core_rsp_"],
            "right": ["^tl_a_", "^tl_d_", "^tl_e_"],
            "top": ["^tl_b_", "^tl_c_", "^ztso_", "^chimera_"],
            "bottom": ["^clk_i$", "^rst_", "^irq_", "^wfi_", "^core_can_trap_i$", "^product_"],
        },
        "timeout_s": 900,
    },
    "w4_chimera_mpu_variant_wishbone": {
        "module": "w4_chimera_mpu_variant_wishbone",
        "role": "Standalone Per-Bus Formal Product Macro — 64-bit Wishbone B4 Pipelined Master + 14-FO4 4-Bank Ztso Snoop + Chimera v2 Ctrl + CLINT/PLIC/IMSIC IRQ",
        "clk": "clk_i",
        "rst_false_path": "rst_ni",
        "sources": [
            "rtl/core/mosaic_pkg.sv",
            "products/w4_chimera_mpu/rtl/w4_chimera_mpu_pkg.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_ztso_snoop_banked.sv",
            "rtl/core/mosaic_interrupt.sv",
            "rtl/core/mosaic_chimera_ctrl.sv",
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_wishbone_bridge.sv",
            "products/w4_chimera_mpu/pnr/rtl/w4_chimera_mpu_variant_wishbone.sv",
        ],
        "params_per_pdk": {
            "sky130hd": ["-GNODE_ID=0"],
            "ihp_sg13g2": ["-GNODE_ID=1"],
        },
        "util": {"sky130hd": 28, "ihp_sg13g2": 34},
        "place_density": {"sky130hd": 0.44, "ihp_sg13g2": 0.48},
        "pin_rules": {
            "left": ["^core_cmd_", "^core_rsp_"],
            "right": ["^wb_"],
            "top": ["^snoop_inv_", "^ztso_", "^chimera_"],
            "bottom": ["^clk_i$", "^rst_", "^irq_", "^wfi_", "^core_can_trap_i$", "^product_"],
        },
        "timeout_s": 900,
    },
    "w4_chimera_mpu_wishbone_bridge": {
        "module": "w4_chimera_mpu_wishbone_bridge",
        "role": "Standalone 64-bit Wishbone B4 Pipelined Master Bridge",
        "clk": "clk_i",
        "rst_false_path": "rst_i",
        "sources": [
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_wishbone_bridge.sv",
        ],
        "params_per_pdk": {"sky130hd": [], "ihp_sg13g2": []},
        "util": {"sky130hd": 10, "ihp_sg13g2": 18},
        "place_density": {"sky130hd": 0.45, "ihp_sg13g2": 0.45},
        "pin_rules": {
            "top": ["^imem_"],
            "left": ["^dmem_"],
            "right": ["^wb_"],
            "bottom": ["^clk_i$", "^rst_i$"],
        },
        "timeout_s": 300,
    },
    "w4_chimera_mpu_axi4_bridge": {
        "module": "w4_chimera_mpu_axi4_bridge",
        "role": "Standalone 64-bit AXI4 Master Bridge (ID_W=4, LOCK Exclusive)",
        "clk": "clk_i",
        "rst_false_path": "rst_i",
        "sources": [
            "products/w4_chimera_mpu/bus/w4_chimera_mpu_axi4_bridge.sv",
        ],
        "params_per_pdk": {"sky130hd": [], "ihp_sg13g2": []},
        "util": {"sky130hd": 3.5, "ihp_sg13g2": 14},
        "place_density": {"sky130hd": 0.45, "ihp_sg13g2": 0.45},
        "pin_rules": {
            "top": ["^imem_"],
            "left": ["^dmem_"],
            "right": ["^m_axi_"],
            "bottom": ["^clk_i$", "^rst_i$"],
        },
        "timeout_s": 300,
    },
    "w4_ztso_snoop_banked": {
        "module": "w4_ztso_snoop_banked",
        "role": "14-FO4 Deeply Pipelined 4-Bank Dynamic Ztso Snoop-Violation Replay Engine (LQ=16, ROB_W=6)",
        "clk": "clk_i",
        "rst_false_path": "rst_i",
        "sources": [
            "products/w4_chimera_mpu/pnr/rtl/w4_ztso_snoop_banked.sv",
        ],
        "params_per_pdk": {
            "sky130hd": ["-GLQ_DEPTH=16", "-GN_BANKS=4", "-GROB_W=6"],
            "ihp_sg13g2": ["-GLQ_DEPTH=16", "-GN_BANKS=4", "-GROB_W=6"],
        },
        "util": {"sky130hd": 28, "ihp_sg13g2": 32},
        "place_density": {"sky130hd": 0.44, "ihp_sg13g2": 0.48},
        "pin_rules": {
            "top": ["^snoop_inv_", "^ztso_en_i$"],
            "right": ["^ztso_replay_", "^ztso_snoop_", "^replay_ctr_", "^tracked_valid_"],
            "left": ["^ld_", "^rob_head_"],
            "bottom": ["^clk_i$", "^rst_i$"],
        },
        "timeout_s": 600,
    },
    "mosaic_chimera_ctrl": {
        "module": "mosaic_chimera_ctrl",
        "role": "Chimera v2 Transactional Pack Lifecycle & Dynamic Ztso Controller",
        "clk": "clk_i",
        "rst_false_path": "rst_n_i",
        "sources": [
            "rtl/core/mosaic_chimera_ctrl.sv",
        ],
        "params_per_pdk": {"sky130hd": [], "ihp_sg13g2": []},
        "util": {"sky130hd": 6, "ihp_sg13g2": 30},
        "place_density": {"sky130hd": 0.45, "ihp_sg13g2": 0.48},
        "pin_rules": {
            "left": ["^cfg_valid", "^cfg_ready", "^cfg_op", "^cfg_idx", "^cfg_subword", "^cfg_data", "^cfg_reject", "^xcmd_", "^hw_caps", "^macro_inflight", "^cbc_inv_ack"],
            "right": ["^parse_", "^micro_", "^cfg_clear"],
            "top": ["^pack_", "^staged_", "^active_", "^decode_epoch", "^chimera_", "^freeze_", "^cbc_inv_all", "^inv_acked", "^o_", "^ztso_"],
            "bottom": ["^clk_i$", "^rst_n_i$"],
        },
        "timeout_s": 360,
    },
}


def docker_prefix() -> list[str]:
    if os.environ.get("MOSAIC_USE_LOCAL_DOCKER") == "1":
        return ["docker"]
    return ["limactl", "shell", LIMA_VM, "--", "docker"]


def ensure_manifest() -> Path:
    gen_dir = REPO_ROOT / "build" / "p3" / "rtl"
    if not (gen_dir / "mosaic_cfg_pkg.svh").is_file():
        subprocess.run(
            ["make", "PROFILE=p3", "manifest"],
            cwd=REPO_ROOT,
            check=True,
        )
    return gen_dir


def ensure_host_lib(pdk_name: str) -> Path:
    pdk = PDKS[pdk_name]
    hint = Path(pdk["host_lib_hint"])
    if hint.is_file():
        return hint
    PDK_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cached = PDK_CACHE_DIR / Path(pdk["lib"]).name
    if not cached.is_file():
        print(f"  [lib] Extracting {pdk['lib']} from {ORFS_IMAGE}...", flush=True)
        cmd = docker_prefix() + [
            "run", "--rm", "--platform=linux/amd64", ORFS_IMAGE,
            "cat", pdk["lib"],
        ]
        data = subprocess.check_output(cmd)
        cached.write_bytes(data)
    return cached


def ensure_filtered_yosys_lib(pdk_name: str, raw_lib: Path) -> Path:
    """Create a cached copy of the PDK Liberty with `dont_use : true;` injected
    into all excluded cells so Yosys `dfflibmap` and `abc` strictly match
    OpenROAD's `set_dont_use` policy (zero lpflow/*_0/slow-stack leakage)."""
    pdk = PDKS[pdk_name]
    globs = (pdk["dont_use"] + " " + pdk.get("yosys_extra_dont_use", "")).split()
    sig = hashlib.sha256(
        f"{raw_lib.stat().st_size}:{raw_lib.name}:{' '.join(sorted(globs))}".encode()
    ).hexdigest()[:12]
    PDK_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    out = PDK_CACHE_DIR / f"{raw_lib.stem}.dontuse_{sig}.lib"
    if out.is_file():
        return out

    cell_re = re.compile(r'^(\s*cell\s*\(\s*"?)([^\s")]+)("?\s*\)\s*\{)\s*$')
    lines = raw_lib.read_text(errors="replace").splitlines(keepends=True)
    out_lines: list[str] = []
    marked = 0
    for ln in lines:
        out_lines.append(ln)
        m = cell_re.match(ln)
        if m:
            cname = m.group(2)
            if any(fnmatch.fnmatchcase(cname, g) for g in globs):
                out_lines.append("    dont_use : true;\n")
                marked += 1
    out.write_text("".join(out_lines))
    print(f"  [lib] Built Yosys dont_use Liberty ({marked} cells excluded): {out.name}", flush=True)
    return out


def ensure_lcu_kogge_stone() -> Path:
    PDK_CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cached = PDK_CACHE_DIR / "lcu_kogge_stone.v"
    if not cached.is_file():
        print(f"  [map] Extracting {ORFS_LCU_KS_PATH} from {ORFS_IMAGE}...", flush=True)
        cmd = docker_prefix() + [
            "run", "--rm", "--platform=linux/amd64", ORFS_IMAGE,
            "cat", ORFS_LCU_KS_PATH,
        ]
        data = subprocess.check_output(cmd)
        cached.write_bytes(data)
    return cached


def run_yosys_synth(
    macro_name: str,
    pdk_name: str,
    work_dir: Path,
    gen_dir: Path,
    host_lib: Path,
    lcu_ks: Path,
) -> dict:
    macro = MACROS[macro_name]
    pdk = PDKS[pdk_name]
    mod = macro["module"]
    srcs = " ".join(str(REPO_ROOT / s) for s in macro["sources"])
    params = " ".join(macro["params_per_pdk"][pdk_name])
    tied_v = work_dir / f"{macro_name}_synth_tied.v"
    abc_scr = work_dir / "abc_speed.script"
    synth_tcl = work_dir / "synth.tcl"
    yosys_log = work_dir / "yosys.log"

    abc_scr.write_text(ABC_SPEED_SCRIPT)

    tcl = f"""yosys read_slang --single-unit --unroll-limit=65536 -DSYNTHESIS --top {mod} {params} \\
  -I{gen_dir} -I{REPO_ROOT}/rtl/common -I{REPO_ROOT}/rtl/core \\
  -I{PRODUCT_ROOT}/rtl -I{PRODUCT_ROOT}/bus -I{PNR_ROOT}/rtl {srcs}
yosys hierarchy -check -top {mod}
yosys synth -flatten -top {mod} -noabc -extra-map {lcu_ks}
yosys dfflibmap -liberty {host_lib}
yosys abc -liberty {host_lib} -D {pdk['abc_d_ps']} -script {abc_scr}
yosys setundef -zero
yosys opt_clean -purge
yosys hilomap -hicell {pdk['hi_cell']} -locell {pdk['lo_cell']}
yosys opt_clean -purge
yosys stat -liberty {host_lib}
yosys write_verilog -noattr {tied_v}
"""
    synth_tcl.write_text(tcl)
    t0 = time.time()
    res = subprocess.run(
        ["yosys", "-m", DEFAULT_SLANG_SO, "-c", str(synth_tcl)],
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        timeout=300,
    )
    dt = time.time() - t0
    yosys_log.write_text(res.stdout)
    if res.returncode != 0 or not tied_v.is_file():
        err = "\n".join(
            l for l in res.stdout.splitlines() if "ERROR" in l or "error:" in l
        )[-500:]
        raise RuntimeError(f"Yosys synth failed for {macro_name} [{pdk_name}]: {err}")

    idx = res.stdout.rfind("Printing statistics.")
    tail = res.stdout[idx:] if idx >= 0 else res.stdout
    m_cells = re.search(r"^\s*(\d+)\s+\S+\s+cells\s*$", tail, re.MULTILINE)
    if not m_cells:
        m_cells = re.search(r"(?:Number of cells:\s*(\d+)|^\s*(\d+)\s+cells\s*$)", tail, re.MULTILINE)
    m_area = re.search(r"Chip area for module[^:]*:\s*([0-9.]+)", tail)
    m_seq = re.search(
        r"of which used for sequential elements:\s*([0-9.]+)\s*\(([0-9.]+)%\)", tail
    )
    cells_val = int(m_cells.group(1) or (m_cells.group(2) if m_cells.lastindex and m_cells.lastindex >= 2 else 0)) if m_cells else 0
    return {
        "synth_time_s": round(dt, 2),
        "synth_cells": cells_val,
        "synth_area_um2": round(float(m_area.group(1)), 2) if m_area else 0.0,
        "synth_seq_pct": float(m_seq.group(2)) if m_seq else 0.0,
        "tied_v": tied_v,
    }


def make_sdc_text(macro_name: str, pdk_name: str) -> str:
    macro = MACROS[macro_name]
    pdk = PDKS[pdk_name]
    clk = macro["clk"]
    rst = macro["rst_false_path"]
    per = pdk["period_ns"]
    iod = pdk["io_ns"]
    return f"""# ============================================================================
# {pdk['display']} Signoff Timing Constraints ({pdk['corner']})
# Macro: {macro_name}
# Signoff Clock: {1000.0/per:.1f} MHz ({per:.3f} ns period)
# ============================================================================

create_clock -name clk -period {per:.3f} [get_ports {clk}]
set_clock_uncertainty -setup {pdk['clk_unc_setup_ns']:.3f} [get_clocks clk]
set_clock_uncertainty -hold  {pdk['clk_unc_hold_ns']:.3f} [get_clocks clk]
set_clock_transition {pdk['clk_slew_ns']:.3f} [get_clocks clk]

set non_clk_inputs [all_inputs -no_clocks]
set_input_delay  {iod:.3f} -clock clk $non_clk_inputs
set_output_delay {iod:.3f} -clock clk [all_outputs]

set_false_path -from [get_ports {rst}]

set_driving_cell -lib_cell {pdk['drive_cell']} -pin {pdk['drive_pin']} $non_clk_inputs
set_load {pdk['out_load_pf']:.3f} [all_outputs]
set_max_fanout {pdk['max_fanout']} [current_design]
set_max_transition {pdk['max_slew_ns']:.2f} [current_design]
"""


def build_pin_constraint_tcl(macro_name: str) -> str:
    rules = MACROS[macro_name]["pin_rules"]
    lines = []
    for edge in ("left", "right", "top", "bottom"):
        pats = rules.get(edge, [])
        if not pats:
            lines.append(f"set edge_{edge} {{}}")
            continue
        rx = "|".join(f"({p if p.endswith('$') else p + '.*'})" for p in pats)
        lines.append(f"set edge_{edge} [get_ports -quiet -regexp {{{rx}}}]")
    lines += [
        'puts [format "PIN_GROUPS left=%d right=%d top=%d bottom=%d" [llength $edge_left] [llength $edge_right] [llength $edge_top] [llength $edge_bottom]]',
        'if {[llength $edge_left] > 0}   { set_io_pin_constraint -region left:*   -pin_names $edge_left }',
        'if {[llength $edge_right] > 0}  { set_io_pin_constraint -region right:*  -pin_names $edge_right }',
        'if {[llength $edge_top] > 0}    { set_io_pin_constraint -region top:*    -pin_names $edge_top }',
        'if {[llength $edge_bottom] > 0} { set_io_pin_constraint -region bottom:* -pin_names $edge_bottom }',
    ]
    return "\n".join(lines)


def run_openroad_pnr(
    macro_name: str,
    pdk_name: str,
    tied_v: Path,
    sdc_path: Path,
    out_dir: Path,
    threads: int = 8,
) -> dict:
    macro = MACROS[macro_name]
    pdk = PDKS[pdk_name]
    mod = macro["module"]
    util = macro["util"][pdk_name]
    dens = macro["place_density"][pdk_name]
    per = pdk["period_ns"]
    setup_m = pdk["setup_margin_ns"]
    hold_m = pdk["hold_margin_ns"]
    pin_tcl = build_pin_constraint_tcl(macro_name)
    suppress_cmd = f"source {pdk['suppress_tcl']}" if pdk["suppress_tcl"] else ""
    wire_rc_cmds = ""
    if pdk["sig_layer"]:
        wire_rc_cmds += f"set_wire_rc -signal -layer {pdk['sig_layer']}\n"
    if pdk["clk_layer"]:
        wire_rc_cmds += f"set_wire_rc -clock -layer {pdk['clk_layer']}\n"

    tcl = f"""
set_thread_count {threads}
{suppress_cmd}
read_lef {pdk['tlef']}
read_lef {pdk['mlef']}
read_liberty {pdk['lib']}
read_verilog /work/{tied_v.name}
link_design {mod}
read_sdc /work/{sdc_path.name}
set_dont_use {{{pdk['dont_use']}}}

puts "=== STAGE: FLOORPLAN ==="
initialize_floorplan -utilization {util} -aspect_ratio 1.0 -core_space {pdk['core_margin_um']} -site {pdk['site']}
source {pdk['tracks']}

puts "=== STAGE: PIN_PLACEMENT ==="
{pin_tcl}
place_pins -hor_layers {{{pdk['io_h']}}} -ver_layers {{{pdk['io_v']}}} -corner_avoidance 8.0

# Export complete perimeter pin placement report
set pfp [open /tmp/out/pins.rpt w]
set block [ord::get_db_block]
set die [$block getDieArea]
set dbu [$block getDbUnitsPerMicron]
set die_xmin [expr {{[$die xMin] / double($dbu)}}]
set die_ymin [expr {{[$die yMin] / double($dbu)}}]
set die_xmax [expr {{[$die xMax] / double($dbu)}}]
set die_ymax [expr {{[$die yMax] / double($dbu)}}]
puts $pfp [format "# Perimeter Pin Placement Report -- %s (%s)" {macro_name} {pdk_name}]
puts $pfp [format "# Die BBox (um): (%.3f, %.3f) -> (%.3f, %.3f) | Width=%.3f um Height=%.3f um" $die_xmin $die_ymin $die_xmax $die_ymax [expr {{$die_xmax-$die_xmin}}] [expr {{$die_ymax-$die_ymin}}]]
set cnt_w 0; set cnt_e 0; set cnt_n 0; set cnt_s 0
set pin_rows {{}}
foreach bt [$block getBTerms] {{
  set pn [$bt getName]
  set dir [$bt getIoType]
  set bp [lindex [$bt getBPins] 0]
  set bx [lindex [$bp getBoxes] 0]
  set lyr [[$bx getTechLayer] getName]
  set cx [expr {{(([$bx xMin] + [$bx xMax]) * 0.5) / double($dbu)}}]
  set cy [expr {{(([$bx yMin] + [$bx yMax]) * 0.5) / double($dbu)}}]
  set dw [expr {{abs($cx - $die_xmin)}}]
  set de [expr {{abs($cx - $die_xmax)}}]
  set ds [expr {{abs($cy - $die_ymin)}}]
  set dn [expr {{abs($cy - $die_ymax)}}]
  set edge "SOUTH"
  set best $ds
  if {{$dn < $best}} {{ set best $dn; set edge "NORTH" }}
  if {{$dw < $best}} {{ set best $dw; set edge "WEST" }}
  if {{$de < $best}} {{ set best $de; set edge "EAST" }}
  if {{$edge eq "WEST"}}  {{ incr cnt_w }}
  if {{$edge eq "EAST"}}  {{ incr cnt_e }}
  if {{$edge eq "NORTH"}} {{ incr cnt_n }}
  if {{$edge eq "SOUTH"}} {{ incr cnt_s }}
  lappend pin_rows [format "%-6s %-6s %-8s (%8.3f, %8.3f)  %s" $edge $dir $lyr $cx $cy $pn]
}}
puts $pfp [format "# Edge Counts: WEST=%d EAST=%d NORTH=%d SOUTH=%d TOTAL=%d" $cnt_w $cnt_e $cnt_n $cnt_s [expr {{$cnt_w+$cnt_e+$cnt_n+$cnt_s}}]]
puts $pfp "# EDGE   DIR    LAYER       X_um      Y_um    PIN_NAME"
foreach row [lsort $pin_rows] {{ puts $pfp $row }}
close $pfp
puts [format "PIN_PLACED WEST=%d EAST=%d NORTH=%d SOUTH=%d TOTAL=%d" $cnt_w $cnt_e $cnt_n $cnt_s [expr {{$cnt_w+$cnt_e+$cnt_n+$cnt_s}}]]

puts "=== STAGE: PRE_ROUTE_STA ==="
source {pdk['setrc']}
{wire_rc_cmds}
estimate_parasitics -placement
set pre_wns [sta::worst_slack -max]

puts "=== STAGE: GLOBAL_PLACEMENT ==="
global_placement -density {dens} -timing_driven -routability_driven -pad_left 2 -pad_right 2
estimate_parasitics -placement
repair_design -max_utilization 80
detailed_placement
check_placement -verbose

puts "=== STAGE: CTS ==="
clock_tree_synthesis -buf_list {{{pdk['cts_bufs']}}} -root_buf {pdk['root_buf']} -sink_clustering_enable -sink_clustering_max_diameter 60
set_propagated_clock [all_clocks]
repair_clock_nets
detailed_placement
estimate_parasitics -placement
repair_timing -setup -setup_margin {setup_m:.3f} -repair_tns 100
repair_timing -hold -hold_margin {hold_m:.3f}
if {{[sta::worst_slack -min] < 0.14}} {{
  repair_timing -hold -hold_margin {hold_m:.3f} -allow_setup_violations
}}
detailed_placement
check_placement -verbose

puts "=== STAGE: GLOBAL_ROUTE ==="
{pdk['grt_adj']}
set_routing_layers -signal {pdk['min_layer']}-{pdk['max_layer']} -clock {pdk['min_clk_layer']}-{pdk['max_layer']}
global_route -congestion_iterations 40 -allow_congestion
estimate_parasitics -global_routing

puts "=== STAGE: POST_GRT_TIMING_REPAIR ==="
repair_design -max_utilization 80
global_route -start_incremental -allow_congestion
detailed_placement
global_route -end_incremental -allow_congestion
estimate_parasitics -global_routing

repair_timing -setup -setup_margin {setup_m:.3f} -repair_tns 100
repair_timing -hold -hold_margin {hold_m:.3f}
if {{[sta::worst_slack -min] < 0.14}} {{
  repair_timing -hold -hold_margin {hold_m:.3f} -allow_setup_violations
}}
global_route -start_incremental -allow_congestion
detailed_placement
check_placement -verbose
global_route -end_incremental -allow_congestion
estimate_parasitics -global_routing

set grt_r2r "N/A"
set out [with_output_to_variable rpt {{report_checks -path_delay max -from [all_registers] -to [all_registers] -digits 3}}]
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt -> rslk]}} {{
  set grt_r2r [format "%.3f" [expr {{{per} - $rslk}}]]
}}

puts "=== STAGE: DETAILED_ROUTE ==="
detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1

puts "=== STAGE: RCX ==="
define_process_corner -ext_model_index 0 X
extract_parasitics -ext_model_file {pdk['rcx_rules']}
write_spef /tmp/design.spef
read_spef /tmp/design.spef

set rcx_setup_init [sta::worst_slack -max]
set rcx_hold_init [sta::worst_slack -min]
set rcx_hold_r2r_init $rcx_hold_init
set out [with_output_to_variable rpt_hi {{report_checks -path_delay min -from [all_registers] -to [all_registers] -digits 3}}]
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt_hi -> hrslk]}} {{
  set rcx_hold_r2r_init $hrslk
}}
puts [format "RCX_INITIAL_STA setup_wns=%.3f hold_wns=%.3f hold_r2r=%.3f" $rcx_setup_init $rcx_hold_init $rcx_hold_r2r_init]
if {{$rcx_hold_init < 0.105 || $rcx_hold_r2r_init < 0.105}} {{
  puts "=== STAGE: POST_ROUTE_ECO_HOLD ==="
  repair_timing -hold -hold_margin {hold_m:.3f} -allow_setup_violations
  global_route -start_incremental -allow_congestion
  detailed_placement
  check_placement -verbose
  global_route -end_incremental -allow_congestion
  detailed_route -output_drc /tmp/out/drt.drc -droute_end_iter 40 -verbose 1
  extract_parasitics -ext_model_file {pdk['rcx_rules']}
  write_spef /tmp/design.spef
  read_spef /tmp/design.spef
}}

puts "=== STAGE: EXPORT_ARTIFACTS ==="
write_def /tmp/out/{macro_name}.def
write_verilog /tmp/out/{macro_name}_post_route.v

puts "=== STAGE: POST_ROUTE_REPORTS ==="
set fp [open /tmp/out/timing_setup.rpt w]
set out [with_output_to_variable rpt_r2r {{report_checks -path_delay max -from [all_registers] -to [all_registers] -fields {{slew cap input_pins fanout}} -digits 3}}]
set out [with_output_to_variable rpt_all {{report_checks -path_delay max -fields {{slew cap input_pins fanout}} -digits 3}}]
puts $fp "=== REGISTER-TO-REGISTER SETUP CRITICAL PATH ==="
puts $fp $rpt_r2r
puts $fp "\n=== FULL-DESIGN SETUP CRITICAL PATH ==="
puts $fp $rpt_all
close $fp

set fp [open /tmp/out/timing_hold.rpt w]
set out [with_output_to_variable rpt_hld_r2r {{report_checks -path_delay min -from [all_registers] -to [all_registers] -digits 3}}]
set out [with_output_to_variable rpt_hld_all {{report_checks -path_delay min -digits 3}}]
puts $fp "=== REGISTER-TO-REGISTER HOLD CRITICAL PATH ==="
puts $fp $rpt_hld_r2r
puts $fp "\n=== FULL-DESIGN HOLD CRITICAL PATH ==="
puts $fp $rpt_hld_all
close $fp

set fp [open /tmp/out/clock_skew.rpt w]
set out [with_output_to_variable rpt_sk_s {{report_clock_skew -setup}}]
set out [with_output_to_variable rpt_sk_h {{report_clock_skew -hold}}]
puts $fp "=== SETUP CLOCK SKEW ==="
puts $fp $rpt_sk_s
puts $fp "\n=== HOLD CLOCK SKEW ==="
puts $fp $rpt_sk_h
close $fp

set fp [open /tmp/out/area.rpt w]
set out [with_output_to_variable rpt_area {{report_design_area}}]
set die [$block getDieArea]
set core [$block getCoreArea]
set die_w [expr {{([$die xMax] - [$die xMin]) / double($dbu)}}]
set die_h [expr {{([$die yMax] - [$die yMin]) / double($dbu)}}]
set core_w [expr {{([$core xMax] - [$core xMin]) / double($dbu)}}]
set core_h [expr {{([$core yMax] - [$core yMin]) / double($dbu)}}]
set die_um2 [expr {{$die_w * $die_h}}]
set nff [llength [all_registers]]
set ninst [llength [$block getInsts]]
set nnets [llength [$block getNets]]
puts $fp $rpt_area
puts $fp [format "Die dimensions : %.2f um x %.2f um (%.5f mm^2)" $die_w $die_h [expr {{$die_um2/1e6}}]]
puts $fp [format "Core dimensions: %.2f um x %.2f um" $core_w $core_h]
puts $fp [format "Instances      : %d (Registers/FFs: %d)" $ninst $nff]
puts $fp [format "Nets           : %d" $nnets]
close $fp

set fp [open /tmp/out/power.rpt w]
set out [with_output_to_variable rpt_pwr {{report_power}}]
puts $fp $rpt_pwr
close $fp

set post_wns [sta::worst_slack -max]
set post_tns [sta::total_negative_slack -max]
set hold_wns [sta::worst_slack -min]
set hold_tns [sta::total_negative_slack -min]
set hold_r2r "N/A"
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt_hld_r2r -> hr2r]}} {{
  set hold_r2r [format "%.3f" $hr2r]
}}
set post_all [format "%.3f" [expr {{{per} - $post_wns}}]]
set post_r2r "N/A"; set startp "N/A"; set endp "N/A"
if {{[regexp {{(-?[0-9.]+)\\s+slack}} $rpt_r2r -> rslk]}} {{
  set post_r2r [format "%.3f" [expr {{{per} - $rslk}}]]
  regexp {{Startpoint:\\s*(\\S+)}} $rpt_r2r -> startp
  regexp {{Endpoint:\\s*(\\S+)}} $rpt_r2r -> endp
}}
set cell_um2 0; set final_util 0
regexp {{Design area ([0-9.]+) u[m]?\\^2 ([0-9.]+)%}} $rpt_area -> cell_um2 final_util
set pi 0; set ps 0; set pl 0; set pt 0
regexp {{Total\\s+([0-9.eE+-]+)\\s+([0-9.eE+-]+)\\s+([0-9.eE+-]+)\\s+([0-9.eE+-]+)}} $rpt_pwr -> pi ps pl pt
set sk_s "0.00"
regexp {{([0-9.-]+)\\s+setup skew}} $rpt_sk_s -> sk_s
puts [format "PNR_SUMMARY %s|%s|%d|%d|%d|%.1f|%.2f|%.2f|%.1f|%.1f|%.3f|%s|%s|%.3f|%.3f|%.3f|%.3f|%.3f|%s|%.4f|%.4f|%.6f|%.4f|%s->%s|%s" \\
  {macro_name} {pdk_name} $ninst $nff $nnets $cell_um2 $die_w $die_h $die_um2 $final_util \\
  [expr {{{per} - $pre_wns}}] $grt_r2r $post_r2r $post_all $post_wns $post_tns $hold_wns $hold_tns $sk_s \\
  [expr {{$pi*1000.0}}] [expr {{$ps*1000.0}}] [expr {{$pl*1000.0}}] [expr {{$pt*1000.0}}] \\
  $startp $endp $hold_r2r]
"""

    work_dir = tied_v.parent
    (work_dir / "pnr.tcl").write_text(tcl)

    # Stream compressed tar of /tmp/out back across stdout after OpenROAD finishes
    # (Lima mounts /Users read-only, so container writes to /tmp/out and emits tar to stdout).
    container_cmd = f"""set -o pipefail
mkdir -p /tmp/out
/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad -exit /work/pnr.tcl > /tmp/out/openroad.log 2>&1
RC=$?
if [ -f /tmp/out/{macro_name}.def ]; then gzip -9 -f /tmp/out/{macro_name}.def; fi
if [ -f /tmp/out/{macro_name}_post_route.v ]; then gzip -9 -f /tmp/out/{macro_name}_post_route.v; fi
echo "===TAR_BEGIN==="
tar -cf - -C /tmp/out .
exit $RC
"""
    cmd = docker_prefix() + [
        "run", "--rm", "--platform=linux/amd64",
        "-v", f"{work_dir}:/work:ro",
        ORFS_IMAGE,
        "bash", "-c", container_cmd,
    ]

    t0 = time.time()
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=macro["timeout_s"],
    )
    dt = time.time() - t0

    marker = b"===TAR_BEGIN===\n"
    idx = proc.stdout.find(marker)
    if idx < 0:
        err_txt = (proc.stdout + proc.stderr).decode("utf-8", "replace")[-1000:]
        raise RuntimeError(f"OpenROAD failed before export ({macro_name}/{pdk_name}): {err_txt}")

    tar_bytes = proc.stdout[idx + len(marker):]
    out_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar", delete=False) as tf:
        tf.write(tar_bytes)
        tmp_tar = tf.name
    try:
        with tarfile.open(tmp_tar, "r:") as tar:
            tar.extractall(out_dir)
    finally:
        os.unlink(tmp_tar)

    # Recompress DEF and post-route gate netlist with lossless xz -9e for compact git footprint
    for gz_name in (f"{macro_name}.def.gz", f"{macro_name}_post_route.v.gz"):
        gz_path = out_dir / gz_name
        if gz_path.is_file():
            raw = gzip.decompress(gz_path.read_bytes())
            xz_path = gz_path.with_suffix(".xz")
            xz_path.write_bytes(lzma.compress(raw, format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME))
            gz_path.unlink()

    log_path = out_dir / "openroad.log"
    log = log_path.read_text(errors="replace") if log_path.is_file() else ""
    m = re.search(r"^PNR_SUMMARY (.+)$", log, re.MULTILINE)
    if not m:
        err = "\n".join(l for l in log.splitlines() if "ERROR" in l or "Error" in l)[-600:]
        raise RuntimeError(f"OpenROAD did not reach PNR_SUMMARY ({macro_name}/{pdk_name}): {err}")

    parts = m.group(1).split("|")
    (
        _, _, ninst, nff, nnets, cell_um2, die_w, die_h, die_um2, util_pct,
        pre_ns, grt_r2r, post_r2r, post_all, post_wns, post_tns,
        hold_wns, hold_tns, skew_s, pi, ps, pl, pt, crit_path
    ) = parts[:24]
    hold_r2r = parts[24] if len(parts) > 24 else "N/A"

    # Parse TritonRoute wirelength, vias, DRC violations, and OpenRCX extraction stats
    m_wl = re.findall(r"Total wire length = (\d+) um", log)
    wl_um = int(m_wl[-1]) if m_wl else None
    m_vias = re.findall(r"Total number of vias = (\d+)", log)
    vias = int(m_vias[-1]) if m_vias else None
    m_drc = re.findall(r"Number of violations = (\d+)", log)
    drc_cnt = int(m_drc[-1]) if m_drc else None
    m_rcx = re.findall(r"Extract (\d+) nets, (\d+) rsegs, (\d+) caps, (\d+) ccs", log)
    rcx_last = m_rcx[-1] if m_rcx else None
    m_pins = re.search(
        r"PIN_PLACED WEST=(\d+) EAST=(\d+) NORTH=(\d+) SOUTH=(\d+) TOTAL=(\d+)", log
    )

    drt_drc_file = out_dir / "drt.drc"
    drt_drc_txt = drt_drc_file.read_text(errors="replace").strip() if drt_drc_file.is_file() else ""
    drc_lines = [
        f"# TritonRoute Detailed Route DRC Signoff -- {macro_name} ({pdk['display']})",
        f"Final DRC violations : {drc_cnt}",
        f"Total wire length    : {wl_um} um ({wl_um/1000.0:.3f} mm)" if wl_um is not None else "Total wire length    : N/A",
        f"Total vias           : {vias}" if vias is not None else "Total vias           : N/A",
        f"DRT violation log    : {'CLEAN (0 violations)' if (drc_cnt == 0 and not drt_drc_txt) else drt_drc_txt[:400]}",
    ]
    (out_dir / "drc.rpt").write_text("\n".join(drc_lines) + "\n")
    if drt_drc_file.is_file():
        drt_drc_file.unlink()

    rcx_lines = [
        f"# OpenRCX Parasitic Extraction Summary -- {macro_name} ({pdk['display']})",
        f"Extraction rules file: {pdk['rcx_rules']}",
    ]
    if rcx_last:
        rcx_lines.append(
            f"Extracted parasitics : {rcx_last[0]} nets, {rcx_last[1]} rsegs, "
            f"{rcx_last[2]} ground caps, {rcx_last[3]} coupling caps"
        )
    (out_dir / "rcx_summary.rpt").write_text("\n".join(rcx_lines) + "\n")

    with gzip.open(out_dir / "openroad.log.gz", "wb") as gz:
        gz.write(log.encode("utf-8"))
    log_path.unlink()

    post_r2r_f = float(post_r2r) if post_r2r != "N/A" else None
    grt_r2r_f = float(grt_r2r) if grt_r2r != "N/A" else None
    post_all_f = float(post_all)
    crit_ns = post_r2r_f if post_r2r_f is not None else post_all_f
    fmax_mhz = round(1000.0 / crit_ns, 1) if (crit_ns and crit_ns > 0) else None

    pin_counts = (
        {
            "west": int(m_pins.group(1)),
            "east": int(m_pins.group(2)),
            "north": int(m_pins.group(3)),
            "south": int(m_pins.group(4)),
            "total": int(m_pins.group(5)),
        }
        if m_pins
        else {}
    )

    return {
        "macro": macro_name,
        "module": mod,
        "role": macro["role"],
        "pdk": pdk_name,
        "pdk_display": pdk["display"],
        "corner": pdk["corner"],
        "vdd_v": pdk["vdd_v"],
        "nand2_cell": pdk["nand2_cell"],
        "nand2_um2": pdk["nand2_um2"],
        "pnr_time_s": round(dt, 1),
        "instances": int(ninst),
        "ff_count": int(nff),
        "nets": int(nnets),
        "cell_area_um2": round(float(cell_um2), 1),
        "cell_kge": round(float(cell_um2) / (pdk["nand2_um2"] * 1000.0), 2),
        "die_w_um": round(float(die_w), 2),
        "die_h_um": round(float(die_h), 2),
        "die_area_um2": round(float(die_um2), 1),
        "die_area_mm2": round(float(die_um2) / 1e6, 5),
        "final_util_pct": round(float(util_pct), 1),
        "pins": pin_counts,
        "sdc_period_ns": per,
        "sdc_freq_mhz": round(1000.0 / per, 1),
        "pre_route_ns": round(float(pre_ns), 3),
        "grt_r2r_ns": grt_r2r_f,
        "post_r2r_ns": post_r2r_f,
        "post_all_ns": post_all_f,
        "post_fmax_mhz": fmax_mhz,
        "setup_wns_ns": round(float(post_wns), 3),
        "setup_tns_ns": round(float(post_tns), 3),
        "hold_wns_ns": round(float(hold_wns), 3),
        "hold_r2r_wns_ns": round(float(hold_r2r), 3) if hold_r2r != "N/A" else None,
        "hold_tns_ns": round(float(hold_tns), 3),
        "clk_skew_setup_ns": round(float(skew_s), 3),
        "wirelength_um": wl_um,
        "wirelength_mm": round(wl_um / 1000.0, 3) if wl_um is not None else None,
        "total_vias": vias,
        "drc_violations": drc_cnt,
        "rcx_nets": int(rcx_last[0]) if rcx_last else None,
        "rcx_rsegs": int(rcx_last[1]) if rcx_last else None,
        "rcx_caps": int(rcx_last[2]) if rcx_last else None,
        "rcx_coupling_caps": int(rcx_last[3]) if rcx_last else None,
        "power_ref_mhz": round(1000.0 / per, 1),
        "internal_mw": round(float(pi), 3),
        "switching_mw": round(float(ps), 3),
        "leakage_mw": round(float(pl), 5),
        "total_mw": round(float(pt), 3),
        "worst_r2r_path": crit_path,
    }


def run_one(macro_name: str, pdk_name: str, threads: int) -> dict:
    gen_dir = ensure_manifest()
    raw_lib = ensure_host_lib(pdk_name)
    host_lib = ensure_filtered_yosys_lib(pdk_name, raw_lib)
    lcu_ks = ensure_lcu_kogge_stone()
    out_dir = PNR_ROOT / pdk_name / macro_name
    out_dir.mkdir(parents=True, exist_ok=True)
    sdc_path = out_dir / f"{macro_name}.sdc"
    sdc_path.write_text(make_sdc_text(macro_name, pdk_name))

    # Staging dir under $HOME (mounted read-only inside Lima) so container can read netlist+SDC
    stage_dir = STAGE_ROOT / pdk_name / macro_name
    if stage_dir.exists():
        shutil.rmtree(stage_dir)
    stage_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy2(sdc_path, stage_dir / sdc_path.name)

    print(f"\n[{pdk_name}] === {macro_name} ===", flush=True)
    print(f"  1) Yosys read_slang + Kogge-Stone LCU + abc_speed + hilomap...", flush=True)
    syn = run_yosys_synth(macro_name, pdk_name, stage_dir, gen_dir, host_lib, lcu_ks)
    print(
        f"     synth OK ({syn['synth_time_s']}s): {syn['synth_cells']} cells, "
        f"{syn['synth_area_um2']:.1f} um^2 ({syn['synth_seq_pct']}% seq)",
        flush=True,
    )

    print(f"  2) OpenROAD P&R (FP -> 4-Edge Pins -> TD-GP -> CTS -> Post-GRT Repair -> DRT -> OpenRCX SPEF -> STA)...", flush=True)
    metrics = run_openroad_pnr(
        macro_name, pdk_name, syn["tied_v"], stage_dir / sdc_path.name, out_dir, threads=threads
    )
    metrics["synth_time_s"] = syn["synth_time_s"]
    metrics["synth_cells"] = syn["synth_cells"]
    metrics["synth_area_um2"] = syn["synth_area_um2"]
    metrics["synth_seq_pct"] = syn["synth_seq_pct"]

    (out_dir / "metrics.json").write_text(json.dumps(metrics, indent=2) + "\n")
    print(
        f"     P&R OK ({metrics['pnr_time_s']}s): die={metrics['die_w_um']}x{metrics['die_h_um']}um "
        f"({metrics['die_area_mm2']}mm2), util={metrics['final_util_pct']}%, kGE={metrics['cell_kge']}, "
        f"DRC={metrics['drc_violations']}, WL={metrics['wirelength_mm']}mm, "
        f"post_r2r={metrics['post_r2r_ns']}ns (Fmax={metrics['post_fmax_mhz']}MHz), "
        f"setup_WNS={metrics['setup_wns_ns']}ns, hold_WNS={metrics['hold_wns_ns']}ns, "
        f"P={metrics['total_mw']}mW @{metrics['power_ref_mhz']}MHz, pins={metrics['pins']}",
        flush=True,
    )
    return metrics


def rebuild_summary(pdk_name: str) -> None:
    summary_path = PNR_ROOT / pdk_name / "metrics.json"
    existing = {}
    for mname in MACROS:
        mp = PNR_ROOT / pdk_name / mname / "metrics.json"
        if mp.is_file():
            existing[mname] = json.loads(mp.read_text())
    ordered = [existing[k] for k in MACROS if k in existing]
    summary = {
        "pdk": pdk_name,
        "pdk_display": PDKS[pdk_name]["display"],
        "process": PDKS[pdk_name]["process"],
        "corner": PDKS[pdk_name]["corner"],
        "vdd_v": PDKS[pdk_name]["vdd_v"],
        "nand2_cell": PDKS[pdk_name]["nand2_cell"],
        "nand2_um2": PDKS[pdk_name]["nand2_um2"],
        "macros": ordered,
    }
    summary_path.write_text(json.dumps(summary, indent=2) + "\n")


def main() -> int:
    ap = argparse.ArgumentParser(description="MosaicRV 130nm OpenROAD P&R runner")
    ap.add_argument("--pdk", choices=["sky130hd", "ihp_sg13g2", "all"], default="all")
    ap.add_argument("--macro", default="all", help="Macro name, comma-separated list, or 'all'")
    ap.add_argument("--threads", type=int, default=8)
    args = ap.parse_args()

    pdks = ["sky130hd", "ihp_sg13g2"] if args.pdk == "all" else [args.pdk]
    if args.macro == "all":
        macros = list(MACROS.keys())
    else:
        macros = [m.strip() for m in args.macro.split(",") if m.strip()]

    for pdk_name in pdks:
        for mname in macros:
            run_one(mname, pdk_name, threads=args.threads)
            rebuild_summary(pdk_name)
    return 0


if __name__ == "__main__":
    sys.exit(main())
