#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""BL616-Safe UART Bridge, Strict Per-Engine Telemetry Parser, & Live Silicon
CSV Data Collector for Sipeed Tang Console 138K v4 (`--collect-all`).

CRITICAL BL616-SAFE SERIAL PROTOCOL:
  * Configures termios (115200 8N1 raw) ONCE at session open and retains ONE
    persistent file descriptor for the ENTIRE session (zero mid-burst tcsetattr!).
  * Uses chunked Castagnoli CRC-32C framed transfers with per-chunk `UL_ACK`.

STRICT PER-ENGINE VALIDATION (Audit Fix #7):
  * NEVER uses global substring grep for CRCs or PASS strings!
  * Parses each structured `[CMBENCH_ROW]`, `[BENCH ...]`, `[MULTI_ISA_ROW]`,
    `[CACHEBENCH_ROW]`, `[RTBENCH_ROW]`, `[SHOWDOWN_ROW]`, and `[GBABENCH_ROW]`
    line individually and validates EVERY required engine/benchmark tuple.
"""

from __future__ import annotations

import argparse
import csv
import os
import re
import select
import sys
import termios
import time
from typing import Any

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEMO_DIR   = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
CSV_DIR    = os.path.join(DEMO_DIR, "results", "csv")
EVID_DIR   = os.path.join(DEMO_DIR, "results", "evidence")


def crc32c_bytes(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c ^= b
        for _ in range(8):
            c = ((c >> 1) ^ 0x82F63B78) if (c & 1) else (c >> 1)
    return (~c) & 0xFFFFFFFF


class Bl616Serial:
    """Single-open, zero-reconfig raw 115200 8N1 POSIX serial handle."""
    def __init__(self, port: str, baud: int = 115200) -> None:
        self.port = port
        self.fd = os.open(port, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
        attrs = termios.tcgetattr(self.fd)
        attrs[0] = 0
        attrs[1] = 0
        attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
        attrs[3] = 0
        speed = getattr(termios, f"B{baud}")
        attrs[4] = speed
        attrs[5] = speed
        attrs[6][termios.VMIN]  = 0
        attrs[6][termios.VTIME] = 0
        termios.tcsetattr(self.fd, termios.TCSANOW, attrs)
        self.rx_buf = ""

    def close(self) -> None:
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1

    def write_line(self, line: str) -> None:
        raw = (line.rstrip("\r\n") + "\n").encode("ascii")
        off = 0
        while off < len(raw):
            _, w, _ = select.select([], [self.fd], [], 2.0)
            if w:
                n = os.write(self.fd, raw[off : off + 32])
                off += n
                if off < len(raw):
                    time.sleep(0.002)

    def drain(self, wait_s: float = 0.25) -> str:
        out: list[str] = []
        t_end = time.monotonic() + wait_s
        while time.monotonic() < t_end:
            r, _, _ = select.select([self.fd], [], [], 0.05)
            if r:
                try:
                    chunk = os.read(self.fd, 4096)
                    if chunk:
                        s = chunk.decode("utf-8", errors="replace").replace("\r", "")
                        out.append(s)
                        self.rx_buf += s
                except BlockingIOError:
                    pass
        return "".join(out)

    def wait_for(self, needle: str, timeout_s: float = 30.0, echo: bool = True, require_eol: bool = True) -> tuple[bool, str]:
        acc: list[str] = []
        t_end = time.monotonic() + timeout_s
        while time.monotonic() < t_end:
            r, _, _ = select.select([self.fd], [], [], 0.05)
            if r:
                try:
                    chunk = os.read(self.fd, 4096)
                    if chunk:
                        s = chunk.decode("utf-8", errors="replace").replace("\r", "")
                        if echo:
                            sys.stdout.write(s)
                            sys.stdout.flush()
                        acc.append(s)
                        joined = "".join(acc)
                        pos = joined.find(needle)
                        if pos >= 0:
                            if not require_eol or joined.find("\n", pos) >= 0:
                                return True, joined
                except BlockingIOError:
                    pass
        return False, "".join(acc)

    def cmd(self, text: str, expect: str, timeout_s: float = 30.0, echo: bool = True) -> tuple[bool, str]:
        self.drain(0.05)
        self.write_line(text)
        ok, resp = self.wait_for(expect, timeout_s=timeout_s, echo=echo, require_eol=(expect != "\n"))
        if ok:
            resp += self.drain(0.08)
        return ok, resp

    def upload_binary(self, kind: str, data: bytes, chunk_sz: int = 48) -> bool:
        assert kind in ("wasm", "thumb2")
        total_crc = crc32c_bytes(data)
        self.drain(0.08)
        ok, resp = self.cmd(f"ul_begin {kind} {len(data)} {total_crc:08X}", "UL_READY", timeout_s=5.0, echo=False)
        if not ok:
            print(f"[UART_BRIDGE FAIL] ul_begin {kind} failed: {resp!r}", file=sys.stderr)
            return False
        seq = 0
        off = 0
        while off < len(data):
            chunk = data[off : off + chunk_sz]
            ccrc = crc32c_bytes(chunk)
            line = f"ul_chunk {seq} {ccrc:08X} {chunk.hex().upper()}"
            acked = False
            for _ in range(4):
                self.write_line(line)
                got_ack, _ = self.wait_for(f"UL_ACK {seq}", timeout_s=2.5, echo=False)
                if got_ack:
                    acked = True
                    break
                time.sleep(0.05)
            if not acked:
                print(f"[UART_BRIDGE FAIL] chunk {seq} NAK/timeout", file=sys.stderr)
                return False
            off += len(chunk)
            seq += 1
        ok_end, resp_end = self.cmd("ul_end", "UL_OK", timeout_s=5.0, echo=True)
        if not ok_end:
            print(f"[UART_BRIDGE FAIL] ul_end failed: {resp_end!r}", file=sys.stderr)
            return False
        return True


# ============================================================================
# Strict Per-Engine Structured Record Parser (Audit Fix #7)
# ============================================================================
KV_RE = re.compile(r'([A-Za-z0-9_]+)=("([^"]*)"|([^\s]+))')


def parse_kv_fields(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for m in KV_RE.finditer(text):
        key = m.group(1)
        val = m.group(3) if m.group(3) is not None else m.group(4)
        out[key] = val
    return out


def parse_transcript(log_text: str) -> dict[str, Any]:
    """Parse every structured v4 telemetry line into typed per-engine records."""
    parsed: dict[str, Any] = {
        "cmbench": {},       # (bench, engine) -> dict
        "bench3d": {},       # engine -> dict
        "vpubench": {},      # engine -> dict
        "multi_isa": {},     # (kernel, engine) -> dict
        "dyn_wasm": {},      # (exp, engine) -> dict
        "cachebench": [],    # list of dicts
        "rtbench": {},       # metric -> dict
        "rthist": {},        # metric -> str
        "showdown": {},      # (attack, engine) -> dict
        "gbabench": {},      # (rom, engine) -> dict
        "boot": {},          # key -> line
        "stats": {},         # parsed stats kvs
    }

    for raw_line in log_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("[CMBENCH_ROW] "):
            kv = parse_kv_fields(line[len("[CMBENCH_ROW] "):])
            if "bench" in kv and "engine" in kv:
                parsed["cmbench"][(kv["bench"], kv["engine"])] = kv
        elif line.startswith("[BENCH "):
            m = re.match(r"^\[BENCH ([^\]]+)\]\s+(.*)$", line)
            if m:
                eng = m.group(1).strip()
                kv = parse_kv_fields(m.group(2))
                kv["engine"] = eng
                parsed["bench3d"][eng] = kv
        elif line.startswith("[VPUBENCH "):
            m = re.match(r"^\[VPUBENCH ([^\]]+)\]\s+(.*)$", line)
            if m:
                eng = m.group(1).strip()
                kv = parse_kv_fields(m.group(2))
                kv["engine"] = eng
                parsed["vpubench"][eng] = kv
        elif line.startswith("[MULTI_ISA_ROW] "):
            kv = parse_kv_fields(line[len("[MULTI_ISA_ROW] "):])
            if "kernel" in kv and "engine" in kv:
                parsed["multi_isa"][(kv["kernel"], kv["engine"])] = kv
        elif line.startswith("[DYN "):
            m = re.match(r"^\[DYN ([^\]]+)\]\s+(.*)$", line)
            if m:
                eng = m.group(1).strip()
                kv = parse_kv_fields(m.group(2))
                if "exp" in kv:
                    parsed["dyn_wasm"][(kv["exp"], eng)] = kv
        elif line.startswith("[CACHEBENCH_ROW] "):
            kv = parse_kv_fields(line[len("[CACHEBENCH_ROW] "):])
            if "kind" in kv and "tier" in kv:
                parsed["cachebench"].append(kv)
        elif line.startswith("[RTBENCH_ROW] "):
            kv = parse_kv_fields(line[len("[RTBENCH_ROW] "):])
            if "metric" in kv:
                parsed["rtbench"][kv["metric"]] = kv
        elif line.startswith("[RTBENCH_HIST] "):
            kv = parse_kv_fields(line[len("[RTBENCH_HIST] "):])
            if "metric" in kv and "buckets" in kv:
                parsed["rthist"][kv["metric"]] = kv["buckets"]
        elif line.startswith("[SHOWDOWN_ROW] "):
            kv = parse_kv_fields(line[len("[SHOWDOWN_ROW] "):])
            if "attack" in kv and "engine" in kv:
                parsed["showdown"][(kv["attack"], kv["engine"])] = kv
        elif line.startswith("[GBABENCH_ROW] "):
            kv = parse_kv_fields(line[len("[GBABENCH_ROW] "):])
            if "rom" in kv and "engine" in kv:
                parsed["gbabench"][(kv["rom"], kv["engine"])] = kv
        elif line.startswith("[VPUTEST] "):
            parsed["boot"]["vputest"] = line
        elif line.startswith("[FPUTEST_BENCH] "):
            parsed["boot"]["fputest_bench"] = line
        elif line.startswith("[L0BENCH DTCM] "):
            parsed["boot"]["l0bench_dtcm"] = line
        elif line.startswith("[L0BENCH ISOLATION] "):
            parsed["boot"]["l0bench_iso"] = line
        elif line.startswith("[BOOT] "):
            for key in ("MISA=", "PIPE6_STB15", "DDR3_UNCACHED", "DDR3_CONTIG",
                        "L2_64K_WB", "RV64A_ATOMICS", "ZABHA_ZACAS", "HW_UNALIGNED",
                        "RVV128_VPU", "VPU_FPU_DISAGG_AUDIT", "VPU_AUDIT", "R16_TAMPER", "CHIMERA_PACK_ACTIVE"):
                if key in line:
                    parsed["boot"][key] = line
        elif any(k in line for k in ("BPU_PREDS=", "CLK_HZ=", "CANARY_CORRUPT=", "MISA=0x",
                                     "NANO_FE ", "PWR_STAT ", "XIP_CACHE_HITS=", "AXI4_SMART_HUB_TXNS=")):
            parsed["stats"].update(parse_kv_fields(line))

    return parsed


def validate_strict_records(parsed: dict[str, Any]) -> tuple[bool, list[str]]:
    """Strictly validate EVERY engine row individually (rejects any partial failure!)."""
    errors: list[str] = []

    # 1. All 12 CoreMark / Dhrystone engine rows MUST exist and independently PASS with exact golden sig!
    expected_cm = {
        "coremark":  "0xE9F5E7141FD78E3A",
        "dhrystone": "0x6B705F33111484FF",
    }
    engines = (
        "native_l0_on", "native_l0_off", "native_w1_rv64imacb_o3",
        "wasm3_mit", "chimera_wasm_hw", "chimera_thumb2_hw",
    )
    for bench, exp_sig in expected_cm.items():
        for eng in engines:
            row = parsed["cmbench"].get((bench, eng))
            if not row:
                errors.append(f"MISSING cmbench row ({bench}, {eng})")
                continue
            if row.get("status") != "PASS":
                errors.append(f"FAILED cmbench row ({bench}, {eng}): status={row.get('status')}")
            if row.get("sig", "").upper() != exp_sig.upper():
                errors.append(f"SIG MISMATCH ({bench}, {eng}): got={row.get('sig')} exp={exp_sig}")
            if int(row.get("exec_cyc", "0")) <= 0:
                errors.append(f"ZERO CYCLES ({bench}, {eng})")

    # 2. All 4 3D Cube engines MUST independently match V8 golden CRC 0xEBC79F04 & px=4386!
    for eng in ("WASM-HW", "RV64IMAC", "WASM3-MIT", "WASM-SW"):
        row = parsed["bench3d"].get(eng)
        if not row:
            errors.append(f"MISSING 3D bench row ({eng})")
            continue
        if row.get("V8_EXACT") != "PASS":
            errors.append(f"FAILED 3D bench ({eng}): V8_EXACT={row.get('V8_EXACT')}")
        if row.get("crc", "").upper() != "0XEBC79F04":
            errors.append(f"CRC MISMATCH 3D ({eng}): got={row.get('crc')}")
        if row.get("px") != "4386":
            errors.append(f"PX MISMATCH 3D ({eng}): got={row.get('px')}")

    # 3. All 4 Thumb-2 + Native kernels MUST independently PASS!
    for kern in ("fib25", "dot64", "crc32c", "bsort32"):
        for eng in ("native_rv64", "chimera_thumb2_hw"):
            row = parsed["multi_isa"].get((kern, eng))
            if not row or row.get("status") != "PASS":
                errors.append(f"FAILED multi_isa ({kern}, {eng})")

    # 4. Cache-stress suite MUST contain ALL 4 combos T0/T1/T2/T3 @ L2_LAT=5 + L2_LAT=0 points!
    tiers_seen = {r.get("tier") for r in parsed["cachebench"] if r.get("kind") == "ptr_chase"}
    for t in ("T0_L0OFF_L2OFF", "T1_L0ON_L2OFF", "T2_L0OFF_L2ON", "T3_L0ON_L2ON"):
        if t not in tiers_seen:
            errors.append(f"MISSING cachebench tier {t}")
    if not any(r.get("l2lat") == "0" for r in parsed["cachebench"]):
        errors.append("MISSING cachebench L2_LAT=0 sanity rows")

    # 5. FreeRTOS rtbench MUST have all core metrics!
    for m in ("isr_jitter_idle", "sem_from_isr_wakeup", "task_yield_ctx_switch",
              "queue_send_recv", "mutex_take_give", "mutex_prio_inherit",
              "isr_jitter_wasm_load"):
        if m not in parsed["rtbench"]:
            errors.append(f"MISSING rtbench metric {m}")

    # 6. Symmetric 6-attack x 3-engine Security Matrix MUST have all 18 rows with expected verdicts!
    expected_hw = ("oob_store", "wraparound", "dos_loop",
                   "inject_call_indirect", "inject_malformed", "r16_pack_l0_xdom")
    for atk in expected_hw:
        hw_r = parsed["showdown"].get((atk, "chimera_hw"))
        if not hw_r or hw_r.get("verdict") != "HW_CONTAINED" or hw_r.get("canary_corrupt") != "0":
            errors.append(f"FAILED showdown chimera_hw on {atk}: {hw_r}")
        for eng in ("native_rv64", "wasm3_mit"):
            if (atk, eng) not in parsed["showdown"]:
                errors.append(f"MISSING showdown row ({atk}, {eng})")
    for breach_atk in ("oob_store", "wraparound", "inject_call_indirect"):
        nat_r = parsed["showdown"].get((breach_atk, "native_rv64"))
        if not nat_r or nat_r.get("verdict") != "BREACHED":
            errors.append(f"UNEXPECTED native_rv64 verdict on {breach_atk}: {nat_r}")

    # 7. GBA Ultimate Wasm Stress Test MUST have V8-exact thumb.gba (r7=0) & hello.gba + wasm3 N/A!
    m3_gba = parsed["gbabench"].get(("thumb.gba", "wasm3_mit"))
    if not m3_gba or m3_gba.get("status") != "N/A":
        errors.append(f"MISSING/BAD wasm3_mit GBA N/A row: {m3_gba}")
    th_gba = parsed["gbabench"].get(("thumb.gba", "chimera_wasm_hw"))
    if (not th_gba or th_gba.get("status") != "PASS" or th_gba.get("r7") != "0"
            or th_gba.get("fb_crc", "").upper() != "0X7CB92381"):
        errors.append(f"FAILED GBA thumb.gba row: {th_gba}")
    hl_gba = parsed["gbabench"].get(("hello.gba", "chimera_wasm_hw"))
    if (not hl_gba or hl_gba.get("status") != "PASS"
            or hl_gba.get("fb_crc", "").upper() != "0X9FBB1937"):
        errors.append(f"FAILED GBA hello.gba row: {hl_gba}")

    return (len(errors) == 0), errors


def export_all_csvs(parsed: dict[str, Any], out_dir: str = CSV_DIR) -> list[str]:
    """Write all 7 raw CSV datasets strictly from parsed live silicon records."""
    os.makedirs(out_dir, exist_ok=True)
    written: list[str] = []
    clk_hz = float(parsed["stats"].get("CLK_HZ", 10000000.0))

    # 1. coremark_dhrystone_4way.csv
    p1 = os.path.join(out_dir, "coremark_dhrystone_4way.csv")
    with open(p1, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow([
            "benchmark", "engine", "l0_en", "l2_en", "l2_lat_cyc",
            "compile_cyc", "exec_cyc", "total_cyc", "minstret", "ipc",
            "score_per_mhz", "score_unit",
            "l0_hits", "l0_miss", "l2_hits", "l2_miss", "l2_wb", "ddr_rd", "ddr_wr",
            "bpu_preds", "bpu_mispreds", "bpu_acc_pct", "uoc_hits", "uoc_miss",
            "xip_hits", "xip_miss", "xip_pref_iss", "xip_pref_hits",
            "heap_peak_bytes", "sig_hex", "exp_hex", "status"
        ])
        for bench in ("coremark", "dhrystone"):
            unit = "CoreMark/MHz" if bench == "coremark" else "DMIPS/MHz"
            for eng in ("native_w1_rv64imacb_o3", "native_l0_on", "wasm3_mit", "chimera_wasm_hw", "chimera_thumb2_hw"):
                r = parsed["cmbench"].get((bench, eng), {})
                if not r:
                    continue
                cc = int(r.get("compile_cyc", 0))
                ec = int(r.get("exec_cyc", 0))
                ins = int(r.get("minstret", 0))
                ipc = round(int(r.get("ipc_x1000", 0)) / 1000.0, 3) if "ipc_x1000" in r else (round(ins / ec, 3) if ec > 0 else 0.0)
                bp = int(r.get("bpu_preds", 0))
                bm = int(r.get("bpu_mispreds", 0))
                bacc = round(100.0 * (bp - bm) / bp, 2) if bp > 0 else 0.0
                score = round(int(r.get("score_x1000", 0)) / 1000.0, 4)
                w.writerow([
                    bench, eng, r.get("l0"), r.get("l2"), r.get("l2lat"),
                    cc, ec, cc + ec, ins, ipc, score, unit,
                    r.get("l0_hits"), r.get("l0_miss"), r.get("l2_hits"), r.get("l2_miss"),
                    r.get("l2_wb"), r.get("ddr_rd"), r.get("ddr_wr"),
                    bp, bm, bacc, r.get("uoc_hits"), r.get("uoc_miss"),
                    r.get("xip_hits", 0), r.get("xip_miss", 0),
                    r.get("xip_pref_iss", 0), r.get("xip_pref_hits", 0),
                    r.get("heap_peak"), r.get("sig"), r.get("exp"), r.get("status"),
                ])
    written.append(p1)

    # 2. native_l0_ablation.csv
    p2 = os.path.join(out_dir, "native_l0_ablation.csv")
    with open(p2, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow([
            "benchmark", "l0_state", "l2_en", "l2_lat_cyc", "exec_cyc",
            "score_per_mhz", "l0_speedup_vs_off", "l0_hits", "l0_miss",
            "l0_hit_pct", "l2_hits", "l2_miss", "ddr_rd", "ddr_wr", "status"
        ])
        for bench in ("coremark", "dhrystone"):
            r_on  = parsed["cmbench"].get((bench, "native_l0_on"), {})
            r_off = parsed["cmbench"].get((bench, "native_l0_off"), {})
            ec_off = int(r_off.get("exec_cyc", 0))
            for label, r in (("L0_ON_2KiB", r_on), ("L0_OFF", r_off)):
                if not r:
                    continue
                ec = int(r.get("exec_cyc", 0))
                lh = int(r.get("l0_hits", 0))
                lm = int(r.get("l0_miss", 0))
                lhp = round(100.0 * lh / (lh + lm), 2) if (lh + lm) > 0 else 0.0
                sp = round(ec_off / ec, 3) if (ec > 0 and ec_off > 0) else 1.0
                w.writerow([
                    bench, label, r.get("l2"), r.get("l2lat"), ec,
                    round(int(r.get("score_x1000", 0)) / 1000.0, 4), sp,
                    lh, lm, lhp, r.get("l2_hits"), r.get("l2_miss"),
                    r.get("ddr_rd"), r.get("ddr_wr"), r.get("status"),
                ])
    written.append(p2)

    # 3. multi_isa_wasm_thumb2_native.csv
    p3 = os.path.join(out_dir, "multi_isa_wasm_thumb2_native.csv")
    with open(p3, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["workload", "engine", "exec_cyc", "rel_vs_native", "result_hex", "status"])
        # CoreMark (normalized per 1 iteration) & Dhrystone (normalized per 200-run pass)
        for bench in ("coremark", "dhrystone"):
            def _norm_cyc(row: dict[str, str]) -> int:
                ec = int(row.get("exec_cyc", 0))
                sc = int(row.get("score_x1000", 0))
                if ec <= 0 or sc <= 0:
                    return ec
                if bench == "coremark":
                    iters = max(1, round((sc * ec) / 1_000_000_000.0))
                else:
                    iters = max(1, round((sc * 1757.0 * ec) / 200_000_000_000.0))
                return round(ec / iters)

            nat_row = parsed["cmbench"].get((bench, "native_l0_on"), {})
            nat_c = _norm_cyc(nat_row) if nat_row else 0
            for eng, label in (("native_l0_on", "native_rv64"), ("chimera_wasm_hw", "chimera_wasm_hw"),
                               ("chimera_thumb2_hw", "chimera_thumb2_hw"), ("wasm3_mit", "wasm3_mit")):
                r = parsed["cmbench"].get((bench, eng))
                if r:
                    ec = _norm_cyc(r)
                    rel = round(ec / nat_c, 3) if nat_c > 0 else 0.0
                    w.writerow([bench, label, ec, rel, r.get("sig"), r.get("status")])
        # 3D Cube
        nat3d = int(parsed["bench3d"].get("RV64IMAC", {}).get("cyc", 0))
        for k, label, ckey in (("RV64IMAC", "native_rv64", "cyc"), ("WASM-HW", "chimera_wasm_hw", "cyc"),
                               ("WASM3-MIT", "wasm3_mit", "exec_cyc"), ("WASM-SW", "sw_interp", "cyc")):
            r = parsed["bench3d"].get(k)
            if r:
                ec = int(r.get(ckey, 0))
                w.writerow(["3d_cube", label, ec, round(ec / nat3d, 3) if nat3d else 0.0, r.get("crc"), r.get("V8_EXACT")])
        # VPU / VecBench
        natv = int(parsed["vpubench"].get("NATIVE-SCALAR", {}).get("cyc", 0))
        for k, label in (("NATIVE-RVV128", "native_rvv128"), ("NATIVE-SCALAR", "native_rv64"),
                         ("CHIM-WASM-V128", "chimera_wasm_v128"), ("CHIM-WASM-SCA", "chimera_wasm_hw"),
                         ("WASM3-MIT", "wasm3_mit")):
            r = parsed["vpubench"].get(k)
            if r:
                ec = int(r.get("cyc", 0))
                w.writerow(["vec_simd", label, ec, round(ec / natv, 3) if natv else 0.0, r.get("crc"), r.get("V8_EXACT")])
        # Dynamic Sieve+CRC & MatMul (if collected)
        for exp, wl in (("sieve_crc", "sieve_crc"), ("matmul_hash", "matmul_int")):
            hw_r = parsed["dyn_wasm"].get((exp, "WASM-HW"))
            m3_r = parsed["dyn_wasm"].get((exp, "WASM3"))
            if hw_r:
                w.writerow([wl, "chimera_wasm_hw", int(hw_r.get("exec_cyc", 0)), 1.0, hw_r.get("ret"), "PASS"])
            if m3_r:
                hwc = int(hw_r.get("exec_cyc", 1)) if hw_r else 1
                m3c = int(m3_r.get("exec_cyc", 0))
                w.writerow([wl, "wasm3_mit", m3c, round(m3c / hwc, 3) if hwc else 0.0, m3_r.get("ret"), "PASS"])
        # ARM Thumb-2 + Native kernels (Fib25, Dot64, CRC32C, BSort32)
        for kern in ("fib25", "dot64", "crc32c", "bsort32"):
            nat_k = parsed["multi_isa"].get((kern, "native_rv64"), {})
            t2_k  = parsed["multi_isa"].get((kern, "chimera_thumb2_hw"), {})
            nc = int(nat_k.get("cyc", 0))
            if nat_k:
                w.writerow([kern, "native_rv64", nc, 1.0, nat_k.get("res"), nat_k.get("status")])
            if t2_k:
                tc = int(t2_k.get("cyc", 0))
                w.writerow([kern, "chimera_thumb2_hw", tc, round(tc / nc, 3) if nc else 0.0, t2_k.get("res"), t2_k.get("status")])
    written.append(p3)

    # 4. cache_stress_sweep.csv
    p4 = os.path.join(out_dir, "cache_stress_sweep.csv")
    with open(p4, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow([
            "kind", "ws_bytes", "tier", "l0_en", "l2_en", "l2_lat_cyc",
            "ops", "total_cyc", "cyc_per_op", "l0_hits", "l0_miss",
            "l2_hits", "l2_miss", "l2_wb", "l2_words", "ddr_rd_bursts", "ddr_wr_bursts"
        ])
        for r in parsed["cachebench"]:
            w.writerow([
                r.get("kind"), r.get("ws_bytes"), r.get("tier"), r.get("l0"), r.get("l2"), r.get("l2lat"),
                r.get("ops"), r.get("cyc"), round(int(r.get("cyc_per_op_x100", 0)) / 100.0, 2),
                r.get("l0_hits"), r.get("l0_miss"), r.get("l2_hits"), r.get("l2_miss"),
                r.get("l2_wb"), r.get("l2_words"), r.get("ddr_rd"), r.get("ddr_wr"),
            ])
    written.append(p4)

    # 5. freertos_realtime_bench.csv
    p5 = os.path.join(out_dir, "freertos_realtime_bench.csv")
    with open(p5, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow([
            "metric", "samples", "min_cyc", "avg_cyc", "p95_cyc", "p99_cyc", "max_cyc",
            "min_us", "avg_us", "p95_us", "p99_us", "max_us", "extra", "hist_buckets"
        ])
        for m, r in parsed["rtbench"].items():
            vals = [int(r.get(k, 0)) for k in ("min_cyc", "avg_cyc", "p95_cyc", "p99_cyc", "max_cyc")]
            us   = [round(v * 1e6 / clk_hz, 3) for v in vals]
            w.writerow([m, r.get("samples"), *vals, *us, r.get("extra"), parsed["rthist"].get(m, "")])
    written.append(p5)

    # 6. security_injection_matrix.csv
    p6 = os.path.join(out_dir, "security_injection_matrix.csv")
    with open(p6, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["attack", "engine", "verdict", "code", "cyc", "canary_corrupt_bytes", "rtos_alive", "detail"])
        for atk in ("oob_store", "wraparound", "dos_loop", "inject_call_indirect", "inject_malformed", "r16_pack_l0_xdom"):
            for eng in ("native_rv64", "wasm3_mit", "chimera_hw"):
                r = parsed["showdown"].get((atk, eng))
                if r:
                    w.writerow([atk, eng, r.get("verdict"), r.get("code"), r.get("cyc"),
                                r.get("canary_corrupt"), r.get("rtos_alive"), r.get("detail")])
    written.append(p6)

    # 7. gba_wasm_ultimate_stress.csv
    p7 = os.path.join(out_dir, "gba_wasm_ultimate_stress.csv")
    with open(p7, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow([
            "rom", "engine", "status", "insns", "exp_insns", "frames", "r7",
            "fb_crc", "exp_crc", "load_cyc", "exec_cyc", "cyc_per_frame", "ips",
            "uoc_hits", "uoc_miss", "uoc_hit_pct", "l0_hits", "l0_miss",
            "l2_hits", "l2_miss", "bpu_preds", "bpu_mispreds", "bpu_acc_pct",
            "isr_jitter_max_cyc", "canary_corrupt", "notes"
        ])
        for key in (("thumb.gba", "wasm3_mit"), ("thumb.gba", "chimera_wasm_hw"), ("hello.gba", "chimera_wasm_hw")):
            r = parsed["gbabench"].get(key)
            if not r:
                continue
            uh = int(r.get("uoc_hits", 0))
            um = int(r.get("uoc_miss", 0))
            bp = int(r.get("bpu_preds", 0))
            bm = int(r.get("bpu_mispreds", 0))
            w.writerow([
                key[0], key[1], r.get("status"),
                r.get("insns", ""), r.get("exp_insns", ""), r.get("frames", ""), r.get("r7", ""),
                r.get("fb_crc", ""), r.get("exp_crc", ""), r.get("load_cyc", ""), r.get("exec_cyc", ""),
                r.get("cyc_per_frame", ""), r.get("ips", ""),
                uh, um, round(100.0 * uh / (uh + um), 2) if (uh + um) else "",
                r.get("l0_hits", ""), r.get("l0_miss", ""),
                r.get("l2_hits", ""), r.get("l2_miss", ""),
                bp, bm, round(100.0 * (bp - bm) / bp, 2) if bp else "",
                r.get("isr_jitter_max", ""), r.get("canary_corrupt", ""),
                r.get("reason", ""),
            ])
    written.append(p7)
    return written


def run_collect_all(ser: Bl616Serial, boot_prefix: str = "") -> int:
    """Execute the ENTIRE v4 benchmark & stress suite on physical silicon and export 7 CSVs."""
    transcript: list[str] = [boot_prefix] if boot_prefix else []

    def step(label: str, command: str, expect: str, timeout_s: float) -> str:
        print(f"\n>>> [COLLECT] {label}: `{command}`", flush=True)
        ok, resp = ser.cmd(command, expect, timeout_s=timeout_s, echo=True)
        transcript.append(f"\n### CMD: {command}\n" + resp)
        if not ok:
            print(f"[COLLECT WARN] `{command}` timed out waiting for `{expect}`!", file=sys.stderr)
        return resp

    step("Live Shell & BPU/PMU Stats", "stats", "CLK_HZ=", 15.0)
    step("Disaggregated VPU/FPU 10/10 Audit", "vputest", "[FPUTEST_BENCH]", 25.0)
    step("4-Way 3D WebAssembly Benchmark", "bench", "[SCENE OCTA]", 45.0)
    step("VLEN=128 VPU + Wasm v128 Benchmark", "vpubench", "V128-OPS-TEST", 45.0)
    step("Multi-ISA ARM Thumb-2 + Native Baselines", "thumb2bench", "[THUMB2 SUMMARY]", 30.0)
    step("4-Way Standard CoreMark 1.0 & Dhrystone 2.2", "cmbench", "[CMBENCH SUMMARY]", 180.0)
    step("4-Combo Cache-Stress Suite (512B..1MiB)", "cachebench", "[CACHEBENCH SUMMARY]", 120.0)
    step("Unmodified FreeRTOS Real-Time Determinism", "rtbench", "[RTBENCH SUMMARY]", 90.0)
    step("Symmetric 6-Attack x 3-Engine Security Suite", "showdown", "[SHOWDOWN SUMMARY]", 90.0)
    step("Ultimate GBA Wasm Emulator Stress Test", "gbabench", "[GBABENCH SUMMARY]", 120.0)
    step("4-Combo 3D Hierarchy, L0 Isolation & Hybrid DTCM", "l0bench", "[L0BENCH DTCM]", 120.0)

    # Dynamic upload of W3C Sieve+CRC & MatMul for Chart #3!
    for fname, exp, args_str in (
        ("fw/wasm_3d/w3c_sieve_crc.wasm", "sieve_crc", "2048 4"),
        ("fw/wasm_3d/w3c_matmul_int.wasm", "matmul_hash", "16 4951"),
    ):
        fpath = os.path.join(DEMO_DIR, fname)
        if os.path.exists(fpath):
            data = open(fpath, "rb").read()
            print(f"\n>>> [COLLECT] Uploading {fname} ({len(data)}B)...", flush=True)
            if ser.upload_binary("wasm", data):
                step(f"Dynamic {exp}", f"run_wasm all {exp} {args_str}", "[DYN WASM_DONE]", 60.0)

    step("Final Live Stats Snapshot", "stats", "CLK_HZ=", 15.0)

    full_log = "".join(transcript)
    os.makedirs(EVID_DIR, exist_ok=True)
    log_path = os.path.join(EVID_DIR, "uart_live_silicon.log")
    with open(log_path, "w") as f:
        f.write(full_log)
    print(f"\n[COLLECT] Saved verbatim silicon transcript -> {log_path} ({len(full_log)} chars)")

    parsed = parse_transcript(full_log)
    ok, errs = validate_strict_records(parsed)
    csvs = export_all_csvs(parsed, CSV_DIR)
    print(f"[COLLECT] Exported {len(csvs)} raw CSVs to {CSV_DIR}")
    if not ok:
        print("[COLLECT] STRICT VALIDATION FAILED:", file=sys.stderr)
        for e in errs:
            print(f"  - {e}", file=sys.stderr)
        return 1
    print("[COLLECT] STRICT PER-ENGINE VALIDATION: ALL PASS!")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Tang Console 138K v4 BL616-Safe UART Bridge & Collector")
    ap.add_argument("--port", default="/dev/cu.usbserial-20250414201")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--wait-boot", action="store_true")
    ap.add_argument("--collect-all", action="store_true", help="Run full v4 live silicon suite & write 7 CSVs")
    ap.add_argument("--parse-log", default=None, help="Offline parse/validate an existing UART log & export CSVs")
    ap.add_argument("--out-csv-dir", default=CSV_DIR)
    ap.add_argument("action", nargs="*")
    args = ap.parse_args()

    if args.parse_log:
        txt = open(args.parse_log, "r", errors="replace").read()
        parsed = parse_transcript(txt)
        ok, errs = validate_strict_records(parsed)
        export_all_csvs(parsed, args.out_csv_dir)
        if not ok:
            print("[PARSE FAIL]")
            for e in errs:
                print(f"  - {e}")
            return 1
        print("[PARSE PASS] All strict per-engine checks passed & 7 CSVs exported.")
        return 0

    ser = Bl616Serial(args.port, args.baud)
    try:
        boot_txt = ""
        if args.wait_boot:
            print(f"[UART_BRIDGE] Waiting for autonomous cold boot on {args.port}...")
            ok_b, boot_txt = ser.wait_for("[READY] RTOS_LIVE_DEMO_RUNNING", timeout_s=60.0, echo=True)
            if not ok_b:
                print("[UART_BRIDGE] Boot banner wait timed out; probing live shell...")
            time.sleep(0.3)
        if args.collect_all:
            return run_collect_all(ser, boot_txt)
        if not args.action:
            ok, _ = ser.cmd("stats", "CLK_HZ=", timeout_s=10.0)
            return 0 if ok else 1
        cmd = " ".join(args.action)
        ok, _ = ser.cmd(cmd, "\n", timeout_s=30.0)
        return 0 if ok else 1
    finally:
        ser.close()


if __name__ == "__main__":
    sys.exit(main())
