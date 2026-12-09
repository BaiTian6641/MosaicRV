#!/usr/bin/env python3
"""Convert raw little-endian binary image into 64-bit word-per-line `$readmemh`
format for `tang_bram_bootrom.sv` (8192 x 64-bit = 64 KiB)."""

import sys

if len(sys.argv) < 3:
    print(f"Usage: {sys.argv[0]} <input.bin> <output.hex> [depth_words=8192]", file=sys.stderr)
    sys.exit(1)

in_bin = sys.argv[1]
out_hex = sys.argv[2]
depth = int(sys.argv[3]) if len(sys.argv) > 3 else 8192

with open(in_bin, "rb") as f:
    data = f.read()

max_bytes = depth * 8
if len(data) > max_bytes:
    raise SystemExit(f"ERROR: firmware binary {len(data)}B exceeds {max_bytes}B BRAM!")

padded = data + bytes((-len(data)) & 7)
nwords = len(padded) // 8

with open(out_hex, "w", encoding="utf-8") as f:
    for i in range(depth):
        if i < nwords:
            w = int.from_bytes(padded[i * 8 : (i + 1) * 8], "little")
            f.write(f"{w:016x}\n")
        else:
            f.write("0000000000000000\n")

print(f"[ELF2HEX64] {in_bin} ({len(data)} bytes = {nwords}/{depth} 64b words) -> {out_hex}")
