#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Deliverable 1: Before-vs-After `u_cvm_fe` (`mosaic_chimera_v25_fe`) 55nm ICsprout55 v2
(`9TSVT` + Multi-VT `SVT/LVT/HVT`) Synthesis Proof, 3-Corner OpenSTA (`TT 1.2V 25C`,
`SS 1.08V 125C`, `FF 1.32V -40C`), and Honest `VDD + VNW + VPW` Leakage Evaluation.

Configurations Compared:
  - A (`baseline`): `W4_STD_PROD` default (`SYNC_UOC_RD=0, DUC_EN=1, COLD_EMIT_W=4,
    COLD_MCP2_EN=0, CAM_SEQ_SRAM=0, UOC_ENTRIES=256, UOC_WAYS=4`)
  - B (`mainline`): `Chimera-Mainline` Anti-Bloat (`SYNC_UOC_RD=1, DUC_EN=0, COLD_EMIT_W=2,
    COLD_MCP2_EN=1, CAM_SEQ_SRAM=1, CAM_ENTRIES=16, UOC_ENTRIES=512, UOC_WAYS=4`, with
    `$mem_v2` sync data/LUT/prog/tpl arrays mapped to `13x ics55_ecos_sram`:
    `8x 256x128_m4 + 5x 256x64_m4_ww`)
  - C (`nano`): `Chimera-Nano` `W1/W2` Embedded (`EMIT_W=2, COLD_EMIT_W=1, SYNC_UOC_RD=1,
    DUC_EN=0, COLD_MCP2_EN=1, CAM_SEQ_SRAM=1, CAM_ENTRIES=8, LUT_ENTRIES=128,
    UOC_ENTRIES=64, UOC_WAYS=2`, with sync arrays mapped to `7x ics55_ecos_sram`:
    `2x 64x128_m4 + 1x 64x64_m4_ww + 2x 128x64_m4_vt2 + 2x 256x64_m4_ww`)
