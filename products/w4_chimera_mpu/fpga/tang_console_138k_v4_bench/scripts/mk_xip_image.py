#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pack XIP main firmware ELF/BIN with 64-byte MRV4 header & Castagnoli CRC-32C
for Winbond W25Q64 offset 0x600000 (Hardware XIP base 0x2060_0000)."""

import struct
import subprocess
import sys
from pathlib import Path

MRV4_MAGIC = 0x4D525634  # "MRV4"
HEADER_VER = 1


def crc32c(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c ^= b
        for _ in range(8):
            c = ((c >> 1) ^ 0x82F63B78) if (c & 1) else (c >> 1)
    return (~c) & 0xFFFFFFFF


def read_elf_syms(elf_path: Path) -> dict[str, int]:
    out = subprocess.check_output(["riscv64-elf-nm", "-n", str(elf_path)], text=True)
    syms: dict[str, int] = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3:
            try:
                syms[parts[2]] = int(parts[0], 16)
            except ValueError:
                pass
    return syms


def main() -> int:
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} <firmware.elf> <firmware.bin> <out_flash.bin>")
        return 2
    elf_p, bin_p, out_p = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
    payload = bin_p.read_bytes()
    # Pad payload to 8-byte alignment for clean 64-bit XIP streaming
    rem = len(payload) & 7
    if rem:
        payload += b"\x00" * (8 - rem)

    syms = read_elf_syms(elf_p)
    entry_pc = syms["_start"]
    data_lma = syms["__data_lma"]
    data_start = syms["__data_start"]
    data_end = syms["__data_end"]
    bss_start = syms["__bss_start"]
    bss_end = syms["__bss_end"]

    data_len = data_end - data_start
    bss_len = bss_end - bss_start
    crc = crc32c(payload)

    hdr = struct.pack(
        "<IIIIQQQQQQ",
        MRV4_MAGIC,
        HEADER_VER,
        len(payload),
        crc,
        entry_pc,
        data_lma,
        data_start,
        data_len,
        bss_start,
        bss_len,
    )
    assert len(hdr) == 64
    out_p.parent.mkdir(parents=True, exist_ok=True)
    out_p.write_bytes(hdr + payload)
    print(
        f"[mk_xip_image] {out_p}: total={len(hdr) + len(payload)} B "
        f"(hdr=64, payload={len(payload)}, crc32c=0x{crc:08X}, "
        f"entry=0x{entry_pc:08X}, data={data_len}B @ 0x{data_lma:08X}->0x{data_start:08X}, "
        f"bss={bss_len}B @ 0x{bss_start:08X})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
