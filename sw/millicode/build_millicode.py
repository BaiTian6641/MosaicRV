#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/millicode/build_millicode.py -- W4 Chimera-Omni v3.1 Phase 5A
Write-Locked <= 16 KiB Native RV64 Millicode ROM Builder, Table Generator,
and Castagnoli CRC-32C Signer.

Generates:
  - sw/millicode/x87_tables.h            (150-digit exact Q2.126 & 256b tables)
  - sw/millicode/millicode_v31.bin       (<= 16,384 B CRC-32C signed flat ROM)
  - sw/millicode/millicode_v31_rom.h     (C/C++ array header for TB / firmware)
  - sw/millicode/millicode_v31_manifest.json (exact routine & table byte sizes)
"""

from __future__ import annotations

import argparse
import decimal
from decimal import Decimal
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

# ============================================================================
# 150-digit Pure-Python Decimal Mathematical Primitives (Zero External Deps)
# ============================================================================
PREC = 160
decimal.getcontext().prec = PREC


def dec_atan_small(x: Decimal) -> Decimal:
    """High-precision atan(x) for |x| <= 1/5 using Taylor series."""
    x2 = x * x
    term = x
    total = x
    k = 1
    eps = Decimal(10) ** (-(PREC - 8))
    while True:
        term = -term * x2
        add = term / (2 * k + 1)
        if abs(add) < eps:
            break
        total += add
        k += 1
    return total


def dec_pi() -> Decimal:
    """Machin's formula: pi/4 = 4*atan(1/5) - atan(1/239) to 150+ digits."""
    return Decimal(4) * (
        Decimal(4) * dec_atan_small(Decimal(1) / Decimal(5))
        - dec_atan_small(Decimal(1) / Decimal(239))
    )


def dec_sin(x: Decimal) -> Decimal:
    """High-precision sin(x) for |x| <= pi/2."""
    x2 = x * x
    term = x
    total = x
    k = 1
    eps = Decimal(10) ** (-(PREC - 8))
    while True:
        term = -term * x2 / Decimal((2 * k) * (2 * k + 1))
        if abs(term) < eps:
            break
        total += term
        k += 1
    return total


def dec_atan(x: Decimal) -> Decimal:
    """High-precision atan(x) for x in [0, 1] using half-angle reduction."""
    # Reduce x -> x / (1 + sqrt(1 + x^2)) four times so |x| < 1/16
    y = x
    for _ in range(4):
        y = y / (Decimal(1) + (Decimal(1) + y * y).sqrt())
    return Decimal(16) * dec_atan_small(y)


def dec_exp(x: Decimal) -> Decimal:
    """High-precision exp(x) for |x| <= 2 using Taylor series."""
    term = Decimal(1)
    total = Decimal(1)
    k = 1
    eps = Decimal(10) ** (-(PREC - 8))
    while True:
        term = term * x / Decimal(k)
        if abs(term) < eps:
            break
        total += term
        k += 1
    return total


def dec_ln(x: Decimal) -> Decimal:
    """High-precision ln(x) for x in [0.5, 2.0] via 2*atanh((x-1)/(x+1))."""
    # Take square roots 4 times so x is very close to 1
    y = x
    for _ in range(4):
        y = y.sqrt()
    u = (y - Decimal(1)) / (y + Decimal(1))
    u2 = u * u
    term = u
    total = u
    k = 1
    eps = Decimal(10) ** (-(PREC - 8))
    while True:
        term = term * u2
        add = term / Decimal(2 * k + 1)
        if abs(add) < eps:
            break
        total += add
        k += 1
    return Decimal(32) * total


def round_to_int(val: Decimal) -> int:
    """Round Decimal to nearest integer (round half to even)."""
    return int(val.to_integral_value(rounding=decimal.ROUND_HALF_EVEN))


