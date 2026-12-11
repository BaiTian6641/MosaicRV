#!/usr/bin/env python3
"""Packs a Gowin FPGA bitstream (`.bin`/`.fs`) + CRC-32C signed W3C `.wasm`
3D container manifest (`"CHM5"` @ offset `0x0040_0000`, 4 MiB) into a single
16 MiB (or trimmed ~4.1 MiB) SPI Flash persistence image for Tang Console 138K.

Layout in External 128 Mbit (16 MiB) SPI Flash:
  * 0x0000_0000 .. 0x003F_FFFF (4 MiB) : Gowin GW5AST-138B FPGA Bitstream
                                         (includes Stage-0 BootROM + RTOS fallback in BSRAM)
  * 0x0040_0000 .. 0x0040_000F (16 B)  : Signed Manifest Header:
                                           [0..3]  magic = "CHM5" (0x354D4843 LE)
                                           [4..7]  wasm_code_len
                                           [8..11] Castagnoli CRC-32C of wasm_code
                                           [12..15] version = 0x0001_0001
  * 0x0040_0010 ..                     : Raw W3C render_3d.wasm function bytecode
"""

from __future__ import annotations

import argparse
import os
import struct
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
DEMO_DIR   = os.path.abspath(os.path.join(SCRIPT_DIR, ".."))
FLASH_PAYLOAD_OFFSET = 0x0040_0000


def crc32c_bytes(data: bytes) -> int:
    c = 0xFFFFFFFF
    for b in data:
        c ^= b
        for _ in range(8):
            c = ((c >> 1) ^ 0x82F63B78) if (c & 1) else (c >> 1)
    return (~c) & 0xFFFFFFFF


def extract_code_from_wasm(wasm_bytes: bytes) -> bytes:
    """Extract raw function body instruction bytes from W3C .wasm Code section (id=10)."""
    assert wasm_bytes[:8] == b"\x00asm\x01\x00\x00\x00", "Invalid W3C .wasm header"
    pos = 8

    def read_uleb() -> int:
        nonlocal pos
        res, sh = 0, 0
        while True:
            b = wasm_bytes[pos]
            pos += 1
            res |= (b & 0x7F) << sh
            if not (b & 0x80):
                return res
            sh += 7

    while pos < len(wasm_bytes):
        sec_id = wasm_bytes[pos]
        pos += 1
        sec_len = read_uleb()
        sec_end = pos + sec_len
        if sec_id == 10:  # Code section
            func_cnt = read_uleb()
            assert func_cnt >= 1
            body_len = read_uleb()
            body_end = pos + body_len
            local_decl_cnt = read_uleb()
            for _ in range(local_decl_cnt):
                _cnt = read_uleb()
                pos += 1  # valtype
            return wasm_bytes[pos:body_end]
        pos = sec_end
    raise ValueError("No W3C Code section found in .wasm")


def main() -> int:
    ap = argparse.ArgumentParser(description="Pack Tang Console 138K SPI Flash persistence image")
    ap.add_argument("--bitstream", default=None,
                    help="Optional Gowin .bin bitstream placed at offset 0x0000_0000")
    ap.add_argument("--wasm", default=os.path.join(DEMO_DIR, "fw/wasm_3d/render_3d.wasm"))
    ap.add_argument("--out-payload", default=os.path.join(DEMO_DIR, "build/flash_payload_0x400000.bin"),
                    help="Output standalone payload binary to flash at 0x00400000")
    ap.add_argument("--out-full", default=os.path.join(DEMO_DIR, "build/tang_console_138k_full_flash.bin"),
                    help="Output combined flash image (0x00000000 bitstream + 0x00400000 payload)")
    args = ap.parse_args()

    with open(args.wasm, "rb") as f:
        wasm_raw = f.read()
    code_bytes = extract_code_from_wasm(wasm_raw)
    code_crc = crc32c_bytes(code_bytes)
    hdr = struct.pack("<IIII", 0x354D4843, len(code_bytes), code_crc, 0x00010001)
    payload = hdr + code_bytes

    os.makedirs(os.path.dirname(args.out_payload), exist_ok=True)
    with open(args.out_payload, "wb") as f:
        f.write(payload)
    print(f"[FLASH PACK] Payload @ 0x{FLASH_PAYLOAD_OFFSET:06X}: "
          f"{len(payload)} bytes (magic=CHM5, code={len(code_bytes)}B, CRC-32C=0x{code_crc:08X}) -> {args.out_payload}")

    if args.bitstream and os.path.isfile(args.bitstream):
        with open(args.bitstream, "rb") as f:
            bit = f.read()
        if len(bit) > FLASH_PAYLOAD_OFFSET:
            print(f"ERROR: bitstream ({len(bit)}B) exceeds 4 MiB slot!", file=sys.stderr)
            return 1
        img = bytearray(b"\xFF" * (FLASH_PAYLOAD_OFFSET + len(payload)))
        img[0:len(bit)] = bit
        img[FLASH_PAYLOAD_OFFSET:FLASH_PAYLOAD_OFFSET + len(payload)] = payload
        with open(args.out_full, "wb") as f:
            f.write(img)
        print(f"[FLASH PACK] Combined image ({len(img)} bytes) -> {args.out_full}")
    else:
        print("[FLASH PACK] Note: pass --bitstream impl/pnr/tang_console_138k_demo.bin after gw_sh P&R "
              "to produce combined 0x0+0x400000 image, or burn payload directly at -o 0x400000.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
