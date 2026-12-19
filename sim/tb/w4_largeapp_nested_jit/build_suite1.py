#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Builds Suite 1 (Large Multi-Page Application: Tier S / M / L) for:
  - Host macOS reference oracle (exact golden 64-bit digest per tier)
  - Native RV64 (-O3, riscv64-elf-gcc)
  - AArch64 flat image (@ 0x1000, clang -O2, 4 KiB RX/RW page separation)
  - x86-64 flat image  (@ 0x1000, clang -O2, 4 KiB RX/RW page separation)
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import struct
import subprocess
import sys
import tempfile

BASE = pathlib.Path("/tmp/w4_largeapp_jit_bench")
REPO = pathlib.Path("/Users/flare/MosaicRV")
SRC = BASE / "mosaic_large_app.c"
OUT_S1 = BASE / "suite1_bins"
OUT_S1.mkdir(parents=True, exist_ok=True)


def build_elf64_flat_image(
    name: str,
    arch: str,
    sources: list[str],
    arch_flags: list[str],
    extra_cflags: list[str],
    base_addr: int = 0x1000,
    split_x64_stages: bool = False,
) -> dict:
    clang = "/usr/bin/clang"
    objs = []
    with tempfile.TemporaryDirectory() as td:
        for idx, src in enumerate(sources):
            out_o = os.path.join(td, f"obj_{idx}.o")
            cmd = [
                clang,
                *arch_flags,
                "-O2", "-ffreestanding", "-fno-builtin", "-fno-stack-protector",
                "-fno-jump-tables", "-fno-unwind-tables", "-fno-asynchronous-unwind-tables",
                "-fno-optimize-sibling-calls", "-fno-pie", "-fno-pic",
                *extra_cflags, "-c", src, "-o", out_o,
            ]
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                raise RuntimeError(f"clang {name} failed on {src}:\n{r.stderr}")
            raw = pathlib.Path(out_o).read_bytes()
            assert raw[:4] == b"\x7fELF" and raw[4] == 2
            e_shoff, = struct.unpack_from("<Q", raw, 40)
            e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", raw, 58)
            shs = [struct.unpack_from("<IIQQQQIIQQ", raw, e_shoff + k * e_shentsize) for k in range(e_shnum)]
            shstr = raw[shs[e_shstrndx][4] : shs[e_shstrndx][4] + shs[e_shstrndx][5]]

            def get_str(tbl: bytes, off: int) -> str:
                end = tbl.index(0, off)
                return tbl[off:end].decode("utf-8", "replace")

            sec_names = [get_str(shstr, sh[0]) for sh in shs]
            syms = []
            rela_secs = []
            for si, sh in enumerate(shs):
                if sh[1] == 2:
                    strsh = shs[sh[6]]
                    strtab = raw[strsh[4] : strsh[4] + strsh[5]]
                    for off in range(sh[4], sh[4] + sh[5], 24):
                        st_name, st_info, _st_other, st_shndx, st_val, st_size = struct.unpack_from("<IBBHQQ", raw, off)
                        syms.append((get_str(strtab, st_name), st_val, st_size, st_info, st_shndx))
                elif sh[1] == 4:
                    tgt_si = sh[7]
                    rels = []
                    for off in range(sh[4], sh[4] + sh[5], 24):
                        r_off, r_info, r_addend = struct.unpack_from("<QQq", raw, off)
                        rels.append((r_off, r_info >> 32, r_info & 0xFFFFFFFF, r_addend))
                    rela_secs.append((tgt_si, rels))
            objs.append({
                "src": src, "raw": raw, "shs": shs, "sec_names": sec_names,
                "syms": syms, "rela_secs": rela_secs, "sec_vaddr": {},
            })

    img = bytearray()

    def align_to(buf_len: int, a: int) -> int:
        a = max(int(a), 8)
        return (buf_len + a - 1) & ~(a - 1)

    bss_cursor = 0

    def place_sections(pred, is_bss: bool = False) -> None:
        nonlocal bss_cursor
        for obj in objs:
            for si, sh in enumerate(obj["shs"]):
                sh_type, sh_flags, sh_off, sh_size, sh_align = sh[1], sh[2], sh[4], sh[5], sh[8]
                sname = obj["sec_names"][si]
                if not (sh_flags & 2):
                    continue
                if sname.startswith((".eh_frame", ".note")):
                    continue
                if not pred(sname, sh_type, sh_flags):
                    continue
                if is_bss:
                    bss_cursor = align_to(bss_cursor, sh_align)
                    obj["sec_vaddr"][si] = base_addr + bss_cursor
                    bss_cursor += sh_size
                else:
                    cur = align_to(len(img), sh_align)
                    if cur > len(img):
                        img.extend(b"\x00" * (cur - len(img)))
                    obj["sec_vaddr"][si] = base_addr + len(img)
                    img.extend(obj["raw"][sh_off : sh_off + sh_size])

    # 1. RX code sections (.text.entry first, then all SHF_EXECINSTR)
    if split_x64_stages:
        # Place Modules 1-4 RX code first, then .rodata + 4 KiB-aligned RW .data/.bss
        # (keeping all RIP-relative disp32 < +32 KiB to bypass W4-V27-X64PACK-P0-2),
        # then 4 KiB-aligned stage_kernel_* RX pages (zero RIP-relative data refs).
        place_sections(lambda n, t, f: t == 1 and n == ".text.entry")
        place_sections(lambda n, t, f: t == 1 and (f & 4) and n != ".text.entry" and not n.startswith(".text.stage_kernel_"))
        core_text_bytes = len(img)
        core_text_pages = (core_text_bytes + 4095) // 4096

        # 2. RO data (.rodata)
        place_sections(lambda n, t, f: t == 1 and not (f & 4) and not (f & 1))

        # 3. Page-align RW data/bss to a fresh 4 KiB page (strict RX/RW separation!)
        rw_start_off = align_to(len(img), 4096)
        if rw_start_off > len(img):
            img.extend(b"\x00" * (rw_start_off - len(img)))
        rw_start_va = base_addr + rw_start_off

        place_sections(lambda n, t, f: t == 1 and not (f & 4) and (f & 1))
        rom_len = align_to(len(img), 16)
        if rom_len > len(img):
            img.extend(b"\x00" * (rom_len - len(img)))
        bss_cursor = rom_len
        place_sections(lambda n, t, f: t == 8, is_bss=True)
        # Handle COMMON symbols into BSS before materializing BSS zeros
        globals_map: dict[str, int] = {}
        for obj in objs:
            for (sname, sval, ssize, sinfo, shndx) in obj["syms"]:
                bind = sinfo >> 4
                if not sname or bind == 0:
                    continue
                if shndx == 0xFFF2:
                    if sname not in globals_map:
                        bss_cursor = align_to(bss_cursor, max(sval, 8))
                        globals_map[sname] = base_addr + bss_cursor
                        bss_cursor += ssize
        rw_end_off = align_to(bss_cursor, 64)
        rw_len = (base_addr + rw_end_off) - rw_start_va
        # Materialize zero-filled BSS + page-align before stage_kernel_* RX pages
        stages_start_off = align_to(rw_end_off, 4096)
        if stages_start_off > len(img):
            img.extend(b"\x00" * (stages_start_off - len(img)))
        stage_before = len(img)
        place_sections(lambda n, t, f: t == 1 and (f & 4) and n.startswith(".text.stage_kernel_"))
        stage_text_bytes = len(img) - stage_before
        stage_text_pages = (stage_text_bytes + 4095) // 4096
        text_bytes = core_text_bytes + stage_text_bytes
        text_pages = core_text_pages + stage_text_pages
        bss_cursor = len(img)
        for obj in objs:
            for (sname, sval, ssize, sinfo, shndx) in obj["syms"]:
                bind = sinfo >> 4
                if not sname or bind == 0:
                    continue
                if shndx != 0xFFF2 and shndx in obj["sec_vaddr"]:
                    globals_map[sname] = obj["sec_vaddr"][shndx] + sval
    else:
        place_sections(lambda n, t, f: t == 1 and n == ".text.entry")
        place_sections(lambda n, t, f: t == 1 and (f & 4) and n != ".text.entry")
        text_bytes = len(img)
        text_pages = (text_bytes + 4095) // 4096

        # 2. RO data (.rodata)
        place_sections(lambda n, t, f: t == 1 and not (f & 4) and not (f & 1))

        # 3. Page-align RW data/bss to a fresh 4 KiB page (standard OS RX/RW separation!)
        rw_start_off = align_to(len(img), 4096)
        if rw_start_off > len(img):
            img.extend(b"\x00" * (rw_start_off - len(img)))
        rw_start_va = base_addr + rw_start_off

        place_sections(lambda n, t, f: t == 1 and not (f & 4) and (f & 1))
        rom_len = align_to(len(img), 16)
        if rom_len > len(img):
            img.extend(b"\x00" * (rom_len - len(img)))
        bss_cursor = rom_len
        place_sections(lambda n, t, f: t == 8, is_bss=True)

        globals_map: dict[str, int] = {}
        for obj in objs:
            for (sname, sval, ssize, sinfo, shndx) in obj["syms"]:
                bind = sinfo >> 4
                if not sname or bind == 0:
                    continue
                if shndx == 0xFFF2:
                    if sname not in globals_map:
                        bss_cursor = align_to(bss_cursor, max(sval, 8))
                        globals_map[sname] = base_addr + bss_cursor
                        bss_cursor += ssize
                elif shndx in obj["sec_vaddr"]:
                    globals_map[sname] = obj["sec_vaddr"][shndx] + sval
        rw_len = (base_addr + align_to(bss_cursor, 64)) - rw_start_va

    for obj in objs:
        for tgt_si, rels in obj["rela_secs"]:
            if tgt_si not in obj["sec_vaddr"]:
                continue
            sec_base = obj["sec_vaddr"][tgt_si]
            for (r_off, r_sym, r_type, r_addend) in rels:
                if r_type == 0:
                    continue
                sname, sval, _ssz, sinfo, shndx = obj["syms"][r_sym]
                bind = sinfo >> 4
                if shndx == 0 or shndx == 0xFFF2:
                    if sname not in globals_map:
                        raise RuntimeError(f"[{name}] Unresolved symbol: {sname}")
                    S = globals_map[sname]
                elif bind != 0 and sname in globals_map:
                    S = globals_map[sname]
                else:
                    S = obj["sec_vaddr"][shndx] + sval
                P = sec_base + r_off
                A = r_addend
                img_off = P - base_addr

                if arch == "aarch64":
                    if r_type == 257:
                        struct.pack_into("<Q", img, img_off, (S + A) & 0xFFFFFFFFFFFFFFFF)
                    elif r_type == 258:
                        struct.pack_into("<I", img, img_off, (S + A) & 0xFFFFFFFF)
                    elif r_type == 261:
                        struct.pack_into("<i", img, img_off, S + A - P)
                    elif r_type == 274:
                        disp = S + A - P
                        immlo = disp & 3
                        immhi = (disp >> 2) & 0x7FFFF
                        w, = struct.unpack_from("<I", img, img_off)
                        w = (w & ~((3 << 29) | (0x7FFFF << 5))) | (immlo << 29) | (immhi << 5)
                        struct.pack_into("<I", img, img_off, w)
                    elif r_type == 275:
                        pg_disp = ((S + A) & ~0xFFF) - (P & ~0xFFF)
                        immlo = (pg_disp >> 12) & 3
                        immhi = (pg_disp >> 14) & 0x7FFFF
                        w, = struct.unpack_from("<I", img, img_off)
                        w = (w & ~((3 << 29) | (0x7FFFF << 5))) | (immlo << 29) | (immhi << 5)
                        struct.pack_into("<I", img, img_off, w)
                    elif r_type == 277:
                        imm12 = (S + A) & 0xFFF
                        w, = struct.unpack_from("<I", img, img_off)
                        w = (w & ~(0xFFF << 10)) | (imm12 << 10)
                        struct.pack_into("<I", img, img_off, w)
                    elif r_type in (278, 284, 285, 286, 299):
                        sh_map = {278: 0, 284: 1, 285: 2, 286: 3, 299: 4}
                        imm12 = ((S + A) & 0xFFF) >> sh_map[r_type]
                        w, = struct.unpack_from("<I", img, img_off)
                        w = (w & ~(0xFFF << 10)) | (imm12 << 10)
                        struct.pack_into("<I", img, img_off, w)
                    elif r_type in (282, 283):
                        disp = S + A - P
                        assert -(1 << 27) <= disp < (1 << 27) and (disp & 3) == 0
                        imm26 = (disp >> 2) & 0x3FFFFFF
                        w, = struct.unpack_from("<I", img, img_off)
                        w = (w & 0xFC000000) | imm26
                        struct.pack_into("<I", img, img_off, w)
                    else:
                        raise RuntimeError(f"[{name}] Unsupported AArch64 reloc {r_type} for {sname}")
                else:
                    if r_type == 1:
                        struct.pack_into("<Q", img, img_off, (S + A) & 0xFFFFFFFFFFFFFFFF)
                    elif r_type in (2, 4):
                        disp = S + A - P
                        assert -(1 << 31) <= disp < (1 << 31)
                        struct.pack_into("<i", img, img_off, disp)
                    elif r_type == 10:
                        val = S + A
                        assert 0 <= val < (1 << 32)
                        struct.pack_into("<I", img, img_off, val)
                    elif r_type == 11:
                        val = S + A
                        assert -(1 << 31) <= val < (1 << 31)
                        struct.pack_into("<i", img, img_off, val)
                    else:
                        raise RuntimeError(f"[{name}] Unsupported x86_64 reloc {r_type} for {sname}")

    total_mem = align_to(bss_cursor, 64)
    return {
        "blob": bytes(img),
        "text_bytes": text_bytes,
        "text_pages": text_pages,
        "rw_start_va": rw_start_va,
        "rw_len": rw_len,
        "end_va": base_addr + total_mem,
    }


