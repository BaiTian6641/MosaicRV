#!/usr/bin/env python3
"""
Generate Vivado JTAG-AXI Tcl memory image chunks from a 64-bit RISC-V ELF
for Lake Wingra W1.5 v5.8 on VCU1525 (PA_BASE=0x4000_0000 -> C2 DDR4 0x0002_0000_0000).

Each chunk is 8-byte aligned, <= 128 beats (1024 bytes), and strictly does not
cross a 4 KiB AXI4 burst boundary.
"""
import argparse
import os
import struct

PA_BASE = 0x4000_0000
DDR_JTAG_BASE = 0x0002_0000_0000
MAX_BEATS = 128  # 1024 bytes per AXI4 burst (under 256-beat & 4 KiB limits)


def parse_elf64_load_segments(elf_path: str):
    with open(elf_path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ValueError(f"{elf_path}: not a 64-bit little-endian ELF")
    e_entry, e_phoff = struct.unpack_from("<QQ", data, 24)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)

    segs = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_flags, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_align = (
            struct.unpack_from("<IIQQQQQQ", data, off)
        )
        if p_type != 1 or p_memsz == 0:  # PT_LOAD
            continue
        paddr = p_paddr if p_paddr != 0 else p_vaddr
        if paddr < PA_BASE or (paddr + p_memsz) > (PA_BASE + 0x1_0000_0000):
            raise ValueError(
                f"{elf_path}: PT_LOAD 0x{paddr:x}+0x{p_memsz:x} outside 4 GiB C2 DDR4 window"
            )
        seg_bytes = bytearray(data[p_offset : p_offset + p_filesz])
        # Note: startup code zeroes .bss cleanly, but zeroing small BSS (<= 256 KiB)
        # here ensures deterministic initial DDR4 image as well.
        zero_pad = p_memsz - p_filesz
        if zero_pad > 0 and zero_pad <= 256 * 1024:
            seg_bytes.extend(b"\x00" * zero_pad)
        segs.append((paddr, bytes(seg_bytes), p_filesz, p_memsz))
    return e_entry, segs


def merge_and_chunk(segs):
    mem = {}
    for paddr, raw, _, _ in segs:
        start = paddr & ~7
        end = (paddr + len(raw) + 7) & ~7
        for addr in range(start, end, 8):
            cur = bytearray(mem.get(addr, b"\x00" * 8))
            for b in range(8):
                pa = addr + b
                if paddr <= pa < paddr + len(raw):
                    cur[b] = raw[pa - paddr]
            mem[addr] = bytes(cur)

    addrs = sorted(mem.keys())
    chunks = []
    idx = 0
    while idx < len(addrs):
        start_pa = addrs[idx]
        words = []
        cur_pa = start_pa
        page_end = (start_pa & ~0xFFF) + 0x1000
        while (
            idx < len(addrs)
            and addrs[idx] == cur_pa
            and len(words) < MAX_BEATS
            and (cur_pa + 8) <= page_end
        ):
            w64 = struct.unpack("<Q", mem[cur_pa])[0]
            words.append(f"{w64:016X}")
            cur_pa += 8
            idx += 1
        jtag_addr = DDR_JTAG_BASE + (start_pa - PA_BASE)
        chunks.append((jtag_addr, start_pa, words))
    return chunks, mem


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("elf", help="Input RV64 ELF path")
    ap.add_argument("-o", "--out", required=True, help="Output Tcl chunk file")
    ap.add_argument("--name", required=True, help="Tcl variable index name")
    args = ap.parse_args()

    e_entry, segs = parse_elf64_load_segments(args.elf)
    chunks, mem = merge_and_chunk(segs)
    total_words = sum(len(w) for _, _, w in chunks)
    total_bytes = total_words * 8

    sorted_addrs = sorted(mem.keys())
    spot_indices = sorted(
        set(
            [
                0,
                len(sorted_addrs) // 4,
                len(sorted_addrs) // 2,
                (3 * len(sorted_addrs)) // 4,
                len(sorted_addrs) - 1,
            ]
        )
    )
    spots = []
    for si in spot_indices:
        pa = sorted_addrs[si]
        w64 = struct.unpack("<Q", mem[pa])[0]
        spots.append((DDR_JTAG_BASE + (pa - PA_BASE), f"{w64:016X}"))

    with open(args.out, "w", encoding="utf-8") as f:
        f.write(f"# Auto-generated from {os.path.basename(args.elf)}\n")
        f.write(f"# entry=0x{e_entry:016x} chunks={len(chunks)} bytes={total_bytes}\n")
        f.write(f"set ELF_ENTRY({args.name}) \"{e_entry:016X}\"\n")
        f.write(f"set ELF_BYTES({args.name}) {total_bytes}\n")
        f.write(f"set ELF_CHUNKS({args.name}) [list \\\n")
        for jtag_addr, _pa, words in chunks:
            f.write(f"    [list {jtag_addr:012X} [list {' '.join(words)}]] \\\n")
        f.write("]\n")
        f.write(f"set ELF_SPOTS({args.name}) [list \\\n")
        for jtag_addr, w_hex in spots:
            f.write(f"    [list {jtag_addr:012X} {w_hex}] \\\n")
        f.write("]\n")

    print(
        f"Generated {args.out}: entry=0x{e_entry:016x}, segs={len(segs)}, "
        f"chunks={len(chunks)}, bytes={total_bytes}, spots={len(spots)}"
    )


if __name__ == "__main__":
    main()
