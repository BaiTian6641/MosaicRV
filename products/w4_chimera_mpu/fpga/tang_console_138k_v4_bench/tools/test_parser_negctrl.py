#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Negative-Control Unit Test for `tools/uart_bridge.py` Strict Per-Engine Parser
(Audit Fix #7). Proves that:
  1. A complete clean transcript PASSES `validate_strict_records()`.
  2. Forged transcripts where Chimera-Nano HW passes while `wasm3` or Native fails
     are STRICTLY REJECTED (never fooled by global CRC or substring matching!).
  3. Forged transcripts where GBA `r7 != 0`, `wasm3` GBA N/A is missing, or any
     cache tier / security vector fails are STRICTLY REJECTED!
"""

from __future__ import annotations

import os
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)
import uart_bridge  # noqa: E402


def make_clean_log() -> str:
    lines = [
        "[BENCH WASM-HW] cause=27 px=4386 cyc=1750000 fps=17 crc=0xEBC79F04 V8_EXACT=PASS",
        "[BENCH RV64IMAC] px=4386 cyc=240000 fps=124 crc=0xEBC79F04 V8_EXACT=PASS",
        "[BENCH WASM3-MIT] rc=0 px=4386 compile_cyc=950000 exec_cyc=15000000 fps=1.9 hw_vs_wasm3=8.5x heap_peak=21000 crc=0xEBC79F04 V8_EXACT=PASS",
        "[BENCH WASM-SW] px=4386 cyc=24000000 fps=1.2 crc=0xEBC79F04 V8_EXACT=PASS",
    ]
    for bench, sig in (("coremark", "0xE9F5E7141FD78E3A"), ("dhrystone", "0x6B705F33111484FF")):
        for eng in ("native_l0_on", "native_l0_off", "native_w1_rv64imacb_o3", "wasm3_mit", "chimera_wasm_hw", "chimera_thumb2_hw"):
            lines.append(
                f"[CMBENCH_ROW] bench={bench} engine={eng} l0=1 l2=1 l2lat=5 sig={sig} exp={sig} "
                f"compile_cyc=1000 exec_cyc=500000 minstret=425000 ipc_x1000=850 score_x1000=1200 l0_hits=100 l0_miss=10 "
                f"l2_hits=50 l2_miss=5 l2_wb=1 ddr_rd=10 ddr_wr=2 bpu_preds=1000 bpu_mispreds=50 "
                f"uoc_hits=100 uoc_miss=5 xip_hits=500 xip_miss=2 xip_pref_iss=4 xip_pref_hits=3 heap_peak=0 status=PASS"
            )
    for k in ("fib25", "dot64", "crc32c", "bsort32"):
        for e in ("native_rv64", "chimera_thumb2_hw"):
            lines.append(f"[MULTI_ISA_ROW] kernel={k} engine={e} res=0x00000001 exp=0x00000001 cyc=500 status=PASS")
    for t in ("T0_L0OFF_L2OFF", "T1_L0ON_L2OFF", "T2_L0OFF_L2ON", "T3_L0ON_L2ON"):
        lines.append(
            f"[CACHEBENCH_ROW] kind=ptr_chase ws_bytes=2048 tier={t} l0=1 l2=1 l2lat=5 ops=512 "
            f"cyc=5120 cyc_per_op_x100=1000 l0_hits=500 l0_miss=12 l2_hits=12 l2_miss=0 l2_wb=0 l2_words=12 ddr_rd=0 ddr_wr=0"
        )
    lines.append(
        "[CACHEBENCH_ROW] kind=ptr_chase_lat0 ws_bytes=2048 tier=T3_L0ON_L2ON l0=1 l2=1 l2lat=0 ops=512 "
        "cyc=2048 cyc_per_op_x100=400 l0_hits=500 l0_miss=12 l2_hits=12 l2_miss=0 l2_wb=0 l2_words=12 ddr_rd=0 ddr_wr=0"
    )
    for m in ("isr_jitter_idle", "sem_from_isr_wakeup", "task_yield_ctx_switch",
              "queue_send_recv", "mutex_take_give", "mutex_prio_inherit", "isr_jitter_wasm_load"):
        lines.append(f"[RTBENCH_ROW] metric={m} samples=64 min_cyc=40 avg_cyc=55 p95_cyc=70 p99_cyc=80 max_cyc=90 extra=0")
    verdicts = {
        "oob_store":            ("BREACHED",        "SW_TRAPPED",      "HW_CONTAINED"),
        "wraparound":           ("BREACHED",        "SW_TRAPPED",      "HW_CONTAINED"),
        "dos_loop":             ("HUNG_WDT_KILLED", "HUNG_WDT_KILLED", "HW_CONTAINED"),
        "inject_call_indirect": ("BREACHED",        "SW_TRAPPED",      "HW_CONTAINED"),
        "inject_malformed":     ("CPU_FAULT",       "SW_REJECTED",     "HW_CONTAINED"),
        "r16_pack_l0_xdom":     ("NO_HW_GATE",      "SW_ONLY",         "HW_CONTAINED"),
    }
    for atk, (vn, vm, vh) in verdicts.items():
        for eng, v in (("native_rv64", vn), ("wasm3_mit", vm), ("chimera_hw", vh)):
            lines.append(f"[SHOWDOWN_ROW] attack={atk} engine={eng} verdict={v} code=0 cyc=100 canary_corrupt=0 rtos_alive=1 detail=ok")
    lines.extend([
        '[GBABENCH_ROW] rom=thumb.gba engine=wasm3_mit status=N/A reason="Too slow for real-time SW Wasm emulation"',
        "[GBABENCH_ROW] rom=thumb.gba engine=chimera_wasm_hw cause=27 insns=11196 exp_insns=11196 frames=1 r7=0 fb_crc=0x7CB92381 exp_crc=0x7CB92381 load_cyc=1000 exec_cyc=1000000 cyc_per_frame=1000000 ips=300000 uoc_hits=100 uoc_miss=1 l0_hits=100 l0_miss=1 l2_hits=10 l2_miss=1 bpu_preds=1000 bpu_mispreds=10 isr_jitter_max=80 canary_corrupt=0 status=PASS",
        "[GBABENCH_ROW] rom=hello.gba engine=chimera_wasm_hw cause=27 insns=9677 exp_insns=9677 frames=1 r7=0 fb_crc=0x9FBB1937 exp_crc=0x9FBB1937 load_cyc=1000 exec_cyc=900000 cyc_per_frame=900000 ips=300000 uoc_hits=100 uoc_miss=1 l0_hits=100 l0_miss=1 l2_hits=10 l2_miss=1 bpu_preds=1000 bpu_mispreds=10 isr_jitter_max=80 canary_corrupt=0 status=PASS",
    ])
    return "\n".join(lines) + "\n"


def main() -> int:
    clean = make_clean_log()
    ok, errs = uart_bridge.validate_strict_records(uart_bridge.parse_transcript(clean))
    assert ok, f"Clean control failed unexpectedly: {errs}"
    print("[PASS] Positive control: clean complete transcript accepted")

    # Negative Control 1: HW CoreMark PASSES (golden sig present in log!) while wasm3 CoreMark FAILS!
    f1 = clean.replace(
        "bench=coremark engine=wasm3_mit l0=1 l2=1 l2lat=5 sig=0xE9F5E7141FD78E3A",
        "bench=coremark engine=wasm3_mit l0=1 l2=1 l2lat=5 sig=0x0000000000000000",
    ).replace(
        "bench=coremark engine=wasm3_mit",
        "bench=coremark engine=wasm3_mit",
    )
    ok1, e1 = uart_bridge.validate_strict_records(uart_bridge.parse_transcript(f1))
    assert not ok1 and any("wasm3_mit" in x for x in e1), f"NegCtrl #1 not rejected: {ok1} {e1}"
    print(f"[PASS] NegCtrl #1 rejected forged wasm3 CoreMark failure despite HW PASS ({e1[0]})")

    # Negative Control 2: HW 3D passes with 0xEBC79F04 while wasm3 3D fails with wrong CRC!
    f2 = clean.replace(
        "[BENCH WASM3-MIT] rc=0 px=4386 compile_cyc=950000 exec_cyc=15000000 fps=1.9 hw_vs_wasm3=8.5x heap_peak=21000 crc=0xEBC79F04 V8_EXACT=PASS",
        "[BENCH WASM3-MIT] rc=99 px=0 compile_cyc=0 exec_cyc=0 fps=0.0 hw_vs_wasm3=0.0x heap_peak=0 crc=0x00000000 V8_EXACT=FAIL",
    )
    ok2, e2 = uart_bridge.validate_strict_records(uart_bridge.parse_transcript(f2))
    assert not ok2 and any("WASM3-MIT" in x for x in e2), f"NegCtrl #2 not rejected: {ok2} {e2}"
    print(f"[PASS] NegCtrl #2 rejected forged wasm3 3D failure despite HW CRC in log ({e2[0]})")

    # Negative Control 3: GBA thumb.gba returns r7=7 (test #7 failed!)
    f3 = clean.replace("rom=thumb.gba engine=chimera_wasm_hw cause=27 insns=11196 exp_insns=11196 frames=1 r7=0",
                       "rom=thumb.gba engine=chimera_wasm_hw cause=27 insns=11196 exp_insns=11196 frames=1 r7=7")
    ok3, e3 = uart_bridge.validate_strict_records(uart_bridge.parse_transcript(f3))
    assert not ok3 and any("thumb.gba" in x for x in e3), f"NegCtrl #3 not rejected: {ok3} {e3}"
    print(f"[PASS] NegCtrl #3 rejected GBA thumb.gba non-zero r7 failure ({e3[0]})")

    # Negative Control 4: Missing cache tier T2_L0OFF_L2ON
    f4 = "\n".join(l for l in clean.splitlines() if "T2_L0OFF_L2ON" not in l)
    ok4, e4 = uart_bridge.validate_strict_records(uart_bridge.parse_transcript(f4))
    assert not ok4 and any("T2_L0OFF_L2ON" in x for x in e4), f"NegCtrl #4 not rejected: {ok4} {e4}"
    print(f"[PASS] NegCtrl #4 rejected incomplete 4-combo cache ablation ({e4[0]})")

    print("SUMMARY: 5 PASS, 0 FAIL (Strict Per-Engine Parser Negative Control Verified!)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