def compute_host_golden(tier: int) -> str:
    harness = f"""
#include <stdio.h>
#include <stdint.h>
#define APP_TIER {tier}
#define BUILD_HOST_ORACLE 1
#include "{SRC}"
int main(void) {{
  uint64_t d = run_large_app();
  printf("0x%016llx\\n", (unsigned long long)d);
  return d == 0ULL ? 1 : 0;
}}
"""
    with tempfile.TemporaryDirectory() as td:
        cpath = os.path.join(td, "host_ref.c")
        opath = os.path.join(td, "host_ref")
        pathlib.Path(cpath).write_text(harness, encoding="utf-8")
        subprocess.run(["/usr/bin/clang", "-O2", cpath, "-o", opath], check=True)
        out = subprocess.check_output([opath], text=True).strip()
        return out


def build_native_rv64(tier_name: str, tier: int) -> dict:
    port_dir = REPO / "tests/benchmarks/port"
    elf_path = OUT_S1 / f"rv64_large_app_{tier_name}.elf"
    cmd = [
        "riscv64-elf-gcc",
        "-march=rv64imac_zicsr_zifencei_zba_zbb_zbc_zbs_zicond_zcb",
        "-mabi=lp64", "-O3", "-mcmodel=medany", "-mno-relax",
        "-ffunction-sections", "-fdata-sections", "-ffreestanding", "-fno-builtin",
        f"-I{port_dir}", "-DBUILD_NATIVE_RV64", f"-DAPP_TIER={tier}",
        "-T", str(port_dir / "bench.ld"),
        "-nostdlib", "-Wl,--gc-sections",
        str(port_dir / "start.S"), str(SRC),
        "-lgcc", "-o", str(elf_path),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"rv64 build failed:\n{r.stderr}")
    # Inspect .text size via riscv64-elf-size or readelf
    sz_out = subprocess.check_output(["riscv64-elf-size", "-A", str(elf_path)], text=True)
    text_bytes = 0
    for line in sz_out.splitlines():
        parts = line.split()
        if parts and parts[0] in (".text", ".text.init"):
            text_bytes += int(parts[1])
    sha = hashlib.sha256(elf_path.read_bytes()).hexdigest()
    return {
        "path": str(elf_path),
        "text_bytes": text_bytes,
        "text_pages": (text_bytes + 4095) // 4096,
        "sha256": sha,
    }