def to_u128_q(val: Decimal, frac_bits: int) -> tuple[int, int]:
    """Convert non-negative Decimal to (hi64, lo64) in fixed-point with frac_bits."""
    scaled = round_to_int(val * Decimal(1 << frac_bits))
    assert 0 <= scaled < (1 << 128), f"Q-format overflow: {val}"
    return (scaled >> 64) & 0xFFFFFFFFFFFFFFFF, scaled & 0xFFFFFFFFFFFFFFFF


def to_u64_q(val: Decimal, frac_bits: int) -> int:
    scaled = round_to_int(val * Decimal(1 << frac_bits))
    assert 0 <= scaled < (1 << 64), f"Q64 overflow: {val}"
    return scaled


def generate_tables_header(out_path: Path) -> None:
    """Generate sw/millicode/x87_tables.h with 150-digit exact constants."""
    pi = dec_pi()
    ln2 = dec_ln(Decimal(2))
    two_over_ln2 = Decimal(2) / ln2
    inv_ln2 = Decimal(1) / ln2

    # Verify self-consistency to 140 digits
    assert abs(dec_sin(pi / Decimal(2)) - Decimal(1)) < Decimal(10) ** -140
    assert abs(dec_exp(ln2) - Decimal(2)) < Decimal(10) ** -140
    assert abs(dec_atan(Decimal(1)) - pi / Decimal(4)) < Decimal(10) ** -140

    # 1. 256-bit INV_PI_128 = round((128 / pi) * 2^250), little-endian 4 x u64
    inv_pi_128_int = round_to_int((Decimal(128) / pi) * Decimal(1 << 250))
    assert (1 << 255) <= inv_pi_128_int < (1 << 256)
    inv_pi_words = [(inv_pi_128_int >> (64 * i)) & 0xFFFFFFFFFFFFFFFF for i in range(4)]

    # 2. Normalized pi/2 in Q1.127 (bit 127 = 1, representing [1, 2))
    #    Note: pi/128 = (pi/2) * 2^-6!
    pi2_q127 = to_u128_q(pi / Decimal(2), 127)

    # 3. Common constants in Q2.126 (1.0 == 1 << 126)
    pi_q126 = to_u128_q(pi, 126)
    pi2_q126 = to_u128_q(pi / Decimal(2), 126)
    pi4_q126 = to_u128_q(pi / Decimal(4), 126)
    pi34_q126 = to_u128_q(Decimal(3) * pi / Decimal(4), 126)
    ln2_q126 = to_u128_q(ln2, 126)
    ln2_q128 = to_u128_q(ln2, 128)          # ln2 in [0.5, 1) -> Q0.128 (MSB=0.5)
    two_over_ln2_q126 = to_u128_q(two_over_ln2, 126)
    inv_ln2_q126 = to_u128_q(inv_ln2, 126)

    # 4. SIN_TAB[65]: sin(k * pi / 128) in Q2.126 (k = 0..64)
    sin_tab = [to_u128_q(dec_sin(Decimal(k) * pi / Decimal(128)), 126) for k in range(65)]

    # 5. ATAN_TAB[33]: atan(i / 32) in Q2.126 (i = 0..32)
    atan_tab = [to_u128_q(dec_atan(Decimal(i) / Decimal(32)), 126) for i in range(33)]

    # 6. EXP2_TAB[64]: 2^(j / 64) in Q2.126 (j = 0..63)
    exp2_tab = [to_u128_q(dec_exp(Decimal(j) * ln2 / Decimal(64)), 126) for j in range(64)]

    # 7. LOG2_TAB[64]: log2(1 + j / 64) in Q2.126 (j = 0..63)
    log2_tab = [
        to_u128_q(dec_ln(Decimal(64 + j) / Decimal(64)) / ln2, 126) for j in range(64)
    ]

    # 8. Exact Q0.64 reciprocal factorial & odd reciprocals for tiny-interval polynomials
    c_inv3 = to_u64_q(Decimal(1) / Decimal(3), 64)
    c_inv5 = to_u64_q(Decimal(1) / Decimal(5), 64)
    c_inv6 = to_u64_q(Decimal(1) / Decimal(6), 64)
    c_inv7 = to_u64_q(Decimal(1) / Decimal(7), 64)
    c_inv9 = to_u64_q(Decimal(1) / Decimal(9), 64)
    c_inv11 = to_u64_q(Decimal(1) / Decimal(11), 64)
    c_inv24 = to_u64_q(Decimal(1) / Decimal(24), 64)
    c_inv120 = to_u64_q(Decimal(1) / Decimal(120), 64)
    c_inv720 = to_u64_q(Decimal(1) / Decimal(720), 64)
    c_inv5040 = to_u64_q(Decimal(1) / Decimal(5040), 64)
    c_inv40320 = to_u64_q(Decimal(1) / Decimal(40320), 64)
    c_inv362880 = to_u64_q(Decimal(1) / Decimal(362880), 64)

    lines: list[str] = [
        "/* SPDX-License-Identifier: Apache-2.0 */",
        "/* AUTO-GENERATED by sw/millicode/build_millicode.py (160-digit Decimal). */",
        "/* DO NOT EDIT MANUALLY. */",
        "#ifndef MOSAIC_W4_V31_X87_TABLES_H_",
        "#define MOSAIC_W4_V31_X87_TABLES_H_",
        "",
        "#include <stdint.h>",
        "",
        "typedef struct { uint64_t hi; uint64_t lo; } u128_pair_t;",
        "",
        "/* 256-bit (128 / pi) * 2^250, little-endian words [0]=LSW .. [3]=MSW */",
        "static const uint64_t kInvPi128_256[4] = {",
        f"    0x{inv_pi_words[0]:016X}ULL, 0x{inv_pi_words[1]:016X}ULL,",
        f"    0x{inv_pi_words[2]:016X}ULL, 0x{inv_pi_words[3]:016X}ULL,",
        "};",
        "",
        "/* Normalized pi/2 in Q1.127 (pi/128 == pi/2 * 2^-6) */",
        f"#define kPi2_Q127_HI     0x{pi2_q127[0]:016X}ULL",
        f"#define kPi2_Q127_LO     0x{pi2_q127[1]:016X}ULL",
        "",
        "/* Core constants in unified Q2.126 (1.0 == 1ULL << 62 in hi) */",
        f"#define kPi_Q126_HI      0x{pi_q126[0]:016X}ULL",
        f"#define kPi_Q126_LO      0x{pi_q126[1]:016X}ULL",
        f"#define kPi2_Q126_HI     0x{pi2_q126[0]:016X}ULL",
        f"#define kPi2_Q126_LO     0x{pi2_q126[1]:016X}ULL",
        f"#define kPi4_Q126_HI     0x{pi4_q126[0]:016X}ULL",
        f"#define kPi4_Q126_LO     0x{pi4_q126[1]:016X}ULL",
        f"#define kPi34_Q126_HI    0x{pi34_q126[0]:016X}ULL",
        f"#define kPi34_Q126_LO    0x{pi34_q126[1]:016X}ULL",
        f"#define kLn2_Q126_HI     0x{ln2_q126[0]:016X}ULL",
        f"#define kLn2_Q126_LO     0x{ln2_q126[1]:016X}ULL",
        f"#define kLn2_Q128_HI     0x{ln2_q128[0]:016X}ULL",
        f"#define kLn2_Q128_LO     0x{ln2_q128[1]:016X}ULL",
        f"#define k2OverLn2_Q126_HI 0x{two_over_ln2_q126[0]:016X}ULL",
        f"#define k2OverLn2_Q126_LO 0x{two_over_ln2_q126[1]:016X}ULL",
        f"#define kInvLn2_Q126_HI  0x{inv_ln2_q126[0]:016X}ULL",
        f"#define kInvLn2_Q126_LO  0x{inv_ln2_q126[1]:016X}ULL",
        "",
        "/* Polynomial coefficients in Q0.64 */",
        f"#define kInv3_Q64        0x{c_inv3:016X}ULL",
        f"#define kInv5_Q64        0x{c_inv5:016X}ULL",
        f"#define kInv6_Q64        0x{c_inv6:016X}ULL",
        f"#define kInv7_Q64        0x{c_inv7:016X}ULL",
        f"#define kInv9_Q64        0x{c_inv9:016X}ULL",
        f"#define kInv11_Q64       0x{c_inv11:016X}ULL",
        f"#define kInv24_Q64       0x{c_inv24:016X}ULL",
        f"#define kInv120_Q64      0x{c_inv120:016X}ULL",
        f"#define kInv720_Q64      0x{c_inv720:016X}ULL",
        f"#define kInv5040_Q64     0x{c_inv5040:016X}ULL",
        f"#define kInv40320_Q64    0x{c_inv40320:016X}ULL",
        f"#define kInv362880_Q64   0x{c_inv362880:016X}ULL",
        "",
    ]

    def emit_table(name: str, items: list[tuple[int, int]], comment: str) -> None:
        lines.append(f"/* {comment} ({len(items)} x 16B = {len(items) * 16} B) */")
        lines.append(f"static const u128_pair_t {name}[{len(items)}] = {{")
        for idx, (hi, lo) in enumerate(items):
            lines.append(f"    {{ 0x{hi:016X}ULL, 0x{lo:016X}ULL }}, /* [{idx:2d}] */")
        lines.append("};")
        lines.append("")

    emit_table("kSinTab128", sin_tab, "sin(k * pi / 128) in Q2.126, k=0..64")
    emit_table("kAtanTab32", atan_tab, "atan(i / 32) in Q2.126, i=0..32")
    emit_table("kExp2Tab64", exp2_tab, "2^(j / 64) in Q2.126, j=0..63")
    emit_table("kLog2Tab64", log2_tab, "log2(1 + j / 64) in Q2.126, j=0..63")

    lines.append("#endif /* MOSAIC_W4_V31_X87_TABLES_H_ */")
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")


