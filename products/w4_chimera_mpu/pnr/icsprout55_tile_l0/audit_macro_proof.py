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

import os
import re
import sys
import tempfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "../../../.."))
SYNTH_DIR = os.path.join(REPO_ROOT, "build", "icsprout55_tile_l0_synth")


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


def main() -> int:
    after_net = os.path.join(SYNTH_DIR, "mosaic_tile_l0_after_ics55.v")
    after_log = os.path.join(SYNTH_DIR, "yosys_after.log")
    bank_net = os.path.join(SYNTH_DIR, "mosaic_tile_l0_bank_ics55_synth.v")
    bank_log = os.path.join(SYNTH_DIR, "yosys_bank_ics55.log")
    before_net = os.path.join(SYNTH_DIR, "mosaic_tile_l0_before_ics55.v")
    before_log = os.path.join(SYNTH_DIR, "yosys_before.log")

    # 1. Positive proof: 4-bank mosaic_tile_l0 (16 macros) + single-bank (4 macros)
    ok_top, errs_top = audit_one(after_net, after_log, 16, "tile_l0_after_16m")
    ok_bank, errs_bank = audit_one(bank_net, bank_log, 4, "tile_l0_bank_4m")
    if not ok_top or not ok_bank:
        for e in errs_top + errs_bank:
            print(f"[FAIL] {e}", file=sys.stderr)
        return 1
    print("[PASS] 3-way macro proof: mosaic_tile_l0 has exact 16x ics55_ecos_sram_64x128_m4, 0 data_mem_q fallback, 0 latches/mod/div")
    print("[PASS] 3-way macro proof: mosaic_tile_l0_bank has exact 4x ics55_ecos_sram_64x128_m4, 0 data_mem_q fallback, 0 latches/mod/div")

    # 2. Negative control A: before (`USE_ICS55_HARD_SRAM=0`) MUST fail audit loudly!
    ok_before, errs_before = audit_one(before_net, before_log, 16, "negctrl_before_no_macro")
    if ok_before:
        print("[FAIL] Remove-macro negative control A (before netlist) unexpectedly PASSED!", file=sys.stderr)
        return 1
    print(f"[KILLED] Remove-macro neg-ctrl A (USE_ICS55_HARD_SRAM=0) rejected loudly: {errs_before[0]}")

    # 3. Negative control B: strip macro instances from a temp copy of after netlist -> MUST fail!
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

    print("========================================================================")
    print("3-WAY MACRO AUDIT + 2/2 REMOVE-MACRO NEGATIVE CONTROLS: PASS")
    print("========================================================================")
    return 0


if __name__ == "__main__":
    sys.exit(main())