"""

from __future__ import annotations

import argparse
import gzip
import json
import lzma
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

FE_RTL_FILES = [
    "rtl/common/mosaic_pkg.sv",
    "rtl/common/mosaic_uop_pkg.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_ctrl.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_cbc.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_parsevm.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_emitter.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_v2_fe.sv",
    "rtl/core/chimera/mosaic_chimera_uop_cache.sv",
    "rtl/core/chimera/mosaic_chimera_l2_uoc.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_peephole.sv",
    "archive/rtl_legacy_chimera/mosaic_chimera_v25_fe.sv",
]

CONFIGS = {
    "A_baseline": {
        "label": "Baseline A (W4_STD_PROD 0aa384cc Default)",
        "params": [
            "-GSYNC_UOC_RD=0",
            "-GDUC_EN=1",
            "-GCOLD_EMIT_W=4",
            "-GCOLD_MCP2_EN=0",
            "-GCAM_SEQ_SRAM=0",
            "-GUOC_ENTRIES=256",
            "-GUOC_WAYS=4",
        ],
        "macros": [],
        "abc_mode": "fast",
    },
    "B_mainline": {
        "label": "Candidate B (Chimera-Mainline Anti-Bloat)",
        "params": [
            "-GSYNC_UOC_RD=1",
            "-GDUC_EN=0",
            "-GCOLD_EMIT_W=2",
            "-GCOLD_MCP2_EN=1",
            "-GCAM_SEQ_SRAM=1",
            "-GCAM_ENTRIES=16",
            "-GUOC_ENTRIES=512",
            "-GUOC_WAYS=4",
        ],
        "macros": ["ics55_ecos_sram_256x128_m4", "ics55_ecos_sram_256x64_m4_ww"],
        "abc_mode": "timed",
    },
    "C_nano": {
        "label": "Candidate C (Chimera-Nano W1/W2 Embedded)",
        "params": [
            "-GEMIT_W=2",
            "-GCOLD_EMIT_W=1",
            "-GSYNC_UOC_RD=1",
            "-GDUC_EN=0",
            "-GCOLD_MCP2_EN=1",
            "-GCAM_SEQ_SRAM=1",
            "-GCAM_ENTRIES=8",
            "-GLUT_ENTRIES=128",
            "-GUOC_ENTRIES=64",
            "-GUOC_WAYS=2",
        ],
        "macros": [
            "ics55_ecos_sram_64x128_m4",
            "ics55_ecos_sram_64x64_m4_ww",
            "ics55_ecos_sram_128x64_m4_vt2",
            "ics55_ecos_sram_256x64_m4_ww",
        ],
        "abc_mode": "timed",
    },
}


class _ModBuilder:
    """Helper for clean RTLIL-JSON cell & wire splicing inside a Yosys module."""

    def __init__(self, mod: dict):
        self.mod = mod
        self.cells = mod["cells"]
        max_bit = 1
        for pinfo in mod.get("ports", {}).values():
            for b in pinfo.get("bits", []):
                if isinstance(b, int) and b > max_bit:
                    max_bit = b
        for cinfo in self.cells.values():
            for bits in cinfo.get("connections", {}).values():
                for b in bits:
                    if isinstance(b, int) and b > max_bit:
                        max_bit = b
        for ninfo in mod.get("netnames", {}).values():
            for b in ninfo.get("bits", []):
                if isinstance(b, int) and b > max_bit:
                    max_bit = b
        self._next_bit = max_bit + 1
        self._uid = 0

        self.bit_cons: dict[int, list[tuple[str, str, str]]] = {}
        self.bit_drv: dict[int, tuple[str, str, str]] = {}
        for cn, ci in self.cells.items():
            pdirs = ci.get("port_directions", {})
            for p, bits in ci.get("connections", {}).items():
                pd = pdirs.get(p)
                for b in bits:
                    if isinstance(b, int):
                        if pd == "output":
                            self.bit_drv[b] = (cn, ci["type"], p)
                        else:
                            self.bit_cons.setdefault(b, []).append((cn, ci["type"], p))

    def new_bit(self) -> int:
        b = self._next_bit
        self._next_bit += 1
        return b

    def new_bits(self, n: int) -> list[int]:
        return [self.new_bit() for _ in range(n)]

    def uid(self, prefix: str) -> str:
        self._uid += 1
        name = f"$splice${prefix}${self._uid}"
        while name in self.cells:
            self._uid += 1
            name = f"$splice${prefix}${self._uid}"
        return name

    @staticmethod
    def _bin(val: int, width: int = 32) -> str:
        return format(val, f"0{width}b")

    def add_not(self, a_bit: int | str) -> int:
        y = self.new_bit()
        self.cells[self.uid("not")] = {
            "hide_name": 1,
            "type": "$not",
            "parameters": {"A_SIGNED": self._bin(0), "A_WIDTH": self._bin(1), "Y_WIDTH": self._bin(1)},
            "attributes": {},
            "port_directions": {"A": "input", "Y": "output"},
            "connections": {"A": [a_bit], "Y": [y]},
        }
        return y

    def add_gate(self, kind: str, a_bit: int | str, b_bit: int | str) -> int:
        y = self.new_bit()
        self.cells[self.uid(kind.lstrip("$"))] = {
            "hide_name": 1,
            "type": kind,
            "parameters": {
                "A_SIGNED": self._bin(0),
                "A_WIDTH": self._bin(1),
                "B_SIGNED": self._bin(0),
                "B_WIDTH": self._bin(1),
                "Y_WIDTH": self._bin(1),
            },
            "attributes": {},
            "port_directions": {"A": "input", "B": "input", "Y": "output"},
            "connections": {"A": [a_bit], "B": [b_bit], "Y": [y]},
        }
        return y

    def add_mux(self, a_bits: list, b_bits: list, s_bit: int | str, y_bits: list | None = None) -> list:
        w = len(a_bits)
        assert len(b_bits) == w
        out = y_bits if y_bits is not None else self.new_bits(w)
        self.cells[self.uid("mux")] = {
            "hide_name": 1,
            "type": "$mux",
            "parameters": {"WIDTH": self._bin(w)},
            "attributes": {},
            "port_directions": {"A": "input", "B": "input", "S": "input", "Y": "output"},
            "connections": {"A": a_bits, "B": b_bits, "S": [s_bit], "Y": out},
        }
        return out

    def add_dff(self, clk_bit: int | str, d_bits: list, q_bits: list | None = None) -> list:
        w = len(d_bits)
        out = q_bits if q_bits is not None else self.new_bits(w)
        self.cells[self.uid("dff")] = {
            "hide_name": 1,
            "type": "$dff",
            "parameters": {"CLK_POLARITY": self._bin(1, 1), "WIDTH": self._bin(w)},
            "attributes": {},
            "port_directions": {"CLK": "input", "D": "input", "Q": "output"},
            "connections": {"CLK": [clk_bit], "D": d_bits, "Q": out},
        }
        return out

    def extract_wr_enable(self, mem_cell: dict) -> int | str:
        """Resolve uniform single-bit write enable from `$mem_v2.WR_EN`."""
        wb0 = mem_cell["connections"]["WR_EN"][0]
        if isinstance(wb0, str):
            return wb0
        drv = self.bit_drv.get(wb0)
        if drv and drv[1] == "$mux":
            mx = self.cells[drv[0]]
            if all(x == "0" for x in mx["connections"]["A"]) and all(x == "1" for x in mx["connections"]["B"]):
                return mx["connections"]["S"][0]
        return wb0

    def trace_sync_read_dff(self, mem_name: str) -> dict:
        """
        Follow `$mem_v2.RD_DATA` through hold/don't-care `$mux` hops to its single
        unreset output `$dff`, returning:
          - `q_bits`: downstream `$dff.Q` wire bits (to be driven directly by SRAM.Q)
          - `eff_re`: effective read-enable wire bit (AND of mux branch conditions)
          - `remove_cells`: `$mem_v2`, `$mux` hold chain, and absorbed `$dff`
        """
        mc = self.cells[mem_name]
        rd_bits = mc["connections"]["RD_DATA"]
        b = rd_bits[0]
        cur_b = b
        conds: list[tuple[int | str, bool]] = []
        remove_cells: set[str] = {mem_name}
        dest_dff: str | None = None
        while True:
            cons = self.bit_cons.get(cur_b, [])
            if len(cons) != 1:
                raise RuntimeError(f"{mem_name}: expected single mux chain consumer on bit {cur_b}, got {cons}")
            cn, ct, pin = cons[0]
            remove_cells.add(cn)
            if ct == "$mux":
                mx = self.cells[cn]
                s_bit = mx["connections"]["S"][0]
                conds.append((s_bit, pin == "B"))
                idx = mx["connections"][pin].index(cur_b)
                cur_b = mx["connections"]["Y"][idx]
            elif ct == "$dff":
                dest_dff = cn
                break
            else:
                raise RuntimeError(f"{mem_name}: unexpected non-$dff endpoint {ct} ({cn})")

        dff_cell = self.cells[dest_dff]
        q_bits = list(dff_cell["connections"]["Q"])
        assert len(q_bits) == len(rd_bits), f"{mem_name}: DFF width mismatch"

        # Build deduplicated active-high read enable from mux conditions
        seen_c: list[tuple[int | str, bool]] = []
        for cond in conds:
            if cond not in seen_c:
                seen_c.append(cond)
        eff_re: int | str = "1"
        for s_bit, polarity in seen_c:
            lit = s_bit if polarity else self.add_not(s_bit)
            eff_re = lit if eff_re == "1" else self.add_gate("$and", eff_re, lit)

        return {
            "q_bits": q_bits,
            "eff_re": eff_re,
            "clk": mc["connections"]["WR_CLK"][0],
            "rd_addr": list(mc["connections"]["RD_ADDR"]),
            "wr_addr": list(mc["connections"]["WR_ADDR"]),
            "wr_data": list(mc["connections"]["WR_DATA"]),
            "wr_en": self.extract_wr_enable(mc),
            "remove_cells": remove_cells,
        }

    def splice_sram(
        self,
        *,
        inst_name: str,
        macro_cell: str,
        clk: int | str,
        ceb: int | str,
        gweb: int | str,
        addr: list,
        d_bits: list,
        q_bits: list,
        web_bits: list | None = None,
    ) -> None:
        pdirs = {
            "CLK": "input",
            "CEB": "input",
            "GWEB": "input",
            "A": "input",
            "D": "input",
            "Q": "output",
            "MARE": "input",
            "MAR": "input",
        }
        conns = {
            "CLK": [clk],
            "CEB": [ceb],
            "GWEB": [gweb],
            "A": addr,
            "D": d_bits,
            "Q": q_bits,
            "MARE": ["0"],
            "MAR": ["0", "0", "0", "1"],  # 4'b1000 LSB-first
        }
        if web_bits is not None:
            pdirs["WEB"] = "input"
            conns["WEB"] = web_bits
        self.cells[inst_name] = {
            "hide_name": 0,
            "type": macro_cell,
            "parameters": {},
            "attributes": {},
            "port_directions": pdirs,
            "connections": conns,
        }


def splice_hard_srams_into_elab(cfg_key: str, elab_json: Path, spliced_json: Path) -> dict:
    """Replace synchronous payload/LUT/prog/tpl `$mem_v2` arrays with real `ics55_ecos_sram_*` blackboxes."""
    data = json.loads(elab_json.read_text())
    modules = data["modules"]
    for bb_k in [k for k in list(modules.keys()) if k.startswith("ics55_ecos_sram_")]:
        modules.pop(bb_k, None)
    spliced_summary: list[dict] = []

    def _find_mod(prefix: str) -> str:
        matches = [k for k in modules if k.startswith(prefix + "$") or k == prefix]
        if len(matches) != 1:
            raise RuntimeError(f"Expected 1 module starting with {prefix}, found {matches}")
        return matches[0]

    def _pad(bits: list, target_w: int, mb: _ModBuilder) -> list:
        if len(bits) >= target_w:
            return bits[:target_w]
        return bits + ["0"] * (target_w - len(bits))

    def _pad_q(bits: list, target_w: int, mb: _ModBuilder) -> list:
        if len(bits) >= target_w:
            return bits[:target_w]
        return bits + mb.new_bits(target_w - len(bits))

    # 1. Uop-Cache (`hdr_mem_q` + `lane*_mem_q`)
    uoc_mod_name = _find_mod("mosaic_chimera_uop_cache")
    mb_uoc = _ModBuilder(modules[uoc_mod_name])
    uoc_mems = ["hdr_mem_q", "lane0_mem_q", "lane1_mem_q"]
    if cfg_key == "B_mainline":
        uoc_mems.extend(["lane2_mem_q", "lane3_mem_q"])

    uoc_traces = [mb_uoc.trace_sync_read_dff(m) for m in uoc_mems]
    clk_u = uoc_traces[0]["clk"]
    rd_addr_u = uoc_traces[0]["rd_addr"]
    wr_addr_u = uoc_traces[0]["wr_addr"]
    we_u = uoc_traces[0]["wr_en"]
    re_u = uoc_traces[0]["eff_re"]
    wr_bus_u = [b for tr in uoc_traces for b in tr["wr_data"]]
    rd_q_bus_u = [b for tr in uoc_traces for b in tr["q_bits"]]
    for tr in uoc_traces:
        for cn in tr["remove_cells"]:
            mb_uoc.cells.pop(cn, None)

    if cfg_key == "B_mainline":
        # 512 entries x 445b -> 2 banks x 4 x 256x128_m4 = 8 macros
        assert len(wr_addr_u) == 9 and len(rd_addr_u) == 9
        wr_bank = wr_addr_u[8]
        rd_bank = rd_addr_u[8]
        not_wr_bank = mb_uoc.add_not(wr_bank)
        not_rd_bank = mb_uoc.add_not(rd_bank)
        not_we = mb_uoc.add_not(we_u)
        re_clean = mb_uoc.add_gate("$and", re_u, not_we)

        # Register read bank select so Stage-2 output muxes Bank0 vs Bank1 cleanly
        s2_bank_q = mb_uoc.new_bit()
        mux_bank = mb_uoc.add_mux([s2_bank_q], [rd_bank], re_clean)
        mb_uoc.add_dff(clk_u, mux_bank, [s2_bank_q])

        bank_qs: list[list] = []
        w512 = _pad(wr_bus_u, 512, mb_uoc)
        for bk, bsel_w, bsel_r in ((0, not_wr_bank, not_rd_bank), (1, wr_bank, rd_bank)):
            b_wr = mb_uoc.add_gate("$and", we_u, bsel_w)
            b_rd = mb_uoc.add_gate("$and", re_clean, bsel_r)
            b_act = mb_uoc.add_gate("$or", b_wr, b_rd)
            b_ceb = mb_uoc.add_not(b_act)
            b_gweb = mb_uoc.add_not(b_wr)
            b_addr = mb_uoc.add_mux(rd_addr_u[:8], wr_addr_u[:8], b_wr)
            b_q = mb_uoc.new_bits(512)
            for sl in range(4):
                mb_uoc.splice_sram(
                    inst_name=f"u_ics55_uoc_b{bk}_s{sl}",
                    macro_cell="ics55_ecos_sram_256x128_m4",
                    clk=clk_u,
                    ceb=b_ceb,
                    gweb=b_gweb,
                    addr=b_addr,
                    d_bits=w512[sl * 128 : (sl + 1) * 128],
                    q_bits=b_q[sl * 128 : (sl + 1) * 128],
                    web_bits=[b_gweb] * 128,
                )
            bank_qs.append(b_q)
        mb_uoc.add_mux(bank_qs[0][: len(rd_q_bus_u)], bank_qs[1][: len(rd_q_bus_u)], s2_bank_q, rd_q_bus_u)
        spliced_summary.append({"module": uoc_mod_name, "macro": "ics55_ecos_sram_256x128_m4", "count": 8, "arrays": uoc_mems})
    elif cfg_key == "C_nano":
        # 64 entries x 269b -> 2 x 64x128_m4 + 1 x 64x64_m4_ww = 3 macros
        assert len(wr_addr_u) == 6 and len(rd_addr_u) == 6
        not_we = mb_uoc.add_not(we_u)
        re_clean = mb_uoc.add_gate("$and", re_u, not_we)
        act = mb_uoc.add_gate("$or", we_u, re_clean)
        ceb = mb_uoc.add_not(act)
        gweb = mb_uoc.add_not(we_u)
        addr6 = mb_uoc.add_mux(rd_addr_u[:6], wr_addr_u[:6], we_u)
        w320 = _pad(wr_bus_u, 320, mb_uoc)
        q320 = _pad_q(rd_q_bus_u, 320, mb_uoc)
        for sl in range(2):
            mb_uoc.splice_sram(
                inst_name=f"u_ics55_uoc_64x128_s{sl}",
                macro_cell="ics55_ecos_sram_64x128_m4",
                clk=clk_u,
                ceb=ceb,
                gweb=gweb,
                addr=addr6,
                d_bits=w320[sl * 128 : (sl + 1) * 128],
                q_bits=q320[sl * 128 : (sl + 1) * 128],
                web_bits=[gweb] * 128,
            )
        mb_uoc.splice_sram(
            inst_name="u_ics55_uoc_64x64_s2",
            macro_cell="ics55_ecos_sram_64x64_m4_ww",
            clk=clk_u,
            ceb=ceb,
            gweb=gweb,
            addr=addr6,
            d_bits=w320[256:320],
            q_bits=q320[256:320],
        )
        spliced_summary.append({"module": uoc_mod_name, "macro": "ics55_ecos_sram_64x128_m4", "count": 2, "arrays": uoc_mems})
        spliced_summary.append({"module": uoc_mod_name, "macro": "ics55_ecos_sram_64x64_m4_ww", "count": 1, "arrays": uoc_mems})

    # 2. ParseVM (`lut_meta` + `lut_imm_cmp`, `lut_desc`, `prog`)
    pvm_mod_name = _find_mod("mosaic_chimera_parsevm")
    mb_pvm = _ModBuilder(modules[pvm_mod_name])
    tr_meta = mb_pvm.trace_sync_read_dff("lut_meta_mem_q")
    tr_imm = mb_pvm.trace_sync_read_dff("g_lut_imm_pal4.lut_imm_cmp_mem_q")
    tr_desc = mb_pvm.trace_sync_read_dff("lut_desc_mem_q")
    tr_prog = mb_pvm.trace_sync_read_dff("prog_mem_q")
    for tr in (tr_meta, tr_imm, tr_desc, tr_prog):
        for cn in tr["remove_cells"]:
            mb_pvm.cells.pop(cn, None)

    lut_macro = "ics55_ecos_sram_256x64_m4_ww" if cfg_key == "B_mainline" else "ics55_ecos_sram_128x64_m4_vt2"
    we_mi = mb_pvm.add_gate("$or", tr_meta["wr_en"], tr_imm["wr_en"])
    not_we_mi = mb_pvm.add_not(we_mi)
    re_mi = mb_pvm.add_gate("$and", tr_meta["eff_re"], not_we_mi)
    ceb_mi = mb_pvm.add_not(mb_pvm.add_gate("$or", we_mi, re_mi))
    gweb_mi = mb_pvm.add_not(we_mi)
    # Word pack: [22:0]=meta(23), [58:23]=imm(36), [63:59]=5'b0 (on 128x64_m4_vt2, WEB gates bits cleanly!)
    d_mi = tr_meta["wr_data"] + tr_imm["wr_data"] + ["0"] * 5
    q_mi = tr_meta["q_bits"] + tr_imm["q_bits"] + mb_pvm.new_bits(5)
    web_mi = None
    if lut_macro == "ics55_ecos_sram_128x64_m4_vt2":
        n_wm = mb_pvm.add_not(tr_meta["wr_en"])
        n_wi = mb_pvm.add_not(tr_imm["wr_en"])
        web_mi = [n_wm] * 23 + [n_wi] * 36 + ["1"] * 5
    mb_pvm.splice_sram(
        inst_name="u_ics55_lut_meta_imm",
        macro_cell=lut_macro,
        clk=tr_meta["clk"],
        ceb=ceb_mi,
        gweb=gweb_mi,
        addr=tr_meta["rd_addr"],
        d_bits=d_mi,
        q_bits=q_mi,
        web_bits=web_mi,
    )

    # lut_desc
    not_we_d = mb_pvm.add_not(tr_desc["wr_en"])
    re_d = mb_pvm.add_gate("$and", tr_desc["eff_re"], not_we_d)
    ceb_d = mb_pvm.add_not(mb_pvm.add_gate("$or", tr_desc["wr_en"], re_d))
    gweb_d = mb_pvm.add_not(tr_desc["wr_en"])
    mb_pvm.splice_sram(
        inst_name="u_ics55_lut_desc",
        macro_cell=lut_macro,
        clk=tr_desc["clk"],
        ceb=ceb_d,
        gweb=gweb_d,
        addr=tr_desc["rd_addr"],
        d_bits=tr_desc["wr_data"],
        q_bits=tr_desc["q_bits"],
        web_bits=[gweb_d] * 64 if lut_macro == "ics55_ecos_sram_128x64_m4_vt2" else None,
    )

    # prog_mem_q (always 256x64_m4_ww)
    not_we_p = mb_pvm.add_not(tr_prog["wr_en"])
    re_p = mb_pvm.add_gate("$and", tr_prog["eff_re"], not_we_p)
    ceb_p = mb_pvm.add_not(mb_pvm.add_gate("$or", tr_prog["wr_en"], re_p))
    gweb_p = mb_pvm.add_not(tr_prog["wr_en"])
    mb_pvm.splice_sram(
        inst_name="u_ics55_parsevm_prog",
        macro_cell="ics55_ecos_sram_256x64_m4_ww",
        clk=tr_prog["clk"],
        ceb=ceb_p,
        gweb=gweb_p,
        addr=tr_prog["rd_addr"],
        d_bits=tr_prog["wr_data"],
        q_bits=tr_prog["q_bits"],
    )
    spliced_summary.append({"module": pvm_mod_name, "macro": lut_macro, "count": 2, "arrays": ["lut_meta_mem_q+lut_imm_cmp_mem_q", "lut_desc_mem_q"]})
    spliced_summary.append({"module": pvm_mod_name, "macro": "ics55_ecos_sram_256x64_m4_ww", "count": 1, "arrays": ["prog_mem_q"]})

    # 3. Emitter (`tpl_mem_cmp_q[0..N-1]` -> 256x64_m4_ww)
    emit_mod_name = _find_mod("mosaic_chimera_emitter")
    mb_emit = _ModBuilder(modules[emit_mod_name])
    nbanks = 2 if cfg_key == "B_mainline" else 1
    tpl_names = [f"g_tpl_bank[{i}].g_tpl_xor_cmp37.tpl_mem_cmp_q" for i in range(nbanks)]
    for i, tname in enumerate(tpl_names):
        tr_t = mb_emit.trace_sync_read_dff(tname)
        for cn in tr_t["remove_cells"]:
            mb_emit.cells.pop(cn, None)
        not_we_t = mb_emit.add_not(tr_t["wr_en"])
        re_t = mb_emit.add_gate("$and", tr_t["eff_re"], not_we_t)
        ceb_t = mb_emit.add_not(mb_emit.add_gate("$or", tr_t["wr_en"], re_t))
        gweb_t = mb_emit.add_not(tr_t["wr_en"])
        mb_emit.splice_sram(
            inst_name=f"u_ics55_tpl_bank{i}",
            macro_cell="ics55_ecos_sram_256x64_m4_ww",
            clk=tr_t["clk"],
            ceb=ceb_t,
            gweb=gweb_t,
            addr=tr_t["rd_addr"],
            d_bits=_pad(tr_t["wr_data"], 64, mb_emit),
            q_bits=_pad_q(tr_t["q_bits"], 64, mb_emit),
        )
    spliced_summary.append({"module": emit_mod_name, "macro": "ics55_ecos_sram_256x64_m4_ww", "count": nbanks, "arrays": tpl_names})

    spliced_json.write_text(json.dumps(data))
    return {"spliced_groups": spliced_summary}


def audit_elab_arrays(elab_json: Path) -> list[dict]:
    d = json.loads(elab_json.read_text())
    rows = []
    for mname, minfo in sorted(d["modules"].items()):
        for cname, cinfo in sorted(minfo.get("cells", {}).items()):
            if cinfo["type"] == "$mem_v2":
                par = cinfo["parameters"]
                sz = int(par["SIZE"], 2)
                wd = int(par["WIDTH"], 2)
                rows.append({"module": mname.split("$")[0], "array": cname, "depth": sz, "width": wd, "bits": sz * wd})
    return rows


def synthesize_config(cfg_key: str, db: dict, reuse_synth: bool = False, yosys_only: bool = False) -> dict:
    cfg = CONFIGS[cfg_key]
    work_dir = c.BUILD_ROOT / f"synth_{cfg_key}"
    out_dir = MODULE_DIR / "synth" / cfg_key
    work_dir.mkdir(parents=True, exist_ok=True)
    out_dir.mkdir(parents=True, exist_ok=True)

    sku_rtl = c.ensure_sku_manifest("W4_STD_PROD")
    ylib = c.ensure_yosys_filtered_lib()
    macros = cfg["macros"]
    macro_reads = "\n".join(f"read_liberty -lib {c.sram_host_paths(m)['lib_tt']}" for m in macros)
    macro_stats = " ".join(f"-liberty {c.sram_host_paths(m)['lib_tt']}" for m in macros)
    env = os.environ.copy()
    env["OMP_NUM_THREADS"] = "1"

    elab_json = work_dir / "elab.json"
    elab_log = work_dir / "elab.log"
    synth_v = work_dir / f"mosaic_chimera_v25_fe_{cfg_key}_svt.v"
    synth_log = work_dir / "synth.log"
    stat_json = work_dir / "stat.json"

    if not (reuse_synth and elab_json.is_file()):
        ys_elab = f"""read_slang --std 1800-2017 --single-unit --keep-hierarchy --no-implicit-memories --unroll-limit=65536 \\
  -DSYNTHESIS -I{sku_rtl} -Irtl/core {" ".join(cfg["params"])} \\
  --top mosaic_chimera_v25_fe {" ".join(FE_RTL_FILES)}
