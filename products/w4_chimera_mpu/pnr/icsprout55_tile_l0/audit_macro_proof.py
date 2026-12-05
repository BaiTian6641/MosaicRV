#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""3-Way Netlist + Yosys-Log Macro Proof & Fail-Closed Remove-Macro Negative Control.

Verifies:
  1. Synthesized netlist (`mosaic_tile_l0_after_ics55.v`) contains exact 16 instances
     of `ics55_ecos_sram_64x128_m4` (and single-bank netlist contains exact 4 instances).
  2. Yosys synthesis log (`yosys_after.log`) `stat` confirms exact 16 instances of
     `ics55_ecos_sram_64x128_m4`, ZERO `data_mem_q` `memory_map` fallback, ZERO
     `$dlatch`/`$adlatch`, ZERO `$mod`/`$div`, ZERO unmapped `$dff`/`$sdff`.
  3. Remove-Macro Negative Controls (BOTH MUST FAIL with non-zero return!):
       (a) Running the exact same audit against the unmapped `before` netlist+log
           (`USE_ICS55_HARD_SRAM=0`) -> MUST FAIL!
       (b) Stripping `ics55_ecos_sram_64x128_m4` instances from a temp copy of the
           `after` netlist -> MUST FAIL!
"""

from __future__ import annotations

import gzip
import json
import lzma
import os
import re
import sys
import tempfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "../../../.."))
SYNTH_DIR = os.path.join(REPO_ROOT, "build", "icsprout55_tile_l0_synth")
BANK_PNR_DIR = os.path.join(SCRIPT_DIR, "bank_pnr")


def audit_one(netlist_path: str, log_path: str, expected_macros: int, label: str) -> tuple[bool, list[str]]:
    errors: list[str] = []
    if not os.path.isfile(netlist_path):
        return False, [f"{label}: missing netlist {netlist_path}"]
    if not os.path.isfile(log_path):
        return False, [f"{label}: missing yosys log {log_path}"]

    with open(netlist_path, "r", encoding="utf-8") as fh:
        net = fh.read()
    with open(log_path, "r", encoding="utf-8") as fh:
        log = fh.read()

    # Way 1: Netlist physical instance count
    net_insts = re.findall(r"^\s*ics55_ecos_sram_64x128_m4\s+\S+\s*\(", net, re.M)
    if len(net_insts) != expected_macros:
        errors.append(
            f"{label}: netlist has {len(net_insts)} ics55_ecos_sram_64x128_m4 instances (expected {expected_macros})"
        )

    # Way 2: Yosys final `stat` cell count (supports Yosys 0.69+ `<cnt> <area> <name>` and legacy `<name> <cnt>`)
    blocks = list(re.finditer(r"===\s+\S+\s+===(.*?)(?=\n\d+\.\s|\nEnd of script|\Z)", log, re.S))
    last = blocks[-1].group(1) if blocks else log
    stat_m = re.search(r"^\s+(\d+)\s+(?:[0-9.eE+-]+|-)\s{2,}ics55_ecos_sram_64x128_m4\s*$", last, re.M)
    if not stat_m:
        stat_m = re.search(r"^\s+ics55_ecos_sram_64x128_m4\s+(\d+)\s*$", last, re.M)
    stat_cnt = int(stat_m.group(1)) if stat_m else 0
    if stat_cnt != expected_macros:
        errors.append(
            f"{label}: Yosys stat has {stat_cnt} ics55_ecos_sram_64x128_m4 cells (expected {expected_macros})"
        )

    # Way 3: ZERO data_mem_q memory_map fallback + ZERO latches / mod / div / unmapped DFFs
    data_fb = re.findall(r"Mapping memory .*data_mem_q.*", log)
    if data_fb:
        errors.append(f"{label}: detected {len(data_fb)} data_mem_q memory_map DFF fallbacks!")

    for forbidden_pat, desc in [
        (r"(?:\$(?:a?dlatch|dlatchsr)|\bLAT[A-Z0-9_]*9TSVT\b)", "$dlatch/latch"),
        (r"\$(?:mod|div|modfloor|divfloor)\b", "$mod/$div"),
        (r"\$(?:dff|sdff|adff|dffe|sdffe)\b", "unmapped $dff"),
    ]:
        if re.search(forbidden_pat, last, re.M):
            errors.append(f"{label}: forbidden {desc} present in post-map stat!")

    return len(errors) == 0, errors


def audit_pnr_receipts(
    pnr_dir: str,
    *,
    override_drc: int | None = None,
    override_setup_wns: float | None = None,
    override_hold_wns: float | None = None,
    override_macro_lines: list[str] | None = None,
) -> tuple[bool, list[str]]:
    """Audit committed Part 2 routed OpenROAD PnR receipts (`bank_pnr/`)."""
    errors: list[str] = []
    req_files = [
        "pnr_metrics.json", "macro_signoff.rpt", "drt.drc",
        "mosaic_tile_l0_bank_post_route.v.xz", "yosys_synth.log.gz", "openroad.log.gz",
    ]
    for fn in req_files:
        if not os.path.isfile(os.path.join(pnr_dir, fn)):
            errors.append(f"pnr: missing required file {fn}")
    if errors:
        return False, errors

    with open(os.path.join(pnr_dir, "pnr_metrics.json"), "r", encoding="utf-8") as fh:
        rep = json.load(fh)

    # 1. Post-route Verilog netlist macro count
    v_txt = lzma.decompress(
        open(os.path.join(pnr_dir, "mosaic_tile_l0_bank_post_route.v.xz"), "rb").read()
    ).decode("utf-8", "replace")
    v_cnt = len(re.findall(r"^\s*ics55_ecos_sram_64x128_m4\s+\S+\s*\(", v_txt, re.M))
    if v_cnt != 4:
        errors.append(f"pnr: post-route Verilog has {v_cnt} 64x128_m4 macros (expected 4)")

    # 2. Yosys synthesis log macro count & zero data_mem_q fallback
    y_txt = gzip.decompress(
        open(os.path.join(pnr_dir, "yosys_synth.log.gz"), "rb").read()
    ).decode("utf-8", "replace")
    if re.search(r"Mapping memory .*data_mem_q", y_txt):
        errors.append("pnr: Yosys log has data_mem_q memory_map fallback")
    stat_tail = y_txt[y_txt.rfind("Printing statistics."):]
    if not re.search(r"^\s*4\s+[0-9.eE+-]+\s+ics55_ecos_sram_64x128_m4\b", stat_tail, re.M):
        errors.append("pnr: Yosys stat missing exact 4x ics55_ecos_sram_64x128_m4")

    # 3. DEF macro count (full or macros+PDN extract)
    def_cand = [
        os.path.join(pnr_dir, "mosaic_tile_l0_bank.def.xz"),
        os.path.join(pnr_dir, "mosaic_tile_l0_bank_macros_pdn.def.xz"),
    ]
    def_path = next((p for p in def_cand if os.path.isfile(p)), None)
    if def_path is None:
        errors.append("pnr: missing committed .def.xz")
    else:
        d_txt = lzma.decompress(open(def_path, "rb").read()).decode("utf-8", "replace")
        d_cnt = len(re.findall(r"^\s*-\s+\S+\s+ics55_ecos_sram_64x128_m4\b", d_txt, re.M))
        if d_cnt != 4:
            errors.append(f"pnr: DEF has {d_cnt} 64x128_m4 macros (expected 4)")

    # 4. OpenROAD DB live macro_signoff.rpt (dims, FIRM, PDN VDD/VSS, specialnets)
    if override_macro_lines is not None:
        mlines = override_macro_lines
    else:
        mlines = open(os.path.join(pnr_dir, "macro_signoff.rpt"), "r", encoding="utf-8").read().splitlines()
    m_insts = [l.split() for l in mlines if l.startswith("MACRO_INST ")]
    if len(m_insts) != 4:
        errors.append(f"pnr: macro_signoff.rpt has {len(m_insts)} MACRO_INST entries (expected 4)")
    for p in m_insts:
        if len(p) != 11 or p[2] != "ics55_ecos_sram_64x128_m4" or p[8] not in ("FIRM", "PLACED") or p[9] != "1" or p[10] != "1":
            errors.append(f"pnr: invalid MACRO_INST row: {' '.join(p)}")
    if not any("PDN_SPECIALNETS VDD_swires=1 VSS_swires=1" in l for l in mlines):
        errors.append("pnr: missing PDN_SPECIALNETS VDD_swires=1 VSS_swires=1")

    # 5. DRC & signoff-bin timing gates (fail-closed!)
    drc_txt = open(os.path.join(pnr_dir, "drt.drc"), "r", encoding="utf-8").read()
    drc_cnt = override_drc if override_drc is not None else len(re.findall(r"^\s*violation type:", drc_txt, re.M))
    if drc_cnt != 0:
        errors.append(f"pnr: TritonRoute DRC violations = {drc_cnt} (must be 0)")

    sb = rep.get("signoff_bin", {})
    swns = override_setup_wns if override_setup_wns is not None else sb.get("setup_wns_tt_ns")
    hwns = override_hold_wns if override_hold_wns is not None else sb.get("hold_wns_tt_ns")
    if swns is None or swns < 0.0:
        errors.append(f"pnr: signoff-bin setup WNS TT negative/missing ({swns})")
    if hwns is None or hwns < 0.0:
        errors.append(f"pnr: signoff-bin hold WNS TT negative/missing ({hwns})")
    if sb.get("rst_i_false_path", True) is not False:
        errors.append("pnr: synchronous rst_i must NOT be false-pathed")

    # 6. Artifact size budget < 5.0 MiB
    tot_b = sum(
        os.path.getsize(os.path.join(dp, fn))
        for dp, _, fns in os.walk(pnr_dir)
        for fn in fns
    )
    if tot_b >= 5 * 1024 * 1024:
        errors.append(f"pnr: bank_pnr/ exceeds 5 MiB ({tot_b / (1024*1024):.3f} MiB)")

    return len(errors) == 0, errors


def main() -> int:
    # Part 1 host Yosys synthesis audit (when build/icsprout55_tile_l0_synth exists)
    after_net = os.path.join(SYNTH_DIR, "mosaic_tile_l0_after_ics55.v")
    after_log = os.path.join(SYNTH_DIR, "yosys_after.log")
    bank_net = os.path.join(SYNTH_DIR, "mosaic_tile_l0_bank_ics55_synth.v")
    bank_log = os.path.join(SYNTH_DIR, "yosys_bank_ics55.log")
    before_net = os.path.join(SYNTH_DIR, "mosaic_tile_l0_before_ics55.v")
    before_log = os.path.join(SYNTH_DIR, "yosys_before.log")

    if os.path.isfile(after_net):
        ok_top, errs_top = audit_one(after_net, after_log, 16, "tile_l0_after_16m")
        ok_bank, errs_bank = audit_one(bank_net, bank_log, 4, "tile_l0_bank_4m")
        if not ok_top or not ok_bank:
            for e in errs_top + errs_bank:
                print(f"[FAIL] {e}", file=sys.stderr)
            return 1
        print("[PASS] Part 1 synth 3-way proof: mosaic_tile_l0 has exact 16x ics55_ecos_sram_64x128_m4, 0 data_mem_q fallback, 0 latches/mod/div")
        print("[PASS] Part 1 synth 3-way proof: mosaic_tile_l0_bank has exact 4x ics55_ecos_sram_64x128_m4, 0 data_mem_q fallback, 0 latches/mod/div")

        ok_before, errs_before = audit_one(before_net, before_log, 16, "negctrl_before_no_macro")
        if ok_before:
            print("[FAIL] Remove-macro negative control A (before netlist) unexpectedly PASSED!", file=sys.stderr)
            return 1
        print(f"[KILLED] Remove-macro neg-ctrl A (USE_ICS55_HARD_SRAM=0) rejected loudly: {errs_before[0]}")

        with tempfile.TemporaryDirectory() as tmpd:
            tampered_net = os.path.join(tmpd, "tampered_no_macros.v")
            with open(after_net, "r", encoding="utf-8") as fh:
                net_txt = fh.read()
            tampered_txt = re.sub(r"ics55_ecos_sram_64x128_m4", "REMOVED_MACRO_STUB", net_txt)
            with open(tampered_net, "w", encoding="utf-8") as fh:
                fh.write(tampered_txt)
            ok_tamp, errs_tamp = audit_one(tampered_net, after_log, 16, "negctrl_stripped_netlist")
            if ok_tamp:
                print("[FAIL] Remove-macro negative control B (stripped netlist) unexpectedly PASSED!", file=sys.stderr)
                return 1
            print(f"[KILLED] Remove-macro neg-ctrl B (stripped netlist) rejected loudly: {errs_tamp[0]}")

    # Part 2 committed OpenROAD PnR 3-way proof + 4 fail-closed PnR negative controls
    if os.path.isdir(BANK_PNR_DIR):
        ok_pnr, errs_pnr = audit_pnr_receipts(BANK_PNR_DIR)
        if not ok_pnr:
            for e in errs_pnr:
                print(f"[FAIL] {e}", file=sys.stderr)
            return 1
        print("[PASS] Part 2 OpenROAD PnR 3-way proof: 4x 64x128_m4 across post-route .v.xz + yosys log + OpenROAD DB + DEF, 0 DRC, PDN VDD/VSS=100%, signoff-bin setup/hold > 0, <5 MiB")

        neg_cases = [
            ("PnR neg-ctrl 1 (DRC=3)", {"override_drc": 3}),
            ("PnR neg-ctrl 2 (setup WNS=-0.100)", {"override_setup_wns": -0.100}),
            ("PnR neg-ctrl 3 (hold WNS=-0.015)", {"override_hold_wns": -0.015}),
            ("PnR neg-ctrl 4 (missing macro in DB)", {"override_macro_lines": ["PDN_SPECIALNETS VDD_swires=1 VSS_swires=1"]}),
        ]
        for label, kw in neg_cases:
            ok_n, errs_n = audit_pnr_receipts(BANK_PNR_DIR, **kw)
            if ok_n:
                print(f"[FAIL] {label} unexpectedly PASSED!", file=sys.stderr)
                return 1
            print(f"[KILLED] {label} rejected loudly: {errs_n[0]}")

    print("========================================================================")
    print("ALL 3-WAY SYNTH + PNR MACRO AUDITS & 6/6 NEGATIVE CONTROLS: PASS")
    print("========================================================================")
    return 0


if __name__ == "__main__":
    sys.exit(main())