# ============================================================================
# Reflected Castagnoli CRC-32C (0x82F63B78) matching W4 mosaic_chimera_ctrl.sv
# ============================================================================
def crc32c_bytes(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if (crc & 1) else 0)
    return (~crc) & 0xFFFFFFFF


def compute_millicode_crc32c(image: bytes) -> int:
    """Compute CRC-32C over entire ROM image with header.crc32c [16..19] zeroed."""
    buf = bytearray(image)
    buf[16:20] = b"\x00\x00\x00\x00"
    return crc32c_bytes(bytes(buf))


def run_cmd(cmd: list[str], cwd: Path) -> str:
    res = subprocess.run(cmd, cwd=str(cwd), capture_output=True, text=True)
    if res.returncode != 0:
        sys.stderr.write(f"CMD FAILED: {' '.join(cmd)}\n")
        if res.stdout:
            sys.stderr.write(res.stdout)
        if res.stderr:
            sys.stderr.write(res.stderr)
        raise SystemExit(res.returncode)
    return res.stdout


def build_rom(milli_dir: Path, gen_tables_only: bool = False) -> None:
    tables_h = milli_dir / "x87_tables.h"
    generate_tables_header(tables_h)
    if gen_tables_only:
        print(f"Generated {tables_h}")
        return

    # Hygiene check: 0 U+00B7 middle dots across all sw/millicode sources
    for src in sorted(milli_dir.glob("*")):
        if src.suffix in (".c", ".h", ".S", ".ld", ".py"):
            txt = src.read_text(encoding="utf-8")
            if "\u00b7" in txt:
                raise SystemExit(f"HYGIENE FAIL: U+00B7 found in {src}")

    gcc = "riscv64-elf-gcc"
    objcopy = "riscv64-elf-objcopy"
    nm = "riscv64-elf-nm"
    readelf = "riscv64-elf-readelf"

    common_flags = [
        "-march=rv64gcv_zba_zbb_zbc_zbs_zicond",
        "-mabi=lp64d",
        "-ffreestanding",
        "-fno-builtin",
        "-fno-pic",
        "-mno-relax",
        "-mcmodel=medany",
        "-fno-jump-tables",
        "-fno-asynchronous-unwind-tables",
        "-fno-unwind-tables",
        "-ffunction-sections",
        "-fdata-sections",
        "-Wall",
        "-Wextra",
        "-Werror",
        f"-I{milli_dir}",
    ]

    with tempfile.TemporaryDirectory(prefix="w4_millicode_") as td:
        tdir = Path(td)
        objs: list[Path] = []

        # Assemble entry, RVV string ops, HS-mode IDT injection
        for s_name in ("millicode_entry.S", "rvv_string_ops.S", "hs_idt_inject.S"):
            s_path = milli_dir / s_name
            o_path = tdir / (s_path.stem + ".o")
            run_cmd([gcc, *common_flags, "-c", str(s_path), "-o", str(o_path)], milli_dir)
            objs.append(o_path)

        # Compile FP80 x87 transcendentals (-Os keeps hot code in L1I & total ROM << 16 KiB)
        c_path = milli_dir / "x87_transcendentals.c"
        c_obj = tdir / "x87_transcendentals.o"
        run_cmd([gcc, *common_flags, "-Os", "-c", str(c_path), "-o", str(c_obj)], milli_dir)
        objs.append(c_obj)

        # Link freestanding ROM with zero libc / libgcc dependencies!
        elf_path = tdir / "millicode_v31.elf"
        run_cmd(
            [
                gcc,
                *common_flags,
                "-nostdlib",
                "-nostartfiles",
                "-Wl,--gc-sections",
                "-Wl,--no-relax",
                "-Wl,-T",
                str(milli_dir / "millicode.ld"),
                *[str(o) for o in objs],
                "-o",
                str(elf_path),
            ],
            milli_dir,
        )

        # Verify zero undefined symbols and zero writable data / BSS
        nm_undef = run_cmd([nm, "-u", str(elf_path)], milli_dir).strip()
        if nm_undef:
            raise SystemExit(f"FATAL: Undefined external symbols in millicode:\n{nm_undef}")

        sec_out = run_cmd([readelf, "-S", "-W", str(elf_path)], milli_dir)
        for bad_sec in (".data ", ".sdata ", ".bss ", ".sbss ", ".got"):
            if bad_sec in sec_out:
                raise SystemExit(f"FATAL: Forbidden writable/GOT section {bad_sec.strip()} in ROM!\n{sec_out}")

        # Extract flat binary
        raw_bin_path = tdir / "millicode_v31.raw.bin"
        run_cmd([objcopy, "-O", "binary", str(elf_path), str(raw_bin_path)], milli_dir)
        raw = bytearray(raw_bin_path.read_bytes())

        # Pad to 8-byte alignment
        while (len(raw) & 7) != 0:
            raw.append(0)

        size_bytes = len(raw)
        if size_bytes > 16384:
            raise SystemExit(f"FATAL: Millicode ROM size {size_bytes} > 16,384 bytes!")

        # Patch exact padded size_bytes [0x08..0x0B] and Castagnoli CRC-32C [0x10..0x13]
        struct.pack_into("<I", raw, 8, size_bytes)
        crc = compute_millicode_crc32c(bytes(raw))
        struct.pack_into("<I", raw, 16, crc)

        # Double-check CRC-32C round-trip
        assert compute_millicode_crc32c(bytes(raw)) == crc

        # Parse exact per-symbol sizes and addresses from ELF
        nm_out = run_cmd([nm, "-S", "-n", str(elf_path)], milli_dir)
        symbols: list[dict[str, object]] = []
        sym_map: dict[str, dict[str, int]] = {}
        for line in nm_out.splitlines():
            parts = line.split()
            if len(parts) == 4:
                addr = int(parts[0], 16)
                sz = int(parts[1], 16)
                stype = parts[2]
                sname = parts[3]
                symbols.append({"name": sname, "offset": addr, "size": sz, "type": stype})
                sym_map[sname] = {"offset": addr, "size": sz}

        # Decode header fields for manifest
        hdr_fields = struct.unpack_from("<10I", raw, 0)
        entry_offsets = list(struct.unpack_from("<16I", raw, 0x40))

        # Write millicode_v31.bin
        bin_path = milli_dir / "millicode_v31.bin"
        bin_path.write_bytes(bytes(raw))

        # Write millicode_v31_rom.h
        rom_h_path = milli_dir / "millicode_v31_rom.h"
        h_lines = [
            "/* SPDX-License-Identifier: Apache-2.0 */",
            "/* AUTO-GENERATED by sw/millicode/build_millicode.py */",
            "#ifndef MOSAIC_W4_V31_MILLICODE_ROM_H_",
            "#define MOSAIC_W4_V31_MILLICODE_ROM_H_",
            "",
            "#include <stdint.h>",
            "",
            f"#define MILLICODE_V31_ROM_SIZE_BYTES  {size_bytes}U",
            f"#define MILLICODE_V31_ROM_CRC32C      0x{crc:08X}U",
            "",
            f"static const uint8_t kMillicodeV31Rom[{size_bytes}] = {{",
        ]
        for i in range(0, size_bytes, 12):
            chunk = ", ".join(f"0x{b:02X}" for b in raw[i : i + 12])
            h_lines.append(f"    {chunk},")
        h_lines.append("};")
        h_lines.append("")
        h_lines.append("#endif /* MOSAIC_W4_V31_MILLICODE_ROM_H_ */")
        rom_h_path.write_text("\n".join(h_lines) + "\n", encoding="utf-8")

        # Write millicode_v31_manifest.json
        entry_names = [
            "milli_fsin",
            "milli_fcos",
            "milli_fsincos",
            "milli_fptan",
            "milli_fpatan",
            "milli_f2xm1",
            "milli_fyl2x",
            "milli_fyl2xp1",
            "milli_fprem",
            "milli_fprem1",
            "milli_rep_movsb",
            "milli_rep_stosb",
            "milli_rep_cmpsb",
            "milli_rep_scasb",
            "milli_hs_idt_inject",
            "milli_verify_crc32c",
        ]
        entries_manifest = []
        for idx, ename in enumerate(entry_names):
            info = sym_map.get(ename, {"offset": entry_offsets[idx], "size": 0})
            entries_manifest.append(
                {
                    "id": idx,
                    "name": ename,
                    "jump_offset": 0x80 + 4 * idx,
                    "entry_offset": entry_offsets[idx],
                    "size_bytes": info["size"],
                }
            )

        manifest = {
            "magic": f"0x{hdr_fields[0]:08X}",
            "version": f"0x{hdr_fields[1]:08X}",
            "size_bytes": size_bytes,
            "max_bytes": 16384,
            "headroom_bytes": 16384 - size_bytes,
            "utilization_pct": round(100.0 * size_bytes / 16384.0, 2),
            "entry_count": hdr_fields[3],
            "crc32c": f"0x{crc:08X}",
            "flags": f"0x{hdr_fields[5]:08X}",
            "code_bytes": hdr_fields[8],
            "rodata_bytes": hdr_fields[9],
            "entries": entries_manifest,
            "all_symbols": symbols,
        }
        manifest_path = milli_dir / "millicode_v31_manifest.json"
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

        print(
            f"[MILLICODE BUILD PASS] size={size_bytes}/16384 B "
            f"({manifest['utilization_pct']}%, headroom={16384 - size_bytes} B), "
            f"code={hdr_fields[8]} B, rodata={hdr_fields[9]} B, "
            f"CRC-32C=0x{crc:08X}"
        )


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--gen-tables-only", action="store_true")
    args = ap.parse_args()
    milli_dir = Path(__file__).resolve().parent
    build_rom(milli_dir, gen_tables_only=args.gen_tables_only)


if __name__ == "__main__":
    main()