def main() -> int:
    a64_flags = [
        "--target=aarch64-none-elf",
        "-mgeneral-regs-only",
        "-ffixed-x18",
        "-ffixed-x23", "-ffixed-x24", "-ffixed-x25", "-ffixed-x26", "-ffixed-x27", "-ffixed-x28",
        "-fomit-frame-pointer",
    ]
    x64_flags = [
        "--target=x86_64-none-elf",
        "-mcmodel=small",
        "-mno-sse", "-mno-mmx", "-mno-avx", "-mno-red-zone",
        "-fomit-frame-pointer",
    ]

    meta = {}
    for tier_name, tier in [("S", 0), ("M", 1), ("L", 2)]:
        golden = compute_host_golden(tier)
        rv = build_native_rv64(tier_name, tier)
        a64 = build_elf64_flat_image(f"a64_{tier_name}", "aarch64", [str(SRC)], a64_flags, [f"-DAPP_TIER={tier}"])
        x64_extra = [f"-DAPP_TIER={tier}"] + (["-ffunction-sections"] if tier >= 1 else [])
        x64 = build_elf64_flat_image(f"x64_{tier_name}", "x86_64", [str(SRC)], x64_flags, x64_extra, split_x64_stages=(tier >= 1))

        a64_path = OUT_S1 / f"a64_large_app_{tier_name}.bin"
        x64_path = OUT_S1 / f"x64_large_app_{tier_name}.bin"
        a64_path.write_bytes(a64["blob"])
        x64_path.write_bytes(x64["blob"])

        a64_sha = hashlib.sha256(a64["blob"]).hexdigest()
        x64_sha = hashlib.sha256(x64["blob"]).hexdigest()
        meta[tier_name] = {
            "tier": tier,
            "golden_sig": golden,
            "rv64": rv,
            "aarch64": {
                "path": str(a64_path), "sha256": a64_sha, "bin_bytes": len(a64["blob"]),
                "text_bytes": a64["text_bytes"], "text_pages": a64["text_pages"],
                "rw_start_va": a64["rw_start_va"], "rw_len": a64["rw_len"], "end_va": a64["end_va"],
            },
            "x86_64": {
                "path": str(x64_path), "sha256": x64_sha, "bin_bytes": len(x64["blob"]),
                "text_bytes": x64["text_bytes"], "text_pages": x64["text_pages"],
                "rw_start_va": x64["rw_start_va"], "rw_len": x64["rw_len"], "end_va": x64["end_va"],
            },
        }
        print(f"[TIER {tier_name}] golden={golden} | "
              f"RV64 .text={rv['text_bytes']:6d}B ({rv['text_pages']:2d}p) | "
              f"A64 .text={a64['text_bytes']:6d}B ({a64['text_pages']:2d}p, rw=0x{a64['rw_start_va']:x}+0x{a64['rw_len']:x}) | "
              f"X64 .text={x64['text_bytes']:6d}B ({x64['text_pages']:2d}p, rw=0x{x64['rw_start_va']:x}+0x{x64['rw_len']:x})")

    (OUT_S1 / "suite1_manifest.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
