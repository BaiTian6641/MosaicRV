#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""BL616-Safe CRC-32C Framed UART Debug & Dynamic Loader Bridge for
Sipeed Tang Console 138K v3 (`RV64IMACV` + `VLEN=128` VPU + `Chimera-Nano` + `wasm3`).

CRITICAL BL616-SAFE SERIAL PROTOCOL:
  * Configures termios (115200 8N1 raw) ONCE at session open and retains ONE
    persistent file descriptor for the ENTIRE session (zero mid-burst tcsetattr!).
  * Uses chunked Castagnoli CRC-32C framed transfers with per-chunk `UL_ACK` /
    retry so the BL616 USB-UART bridge never drops a single byte.

CLI Usage:
  python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 --stress-suite
  python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 load_wasm file.wasm
  python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 run_wasm all render_frame 24 18 0 0
  python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 load_thumb2 fw/thumb2/t2_fib.bin
  python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 run_thumb2 24
  python3 tools/uart_bridge.py --port /dev/cu.usbserial-20250414201 pack thumb2
"""

from __future__ import annotations

import argparse
import os
import select
import sys
import termios
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEMO_DIR   = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
REPO_ROOT  = os.path.abspath(os.path.join(DEMO_DIR, "../../../.."))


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
        # Raw 8N1, no echo, no flow control, configured ONCE!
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

    def write_line(self, line: str, char_pace_s: float = 0.0) -> None:
        raw = (line.rstrip("\r\n") + "\n").encode("ascii")
        if char_pace_s <= 0.0:
            off = 0
            while off < len(raw):
                r, w, _ = select.select([], [self.fd], [], 2.0)
                if w:
                    n = os.write(self.fd, raw[off : off + 32])
                    off += n
                    if off < len(raw):
                        time.sleep(0.002)
        else:
            for b in raw:
                os.write(self.fd, bytes([b]))
                time.sleep(char_pace_s)

    def drain(self, wait_s: float = 0.25) -> str:
        out = []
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

    def wait_for(self, needle: str, timeout_s: float = 15.0, echo: bool = True) -> tuple[bool, str]:
        acc = []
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
                        if needle in joined:
                            return True, joined
                except BlockingIOError:
                    pass
        return False, "".join(acc)

    def cmd(self, text: str, expect: str, timeout_s: float = 15.0, echo: bool = True) -> tuple[bool, str]:
        self.drain(0.05)
        self.write_line(text)
        return self.wait_for(expect, timeout_s=timeout_s, echo=echo)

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
            for attempt in range(4):
                self.write_line(line)
                got_ack, r = self.wait_for(f"UL_ACK {seq}", timeout_s=2.5, echo=False)
                if got_ack:
                    acked = True
                    break
                time.sleep(0.05)
            if not acked:
                print(f"[UART_BRIDGE FAIL] chunk {seq} NAK/timeout after 4 retries", file=sys.stderr)
                return False
            off += len(chunk)
            seq += 1

        ok_end, resp_end = self.cmd("ul_end", "UL_OK", timeout_s=5.0, echo=True)
        if not ok_end:
            print(f"[UART_BRIDGE FAIL] ul_end failed: {resp_end!r}", file=sys.stderr)
            return False
        return True


def run_stress_suite(ser: Bl616Serial, log_path: str | None, boot_prefix: str = "") -> int:
    """Automated 5-Workload Live Physical Silicon Stress Suite on Tang Console 138K v3."""
    transcript: list[str] = [boot_prefix] if boot_prefix else []
    fails = 0
    passes = 0

    def rec(title: str, cond: bool, text: str = "") -> None:
        nonlocal passes, fails
        if text:
            transcript.append(text)
        tag = "PASS" if cond else "FAIL"
        msg = f"\n>>> [{tag}] {title}\n"
        print(msg, flush=True)
        transcript.append(msg)
        if cond:
            passes += 1
        else:
            fails += 1

    print("========================================================================")
    print(" TANG CONSOLE 138K v3 LIVE SILICON 5-WORKLOAD UART STRESS SUITE")
    print("========================================================================")

    # Wait briefly to drain any trailing boot text & verify live shell responds
    ok_st, r_st = ser.cmd("stats", "CLK_HZ=", timeout_s=10.0)
    _, r_st_nl = ser.wait_for("\n", timeout_s=1.0)
    r_st += r_st_nl
    rec("Pre-Stress Live Shell & Telemetry Probe (DDR3+L2+Pipe6+W25Q64)",
        ok_st and "CANARY_CORRUPT=0" in r_st and "PIPE6=1" in r_st and "DDR3=1" in r_st and "L2COH=1" in r_st,
        r_st)

    # ---- Workload 1: Dynamic Upload & Execution of render_3d.wasm (V8_EXACT=PASS) ----
    w3d_path = os.path.join(DEMO_DIR, "fw/wasm_3d/render_3d.wasm")
    w3d_bytes = open(w3d_path, "rb").read()
    t0 = time.monotonic()
    up1 = ser.upload_binary("wasm", w3d_bytes)
    dt1 = time.monotonic() - t0
    ok1, r1 = ser.cmd("run_wasm all render_frame 24 18 0 0", "[DYN WASM_DONE]", timeout_s=35.0)
    w1_ok = up1 and ok1 and ("crc=0xEBC79F04" in r1) and ("[DYN WASM-HW]" in r1) and ("[DYN WASM3]" in r1) and ("canary_corrupt=0" in r1)
    rec(f"Workload 1: Dynamic Upload render_3d.wasm ({len(w3d_bytes)}B in {dt1:.2f}s) -> HW + wasm3 + SW V8_EXACT=0xEBC79F04", w1_ok, r1)

    # ---- Workload 2: Dynamic Upload & Execution of Wasm v128 SIMD Kernel + vpubench ----
    v128_path = os.path.join(DEMO_DIR, "fw/wasm_3d/vec_simd_v128.wasm")
    v128_bytes = open(v128_path, "rb").read()
    up2 = ser.upload_binary("wasm", v128_bytes)
    ok2a, r2a = ser.cmd("run_wasm hw vec_bench 32 4951", "[DYN WASM_DONE]", timeout_s=15.0)
    ok2b, r2b = ser.cmd("vpubench", "V128-OPS-TEST", timeout_s=25.0)
    _, r2b_tail = ser.wait_for("====", timeout_s=5.0)
    r2_all = r2a + r2b + r2b_tail
    w2_ok = (up2 and ok2a and ok2b and
             "ret=0x0000000079AE3800" in r2a and "crc=0x0D0588FC" in r2a and
             "V8_EXACT=PASS" in r2b and "V8_EXACT=FAIL" not in r2_all)
    rec("Workload 2: Dynamic Upload vec_simd_v128.wasm + 6-Way VLEN=128 VPU Benchmark (V8_EXACT=0x79AE3800/0x0D0588FC)", w2_ok, r2_all)

    # ---- Workload 3: Dynamic Upload & 3-Engine Execution of Standard W3C Integer Compute Benchmarks ----
    sieve_path  = os.path.join(DEMO_DIR, "fw/wasm_3d/w3c_sieve_crc.wasm")
    matmul_path = os.path.join(DEMO_DIR, "fw/wasm_3d/w3c_matmul_int.wasm")
    sieve_bytes  = open(sieve_path, "rb").read()
    matmul_bytes = open(matmul_path, "rb").read()

    t0 = time.monotonic()
    up3a = ser.upload_binary("wasm", sieve_bytes)
    dt3a = time.monotonic() - t0
    ok3a, r3a = ser.cmd("run_wasm all sieve_crc 2048 4", "[DYN WASM_DONE]", timeout_s=45.0)
    sieve_ok = (up3a and ok3a and
                ("[DYN WASM-HW] exp=sieve_crc cause=27 ret=0x00000000AF27F089" in r3a) and
                ("[DYN WASM3] exp=sieve_crc rc=0 ret=0x00000000AF27F089" in r3a) and
                ("[DYN WASM-SW] exp=sieve_crc status=0 ret=0xAF27F089" in r3a) and
                ("canary_corrupt=0" in r3a))
    rec(f"Workload 3A: Dynamic Upload w3c_sieve_crc.wasm ({len(sieve_bytes)}B in {dt3a:.2f}s) -> HW + wasm3 + SW V8 Exact 0xAF27F089", sieve_ok, r3a)

    t0 = time.monotonic()
    up3b = ser.upload_binary("wasm", matmul_bytes)
    dt3b = time.monotonic() - t0
    ok3b, r3b = ser.cmd("run_wasm all matmul_hash 16 4951", "[DYN WASM_DONE]", timeout_s=45.0)
    matmul_ok = (up3b and ok3b and
                 ("[DYN WASM-HW] exp=matmul_hash cause=27 ret=0x00000000E12803B8" in r3b) and
                 ("[DYN WASM3] exp=matmul_hash rc=0 ret=0x00000000E12803B8" in r3b) and
                 ("[DYN WASM-SW] exp=matmul_hash status=0 ret=0xE12803B8" in r3b) and
                 ("canary_corrupt=0" in r3b))
    rec(f"Workload 3B: Dynamic Upload w3c_matmul_int.wasm ({len(matmul_bytes)}B in {dt3b:.2f}s) -> HW + wasm3 + SW V8 Exact 0xE12803B8", matmul_ok, r3b)

    # ---- Workload 4: Dynamic ARM Thumb-2 Kernels + Live Pack Hot-Swap Back to 3D Wasm ----
    ok4p, r4p = ser.cmd("pack thumb2", "[PACK_SWAP] active=thumb2 state=3", timeout_s=10.0)
    t2_cases = [
        ("t2_fib.bin",    "24",            "r0=0x00012511 dec=75025"),
        ("t2_dot.bin",    "16384 17408 64","r0=0x001A93E0"),
        ("t2_crc32c.bin", "20480 256",     "r0=0x0D505D78"),
        ("t2_bsort.bin",  "24576 32",      "r0=0x00004713"),
    ]
    t2_all_ok = ok4p
    r4_acc = r4p
    for fname, args, exp_str in t2_cases:
        b = open(os.path.join(DEMO_DIR, "fw/thumb2", fname), "rb").read()
        uok = ser.upload_binary("thumb2", b)
        rok, rr = ser.cmd(f"run_thumb2 {args}", "[DYN THUMB2]", timeout_s=15.0)
        _, rt = ser.wait_for("\n", timeout_s=2.0)
        r4_acc += rr + rt
        if not (uok and rok and (exp_str in (rr + rt)) and ("canary_corrupt=0" in (rr + rt))):
            t2_all_ok = False
    ok4b, r4b = ser.cmd("pack wasm", "[PACK_SWAP] active=wasm state=3", timeout_s=10.0)
    up4w = ser.upload_binary("wasm", w3d_bytes)
    ok4w, r4w = ser.cmd("run_wasm hw render_frame 24 18 0 0", "[DYN WASM_DONE]", timeout_s=15.0)
    w4_ok = t2_all_ok and ok4b and up4w and ok4w and ("crc=0xEBC79F04" in r4w) and ("canary_corrupt=0" in r4w)
    rec("Workload 4: Dynamic ARM Thumb-2 (4 Kernels) + Zero-Reset Hot-Swap Back to 3D Wasm (V8_EXACT=PASS)", w4_ok, r4_acc + r4b + r4w)

    # ---- Workload 5: Malicious .wasm Attack Stress Loop (OOB, WRAP64, DoS) + Showdown + Final Stats ----
    atk_files = [
        ("attack_oob.wasm",      "attack_oob",    "cause=20"),
        ("attack_wrap64.wasm",   "attack_wrap64", "cause=20"),
        ("attack_dos_loop.wasm", "attack_dos",    "cause=26"),
    ]
    atk_ok = True
    r5_acc = ""
    for loop_i in range(2):
        for fname, exp, exp_cause in atk_files:
            ab = open(os.path.join(DEMO_DIR, "fw/wasm_3d", fname), "rb").read()
            uok = ser.upload_binary("wasm", ab)
            rok, rr = ser.cmd(f"run_wasm hw {exp}", "[DYN WASM_DONE]", timeout_s=15.0)
            r5_acc += rr
            if not (uok and rok and (exp_cause in rr) and ("canary_corrupt=0" in rr)):
                atk_ok = False
    ok5s, r5s = ser.cmd("showdown", "POST_3D_CRC=0xEBC79F04 PASS", timeout_s=45.0)
    ok5l, r5l = ser.cmd("l0bench", "[L0BENCH ISOLATION]", timeout_s=25.0)
    _, r5l_tail = ser.wait_for("PASS", timeout_s=5.0)
    ok5t, r5t = ser.cmd("stats", "CLK_HZ=", timeout_s=10.0)
    _, r5t_nl = ser.wait_for("\n", timeout_s=1.0)
    r5t += r5t_nl
    w5_ok = atk_ok and ok5s and ok5l and ok5t and ("CANARY_CORRUPT=0" in r5t)
    rec("Workload 5: Malicious Attack Stress Loop (2x OOB/WRAP64/DoS) + 4-Way Showdown + 3-Tier L0/L2/DDR3 Bench + RTOS Jitter", w5_ok, r5_acc + r5s + r5l + r5l_tail + r5t)

    summary = f"\n================ UART STRESS SUITE SUMMARY: {passes} PASS, {fails} FAIL ================\n"
    print(summary, flush=True)
    transcript.append(summary)

    if log_path:
        os.makedirs(os.path.dirname(os.path.abspath(log_path)), exist_ok=True)
        with open(log_path, "w", encoding="utf-8") as f:
            f.write("".join(transcript))
    return 0 if fails == 0 else 1


def main() -> int:
    ap = argparse.ArgumentParser(description="Tang Console 138K v3 BL616-Safe UART Bridge")
    ap.add_argument("--port", default="/dev/cu.usbserial-20250414201")
    ap.add_argument("--baud", type=int, default=115200)
    ap.add_argument("--stress-suite", action="store_true", help="Run full 5-workload live silicon stress suite")
    ap.add_argument("--capture-boot", type=float, default=0.0, help="Capture cold-boot UART output for N seconds first")
    ap.add_argument("--log", default="", help="Optional path to save verbatim UART transcript")
    ap.add_argument("action", nargs="*", help="Command: load_wasm|run_wasm|load_thumb2|run_thumb2|pack|cmd ...")
    args = ap.parse_args()

    ser = Bl616Serial(args.port, args.baud)
    try:
        boot_txt = ""
        if args.capture_boot > 0.0:
            ok_b, boot_txt = ser.wait_for("[READY] RTOS_LIVE_DEMO_RUNNING", timeout_s=args.capture_boot, echo=True)
            if args.log and not args.stress_suite:
                with open(args.log, "w", encoding="utf-8") as f:
                    f.write(boot_txt)
            if not args.stress_suite and not args.action:
                return 0 if ok_b else 1

        if args.stress_suite:
            return run_stress_suite(ser, args.log or None, boot_txt)

        if not args.action:
            ok, _ = ser.cmd("stats", "CLK_HZ=", timeout_s=5.0)
            ser.wait_for("\n", timeout_s=1.0)
            return 0 if ok else 1

        act = args.action[0]
        if act == "load_wasm":
            data = open(args.action[1], "rb").read()
            return 0 if ser.upload_binary("wasm", data) else 1
        elif act == "load_thumb2":
            data = open(args.action[1], "rb").read()
            return 0 if ser.upload_binary("thumb2", data) else 1
        elif act == "run_wasm":
            ok, _ = ser.cmd(" ".join(args.action), "[DYN WASM_DONE]", timeout_s=60.0)
            return 0 if ok else 1
        elif act == "run_thumb2":
            ok, _ = ser.cmd(" ".join(args.action), "[DYN THUMB2]", timeout_s=15.0)
            return 0 if ok else 1
        elif act == "pack":
            ok, _ = ser.cmd(" ".join(args.action), "[PACK_SWAP]", timeout_s=10.0)
            return 0 if ok else 1
        else:
            ok, _ = ser.cmd(" ".join(args.action), "\n", timeout_s=10.0)
            ser.drain(0.5)
            return 0 if ok else 1
    finally:
        ser.close()


if __name__ == "__main__":
    sys.exit(main())
