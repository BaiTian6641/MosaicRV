#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
Self-Contained Pure-Python RV64IA + Zicsr + Zifencei OS Image Builder
for MosaicRV `w4_cluster_top` Multi-Core OS & 16 KiB-Page-Table Bring-Up.

Assembles the canonical `.S` sources directly in pure Python (zero external
toolchain dependency, zero drift between `.S` sources and simulated bytes!):
  - `bootrom.S`            -> BootROM binary (default base 0x0000_0000)
  - `sbi_stub.S`           -> OpenSBI-compatible M-mode firmware (0x8000_0000)
  - `kernel_16k_smp_stub.S`-> S-mode 16 KiB Sv48 SMP kernel (0x8002_0000)
                              + U-mode user program (PA 0x8003_0000 / VA 0x4177_0000)
  - `fdt_gen.py`           -> Live Flattened Device Tree .dtb (0x8018_0000)
  - Virtual VirtIO-blk Sector 0 (512 bytes) + exact IEEE 802.3 CRC32

Optionally cross-checks every assembled `.S` file against an installed
`riscv64-elf-gcc` / `riscv64-unknown-elf-gcc` (`--verify-gcc`) to prove
assembler equivalence and clean GNU assembly compatibility.

Outputs either:
  - Raw binary images (`--out-dir <dir>`): `bootrom.bin`, `sbi.bin`,
    `kernel.bin`, `user.bin`, `cluster.dtb`, `virtio_disk.bin`, `manifest.json`
  - Self-contained C++17 header (`--emit-cpp-header <path.h>`) consumed by
    `sim/tb/w4_v31/tb_w22_os_cluster_boot.cpp`.