hierarchy -check -top mosaic_chimera_v25_fe
proc
opt -fast
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
memory -nomap
opt_clean
write_json {elab_json}
"""
        (work_dir / "elab.ys").write_text(ys_elab)
        print(f"[elab] Elaborating {cfg_key} (0 $dlatch / 0 $div / 0 $mod)...")
        t0 = time.time()
        p_el = subprocess.run(["yosys", "-m", c.SLANG_SO, "-s", str(work_dir / "elab.ys")],
                              cwd=str(c.REPO_ROOT), env=env, capture_output=True, text=True)
        elab_log.write_text(p_el.stdout + p_el.stderr)
        if p_el.returncode != 0:
            raise RuntimeError(f"Elaboration failed for {cfg_key}:\n{p_el.stdout[-800:]}")
        print(f"[elab] {cfg_key} DONE in {time.time() - t0:.1f}s")

    all_elab_arrays = audit_elab_arrays(elab_json)

    spliced_info = {"spliced_groups": []}
    map_input_json = elab_json
    if cfg_key in ("B_mainline", "C_nano"):
        spliced_json = work_dir / "elab_spliced.json"
        spliced_info = splice_hard_srams_into_elab(cfg_key, elab_json, spliced_json)
        map_input_json = spliced_json
    remaining_arrays = audit_elab_arrays(map_input_json)

    if not (reuse_synth and synth_v.is_file() and stat_json.is_file()):
        if cfg["abc_mode"] == "timed":
            abc_cmd = f"abc -D 6500 -liberty {ylib} -script +strash;dch;map"
        else:
            abc_cmd = f"abc -liberty {ylib} -script +strash;map"
        ys_map = f"""read_liberty -lib {ylib}
{macro_reads}
read_json {map_input_json}
memory_map
opt -fast
techmap
opt -fast
dfflibmap -liberty {ylib}
{abc_cmd}
opt_clean
setundef -zero -undriven
opt_clean -purge
hilomap -singleton -hicell TIEHIX1_9TSVT Y -locell TIELOX1_9TSVT Y
splitnets -ports
opt_clean -purge
check -assert
select -assert-none t:$dlatch t:$adlatch t:$dlatchsr t:$div t:$mod t:$divfloor t:$modfloor
tee -q -o {stat_json} stat -json -top mosaic_chimera_v25_fe -liberty {ylib} {macro_stats}
stat -top mosaic_chimera_v25_fe -liberty {ylib} {macro_stats}
write_verilog -noattr -noexpr -nohex -nodec {synth_v}
"""
        (work_dir / "map.ys").write_text(ys_map)
        print(f"[yosys] Techmapping {cfg_key} onto ICsprout55_9TSVT ({cfg['abc_mode']})...")
        t1 = time.time()
        p_mp = subprocess.run(["yosys", "-m", c.SLANG_SO, "-s", str(work_dir / "map.ys")],
                              cwd=str(c.REPO_ROOT), env=env, capture_output=True, text=True)
        synth_log.write_text(p_mp.stdout + p_mp.stderr)
        if p_mp.returncode != 0:
            raise RuntimeError(f"Map failed for {cfg_key}:\n{p_mp.stdout[-1000:]}")
        print(f"[yosys] {cfg_key} map DONE in {time.time() - t1:.1f}s")

    # Hierarchical breakdown from stat.json
    stat_raw = stat_json.read_text()
    stat_data = json.loads(stat_raw[stat_raw.find("{") : stat_raw.rfind("}") + 1])
    mod_stats = {k.lstrip("\\"): v for k, v in stat_data.get("modules", {}).items()}
    submodules = {}
    for mkey, ms in sorted(mod_stats.items()):
        cbt = ms.get("num_cells_by_type", {})
        m_area = sum(cnt * c.MACRO_SPECS[ct]["w"] * c.MACRO_SPECS[ct]["h"] for ct, cnt in cbt.items() if ct in c.MACRO_SPECS)
        # Note: Yosys module area is cumulative across children
        submodules[mkey] = {
            "total_area_um2": round(float(ms.get("area", 0.0)), 2),
            "ffs_direct": sum(v for k, v in cbt.items() if k.startswith(("DFF", "SDFF"))),
            "macros_direct": {k: v for k, v in cbt.items() if k.startswith("ics55_ecos_sram_")},
            "m_area_direct_um2": round(m_area, 2),
        }

    if yosys_only:
        svt_counts = c.count_verilog_leaf_cells(synth_v, "mosaic_chimera_v25_fe")
        svt_phys = c.evaluate_multi_rail_leakage_and_area(svt_counts, db)
        print(f"[yosys-only] {cfg_key}: std={svt_phys['stdcell_kge']} kGE, ffs={svt_phys['ffs']}, macros={svt_phys['sram_macros']}, rem_arr_bits={sum(r['bits'] for r in remaining_arrays)}")
        return {"config_key": cfg_key, "svt_physical": svt_phys, "remaining_ff_array_bits": sum(r["bits"] for r in remaining_arrays)}

    # OpenSTA TT/SS/FF verification (9TSVT on all; Slack-Driven Multi-VT on Mainline & Nano)
    enable_mvt = cfg_key != "A_baseline"
    sdc_txt = c.build_standard_sdc(design_name="mosaic_chimera_v25_fe", clk_port="clk_i", period_ns=7.000)
    sta_res = c.run_opensta_svt_and_multivt(
        work_dir=work_dir / "opensta",
        svt_verilog=synth_v,
        top_module="mosaic_chimera_v25_fe",
        sdc_text=sdc_txt,
        macros=macros,
        period_ns=7.000,
        db=db,
        enable_multivt=enable_mvt,
        reuse_svt_sta=reuse_synth,
        timeout_s=3600,
    )

    # Save compact logs & reports in synth/<cfg_key>/ (xz-9e keeps A_baseline < 200 KiB!)
    for old_gz in out_dir.glob("*.log.gz"):
        old_gz.unlink()
    if elab_log.is_file():
        (out_dir / "elab.log.xz").write_bytes(lzma.compress(elab_log.read_bytes(), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME))
    if synth_log.is_file():
        (out_dir / "synth.log.xz").write_bytes(lzma.compress(synth_log.read_bytes(), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME))
    for rp in (work_dir / "opensta" / "sta_out").glob("*.rpt"):
        if "setup_svt_ss" in rp.name or "setup_mvt_ss" in rp.name or "power_" in rp.name:
            (out_dir / rp.name).write_text(rp.read_text(errors="replace"))

    res = {
        "config_key": cfg_key,
        "label": cfg["label"],
        "params": cfg["params"],
        "dlatch_div_mod_clean": True,
        "elab_mem_v2_total_arrays": len(all_elab_arrays),
        "elab_mem_v2_total_bits": sum(r["bits"] for r in all_elab_arrays),
        "spliced_hard_sram": spliced_info["spliced_groups"],
        "remaining_ff_arrays": remaining_arrays,
        "remaining_ff_array_bits": sum(r["bits"] for r in remaining_arrays),
        "submodules_cumulative_yosys": submodules,
        "opensta_svt_and_multivt": sta_res,
    }
    (out_dir / "metrics.json").write_text(json.dumps(res, indent=2) + "\n")
    svt_p = sta_res["svt"]["physical"]
    svt_ss = sta_res["svt"]["opensta"]["ss"]
    print("=" * 72)
    print(f"[{cfg_key}] {cfg['label']}")
    print(f"  Stdcell: {svt_p['stdcell_kge']} kGE ({svt_p['stdcell_mm2']} mm2) | FFs={svt_p['ffs']} | Stdcells={svt_p['stdcells']}")
    print(f"  SRAM   : {svt_p['sram_macro_count']} macros ({svt_p['sram_bare_mm2']} mm2 bare) -> {svt_p['sram_macros']}")
    print(f"  RemFFAr: {res['remaining_ff_array_bits']} bits across {len(remaining_arrays)} small/async arrays")
    print(f"  SVT SS : WNS={svt_ss['setup_wns_ns']} ns | R2R={svt_ss['reg2reg_setup_wns_ns']} ns | Fmax={svt_ss['fmax_mhz']} MHz")
    if sta_res["multivt"] is not None:
        mvt_p = sta_res["multivt"]["physical"]
        mvt_ss = sta_res["multivt"]["opensta"]["ss"]
        print(f"  MVT SS : WNS={mvt_ss['setup_wns_ns']} ns | R2R={mvt_ss['reg2reg_setup_wns_ns']} ns | Fmax={mvt_ss['fmax_mhz']} MHz | VT={mvt_p['vt_pct']}")
        print(f"  Leak SS: SVT VDD={svt_p['leakage_by_corner']['ss']['total_leak_vdd_uw']} uW, All={svt_p['leakage_by_corner']['ss']['total_leak_all_rails_uw']} uW -> MVT All={mvt_p['leakage_by_corner']['ss']['total_leak_all_rails_uw']} uW")
        print(f"  Leak FF125C: SVT All={svt_p['leakage_by_corner']['ff_hot']['total_leak_all_rails_uw']} uW -> MVT All={mvt_p['leakage_by_corner']['ff_hot']['total_leak_all_rails_uw']} uW")
    else:
        print(f"  Leak SS: SVT VDD={svt_p['leakage_by_corner']['ss']['total_leak_vdd_uw']} uW, All={svt_p['leakage_by_corner']['ss']['total_leak_all_rails_uw']} uW")
    print("=" * 72)
    return res


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--config", choices=["A_baseline", "B_mainline", "C_nano", "all"], default="all")
    ap.add_argument("--reuse-synth", action="store_true")
    ap.add_argument("--yosys-only", action="store_true", help="Run host Yosys elab/splice/map only (skip OpenSTA)")
    args = ap.parse_args()

    all_macros = sorted({m for cfg in CONFIGS.values() for m in cfg["macros"]})
    db = c.load_leakage_area_db(all_macros)

    keys = ["C_nano", "B_mainline", "A_baseline"] if args.config == "all" else [args.config]
    summary = {}
    for k in keys:
        summary[k] = synthesize_config(k, db, reuse_synth=args.reuse_synth, yosys_only=args.yosys_only)

    if args.yosys_only:
        return 0

    out_summary = MODULE_DIR / "synth" / "synth_summary.json"
    if args.config == "all":
        out_summary.write_text(json.dumps(summary, indent=2) + "\n")
    else:
        existing = json.loads(out_summary.read_text()) if out_summary.is_file() else {}
        existing.update(summary)
        out_summary.write_text(json.dumps(existing, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