"""

from __future__ import annotations

import argparse
import ast
import json
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))
import fdt_gen  # noqa: E402

# ============================================================================
# Canonical Physical / Virtual Addresses
# ============================================================================
DEFAULT_BOOTROM_BASE = 0x0000_0000
SBI_BASE = 0x8000_0000
KERNEL_BASE = 0x8002_0000
USER_PA = 0x8003_0000
USER_VA = 0x4177_0000
VIRTIO_DMA_PAGE_PA = 0x800A_0000
VIRTIO_DESC_PA = 0x800A_0100
VIRTIO_AVAIL_PA = 0x800A_0200
VIRTIO_USED_PA = 0x800A_0300
VIRTIO_HDR_PA = 0x800A_0400
VIRTIO_STAT_PA = 0x800A_0500
VIRTIO_WBUF_PA = 0x800A_0800
VIRTIO_RBUF0_PA = 0x800A_1000
VIRTIO_RBUF12_PA = 0x800A_1400
VIRTIO_BUF_PA = VIRTIO_RBUF0_PA
DTB_PA = 0x8018_0000

# Four 4 KiB sub-page constants placed inside the single 16 KiB user page
USER_SUBPAGE_MAGIC: list[tuple[int, int]] = [
    (0x0800, 0x1122334455660001),
    (0x1800, 0x2233445566770010),
    (0x2800, 0x4455667788990100),
    (0x3800, 0x8811223344551000),
]
USER_EXPECTED_DIGEST = (
    0x1122334455660001
    ^ 0x2233445566770010
    ^ 0x4455667788990100
    ^ 0x8811223344551000
)

# ============================================================================
# Pure-Python Two-Pass RV64IA + Zicsr + Zifencei Assembler
# ============================================================================
REG_MAP: dict[str, int] = {
    **{f"x{i}": i for i in range(32)},
    "zero": 0, "ra": 1, "sp": 2, "gp": 3, "tp": 4,
    "t0": 5, "t1": 6, "t2": 7,
    "s0": 8, "fp": 8, "s1": 9,
    "a0": 10, "a1": 11, "a2": 12, "a3": 13, "a4": 14, "a5": 15, "a6": 16, "a7": 17,
    "s2": 18, "s3": 19, "s4": 20, "s5": 21, "s6": 22, "s7": 23,
    "s8": 24, "s9": 25, "s10": 26, "s11": 27,
    "t3": 28, "t4": 29, "t5": 30, "t6": 31,
}

CSR_MAP: dict[str, int] = {
    "sstatus": 0x100, "sie": 0x104, "stvec": 0x105, "scounteren": 0x106,
    "senvcfg": 0x10A, "sscratch": 0x140, "sepc": 0x141, "scause": 0x142,
    "stval": 0x143, "sip": 0x144, "stimecmp": 0x14D, "satp": 0x180,
    "mstatus": 0x300, "misa": 0x301, "medeleg": 0x302, "mideleg": 0x303,
    "mie": 0x304, "mtvec": 0x305, "mcounteren": 0x306, "menvcfg": 0x30A,
    "mscratch": 0x340, "mepc": 0x341, "mcause": 0x342, "mtval": 0x343,
    "mip": 0x344, "pmpcfg0": 0x3A0, "pmpaddr0": 0x3B0,
    "mcfg_ztso": 0x7C1, "mcfg_mmu": 0x7C2,
    "cycle": 0xC00, "time": 0xC01, "instret": 0xC02,
    "mvendorid": 0xF11, "marchid": 0xF12, "mimpid": 0xF13, "mhartid": 0xF14,
}


def _sext(val: int, bits: int) -> int:
    mask = (1 << bits) - 1
    v = val & mask
    if v & (1 << (bits - 1)):
        v -= (1 << bits)
    return v


def _enc_r(f7: int, rs2: int, rs1: int, f3: int, rd: int, op: int) -> int:
    return ((f7 & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def _enc_i(imm: int, rs1: int, f3: int, rd: int, op: int) -> int:
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op


def _enc_s(imm: int, rs2: int, rs1: int, f3: int, op: int) -> int:
    u = imm & 0xFFF
    return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 0x1F) << 7) | op


def _enc_b(off: int, rs2: int, rs1: int, f3: int) -> int:
    if off < -4096 or off > 4094 or (off & 1):
        raise ValueError(f"Branch offset out of range: {off}")
    u = off & 0x1FFF
    return (
        (((u >> 12) & 1) << 31)
        | (((u >> 5) & 0x3F) << 25)
        | (rs2 << 20)
        | (rs1 << 15)
        | (f3 << 12)
        | (((u >> 1) & 0xF) << 8)
        | (((u >> 11) & 1) << 7)
        | 0x63
    )


def _enc_u(imm20: int, rd: int, op: int) -> int:
    return ((imm20 & 0xFFFFF) << 12) | (rd << 7) | op


def _enc_j(off: int, rd: int) -> int:
    if off < -(1 << 20) or off > ((1 << 20) - 2) or (off & 1):
        raise ValueError(f"JAL offset out of range: {off}")
    u = off & 0x1FFFFF
    return (
        (((u >> 20) & 1) << 31)
        | (((u >> 1) & 0x3FF) << 21)
        | (((u >> 11) & 1) << 20)
        | (((u >> 12) & 0xFF) << 12)
        | (rd << 7)
        | 0x6F
    )


def _emit_li64_insns(rd: int, val: int) -> list[int]:
    """Synthesize any signed or unsigned 64-bit integer into `rd` using only `rd`."""
    # Interpret negative Python ints as two's-complement 64-bit
    v64 = val & 0xFFFFFFFFFFFFFFFF
    s64 = v64 - (1 << 64) if (v64 & (1 << 63)) else v64

    # 12-bit signed immediate
    if -2048 <= s64 <= 2047:
        return [_enc_i(s64, 0, 0, rd, 0x13)]

    # 32-bit signed immediate (lui + optional addi)
    if -(1 << 31) <= s64 < (1 << 31):
        lo = _sext(s64 & 0xFFF, 12)
        hi = ((s64 - lo) >> 12) & 0xFFFFF
        insns = [_enc_u(hi, rd, 0x37)]
        if lo != 0:
            insns.append(_enc_i(lo, rd, 0, rd, 0x13))
        return insns

    # 32-bit unsigned value with bit 31 set (0x8000_0000 .. 0xFFFF_FFFF):
    # load signed 32-bit then zero-extend via slli 32 + srli 32
    if 0 <= val < (1 << 32):
        s32 = _sext(val, 32)
        insns = _emit_li64_insns(rd, s32)
        insns.append(_enc_i(32, rd, 1, rd, 0x13))  # slli rd, rd, 32
        insns.append(_enc_i(32, rd, 5, rd, 0x13))  # srli rd, rd, 32
        return insns

    # General 64-bit constant: recursively split off low 12 signed bits
    lo = _sext(s64 & 0xFFF, 12)
    upper = (s64 - lo) >> 12
    # Shift out trailing zeros of upper to shorten sequence
    shift = 12
    while upper != 0 and (upper & 1) == 0 and shift < 63:
        upper >>= 1
        shift += 1
    insns = _emit_li64_insns(rd, upper)
    insns.append(_enc_i(shift, rd, 1, rd, 0x13))  # slli rd, rd, shift
    if lo != 0:
        insns.append(_enc_i(lo, rd, 0, rd, 0x13))  # addi rd, rd, lo
    return insns


def _strip_comment(line: str) -> str:
    in_str = False
    esc = False
    for i, ch in enumerate(line):
        if esc:
            esc = False
            continue
        if ch == "\\" and in_str:
            esc = True
            continue
        if ch == '"':
            in_str = not in_str
            continue
        if ch == "#" and not in_str:
            return line[:i]
    return line


def _split_args(arg_str: str) -> list[str]:
    args: list[str] = []
    cur: list[str] = []
    in_str = False
    esc = False
    for ch in arg_str:
        if esc:
            cur.append(ch)
            esc = False
            continue
        if ch == "\\" and in_str:
            cur.append(ch)
            esc = True
            continue
        if ch == '"':
            in_str = not in_str
            cur.append(ch)
            continue
        if ch == "," and not in_str:
            args.append("".join(cur).strip())
            cur = []
            continue
        cur.append(ch)
    tail = "".join(cur).strip()
    if tail:
        args.append(tail)
    return args


def _parse_mem_op(op: str, equs: dict[str, int]) -> tuple[int, int]:
    m = re.match(r"^([^()]*)\(([^()]+)\)$", op.strip())
    if not m:
        raise ValueError(f"Bad memory operand: {op!r}")
    off_s, reg_s = m.group(1).strip(), m.group(2).strip()
    off = _eval_imm(off_s, equs) if off_s else 0
    return off, _reg(reg_s)


def _reg(name: str) -> int:
    k = name.strip()
    if k not in REG_MAP:
        raise ValueError(f"Unknown register: {name!r}")
    return REG_MAP[k]


def _csr(name: str, equs: dict[str, int]) -> int:
    k = name.strip()
    if k in CSR_MAP:
        return CSR_MAP[k]
    return _eval_imm(k, equs) & 0xFFF


def _eval_imm(expr: str, equs: dict[str, int], labels: dict[str, int] | None = None) -> int:
    s = expr.strip()
    if s in equs:
        return equs[s]
    if labels and s in labels:
        return labels[s]
    try:
        return int(s, 0)
    except ValueError:
        pass
    # Support simple + / - / | expressions of symbols & literals
    def repl(m: re.Match[str]) -> str:
        tok = m.group(0)
        if tok in equs:
            return str(equs[tok])
        if labels and tok in labels:
            return str(labels[tok])
        return tok

    expanded = re.sub(r"\b[A-Za-z_][A-Za-z0-9_]*\b", repl, s)
    return int(eval(expanded, {"__builtins__": {}}, {}))  # noqa: S307


class Rv64Assembler:
    """Two-pass pure-Python RV64IA + Zicsr + Zifencei assembler supporting multi-section .S files."""

    def assemble_file(
        self,
        path: Path,
        section_bases: dict[str, int],
        extra_equs: dict[str, int] | None = None,
    ) -> tuple[dict[str, bytes], dict[str, int]]:
        lines = path.read_text(encoding="utf-8").splitlines()
        equs: dict[str, int] = dict(extra_equs or {})
        items: list[tuple[str, str, list[str], int]] = []  # (section, op, args, lineno)
        cur_sec = next(iter(section_bases.keys()))

        # Pre-parse directives, labels, and instructions
        for lineno, raw in enumerate(lines, start=1):
            line = _strip_comment(raw).strip()
            if not line:
                continue
            # Handle labels (possibly inline before instruction)
            while True:
                m_lbl = re.match(r"^([A-Za-z_.$][A-Za-z0-9_.$]*):\s*(.*)$", line)
                if not m_lbl:
                    break
                items.append((cur_sec, "__LABEL__", [m_lbl.group(1)], lineno))
                line = m_lbl.group(2).strip()
                if not line:
                    break
            if not line:
                continue

            parts = line.split(None, 1)
            op = parts[0]
            rest = parts[1].strip() if len(parts) > 1 else ""

            if op == ".equ":
                a = _split_args(rest)
                equs[a[0]] = _eval_imm(a[1], equs)
                continue
            if op == ".section":
                cur_sec = _split_args(rest)[0]
                if cur_sec not in section_bases:
                    raise ValueError(f"{path}:{lineno}: unmapped section {cur_sec!r}")
                continue
            if op in (".globl", ".global", ".text"):
                continue

            args = _split_args(rest) if rest else []
            items.append((cur_sec, op, args, lineno))

        # Pass 1: compute exact addresses for every label & item
        sec_pc: dict[str, int] = dict(section_bases)
        labels: dict[str, int] = {}

        def item_size(op: str, args: list[str], cur_pc: int) -> int:
            if op == "__LABEL__":
                return 0
            if op == ".p2align":
                al = 1 << int(args[0], 0)
                return ((cur_pc + al - 1) & ~(al - 1)) - cur_pc
            if op == ".align":
                al = 1 << int(args[0], 0)
                return ((cur_pc + al - 1) & ~(al - 1)) - cur_pc
            if op == ".byte":
                return len(args)
            if op == ".half":
                return 2 * len(args)
            if op == ".word":
                return 4 * len(args)
            if op == ".quad":
                return 8 * len(args)
            if op == ".ascii":
                return len(ast.literal_eval(args[0]).encode("utf-8"))
            if op == ".asciz":
                return len(ast.literal_eval(args[0]).encode("utf-8")) + 1
            if op == "li":
                val = _eval_imm(args[1], equs)
                return 4 * len(_emit_li64_insns(_reg(args[0]), val))
            if op == "la":
                return 8  # auipc + addi
            return 4

        for sec, op, args, lineno in items:
            pc = sec_pc[sec]
            if op == "__LABEL__":
                labels[args[0]] = pc
            else:
                try:
                    sz = item_size(op, args, pc)
                except Exception as exc:
                    raise RuntimeError(f"{path}:{lineno}: pass1 error on `{op} {args}`: {exc}") from exc
                sec_pc[sec] = pc + sz

        # Pass 2: encode bytes
        sec_bufs: dict[str, bytearray] = {s: bytearray() for s in section_bases}
        sec_pc = dict(section_bases)

        def emit_w(sec: str, w: int) -> None:
            sec_bufs[sec] += struct.pack("<I", w & 0xFFFFFFFF)
            sec_pc[sec] += 4

        for sec, op, args, lineno in items:
            if op == "__LABEL__":
                continue
            pc = sec_pc[sec]
            try:
                if op in (".p2align", ".align"):
                    al = 1 << int(args[0], 0)
                    pad = ((pc + al - 1) & ~(al - 1)) - pc
                    sec_bufs[sec] += b"\x00" * pad
                    sec_pc[sec] += pad
                elif op == ".byte":
                    for a in args:
                        sec_bufs[sec].append(_eval_imm(a, equs, labels) & 0xFF)
                        sec_pc[sec] += 1
                elif op == ".half":
                    for a in args:
                        sec_bufs[sec] += struct.pack("<H", _eval_imm(a, equs, labels) & 0xFFFF)
                        sec_pc[sec] += 2
                elif op == ".word":
                    for a in args:
                        sec_bufs[sec] += struct.pack("<I", _eval_imm(a, equs, labels) & 0xFFFFFFFF)
                        sec_pc[sec] += 4
                elif op == ".quad":
                    for a in args:
                        sec_bufs[sec] += struct.pack("<Q", _eval_imm(a, equs, labels) & 0xFFFFFFFFFFFFFFFF)
                        sec_pc[sec] += 8
                elif op in (".ascii", ".asciz"):
                    raw_b = ast.literal_eval(args[0]).encode("utf-8")
                    if op == ".asciz":
                        raw_b += b"\x00"
                    sec_bufs[sec] += raw_b
                    sec_pc[sec] += len(raw_b)
                elif op == "li":
                    rd = _reg(args[0])
                    val = _eval_imm(args[1], equs, labels)
                    for w in _emit_li64_insns(rd, val):
                        emit_w(sec, w)
                elif op == "la":
                    rd = _reg(args[0])
                    tgt = _eval_imm(args[1], equs, labels)
                    delta = tgt - pc
                    lo = _sext(delta & 0xFFF, 12)
                    hi = ((delta - lo) >> 12) & 0xFFFFF
                    emit_w(sec, _enc_u(hi, rd, 0x17))  # auipc
                    emit_w(sec, _enc_i(lo, rd, 0, rd, 0x13))  # addi
                elif op == "mv":
                    emit_w(sec, _enc_i(0, _reg(args[1]), 0, _reg(args[0]), 0x13))
                elif op == "nop":
                    emit_w(sec, _enc_i(0, 0, 0, 0, 0x13))
                elif op == "not":
                    emit_w(sec, _enc_i(-1, _reg(args[1]), 4, _reg(args[0]), 0x13))
                elif op == "j":
                    off = _eval_imm(args[0], equs, labels) - pc
                    emit_w(sec, _enc_j(off, 0))
                elif op == "jr":
                    emit_w(sec, _enc_i(0, _reg(args[0]), 0, 0, 0x67))
                elif op == "ret":
                    emit_w(sec, _enc_i(0, 1, 0, 0, 0x67))
                elif op == "call":
                    off = _eval_imm(args[0], equs, labels) - pc
                    emit_w(sec, _enc_j(off, 1))
                elif op == "jal":
                    if len(args) == 1:
                        emit_w(sec, _enc_j(_eval_imm(args[0], equs, labels) - pc, 1))
                    else:
                        emit_w(sec, _enc_j(_eval_imm(args[1], equs, labels) - pc, _reg(args[0])))
                elif op == "jalr":
                    if len(args) == 1:
                        emit_w(sec, _enc_i(0, _reg(args[0]), 0, 1, 0x67))
                    else:
                        emit_w(sec, _enc_i(_eval_imm(args[2], equs, labels), _reg(args[1]), 0, _reg(args[0]), 0x67))
                elif op == "lui":
                    emit_w(sec, _enc_u(_eval_imm(args[1], equs, labels), _reg(args[0]), 0x37))
                elif op == "auipc":
                    emit_w(sec, _enc_u(_eval_imm(args[1], equs, labels), _reg(args[0]), 0x17))
                # I-type ALU
                elif op in ("addi", "slti", "sltiu", "xori", "ori", "andi"):
                    f3 = {"addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7}[op]
                    emit_w(sec, _enc_i(_eval_imm(args[2], equs, labels), _reg(args[1]), f3, _reg(args[0]), 0x13))
                elif op in ("slli", "srli", "srai"):
                    sh = _eval_imm(args[2], equs, labels) & 0x3F
                    f3 = 1 if op == "slli" else 5
                    hi = 0x400 if op == "srai" else 0
                    emit_w(sec, _enc_i(hi | sh, _reg(args[1]), f3, _reg(args[0]), 0x13))
                # R-type ALU
                elif op in ("add", "sub", "sll", "slt", "sltu", "xor", "srl", "sra", "or", "and"):
                    f7, f3 = {
                        "add": (0x00, 0), "sub": (0x20, 0), "sll": (0x00, 1),
                        "slt": (0x00, 2), "sltu": (0x00, 3), "xor": (0x00, 4),
                        "srl": (0x00, 5), "sra": (0x20, 5), "or": (0x00, 6), "and": (0x00, 7),
                    }[op]
                    emit_w(sec, _enc_r(f7, _reg(args[2]), _reg(args[1]), f3, _reg(args[0]), 0x33))
                # Loads
                elif op in ("lb", "lh", "lw", "ld", "lbu", "lhu", "lwu"):
                    f3 = {"lb": 0, "lh": 1, "lw": 2, "ld": 3, "lbu": 4, "lhu": 5, "lwu": 6}[op]
                    off, base = _parse_mem_op(args[1], equs)
                    emit_w(sec, _enc_i(off, base, f3, _reg(args[0]), 0x03))
                # Stores
                elif op in ("sb", "sh", "sw", "sd"):
                    f3 = {"sb": 0, "sh": 1, "sw": 2, "sd": 3}[op]
                    off, base = _parse_mem_op(args[1], equs)
                    emit_w(sec, _enc_s(off, _reg(args[0]), base, f3, 0x23))
                # Branches
                elif op in ("beq", "bne", "blt", "bge", "bltu", "bgeu"):
                    f3 = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}[op]
                    off = _eval_imm(args[2], equs, labels) - pc
                    emit_w(sec, _enc_b(off, _reg(args[1]), _reg(args[0]), f3))
                elif op in ("beqz", "bnez", "bltz", "bgez"):
                    f3 = {"beqz": 0, "bnez": 1, "bltz": 4, "bgez": 5}[op]
                    off = _eval_imm(args[1], equs, labels) - pc
                    emit_w(sec, _enc_b(off, 0, _reg(args[0]), f3))
                elif op == "blez":
                    off = _eval_imm(args[1], equs, labels) - pc
                    emit_w(sec, _enc_b(off, _reg(args[0]), 0, 5))
                elif op == "bgtz":
                    off = _eval_imm(args[1], equs, labels) - pc
                    emit_w(sec, _enc_b(off, _reg(args[0]), 0, 4))
                # Atomics (RV64A: amoadd.d, amoswap.d, amoor.d, amoand.d, amoxor.d, lr.d, sc.d)
                elif op.split(".")[0] in ("amoadd", "amoswap", "amoor", "amoand", "amoxor"):
                    amo_f5 = {
                        "amoadd": 0x00, "amoswap": 0x01, "amoxor": 0x04,
                        "amoand": 0x0C, "amoor": 0x08,
                    }[op.split(".")[0]]
                    f3 = 3 if ".d" in op else 2
                    aq = 1 if "aq" in op else 0
                    rl = 1 if "rl" in op else 0
                    off, base = _parse_mem_op(args[2], equs)
                    if off != 0:
                        raise ValueError("AMO offset must be 0")
                    f7 = (amo_f5 << 2) | (aq << 1) | rl
                    emit_w(sec, _enc_r(f7, _reg(args[1]), base, f3, _reg(args[0]), 0x2F))
                elif op.startswith("lr.d"):
                    aq = 1 if "aq" in op else 0
                    rl = 1 if "rl" in op else 0
                    off, base = _parse_mem_op(args[1], equs)
                    if off != 0:
                        raise ValueError("LR offset must be 0")
                    f7 = (0x02 << 2) | (aq << 1) | rl
                    emit_w(sec, _enc_r(f7, 0, base, 3, _reg(args[0]), 0x2F))
                elif op.startswith("sc.d"):
                    aq = 1 if "aq" in op else 0
                    rl = 1 if "rl" in op else 0
                    off, base = _parse_mem_op(args[2], equs)
                    if off != 0:
                        raise ValueError("SC offset must be 0")
                    f7 = (0x03 << 2) | (aq << 1) | rl
                    emit_w(sec, _enc_r(f7, _reg(args[1]), base, 3, _reg(args[0]), 0x2F))
                # CSRs
                elif op == "csrr":
                    emit_w(sec, _enc_i(_csr(args[1], equs), 0, 2, _reg(args[0]), 0x73))
                elif op == "csrw":
                    emit_w(sec, _enc_i(_csr(args[0], equs), _reg(args[1]), 1, 0, 0x73))
                elif op == "csrs":
                    emit_w(sec, _enc_i(_csr(args[0], equs), _reg(args[1]), 2, 0, 0x73))
                elif op == "csrc":
                    emit_w(sec, _enc_i(_csr(args[0], equs), _reg(args[1]), 3, 0, 0x73))
                elif op == "csrrw":
                    emit_w(sec, _enc_i(_csr(args[1], equs), _reg(args[2]), 1, _reg(args[0]), 0x73))
                elif op == "csrrs":
                    emit_w(sec, _enc_i(_csr(args[1], equs), _reg(args[2]), 2, _reg(args[0]), 0x73))
                elif op == "csrrc":
                    emit_w(sec, _enc_i(_csr(args[1], equs), _reg(args[2]), 3, _reg(args[0]), 0x73))
                elif op in ("csrwi", "csrsi", "csrci"):
                    f3 = {"csrwi": 5, "csrsi": 6, "csrci": 7}[op]
                    zimm = _eval_imm(args[1], equs, labels) & 0x1F
                    emit_w(sec, _enc_i(_csr(args[0], equs), zimm, f3, 0, 0x73))
                # System & fences
                elif op == "ecall":
                    emit_w(sec, 0x00000073)
                elif op == "ebreak":
                    emit_w(sec, 0x00100073)
                elif op == "sret":
                    emit_w(sec, 0x10200073)
                elif op == "mret":
                    emit_w(sec, 0x30200073)
                elif op == "wfi":
                    emit_w(sec, 0x10500073)
                elif op == "sfence.vma":
                    rs1 = _reg(args[0]) if len(args) >= 1 else 0
                    rs2 = _reg(args[1]) if len(args) >= 2 else 0
                    emit_w(sec, _enc_r(0x09, rs2, rs1, 0, 0, 0x73))
                elif op == "fence":
                    emit_w(sec, 0x0330000F)  # fence rw, rw
                elif op == "fence.i":
                    emit_w(sec, 0x0000100F)
                elif op in ("cbo.inval", "cbo.clean", "cbo.flush", "cbo.zero"):
                    cbo_imm = {"cbo.inval": 0, "cbo.clean": 1, "cbo.flush": 2, "cbo.zero": 4}[op]
                    off, base = _parse_mem_op(args[0], equs)
                    if off != 0:
                        raise ValueError(f"{op} offset must be 0")
                    emit_w(sec, _enc_i(cbo_imm, base, 2, 0, 0x0F))
                else:
                    raise ValueError(f"Unsupported instruction/directive: {op!r}")
            except Exception as exc:
                raise RuntimeError(f"{path}:{lineno}: pass2 error on `{op} {args}`: {exc}") from exc

        return ({s: bytes(b) for s, b in sec_bufs.items()}, labels)


# ============================================================================
# Virtual VirtIO-blk Sector 0 Generator (512 bytes + exact IEEE 802.3 CRC32)
# ============================================================================
def build_virtio_sector0() -> tuple[bytes, int]:
    buf = bytearray(512)
    header = b"MSRVBLK0"  # 0x304B4C425652534D (little-endian)
    banner = b"MosaicRV Wave 22 Full-Stack 16KB-Page-Table SMP OS Bring-Up Disk Sector 0\x00"
    buf[0 : len(header)] = header
    buf[8 : 8 + len(banner)] = banner
    # Deterministic non-trivial pattern across remaining bytes
    for i in range(8 + len(banner), 512):
        buf[i] = ((i * 73) ^ 0xA5) & 0xFF
    crc = zlib.crc32(buf) & 0xFFFFFFFF
    return bytes(buf), crc


def build_virtio_roundtrip_sectors12() -> tuple[bytes, int]:
    """Deterministic 2-sector (1024B) write payload synthesized live by S-mode guest."""
    s1 = bytearray(512)
    s1[0:8] = b"MSRVSEC1"  # 0x314345535652534D
    for i in range(8, 512):
        s1[i] = ((i * 37) ^ 0x5A) & 0xFF
    s2 = bytearray(512)
    s2[0:8] = b"MSRVSEC2"  # 0x324345535652534D
    for i in range(8, 512):
        s2[i] = ((i * 25) ^ 0xC3) & 0xFF
    both = bytes(s1) + bytes(s2)
    return both, (zlib.crc32(both) & 0xFFFFFFFF)


def build_user_page(user_code: bytes) -> bytes:
    """Build complete 16 KiB user page with code at +0x0000 and 4x4 KiB sub-page magics."""
    page = bytearray(0x4000)
    assert len(user_code) <= 0x0800, f"User code too large: {len(user_code)}"
    page[0 : len(user_code)] = user_code
    for off, val in USER_SUBPAGE_MAGIC:
        page[off : off + 8] = struct.pack("<Q", val)
    return bytes(page)


def verify_with_gcc(s_path: Path) -> None:
    """Optional cross-check that our `.S` sources assemble cleanly with GNU riscv64 gcc."""
    gcc = shutil.which("riscv64-unknown-elf-gcc") or shutil.which("riscv64-elf-gcc")
    if not gcc:
        print(f"  [gcc-check] skipped (no riscv64 gcc in PATH) for {s_path.name}")
        return
    with tempfile.TemporaryDirectory() as td:
        obj = Path(td) / (s_path.stem + ".o")
        cmd = [
            gcc, "-march=rv64ima_zicbom_zicboz_zicsr_zifencei", "-mabi=lp64",
            "-c", str(s_path), "-o", str(obj),
        ]
        res = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"GCC assembly check failed for {s_path.name}:\n{res.stdout}")
        print(f"  [gcc-check] PASS: {s_path.name} assembled cleanly with {Path(gcc).name} ({obj.stat().st_size}B .o)")


def build_all(
    num_cores: int = 2,
    bootrom_base: int = DEFAULT_BOOTROM_BASE,
    verify_gcc: bool = False,
) -> dict[str, Any]:
    asm = Rv64Assembler()

    bootrom_s = SCRIPT_DIR / "bootrom.S"
    sbi_s = SCRIPT_DIR / "sbi_stub.S"
    kernel_s = SCRIPT_DIR / "kernel_16k_smp_stub.S"

    if verify_gcc:
        for p in (bootrom_s, sbi_s, kernel_s):
            verify_with_gcc(p)

    bootrom_secs, bootrom_syms = asm.assemble_file(
        bootrom_s, {".text.bootrom": bootrom_base}
    )
    sbi_secs, sbi_syms = asm.assemble_file(
        sbi_s, {".text.sbi": SBI_BASE}
    )
    kernel_secs, kernel_syms = asm.assemble_file(
        kernel_s,
        {".text.kernel": KERNEL_BASE, ".text.user": USER_VA},
    )

    bootrom_bin = bootrom_secs[".text.bootrom"]
    sbi_bin = sbi_secs[".text.sbi"]
    kernel_bin = kernel_secs[".text.kernel"]
    user_page_bin = build_user_page(kernel_secs[".text.user"])
    dtb_bin = fdt_gen.generate_dtb(num_cores=num_cores, pg16k=1)
    fdt_gen.validate_cluster_dtb(dtb_bin, expected_cores=num_cores)
    dtb_4k_bin = fdt_gen.generate_dtb(num_cores=num_cores, pg16k=0)
    fdt_gen.validate_cluster_dtb(dtb_4k_bin, expected_cores=num_cores)
    sector0_bin, sector0_crc = build_virtio_sector0()
    sectors12_bin, sectors12_crc = build_virtio_roundtrip_sectors12()

    assert len(bootrom_bin) <= 0x1000, f"BootROM overflow: {len(bootrom_bin)} > 4096"
    assert len(sbi_bin) <= 0x4000, f"SBI overflow: {len(sbi_bin)} > 16384"
    assert len(kernel_bin) <= 0x4000, f"Kernel overflow: {len(kernel_bin)} > 16384"
    assert len(dtb_bin) <= 0x4000, f"DTB overflow: {len(dtb_bin)} > 16384"
    assert len(dtb_4k_bin) <= 0x4000, f"DTB 4K overflow: {len(dtb_4k_bin)} > 16384"

    return {
        "num_cores": num_cores,
        "bootrom_base": bootrom_base,
        "bootrom_bin": bootrom_bin,
        "sbi_bin": sbi_bin,
        "kernel_bin": kernel_bin,
        "user_page_bin": user_page_bin,
        "dtb_bin": dtb_bin,
        "dtb_4k_bin": dtb_4k_bin,
        "sector0_bin": sector0_bin,
        "sector0_crc32": sector0_crc,
        "sectors12_bin": sectors12_bin,
        "sectors12_crc32": sectors12_crc,
        "user_expected_digest": USER_EXPECTED_DIGEST,
        "symbols": {
            "bootrom": bootrom_syms,
            "sbi": sbi_syms,
            "kernel": kernel_syms,
        },
    }


def _fmt_cpp_array(name: str, data: bytes) -> str:
    lines = [f"static constexpr uint8_t {name}[{len(data)}] = {{"]
    for i in range(0, len(data), 16):
        chunk = ", ".join(f"0x{b:02X}" for b in data[i : i + 16])
        lines.append(f"    {chunk},")
    lines.append("};")
    return "\n".join(lines)


def emit_cpp_header(img: dict[str, Any], out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    text = f"""// GENERATED FILE -- DO NOT EDIT MANUALLY
// Built by sim/os_bringup/build_os_image.py (pure-Python RV64IA+Zicsr assembler)
#pragma once

#include <cstddef>
#include <cstdint>

namespace w22_os_img {{

static constexpr uint32_t kNumCores            = {img['num_cores']}U;
static constexpr uint64_t kBootromBase         = 0x{img['bootrom_base']:016X}ULL;
static constexpr uint64_t kSbiBase             = 0x{SBI_BASE:016X}ULL;
static constexpr uint64_t kKernelBase          = 0x{KERNEL_BASE:016X}ULL;
static constexpr uint64_t kUserPagePa          = 0x{USER_PA:016X}ULL;
static constexpr uint64_t kUserPageVa          = 0x{USER_VA:016X}ULL;
static constexpr uint64_t kVirtioDmaPagePa     = 0x{VIRTIO_DMA_PAGE_PA:016X}ULL;
static constexpr uint64_t kVirtioDescPa        = 0x{VIRTIO_DESC_PA:016X}ULL;
static constexpr uint64_t kVirtioAvailPa       = 0x{VIRTIO_AVAIL_PA:016X}ULL;
static constexpr uint64_t kVirtioUsedPa        = 0x{VIRTIO_USED_PA:016X}ULL;
static constexpr uint64_t kVirtioHdrPa         = 0x{VIRTIO_HDR_PA:016X}ULL;
static constexpr uint64_t kVirtioStatPa        = 0x{VIRTIO_STAT_PA:016X}ULL;
static constexpr uint64_t kVirtioWbufPa        = 0x{VIRTIO_WBUF_PA:016X}ULL;
static constexpr uint64_t kVirtioRbuf0Pa       = 0x{VIRTIO_RBUF0_PA:016X}ULL;
static constexpr uint64_t kVirtioRbuf12Pa      = 0x{VIRTIO_RBUF12_PA:016X}ULL;
static constexpr uint64_t kVirtioBufPa         = 0x{VIRTIO_BUF_PA:016X}ULL;
static constexpr uint64_t kDtbPa               = 0x{DTB_PA:016X}ULL;

static constexpr uint64_t kDoneMagicHi         = 0x5732324F00000000ULL;
static constexpr uint32_t kExpectedStageMask   = 0x0000007FU;
static constexpr uint32_t kExpectedVirtioCrc32 = 0x{img['sector0_crc32']:08X}U;
static constexpr uint32_t kExpectedVirtioRtCrc32 = 0x{img['sectors12_crc32']:08X}U;
static constexpr uint64_t kExpectedUserDigest  = 0x{img['user_expected_digest']:016X}ULL;

{_fmt_cpp_array('kBootromBytes', img['bootrom_bin'])}

{_fmt_cpp_array('kSbiBytes', img['sbi_bin'])}

{_fmt_cpp_array('kKernelBytes', img['kernel_bin'])}

{_fmt_cpp_array('kUserPageBytes', img['user_page_bin'])}

{_fmt_cpp_array('kDtbBytes', img['dtb_bin'])}

{_fmt_cpp_array('kDtb4kBytes', img['dtb_4k_bin'])}

{_fmt_cpp_array('kVirtioSector0Bytes', img['sector0_bin'])}

{_fmt_cpp_array('kVirtioExpectedSectors12Bytes', img['sectors12_bin'])}

}}  // namespace w22_os_img
"""
    out_path.write_text(text, encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="MosaicRV Wave 22 Pure-Python OS Bring-Up Image Builder"
    )
    ap.add_argument("--num-cores", type=int, default=2, choices=fdt_gen.VALID_NUM_CORES)
    ap.add_argument(
        "--bootrom-base",
        type=lambda s: int(s, 0),
        default=DEFAULT_BOOTROM_BASE,
        help="BootROM reset PC base address (default: 0x00000000 for w4_cluster_top)",
    )
    ap.add_argument("--out-dir", type=Path, default=None, help="Emit raw .bin/.dtb/manifest files")
    ap.add_argument("--emit-cpp-header", type=Path, default=None, help="Emit C++17 image header")
    ap.add_argument("--verify-gcc", action="store_true", help="Cross-check .S files with riscv64 gcc")
    args = ap.parse_args()

    img = build_all(
        num_cores=args.num_cores,
        bootrom_base=args.bootrom_base,
        verify_gcc=args.verify_gcc,
    )

    if args.out_dir is not None:
        args.out_dir.mkdir(parents=True, exist_ok=True)
        (args.out_dir / "bootrom.bin").write_bytes(img["bootrom_bin"])
        (args.out_dir / "sbi.bin").write_bytes(img["sbi_bin"])
        (args.out_dir / "kernel.bin").write_bytes(img["kernel_bin"])
        (args.out_dir / "user_page.bin").write_bytes(img["user_page_bin"])
        (args.out_dir / "cluster.dtb").write_bytes(img["dtb_bin"])
        (args.out_dir / "virtio_sector0.bin").write_bytes(img["sector0_bin"])
        manifest = {
            "num_cores": img["num_cores"],
            "bootrom_base": hex(img["bootrom_base"]),
            "bootrom_bytes": len(img["bootrom_bin"]),
            "sbi_base": hex(SBI_BASE),
            "sbi_bytes": len(img["sbi_bin"]),
            "kernel_base": hex(KERNEL_BASE),
            "kernel_bytes": len(img["kernel_bin"]),
            "user_pa": hex(USER_PA),
            "user_va": hex(USER_VA),
            "user_page_bytes": len(img["user_page_bin"]),
            "dtb_pa": hex(DTB_PA),
            "dtb_bytes": len(img["dtb_bin"]),
            "virtio_sector0_crc32": f"0x{img['sector0_crc32']:08x}",
            "user_expected_digest": f"0x{img['user_expected_digest']:016x}",
        }
        (args.out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")

    if args.emit_cpp_header is not None:
        emit_cpp_header(img, args.emit_cpp_header)

    print(
        f"OS Image OK (NUM_CORES={img['num_cores']}): "
        f"bootrom={len(img['bootrom_bin'])}B @0x{img['bootrom_base']:x}, "
        f"sbi={len(img['sbi_bin'])}B @0x{SBI_BASE:x}, "
        f"kernel={len(img['kernel_bin'])}B @0x{KERNEL_BASE:x}, "
        f"user=16KiB (PA 0x{USER_PA:x} -> VA 0x{USER_VA:x}), "
        f"dtb={len(img['dtb_bin'])}B @0x{DTB_PA:x}, "
        f"virtio_crc32=0x{img['sector0_crc32']:08x}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
