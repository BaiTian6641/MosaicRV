#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compile, extract, simulate, and verify the real Same-C-Source C kernels across:
  - Host Apple Clang (arm64 native reference)
  - RISC-V RVA23 (riscv64-elf-gcc -O2 -march=rv64gc_zba_zbb_zbs + live Spike)
  - x86-64 (clang --target=x86_64-unknown-none-elf -O2 -msse4.2 -mavx2)
  - AArch64 (clang --target=aarch64-unknown-none-elf -O2)
  - ARMv7/Thumb-2 (clang --target=thumbv7em-none-eabi -mthumb -O2 + Python Thumb-2 oracle)
  - WebAssembly 32-bit (clang --target=wasm32-unknown-unknown -mcpu=mvp -O2 + live Node V8)
"""
from __future__ import annotations

import hashlib
import json
import os
import pathlib
import re
import struct
import subprocess
import sys
import tempfile
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
CHIMERA_DIR = SCRIPT_DIR.parent
REPO_ROOT = CHIMERA_DIR.parent.parent
C_DIR = SCRIPT_DIR / "c_kernels"
BENCH_PORT_DIR = REPO_ROOT / "tests" / "benchmarks" / "port"

if str(CHIMERA_DIR) not in sys.path:
    sys.path.insert(0, str(CHIMERA_DIR))

import build_wasm_std_benchmarks as wasm_linker  # noqa: E402

CLANG_BIN = os.environ.get("OMNI_CLANG", "/usr/bin/clang")
OBJDUMP_BIN = os.environ.get("OMNI_OBJDUMP", "/usr/bin/objdump")
RISCV_GCC = os.environ.get("RISCV_GCC", "/opt/homebrew/bin/riscv64-elf-gcc")
RISCV_OBJDUMP = os.environ.get("RISCV_OBJDUMP", "/opt/homebrew/bin/riscv64-elf-objdump")
NODE_BIN = os.environ.get("NODE_BIN", "/opt/homebrew/bin/node")
SPIKE_BIN = os.environ.get(
    "SPIKE_BIN", str(pathlib.Path.home() / "mosaic-ref" / "install" / "bin" / "spike")
)

MASK32 = 0xFFFFFFFF


def _run(cmd: List[str], *, cwd: Optional[pathlib.Path] = None) -> subprocess.CompletedProcess:
    proc = subprocess.run(
        cmd,
        cwd=str(cwd or REPO_ROOT),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"Command failed ({proc.returncode}): {' '.join(cmd)}\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
        )
    return proc


def parse_elf_sections_and_syms(elf_bytes: bytes) -> Dict[str, Any]:
    """Minimal pure-Python ELF32/ELF64 little-endian parser for .text, .rodata, symbols, and relocs."""
    assert elf_bytes[:4] == b"\x7fELF", "Invalid ELF magic"
    ei_class = elf_bytes[4]  # 1=ELF32, 2=ELF64
    ei_data = elf_bytes[5]   # 1=LE
    assert ei_data == 1, "Expected little-endian ELF"
    is64 = ei_class == 2
    if is64:
        e_shoff, = struct.unpack_from("<Q", elf_bytes, 40)
        e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", elf_bytes, 58)
    else:
        e_shoff, = struct.unpack_from("<I", elf_bytes, 32)
        e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", elf_bytes, 46)

    shdrs = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        if is64:
            sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link, sh_info, sh_addralign, sh_entsize = (
                struct.unpack_from("<IIQQQQIIQQ", elf_bytes, off)
            )
        else:
            sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link, sh_info, sh_addralign, sh_entsize = (
                struct.unpack_from("<IIIIIIIIII", elf_bytes, off)
            )
        shdrs.append({
            "idx": i,
            "name_off": sh_name,
            "type": sh_type,
            "flags": sh_flags,
            "addr": sh_addr,
            "offset": sh_offset,
            "size": sh_size,
            "link": sh_link,
            "info": sh_info,
            "addralign": sh_addralign,
            "entsize": sh_entsize,
        })

    shstr_hdr = shdrs[e_shstrndx]
    shstr = elf_bytes[shstr_hdr["offset"] : shstr_hdr["offset"] + shstr_hdr["size"]]

    def _get_str(tbl: bytes, pos: int) -> str:
        end = tbl.find(b"\x00", pos)
        return tbl[pos:end].decode("utf-8", errors="replace")

    by_name: Dict[str, Dict[str, Any]] = {}
    for sh in shdrs:
        sh["name"] = _get_str(shstr, sh["name_off"])
        sh["data"] = b"" if sh["type"] == 8 else elf_bytes[sh["offset"] : sh["offset"] + sh["size"]]
        by_name[sh["name"]] = sh

    symbols: Dict[str, Dict[str, Any]] = {}
    sym_list: List[Dict[str, Any]] = []
    symtab = by_name.get(".symtab")
    if symtab:
        strtab = shdrs[symtab["link"]]["data"]
        es = symtab["entsize"] or (24 if is64 else 16)
        n = symtab["size"] // es
        for i in range(n):
            soff = i * es
            if is64:
                st_name, st_info, st_other, st_shndx, st_value, st_size = struct.unpack_from(
                    "<IBBHQQ", symtab["data"], soff
                )
            else:
                st_name, st_value, st_size, st_info, st_other, st_shndx = struct.unpack_from(
                    "<IIIBBH", symtab["data"], soff
                )
            nm = _get_str(strtab, st_name)
            rec = {"idx": i, "name": nm, "value": st_value, "size": st_size, "shndx": st_shndx, "type": st_info & 0xF}
            sym_list.append(rec)
            if nm:
                symbols[nm] = rec

    relocs: List[Dict[str, Any]] = []
    for sh in shdrs:
        if sh["type"] in (4, 9):  # SHT_RELA=4, SHT_REL=9
            target_sh_name = shdrs[sh["info"]]["name"] if sh["info"] < len(shdrs) else ""
            if target_sh_name != ".text":
                continue
            es = sh["entsize"] or ((24 if sh["type"] == 4 else 16) if is64 else (12 if sh["type"] == 4 else 8))
            n = sh["size"] // es
            for i in range(n):
                roff = i * es
                if is64:
                    if sh["type"] == 4:
                        r_offset, r_info, r_addend = struct.unpack_from("<QQq", sh["data"], roff)
                    else:
                        r_offset, r_info = struct.unpack_from("<QQ", sh["data"], roff)
                        r_addend = 0
                    r_sym = r_info >> 32
                    r_type = r_info & 0xFFFFFFFF
                else:
                    if sh["type"] == 4:
                        r_offset, r_info, r_addend = struct.unpack_from("<IIi", sh["data"], roff)
                    else:
                        r_offset, r_info = struct.unpack_from("<II", sh["data"], roff)
                        r_addend = 0
                    r_sym = r_info >> 8
                    r_type = r_info & 0xFF
                sym_rec = sym_list[r_sym] if r_sym < len(sym_list) else {"name": "", "value": 0, "shndx": 0}
                sym_shndx = int(sym_rec.get("shndx", 0))
                sym_sec_name = shdrs[sym_shndx]["name"] if 0 <= sym_shndx < len(shdrs) else ""
                relocs.append({
                    "offset": r_offset,
                    "type": r_type,
                    "sym_idx": r_sym,
                    "sym_name": sym_rec["name"],
                    "sym_val": sym_rec["value"],
                    "sym_shndx": sym_shndx,
                    "sym_sec_name": sym_sec_name,
                    "addend": r_addend,
                })

    return {
        "is64": is64,
        "text": by_name[".text"]["data"] if ".text" in by_name else b"",
        "sections": shdrs,
        "sections_by_name": by_name,
        "symbols": symbols,
        "relocs": relocs,
    }


def _patch_elf_text_for_disasm(elf_bytes: bytes, elf_info: Dict[str, Any], patched_text: bytes) -> bytes:
    """Return a copy of the ELF object with .text replaced by relocated bytes for exact objdump."""
    text_sh = elf_info["sections_by_name"][".text"]
    assert len(patched_text) == text_sh["size"]
    buf = bytearray(elf_bytes)
    off = text_sh["offset"]
    buf[off : off + len(patched_text)] = patched_text
    return bytes(buf)


def _link_elf_flat_image(elf_bytes: bytes, arch: str) -> Dict[str, Any]:
    """Relocate .text + all SHF_ALLOC .rodata* sections into a position-independent flat image.

    Layout (base 0x0000, invariant under any 4 KiB-aligned load address for ADRP/LO12/RIP-rel):
      [0x0000 .. text_size)                : relocated .text
      [text_size .. rodata_offset)         : zero padding (64B-aligned boundary)
      [rodata_offset .. rodata_offset+sz)  : combined aligned .rodata* sections
    """
    info = parse_elf_sections_and_syms(elf_bytes)
    text_sh = info["sections_by_name"][".text"]
    text_buf = bytearray(info["text"])
    text_size = len(text_buf)

    sec_vaddr: Dict[int, int] = {text_sh["idx"]: 0}
    rodata_offset = (text_size + 63) & ~63
    rodata_buf = bytearray()
    rodata_sections: List[Dict[str, Any]] = []

    for sh in info["sections"]:
        if sh["idx"] == text_sh["idx"]:
            continue
        is_alloc = bool(sh["flags"] & 0x2)
        if not is_alloc or sh["size"] == 0:
            continue
        if not (sh["name"].startswith(".rodata") or sh["name"].startswith(".data")):
            continue
        align = max(1, int(sh.get("addralign", 1)))
        pad = (-len(rodata_buf)) & (align - 1)
        if pad:
            rodata_buf.extend(b"\x00" * pad)
        vaddr = rodata_offset + len(rodata_buf)
        sec_vaddr[sh["idx"]] = vaddr
        rodata_buf.extend(sh["data"])
        rodata_sections.append({"name": sh["name"], "vaddr": vaddr, "size": sh["size"], "align": align})

    resolved_count = 0
    for rel in info["relocs"]:
        shndx = rel["sym_shndx"]
        if shndx not in sec_vaddr:
            raise RuntimeError(
                f"{arch}: relocation at 0x{rel['offset']:x} references unmapped section "
                f"shndx={shndx} ({rel['sym_sec_name']}) sym='{rel['sym_name']}'"
            )
        S = sec_vaddr[shndx] + int(rel["sym_val"])
        A = int(rel["addend"])
        P = int(rel["offset"])
        rtype = int(rel["type"])

        if arch == "x86_64":
            if rtype in (2, 4):  # R_X86_64_PC32=2, R_X86_64_PLT32=4
                val = S + A - P
                if not (-0x80000000 <= val <= 0x7FFFFFFF):
                    raise RuntimeError(f"x86_64 reloc overflow: {val}")
                struct.pack_into("<i", text_buf, P, val)
                resolved_count += 1
            else:
                raise RuntimeError(f"Unsupported x86_64 relocation type {rtype}: {rel}")
        elif arch == "aarch64":
            insn, = struct.unpack_from("<I", text_buf, P)
            if rtype == 275:  # R_AARCH64_ADR_PREL_PG_HI21
                delta_pages = (((S + A) & ~0xFFF) - (P & ~0xFFF)) >> 12
                if not (-(1 << 20) <= delta_pages < (1 << 20)):
                    raise RuntimeError(f"aarch64 ADRP page delta overflow: {delta_pages}")
                imm21 = delta_pages & 0x1FFFFF
                immlo = imm21 & 0x3
                immhi = (imm21 >> 2) & 0x7FFFF
                insn = (insn & ~((0x3 << 29) | (0x7FFFF << 5))) | (immlo << 29) | (immhi << 5)
                struct.pack_into("<I", text_buf, P, insn)
                resolved_count += 1
            elif rtype in (277, 278, 284, 285, 286, 299):  # *_ABS_LO12_NC
                shift_map = {277: 0, 278: 0, 284: 1, 285: 2, 286: 3, 299: 4}
                sh_amt = shift_map[rtype]
                lo12 = (S + A) & 0xFFF
                if lo12 & ((1 << sh_amt) - 1):
                    raise RuntimeError(f"aarch64 unaligned LO12 0x{lo12:x} for rtype={rtype}")
                imm12 = (lo12 >> sh_amt) & 0xFFF
                insn = (insn & ~(0xFFF << 10)) | (imm12 << 10)
                struct.pack_into("<I", text_buf, P, insn)
                resolved_count += 1
            elif rtype in (282, 283):  # R_AARCH64_JUMP26=282, R_AARCH64_CALL26=283
                disp = S + A - P
                if (disp & 3) != 0 or not (-(1 << 27) <= disp < (1 << 27)):
                    raise RuntimeError(f"aarch64 CALL26/JUMP26 overflow: {disp}")
                imm26 = (disp >> 2) & 0x03FFFFFF
                insn = (insn & ~0x03FFFFFF) | imm26
                struct.pack_into("<I", text_buf, P, insn)
                resolved_count += 1
            else:
                raise RuntimeError(f"Unsupported aarch64 relocation type {rtype}: {rel}")
        else:
            raise ValueError(f"Unsupported flat linker arch: {arch}")

    unresolved = len(info["relocs"]) - resolved_count
    assert unresolved == 0, f"{arch}: {unresolved} unresolved relocations remain!"

    patched_text = bytes(text_buf)
    rodata_bytes = bytes(rodata_buf)
    pad_bytes = b"\x00" * (rodata_offset - text_size) if rodata_bytes else b""
    flat_image = patched_text + pad_bytes + rodata_bytes

    fn_offs = {
        k: int(v["value"])
        for k, v in sorted(info["symbols"].items())
        if k.startswith("omni_") and v["type"] == 2 and v["shndx"] == text_sh["idx"]
    }

    return {
        "elf_info": info,
        "text": patched_text,
        "rodata": rodata_bytes,
        "rodata_offset": rodata_offset if rodata_bytes else text_size,
        "rodata_sections": rodata_sections,
        "flat_image": flat_image,
        "relocs_resolved": resolved_count,
        "unresolved_relocs": unresolved,
        "functions": fn_offs,
    }


def _exec_flat_image_live(
    flat_image: bytes,
    fn_offs: Dict[str, int],
    arch: str,
    tdir: pathlib.Path,
) -> Dict[str, int]:
    """Load the exact relocated flat image into page-aligned RWX/MAP_JIT memory and run all 5 kernels live."""
    img_path = tdir / f"flat_{arch}.bin"
    img_path.write_bytes(flat_image)
    runner_c = tdir / f"run_flat_{arch}.c"
    runner_bin = tdir / f"run_flat_{arch}"
    is_arm64 = (arch == "aarch64")
    c_src = (
        "#include <stdint.h>\n"
        "#include <stdio.h>\n"
        "#include <stdlib.h>\n"
        "#include <string.h>\n"
        "#include <sys/mman.h>\n"
        + ("#include <libkern/OSCacheControl.h>\n#include <pthread.h>\n" if is_arm64 else "")
        + "typedef uint32_t (*fn_u2_t)(uint32_t, uint32_t);\n"
        "typedef uint32_t (*fn_u1_t)(uint32_t);\n"
        "typedef uint64_t (*fn_u0_t)(void);\n"
        "int main(int argc, char** argv) {\n"
        "  if (argc < 2) return 2;\n"
        "  FILE* f = fopen(argv[1], \"rb\");\n"
        "  if (!f) return 3;\n"
        "  fseek(f, 0, SEEK_END);\n"
        "  long sz = ftell(f);\n"
        "  fseek(f, 0, SEEK_SET);\n"
        "  size_t msz = (size_t)((sz + 4095) & ~4095L);\n"
        + (
            "  void* mem = mmap(NULL, msz, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);\n"
            "  if (mem == MAP_FAILED) return 4;\n"
            "  pthread_jit_write_protect_np(0);\n"
            "  if ((long)fread(mem, 1, (size_t)sz, f) != sz) return 5;\n"
            "  fclose(f);\n"
            "  pthread_jit_write_protect_np(1);\n"
            "  sys_icache_invalidate(mem, msz);\n"
            if is_arm64
            else
            "  void* mem = mmap(NULL, msz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);\n"
            "  if (mem == MAP_FAILED) return 4;\n"
            "  if ((long)fread(mem, 1, (size_t)sz, f) != sz) return 5;\n"
            "  fclose(f);\n"
            "  if (mprotect(mem, msz, PROT_READ | PROT_EXEC) != 0) return 6;\n"
        )
        + f"  uint8_t* base = (uint8_t*)mem;\n"
        f"  fn_u2_t f_crc = (fn_u2_t)(base + {fn_offs['omni_crc32_bench']}u);\n"
        f"  fn_u1_t f_mv  = (fn_u1_t)(base + {fn_offs['omni_mat_vec_dot']}u);\n"
        f"  fn_u2_t f_fsm = (fn_u2_t)(base + {fn_offs['omni_state_fsm_crc']}u);\n"
        f"  fn_u2_t f_bm  = (fn_u2_t)(base + {fn_offs['omni_bitmanip_mix']}u);\n"
        f"  fn_u0_t f_all = (fn_u0_t)(base + {fn_offs['omni_run_all']}u);\n"
        "  printf(\"{\\\"crc32\\\":%u,\\\"matvec\\\":%u,\\\"fsm\\\":%u,\\\"bitmix\\\":%u,\\\"all\\\":%llu}\\n\",\n"
        "    f_crc(64u, 0x12345678u), f_mv(8u), f_fsm(128u, 0x87654321u),\n"
        "    f_bm(64u, 0x0F1E2D3Cu), (unsigned long long)f_all());\n"
        "  munmap(mem, msz);\n"
        "  return 0;\n"
        "}\n"
    )
    runner_c.write_text(c_src, encoding="utf-8")
    clang_arch = "arm64" if is_arm64 else "x86_64"
    _run([CLANG_BIN, "-arch", clang_arch, "-O2", str(runner_c), "-o", str(runner_bin)])
    run_cmd = [str(runner_bin), str(img_path)] if is_arm64 else ["arch", "-x86_64", str(runner_bin), str(img_path)]
    return json.loads(_run(run_cmd).stdout.strip())


def _patch_thumb2_text_relocs(text: bytes, relocs: List[Dict[str, Any]]) -> Tuple[bytes, int]:
    """Resolve intra-.text R_ARM_THM_CALL (type 10) BL relocations for standalone execution."""
    buf = bytearray(text)
    resolved = 0
    for rel in relocs:
        if rel["type"] == 10:  # R_ARM_THM_CALL
            off = rel["offset"]
            target = rel["sym_val"] & ~1
            pc_plus_4 = off + 4
            disp = target - pc_plus_4
            # Encode 22-bit Thumb-2 BL offset (S:I1:I2:imm10:imm11 << 1)
            s = (disp >> 24) & 1
            j1 = (~((disp >> 23) ^ s)) & 1
            j2 = (~((disp >> 22) ^ s)) & 1
            imm10 = (disp >> 12) & 0x3FF
            imm11 = (disp >> 1) & 0x7FF
            hw0 = 0xF000 | (s << 10) | imm10
            hw1 = 0xD000 | (j1 << 13) | (j2 << 11) | imm11
            struct.pack_into("<HH", buf, off, hw0, hw1)
            resolved += 1
        else:
            raise RuntimeError(f"Unsupported Thumb-2 relocation type {rel['type']}: {rel}")
    assert resolved == len(relocs)
    return bytes(buf), resolved


def parse_objdump_insns(disasm_text: str) -> List[Dict[str, Any]]:
    """Extract ordered (offset, bytes, mnemonic, text) from objdump -d output."""
    insns: List[Dict[str, Any]] = []
    for line in disasm_text.splitlines():
        m = re.match(r"^\s*([0-9a-fA-F]+):\s+((?:[0-9a-fA-F]{2}\s+)+|[0-9a-fA-F]{8}|[0-9a-fA-F]{4}(?:\s+[0-9a-fA-F]{4})?)\s+(.*)$", line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        raw_tok = m.group(2).strip()
        rest = m.group(3).strip()
        mnem = rest.split()[0] if rest else ""
        if " " not in raw_tok and len(raw_tok) in (4, 8):
            b = int(raw_tok, 16).to_bytes(len(raw_tok) // 2, "little")
        elif re.fullmatch(r"[0-9a-fA-F]{4}\s+[0-9a-fA-F]{4}", raw_tok):
            p0, p1 = raw_tok.split()
            b = int(p0, 16).to_bytes(2, "little") + int(p1, 16).to_bytes(2, "little")
        else:
            b = bytes(int(t, 16) for t in raw_tok.split())
        insns.append({"offset": addr, "bytes_hex": b.hex(), "len": len(b), "mnem": mnem, "asm": rest})
    return insns


# =============================================================================
# Pure-Python ARMv7/Thumb-2 Architectural Simulator (verifies clang .text live!)
# =============================================================================

class Thumb2Oracle:
    """Architectural ARMv7-M / Thumb-2 simulator executing real clang ELF .text bytes."""

    def __init__(self, code: bytes, base_pc: int = 0x10000) -> None:
        self.code = code
        self.base_pc = base_pc
        self.mem: Dict[int, int] = {}
        self.regs = [0] * 16
        self.N = 0
        self.Z = 0
        self.C = 0
        self.V = 0
        self.it_state = 0  # [7:4]=cond, [3:0]=mask
        self.steps = 0

    def _r8(self, addr: int) -> int:
        return self.mem.get(addr & MASK32, 0)

    def _w8(self, addr: int, val: int) -> None:
        self.mem[addr & MASK32] = val & 0xFF

    def _r32(self, addr: int) -> int:
        a = addr & MASK32
        return (self._r8(a)) | (self._r8(a + 1) << 8) | (self._r8(a + 2) << 16) | (self._r8(a + 3) << 24)

    def _w32(self, addr: int, val: int) -> None:
        a = addr & MASK32
        v = val & MASK32
        for i in range(4):
            self._w8(a + i, (v >> (8 * i)) & 0xFF)

    def _fetch_hw(self, pc: int) -> int:
        off = pc - self.base_pc
        if not (0 <= off <= len(self.code) - 2):
            raise RuntimeError(f"Thumb-2 fetch out of bounds: pc=0x{pc:x}")
        return struct.unpack_from("<H", self.code, off)[0]

    @staticmethod
    def _sext(v: int, bits: int) -> int:
        s = 1 << (bits - 1)
        m = (1 << bits) - 1
        v &= m
        return (v ^ s) - s

    def _cond_passed(self, cond: int) -> bool:
        c = cond & 0xF
        if c == 0x0:
            return self.Z == 1
        if c == 0x1:
            return self.Z == 0
        if c == 0x2:
            return self.C == 1
        if c == 0x3:
            return self.C == 0
        if c == 0x4:
            return self.N == 1
        if c == 0x5:
            return self.N == 0
        if c == 0x6:
            return self.V == 1
        if c == 0x7:
            return self.V == 0
        if c == 0x8:
            return self.C == 1 and self.Z == 0
        if c == 0x9:
            return self.C == 0 or self.Z == 1
        if c == 0xA:
            return self.N == self.V
        if c == 0xB:
            return self.N != self.V
        if c == 0xC:
            return self.Z == 0 and (self.N == self.V)
        if c == 0xD:
            return self.Z == 1 or (self.N != self.V)
        return True

    def _set_nz(self, res: int) -> int:
        r = res & MASK32
        self.N = (r >> 31) & 1
        self.Z = 1 if r == 0 else 0
        return r

    def _add_flags(self, a: int, b: int, cin: int = 0) -> int:
        ua, ub = a & MASK32, b & MASK32
        s = ua + ub + cin
        res = s & MASK32
        self.N = (res >> 31) & 1
        self.Z = 1 if res == 0 else 0
        self.C = 1 if s > MASK32 else 0
        self.V = 1 if (((ua ^ res) & (ub ^ res)) >> 31) & 1 else 0
        return res

    def _sub_flags(self, a: int, b: int) -> int:
        return self._add_flags(a, (~b) & MASK32, 1)

    @staticmethod
    def _expand_t2_imm12(i: int, imm3: int, imm8: int) -> Tuple[int, Optional[int]]:
        imm12 = (i << 11) | (imm3 << 8) | imm8
        if (imm12 >> 10) == 0:
            sel = (imm12 >> 8) & 3
            if sel == 0:
                return imm8, None
            if sel == 1:
                return ((imm8 << 16) | imm8), None
            if sel == 2:
                return ((imm8 << 24) | (imm8 << 8)), None
            return (imm8 * 0x01010101) & MASK32, None
        unrot = 0x80 | (imm12 & 0x7F)
        rot = (imm12 >> 7) & 0x1F
        val = ((unrot >> rot) | (unrot << (32 - rot))) & MASK32
        return val, (val >> 31) & 1

    @staticmethod
    def _shift_c(val: int, stype: int, amount: int, cin: int) -> Tuple[int, int]:
        v = val & MASK32
        if amount == 0:
            if stype == 0:
                return v, cin
            if stype == 1:
                return 0, (v >> 31) & 1
            if stype == 2:
                s = (v >> 31) & 1
                return (MASK32 if s else 0), s
            # RRX
            return ((cin << 31) | (v >> 1)) & MASK32, v & 1
        if stype == 0:  # LSL
            c = (v >> (32 - amount)) & 1 if amount <= 32 else 0
            return ((v << amount) & MASK32) if amount < 32 else 0, c
        if stype == 1:  # LSR
            c = (v >> (amount - 1)) & 1 if amount <= 32 else 0
            return (v >> amount) if amount < 32 else 0, c
        if stype == 2:  # ASR
            sv = Thumb2Oracle._sext(v, 32)
            c = (v >> (amount - 1)) & 1 if amount < 32 else ((v >> 31) & 1)
            return ((sv >> min(amount, 31)) & MASK32), c
        # ROR
        r = amount & 31
        res = ((v >> r) | (v << (32 - r))) & MASK32 if r else v
        return res, (res >> 31) & 1

    def call(self, func_off: int, args: List[int], max_steps: int = 200000) -> int:
        SENTINEL_LR = 0xFFFFFFFE
        self.regs = [0] * 16
        for i, a in enumerate(args[:4]):
            self.regs[i] = a & MASK32
        self.regs[13] = 0x20000  # SP
        self.regs[14] = SENTINEL_LR
        self.regs[15] = self.base_pc + func_off
        self.it_state = 0
        self.steps = 0

        while self.regs[15] != SENTINEL_LR:
            if self.steps >= max_steps:
                raise RuntimeError(f"Thumb-2 simulation exceeded {max_steps} steps")
            self.steps += 1
            pc = self.regs[15]
            hw0 = self._fetch_hw(pc)
            is_32 = (hw0 >> 11) in (0x1D, 0x1E, 0x1F)
            insn_len = 4 if is_32 else 2
            next_pc = pc + insn_len

            in_it = (self.it_state & 0x0F) != 0
            exec_this = True
            if in_it:
                exec_this = self._cond_passed((self.it_state >> 4) & 0xF)

            branched = False
            if not is_32:
                # 16-bit Thumb instructions
                op_top = hw0 >> 11
                if op_top in (0x00, 0x01, 0x02):
                    imm5 = (hw0 >> 6) & 0x1F
                    rm = (hw0 >> 3) & 0x7
                    rd = hw0 & 0x7
                    stype = (hw0 >> 11) & 3
                    if exec_this:
                        if stype == 0 and imm5 == 0:
                            res, c_out = self.regs[rm], self.C
                        else:
                            res, c_out = self._shift_c(self.regs[rm], stype, imm5, self.C)
                        self.regs[rd] = res
                        if not in_it:
                            self._set_nz(res)
                            self.C = c_out
                elif op_top == 0x03:
                    op2 = (hw0 >> 9) & 0x3
                    rm_imm = (hw0 >> 6) & 0x7
                    rn = (hw0 >> 3) & 0x7
                    rd = hw0 & 0x7
                    if exec_this:
                        if op2 == 0:
                            res = self._add_flags(self.regs[rn], self.regs[rm_imm]) if not in_it else (self.regs[rn] + self.regs[rm_imm]) & MASK32
                        elif op2 == 1:
                            res = self._sub_flags(self.regs[rn], self.regs[rm_imm]) if not in_it else (self.regs[rn] - self.regs[rm_imm]) & MASK32
                        elif op2 == 2:
                            res = self._add_flags(self.regs[rn], rm_imm) if not in_it else (self.regs[rn] + rm_imm) & MASK32
                        else:
                            res = self._sub_flags(self.regs[rn], rm_imm) if not in_it else (self.regs[rn] - rm_imm) & MASK32
                        self.regs[rd] = res
                elif op_top in (0x04, 0x05, 0x06, 0x07):
                    op2 = (hw0 >> 11) & 3
                    rdn = (hw0 >> 8) & 7
                    imm8 = hw0 & 0xFF
                    if exec_this:
                        if op2 == 0:  # MOVS
                            self.regs[rdn] = imm8 if in_it else self._set_nz(imm8)
                        elif op2 == 1:  # CMP
                            self._sub_flags(self.regs[rdn], imm8)
                        elif op2 == 2:  # ADDS
                            self.regs[rdn] = ((self.regs[rdn] + imm8) & MASK32) if in_it else self._add_flags(self.regs[rdn], imm8)
                        else:  # SUBS
                            self.regs[rdn] = ((self.regs[rdn] - imm8) & MASK32) if in_it else self._sub_flags(self.regs[rdn], imm8)
                elif (hw0 >> 10) == 0x10:  # Data-proc 16b
                    dp_op = (hw0 >> 6) & 0xF
                    rm = (hw0 >> 3) & 0x7
                    rdn = hw0 & 0x7
                    if exec_this:
                        a, b = self.regs[rdn], self.regs[rm]
                        if dp_op == 0x0:  # AND
                            r = a & b
                            self.regs[rdn] = r if in_it else self._set_nz(r)
                        elif dp_op == 0x1:  # EOR
                            r = a ^ b
                            self.regs[rdn] = r if in_it else self._set_nz(r)
                        elif dp_op == 0x2:  # LSL
                            sh = b & 0xFF
                            r, c = self._shift_c(a, 0, sh, self.C)
                            self.regs[rdn] = r
                            if not in_it:
                                self._set_nz(r); self.C = c
                        elif dp_op == 0x3:  # LSR
                            sh = b & 0xFF
                            r, c = self._shift_c(a, 1, sh, self.C) if sh else (a, self.C)
                            self.regs[rdn] = r
                            if not in_it:
                                self._set_nz(r); self.C = c
                        elif dp_op == 0x7:  # ROR
                            sh = b & 0xFF
                            r, c = self._shift_c(a, 3, sh, self.C) if sh else (a, self.C)
                            self.regs[rdn] = r
                            if not in_it:
                                self._set_nz(r); self.C = c
                        elif dp_op == 0x8:  # TST
                            self._set_nz(a & b)
                        elif dp_op == 0x9:  # RSB #0
                            self.regs[rdn] = ((-b) & MASK32) if in_it else self._sub_flags(0, b)
                        elif dp_op == 0xA:  # CMP
                            self._sub_flags(a, b)
                        elif dp_op == 0xC:  # ORR
                            r = a | b
                            self.regs[rdn] = r if in_it else self._set_nz(r)
                        elif dp_op == 0xD:  # MUL
                            r = (a * b) & MASK32
                            self.regs[rdn] = r if in_it else self._set_nz(r)
                        elif dp_op == 0xE:  # BIC
                            r = a & ((~b) & MASK32)
                            self.regs[rdn] = r if in_it else self._set_nz(r)
                        elif dp_op == 0xF:  # MVN
                            r = (~b) & MASK32
                            self.regs[rdn] = r if in_it else self._set_nz(r)
                        else:
                            raise RuntimeError(f"Unsupported 16b DP op {dp_op} at 0x{pc:x}")
                elif (hw0 >> 10) == 0x11:  # Special data + BX
                    sop = (hw0 >> 8) & 3
                    dn = ((hw0 >> 7) & 1) << 3
                    rm = (hw0 >> 3) & 0xF
                    rd = dn | (hw0 & 7)
                    if exec_this:
                        if sop == 0:  # ADD hi
                            v = (self.regs[rd] + self.regs[rm]) & MASK32
                            self.regs[rd] = v
                        elif sop == 1:  # CMP hi
                            self._sub_flags(self.regs[rd], self.regs[rm])
                        elif sop == 2:  # MOV hi
                            self.regs[rd] = self.regs[rm]
                        elif sop == 3:  # BX / BLX
                            if (hw0 >> 7) & 1:
                                self.regs[14] = (pc + 2) | 1
                            tgt = self.regs[rm]
                            self.regs[15] = SENTINEL_LR if tgt == SENTINEL_LR else (tgt & ~1)
                            branched = True
                elif (hw0 >> 11) == 0x12 or (hw0 >> 11) == 0x13:  # STR/LDR [SP, #imm8]
                    is_ldr = bool((hw0 >> 11) & 1)
                    rt = (hw0 >> 8) & 7
                    imm32 = (hw0 & 0xFF) << 2
                    if exec_this:
                        addr = (self.regs[13] + imm32) & MASK32
                        if is_ldr:
                            self.regs[rt] = self._r32(addr)
                        else:
                            self._w32(addr, self.regs[rt])
                elif (hw0 >> 12) == 0x6:  # STR/LDR [rn, #imm5*4]
                    is_ldr = bool((hw0 >> 11) & 1)
                    imm32 = ((hw0 >> 6) & 0x1F) << 2
                    rn = (hw0 >> 3) & 7
                    rt = hw0 & 7
                    if exec_this:
                        addr = (self.regs[rn] + imm32) & MASK32
                        if is_ldr:
                            self.regs[rt] = self._r32(addr)
                        else:
                            self._w32(addr, self.regs[rt])
                elif (hw0 >> 11) == 0x15:  # ADD Rd, SP, #imm8*4
                    rd = (hw0 >> 8) & 7
                    imm32 = (hw0 & 0xFF) << 2
                    if exec_this:
                        self.regs[rd] = (self.regs[13] + imm32) & MASK32
                elif (hw0 >> 8) == 0xB0:  # ADD/SUB SP, #imm7*4
                    is_sub = bool((hw0 >> 7) & 1)
                    imm32 = (hw0 & 0x7F) << 2
                    if exec_this:
                        self.regs[13] = (self.regs[13] - imm32 if is_sub else self.regs[13] + imm32) & MASK32
                elif (hw0 & 0xF500) == 0xB100:  # CBZ/CBNZ
                    op_nz = bool((hw0 >> 11) & 1)
                    i_b = (hw0 >> 9) & 1
                    imm5 = (hw0 >> 3) & 0x1F
                    rn = hw0 & 7
                    disp = (i_b << 6) | (imm5 << 1)
                    if (self.regs[rn] == 0) != op_nz:
                        self.regs[15] = (pc + 4 + disp) & MASK32
                        branched = True
                elif (hw0 >> 8) == 0xB2:  # SXTH/SXTB/UXTH/UXTB
                    op2 = (hw0 >> 6) & 3
                    rm = (hw0 >> 3) & 7
                    rd = hw0 & 7
                    if exec_this:
                        v = self.regs[rm]
                        if op2 == 0:
                            self.regs[rd] = self._sext(v, 16) & MASK32
                        elif op2 == 1:
                            self.regs[rd] = self._sext(v, 8) & MASK32
                        elif op2 == 2:
                            self.regs[rd] = v & 0xFFFF
                        else:
                            self.regs[rd] = v & 0xFF
                elif (hw0 >> 9) == 0x5A:  # PUSH
                    m_bit = (hw0 >> 8) & 1
                    rlist = (hw0 & 0xFF) | (m_bit << 14)
                    if exec_this:
                        cnt = bin(rlist).count("1")
                        addr = (self.regs[13] - 4 * cnt) & MASK32
                        self.regs[13] = addr
                        for r in range(16):
                            if (rlist >> r) & 1:
                                self._w32(addr, self.regs[r])
                                addr += 4
                elif (hw0 >> 9) == 0x5E:  # POP
                    p_bit = (hw0 >> 8) & 1
                    rlist = (hw0 & 0xFF) | (p_bit << 15)
                    if exec_this:
                        addr = self.regs[13]
                        for r in range(16):
                            if (rlist >> r) & 1:
                                v = self._r32(addr)
                                if r == 15:
                                    self.regs[15] = SENTINEL_LR if v == SENTINEL_LR else (v & ~1)
                                    branched = True
                                else:
                                    self.regs[r] = v
                                addr += 4
                        self.regs[13] = addr & MASK32
                elif (hw0 >> 8) == 0xBF:  # IT or Hints (NOP)
                    if (hw0 & 0x0F) != 0:
                        self.it_state = hw0 & 0xFF
                        self.regs[15] = next_pc
                        continue
                elif (hw0 >> 12) == 0xD and ((hw0 >> 8) & 0xF) < 0xE:  # B<cond>
                    cond = (hw0 >> 8) & 0xF
                    imm8 = self._sext(hw0 & 0xFF, 8) << 1
                    if self._cond_passed(cond):
                        self.regs[15] = (pc + 4 + imm8) & MASK32
                        branched = True
                elif (hw0 >> 11) == 0x1C:  # B imm11
                    imm11 = self._sext(hw0 & 0x7FF, 11) << 1
                    if exec_this:
                        self.regs[15] = (pc + 4 + imm11) & MASK32
                        branched = True
                else:
                    raise RuntimeError(f"Unimplemented 16b Thumb insn 0x{hw0:04x} at pc=0x{pc:x}")
            else:
                # 32-bit Thumb-2 instructions
                hw1 = self._fetch_hw(pc + 2)
                op1 = (hw0 >> 11) & 0x3
                op2 = (hw0 >> 4) & 0x7F
                op = (hw1 >> 15) & 1

                if op1 == 1 and ((hw0 & 0xFE40) == 0xE840 or (hw0 & 0xFE60) == 0xE940):  # LDRD / STRD
                    P = (hw0 >> 8) & 1
                    U = (hw0 >> 7) & 1
                    W = (hw0 >> 5) & 1
                    L = (hw0 >> 4) & 1
                    rn = hw0 & 0xF
                    rt = (hw1 >> 12) & 0xF
                    rt2 = (hw1 >> 8) & 0xF
                    imm8 = (hw1 & 0xFF) << 2
                    if exec_this:
                        off_addr = (self.regs[rn] + (imm8 if U else -imm8)) & MASK32
                        addr = off_addr if P else self.regs[rn]
                        if L:
                            self.regs[rt] = self._r32(addr)
                            self.regs[rt2] = self._r32(addr + 4)
                        else:
                            self._w32(addr, self.regs[rt])
                            self._w32(addr + 4, self.regs[rt2])
                        if W:
                            self.regs[rn] = off_addr
                elif op1 == 1 and (hw0 & 0xFE40) == 0xE800:  # PUSH.W / POP.W / LDM / STM
                    W = (hw0 >> 5) & 1
                    L = (hw0 >> 4) & 1
                    rn = hw0 & 0xF
                    rlist = hw1
                    if exec_this:
                        cnt = bin(rlist).count("1")
                        if not L and rn == 13 and W:  # PUSH.W
                            addr = (self.regs[13] - 4 * cnt) & MASK32
                            self.regs[13] = addr
                            for r in range(16):
                                if (rlist >> r) & 1:
                                    self._w32(addr, self.regs[r]); addr += 4
                        elif L and rn == 13 and W:  # POP.W
                            addr = self.regs[13]
                            for r in range(16):
                                if (rlist >> r) & 1:
                                    v = self._r32(addr)
                                    if r == 15:
                                        self.regs[15] = SENTINEL_LR if v == SENTINEL_LR else (v & ~1)
                                        branched = True
                                    else:
                                        self.regs[r] = v
                                    addr += 4
                            self.regs[13] = addr & MASK32
                        else:
                            raise RuntimeError(f"Unsupported LDM/STM.W 0x{hw0:04x} 0x{hw1:04x}")
                elif op1 == 1 and (hw0 & 0xFE00) == 0xEA00:  # Data-proc shifted register
                    dp_op = (hw0 >> 5) & 0xF
                    S = (hw0 >> 4) & 1
                    rn = hw0 & 0xF
                    imm3 = (hw1 >> 12) & 0x7
                    rd = (hw1 >> 8) & 0xF
                    imm2 = (hw1 >> 6) & 0x3
                    stype = (hw1 >> 4) & 0x3
                    rm = hw1 & 0xF
                    shamt = (imm3 << 2) | imm2
                    if exec_this:
                        shifted, sc = self._shift_c(self.regs[rm], stype, shamt, self.C)
                        a = self.regs[rn]
                        if dp_op == 0x0:  # AND / TST
                            r = a & shifted
                            if rd != 15:
                                self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r); self.C = sc
                        elif dp_op == 0x1:  # BIC
                            r = a & ((~shifted) & MASK32)
                            self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r); self.C = sc
                        elif dp_op == 0x2:  # ORR / MOV
                            r = shifted if rn == 15 else (a | shifted)
                            self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r); self.C = sc
                        elif dp_op == 0x3:  # ORN / MVN
                            r = ((~shifted) & MASK32) if rn == 15 else (a | ((~shifted) & MASK32))
                            self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r); self.C = sc
                        elif dp_op == 0x4:  # EOR / TEQ
                            r = a ^ shifted
                            if rd != 15:
                                self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r); self.C = sc
                        elif dp_op == 0x8:  # ADD / CMN
                            r = self._add_flags(a, shifted) if (S and not in_it) else ((a + shifted) & MASK32)
                            if rd != 15:
                                self.regs[rd] = r
                        elif dp_op == 0xD:  # SUB / CMP
                            r = self._sub_flags(a, shifted) if (S and not in_it) else ((a - shifted) & MASK32)
                            if rd != 15:
                                self.regs[rd] = r
                        else:
                            raise RuntimeError(f"Unsupported T2 shifted reg op={dp_op} 0x{hw0:04x} 0x{hw1:04x}")
                elif op1 == 2 and op == 0 and ((hw0 >> 9) & 1) == 0:  # Data-proc modified imm
                    i = (hw0 >> 10) & 1
                    dp_op = (hw0 >> 5) & 0xF
                    S = (hw0 >> 4) & 1
                    rn = hw0 & 0xF
                    imm3 = (hw1 >> 12) & 7
                    rd = (hw1 >> 8) & 0xF
                    imm8 = hw1 & 0xFF
                    imm32, ic = self._expand_t2_imm12(i, imm3, imm8)
                    if exec_this:
                        a = self.regs[rn]
                        if dp_op == 0x0:
                            r = a & imm32
                            if rd != 15: self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r)
                                if ic is not None: self.C = ic
                        elif dp_op == 0x1:
                            r = a & ((~imm32) & MASK32)
                            self.regs[rd] = r
                            if S and not in_it: self._set_nz(r)
                        elif dp_op == 0x2:
                            r = imm32 if rn == 15 else (a | imm32)
                            self.regs[rd] = r
                            if S and not in_it: self._set_nz(r)
                        elif dp_op == 0x3:
                            r = ((~imm32) & MASK32) if rn == 15 else (a | ((~imm32) & MASK32))
                            self.regs[rd] = r
                            if S and not in_it: self._set_nz(r)
                        elif dp_op == 0x4:
                            r = a ^ imm32
                            if rd != 15: self.regs[rd] = r
                            if S and not in_it: self._set_nz(r)
                        elif dp_op == 0x8:  # ADD / CMN
                            r = self._add_flags(a, imm32) if (S and not in_it) else ((a + imm32) & MASK32)
                            if rd != 15: self.regs[rd] = r
                        elif dp_op == 0xA:  # ADC (modified immediate)
                            cin = self.C
                            r = self._add_flags(a, imm32, cin) if (S and not in_it) else ((a + imm32 + cin) & MASK32)
                            if rd != 15: self.regs[rd] = r
                        elif dp_op == 0xB:  # SBC (modified immediate)
                            cin = self.C
                            r = self._add_flags(a, (~imm32) & MASK32, cin) if (S and not in_it) else ((a + ((~imm32) & MASK32) + cin) & MASK32)
                            if rd != 15: self.regs[rd] = r
                        elif dp_op == 0xD:  # SUB / CMP
                            r = self._sub_flags(a, imm32) if (S and not in_it) else ((a - imm32) & MASK32)
                            if rd != 15: self.regs[rd] = r
                        else:
                            raise RuntimeError(f"Unsupported T2 mod-imm op={dp_op} 0x{hw0:04x} 0x{hw1:04x}")
                elif op1 == 2 and op == 0 and ((hw0 >> 9) & 1) == 1:  # Plain binary imm12 / MOVW / MOVT
                    i = (hw0 >> 10) & 1
                    op_p = (hw0 >> 4) & 0x1F
                    rn = hw0 & 0xF
                    imm3 = (hw1 >> 12) & 7
                    rd = (hw1 >> 8) & 0xF
                    imm8 = hw1 & 0xFF
                    if exec_this:
                        if op_p == 0x04:  # MOVW
                            imm16 = (rn << 12) | (i << 11) | (imm3 << 8) | imm8
                            self.regs[rd] = imm16
                        elif op_p == 0x0C:  # MOVT
                            imm16 = (rn << 12) | (i << 11) | (imm3 << 8) | imm8
                            self.regs[rd] = (self.regs[rd] & 0xFFFF) | (imm16 << 16)
                        elif op_p == 0x00:  # ADDW
                            imm12 = (i << 11) | (imm3 << 8) | imm8
                            self.regs[rd] = (self.regs[rn] + imm12) & MASK32
                        elif op_p == 0x0A:  # SUBW
                            imm12 = (i << 11) | (imm3 << 8) | imm8
                            self.regs[rd] = (self.regs[rn] - imm12) & MASK32
                        else:
                            raise RuntimeError(f"Unsupported T2 plain-imm op_p=0x{op_p:x} 0x{hw0:04x} 0x{hw1:04x}")
                elif op1 == 2 and op == 1:  # Branches .W / BL
                    if (hw1 & 0xD000) == 0x8000 and ((hw0 >> 6) & 0xF) != 0xE and ((hw0 >> 6) & 0xF) != 0xF:  # B<cc>.W
                        S = (hw0 >> 10) & 1
                        cond = (hw0 >> 6) & 0xF
                        imm6 = hw0 & 0x3F
                        j1 = (hw1 >> 13) & 1
                        j2 = (hw1 >> 11) & 1
                        imm11 = hw1 & 0x7FF
                        disp = (S << 20) | (j2 << 19) | (j1 << 18) | (imm6 << 12) | (imm11 << 1)
                        disp = self._sext(disp, 21)
                        if self._cond_passed(cond):
                            self.regs[15] = (pc + 4 + disp) & MASK32
                            branched = True
                    elif (hw1 & 0xD000) == 0x9000:  # B.W
                        S = (hw0 >> 10) & 1
                        imm10 = hw0 & 0x3FF
                        j1 = (hw1 >> 13) & 1
                        j2 = (hw1 >> 11) & 1
                        i1 = (~(j1 ^ S)) & 1
                        i2 = (~(j2 ^ S)) & 1
                        imm11 = hw1 & 0x7FF
                        disp = self._sext((S << 24) | (i1 << 23) | (i2 << 22) | (imm10 << 12) | (imm11 << 1), 25)
                        if exec_this:
                            self.regs[15] = (pc + 4 + disp) & MASK32
                            branched = True
                    elif (hw1 & 0xD000) == 0xD000:  # BL
                        S = (hw0 >> 10) & 1
                        imm10 = hw0 & 0x3FF
                        j1 = (hw1 >> 13) & 1
                        j2 = (hw1 >> 11) & 1
                        i1 = (~(j1 ^ S)) & 1
                        i2 = (~(j2 ^ S)) & 1
                        imm11 = hw1 & 0x7FF
                        disp = self._sext((S << 24) | (i1 << 23) | (i2 << 22) | (imm10 << 12) | (imm11 << 1), 25)
                        if exec_this:
                            self.regs[14] = (pc + 4) | 1
                            self.regs[15] = (pc + 4 + disp) & MASK32
                            branched = True
                    else:
                        raise RuntimeError(f"Unsupported T2 branch 0x{hw0:04x} 0x{hw1:04x}")
                elif op1 == 3 and (hw0 & 0xFE00) == 0xF800:  # LDR.W / STR.W / UXTB.W etc.
                    # Memory load/store single 32b
                    size = (hw0 >> 5) & 0x3
                    L = (hw0 >> 4) & 1
                    rn = hw0 & 0xF
                    rt = (hw1 >> 12) & 0xF
                    if exec_this:
                        if (hw0 >> 7) & 1:  # imm12
                            imm12 = hw1 & 0xFFF
                            addr = (self.regs[rn] + imm12) & MASK32
                        elif (hw1 & 0xFC0) == 0:  # reg offset
                            rm = hw1 & 0xF
                            sh = (hw1 >> 4) & 3
                            addr = (self.regs[rn] + ((self.regs[rm] << sh) & MASK32)) & MASK32
                        else:
                            P = (hw1 >> 10) & 1
                            U = (hw1 >> 9) & 1
                            W = (hw1 >> 8) & 1
                            imm8 = hw1 & 0xFF
                            off_addr = (self.regs[rn] + (imm8 if U else -imm8)) & MASK32
                            addr = off_addr if P else self.regs[rn]
                            if W:
                                self.regs[rn] = off_addr
                        if L:
                            self.regs[rt] = self._r32(addr)
                        else:
                            self._w32(addr, self.regs[rt])
                elif op1 == 3 and (hw0 & 0xFF00) == 0xFA00:  # Data-proc register (UXTB.W / ROR.W / LSL.W / CLZ / RBIT)
                    rn = hw0 & 0xF
                    rd = (hw1 >> 8) & 0xF
                    rm = hw1 & 0xF
                    if (hw0 & 0xF0) == 0x50 and ((hw1 >> 4) & 0xF) == 0x8:  # UXTB.W
                        rot = ((hw1 >> 4) & 0x3) * 8
                        if exec_this:
                            v = self.regs[rm]
                            v = ((v >> rot) | (v << (32 - rot))) & MASK32 if rot else v
                            self.regs[rd] = v & 0xFF
                    elif (hw0 & 0x80) == 0 and (hw1 & 0xF0) == 0x00:  # LSL/LSR/ASR/ROR reg
                        st = (hw0 >> 5) & 0x3
                        S = (hw0 >> 4) & 1
                        if exec_this:
                            r, c = self._shift_c(self.regs[rn], st, self.regs[rm] & 0xFF, self.C)
                            self.regs[rd] = r
                            if S and not in_it:
                                self._set_nz(r); self.C = c
                    elif (hw0 & 0xF0) == 0xB0 and (hw1 & 0xF0) == 0x80:  # CLZ
                        if exec_this:
                            v = self.regs[rm] & MASK32
                            self.regs[rd] = 32 if v == 0 else (32 - v.bit_length())
                    else:
                        raise RuntimeError(f"Unsupported FA insn 0x{hw0:04x} 0x{hw1:04x} at 0x{pc:x}")
                elif op1 == 3 and (hw0 & 0xFF00) == 0xFB00:  # MUL / MLA / MLS
                    op_m = (hw0 >> 4) & 0x7
                    rn = hw0 & 0xF
                    ra = (hw1 >> 12) & 0xF
                    rd = (hw1 >> 8) & 0xF
                    op2_m = (hw1 >> 4) & 0xF
                    rm = hw1 & 0xF
                    if exec_this:
                        if op_m == 0 and op2_m == 0:
                            prod = (self.regs[rn] * self.regs[rm]) & MASK32
                            self.regs[rd] = prod if ra == 15 else ((prod + self.regs[ra]) & MASK32)
                        elif op_m == 0 and op2_m == 1:
                            prod = (self.regs[rn] * self.regs[rm]) & MASK32
                            self.regs[rd] = (self.regs[ra] - prod) & MASK32
                        else:
                            raise RuntimeError(f"Unsupported FB mul 0x{hw0:04x} 0x{hw1:04x}")
                else:
                    raise RuntimeError(f"Unimplemented 32b Thumb-2 insn 0x{hw0:04x} 0x{hw1:04x} at pc=0x{pc:x}")

            if in_it:
                m4 = self.it_state & 0xF
                nm = (m4 << 1) & 0xF
                if nm == 0:
                    self.it_state = 0
                else:
                    self.it_state = (self.it_state & 0xE0) | (((m4 >> 3) & 1) << 4) | nm
            if not branched:
                self.regs[15] = next_pc

        return self.regs[0] & MASK32


def build_and_verify_c_kernels() -> Dict[str, Any]:
    """Compile the exact same C source across RVA23, Host, x86-64, AArch64, Thumb-2, Wasm32."""
    src_c = C_DIR / "omni_kernels.c"
    rv64_main_c = C_DIR / "rv64_main.c"
    start_s = BENCH_PORT_DIR / "start.S"
    bench_ld = BENCH_PORT_DIR / "bench.ld"

    with tempfile.TemporaryDirectory(prefix="chimera_omni_c_") as td:
        tdir = pathlib.Path(td)

        # 1. Host Apple Clang Golden Oracle
        host_driver = tdir / "host_driver.c"
        host_driver.write_text(
            '#include <stdio.h>\n#include <stdint.h>\n#include "omni_kernels.h"\n'
            'int main(void) {\n'
            '  printf("{\\"crc32\\":%u,\\"matvec\\":%u,\\"fsm\\":%u,\\"bitmix\\":%u,\\"all\\":%llu}\\n",\n'
            '    omni_crc32_bench(64u, 0x12345678u), omni_mat_vec_dot(8u),\n'
            '    omni_state_fsm_crc(128u, 0x87654321u), omni_bitmanip_mix(64u, 0x0F1E2D3Cu),\n'
            '    (unsigned long long)omni_run_all());\n'
            '  return 0;\n}\n',
            encoding="utf-8",
        )
        host_bin = tdir / "host_driver"
        _run([CLANG_BIN, "-O2", f"-I{C_DIR}", str(src_c), str(host_driver), "-o", str(host_bin)])
        golden = json.loads(_run([str(host_bin)]).stdout.strip())
        golden_hex = {
            "crc32": f"0x{golden['crc32']:08x}",
            "matvec": f"0x{golden['matvec']:08x}",
            "fsm": f"0x{golden['fsm']:08x}",
            "bitmix": f"0x{golden['bitmix']:08x}",
            "all": f"0x{golden['all']:016x}",
        }

        # 2. Native RVA23 Baseline (GCC 16.2 + Live Spike)
        rv_flags = [
            "-O2", "-march=rv64gc_zba_zbb_zbs", "-mabi=lp64d", "-mcmodel=medany",
            "-mno-relax", "-ffreestanding", "-fno-builtin", "-nostdlib",
            f"-I{BENCH_PORT_DIR}", f"-I{C_DIR}",
        ]
        _run([RISCV_GCC] + rv_flags + ["-c", str(start_s), "-o", str(tdir / "rv_start.o")])
        _run([RISCV_GCC] + rv_flags + ["-c", str(src_c), "-o", str(tdir / "rv_kernels.o")])
        _run([RISCV_GCC] + rv_flags + ["-c", str(rv64_main_c), "-o", str(tdir / "rv_main.o")])
        rv_elf = tdir / "omni_rva23.elf"
        _run([
            RISCV_GCC, "-march=rv64gc_zba_zbb_zbs", "-mabi=lp64d", "-mcmodel=medany", "-mno-relax",
            "-nostdlib", "-Wl,--gc-sections", "-Wl,--build-id=none", f"-T{bench_ld}",
            str(tdir / "rv_start.o"), str(tdir / "rv_kernels.o"), str(tdir / "rv_main.o"),
            "-o", str(rv_elf),
        ])
        spike_sig = tdir / "spike.sig"
        _run([
            SPIKE_BIN, "--isa=rv64gc_zba_zbb_zbs", "--pc=0x80000000", "-m0x80000000:0x200000",
            f"+signature={spike_sig}", "+signature-granularity=8", str(rv_elf),
        ])
        sig_words = [int(ln.strip(), 16) for ln in spike_sig.read_text().splitlines() if ln.strip()]
        assert sig_words[0] == ((golden["crc32"] << 32) | golden["matvec"]), f"Spike sig[0] mismatch: {sig_words}"
        assert sig_words[1] == ((golden["fsm"] << 32) | golden["bitmix"]), f"Spike sig[1] mismatch: {sig_words}"
        assert sig_words[2] == golden["all"], f"Spike sig[2] mismatch: {sig_words}"
        rv_k_elf = parse_elf_sections_and_syms((tdir / "rv_kernels.o").read_bytes())
        rv_dis = _run([RISCV_OBJDUMP, "-d", str(tdir / "rv_kernels.o")]).stdout
        rv_insns = parse_objdump_insns(rv_dis)
        rvc_count = sum(1 for i in rv_insns if i["len"] == 2)

        # 3. x86-64 (Clang 21 -O2 -msse4.2 -mavx2 + flat .text/.rodata relocation + live execution!)
        x86_obj = tdir / "x86_kernels.o"
        _run([
            CLANG_BIN, "--target=x86_64-unknown-none-elf", "-O2", "-msse4.2", "-mavx2",
            "-ffreestanding", "-fno-builtin", "-nostdlib", f"-I{C_DIR}", "-c", str(src_c), "-o", str(x86_obj),
        ])
        x86_obj_bytes = x86_obj.read_bytes()
        x86_linked = _link_elf_flat_image(x86_obj_bytes, "x86_64")
        x86_patched_obj = tdir / "x86_kernels_patched.o"
        x86_patched_obj.write_bytes(
            _patch_elf_text_for_disasm(x86_obj_bytes, x86_linked["elf_info"], x86_linked["text"])
        )
        x86_insns = parse_objdump_insns(_run([OBJDUMP_BIN, "-d", str(x86_patched_obj)]).stdout)
        assert b"".join(bytes.fromhex(i["bytes_hex"]) for i in x86_insns) == x86_linked["text"], (
            "x86_64 disassembled instructions must match relocated .text byte-for-byte"
        )
        x86_live_out = _exec_flat_image_live(x86_linked["flat_image"], x86_linked["functions"], "x86_64", tdir)
        assert x86_live_out == golden, f"x86_64 flat image live execution mismatch: {x86_live_out} != {golden}"

        # 4. AArch64 (Clang 21 -O2 + flat .text/.rodata relocation + live Apple Silicon execution!)
        a64_obj = tdir / "a64_kernels.o"
        _run([
            CLANG_BIN, "--target=aarch64-unknown-none-elf", "-O2",
            "-ffreestanding", "-fno-builtin", "-nostdlib", f"-I{C_DIR}", "-c", str(src_c), "-o", str(a64_obj),
        ])
        a64_obj_bytes = a64_obj.read_bytes()
        a64_linked = _link_elf_flat_image(a64_obj_bytes, "aarch64")
        a64_patched_obj = tdir / "a64_kernels_patched.o"
        a64_patched_obj.write_bytes(
            _patch_elf_text_for_disasm(a64_obj_bytes, a64_linked["elf_info"], a64_linked["text"])
        )
        a64_insns = parse_objdump_insns(_run([OBJDUMP_BIN, "-d", str(a64_patched_obj)]).stdout)
        assert b"".join(bytes.fromhex(i["bytes_hex"]) for i in a64_insns) == a64_linked["text"], (
            "aarch64 disassembled instructions must match relocated .text byte-for-byte"
        )
        a64_live_out = _exec_flat_image_live(a64_linked["flat_image"], a64_linked["functions"], "aarch64", tdir)
        assert a64_live_out == golden, f"aarch64 flat image live execution mismatch: {a64_live_out} != {golden}"

        # 5. Thumb-2 (Clang 21 thumbv7em-none-eabi -mthumb -O2 + Python Thumb-2 ELF simulator!)
        t2_obj = tdir / "t2_kernels.o"
        _run([
            CLANG_BIN, "--target=thumbv7em-none-eabi", "-mthumb", "-O2",
            "-ffreestanding", "-fno-builtin", "-nostdlib", f"-I{C_DIR}", "-c", str(src_c), "-o", str(t2_obj),
        ])
        t2_obj_bytes = t2_obj.read_bytes()
        t2_elf = parse_elf_sections_and_syms(t2_obj_bytes)
        t2_text, t2_relocs_resolved = _patch_thumb2_text_relocs(t2_elf["text"], t2_elf["relocs"])
        t2_patched_obj = tdir / "t2_kernels_patched.o"
        t2_patched_obj.write_bytes(_patch_elf_text_for_disasm(t2_obj_bytes, t2_elf, t2_text))
        t2_insns = parse_objdump_insns(_run([OBJDUMP_BIN, "-d", str(t2_patched_obj)]).stdout)
        assert b"".join(bytes.fromhex(i["bytes_hex"]) for i in t2_insns) == t2_text, (
            "Thumb-2 disassembled instructions must match patched t2_text byte-for-byte"
        )

        # Execute ALL 4 kernels + omni_run_all on Thumb2Oracle!
        t2_ora = Thumb2Oracle(t2_text)
        t2_crc = t2_ora.call(t2_elf["symbols"]["omni_crc32_bench"]["value"] & ~1, [64, 0x12345678])
        t2_mv = t2_ora.call(t2_elf["symbols"]["omni_mat_vec_dot"]["value"] & ~1, [8])
        t2_fsm = t2_ora.call(t2_elf["symbols"]["omni_state_fsm_crc"]["value"] & ~1, [128, 0x87654321])
        t2_bm = t2_ora.call(t2_elf["symbols"]["omni_bitmanip_mix"]["value"] & ~1, [64, 0x0F1E2D3C])
        t2_all_lo = t2_ora.call(t2_elf["symbols"]["omni_run_all"]["value"] & ~1, [])
        t2_all_hi = t2_ora.regs[1]
        t2_all = ((t2_all_hi & MASK32) << 32) | (t2_all_lo & MASK32)
        assert t2_crc == golden["crc32"], f"Thumb-2 crc mismatch: 0x{t2_crc:08x} != {golden_hex['crc32']}"
        assert t2_mv == golden["matvec"], f"Thumb-2 matvec mismatch: 0x{t2_mv:08x}"
        assert t2_fsm == golden["fsm"], f"Thumb-2 fsm mismatch: 0x{t2_fsm:08x}"
        assert t2_bm == golden["bitmix"], f"Thumb-2 bitmix mismatch: 0x{t2_bm:08x}"
        assert t2_all == golden["all"], f"Thumb-2 omni_run_all mismatch: 0x{t2_all:016x}"

        # Unit self-test for Thumb-2 modified-immediate ADC (dp_op=0xA) with C=1 carry-in
        # 0x3001 = adds r0, #1 (0xFFFFFFFF + 1 -> 0, C=1); 0xF140 0x0005 = adc.w r0, r0, #5 (-> 6); 0x4770 = bx lr
        adc_code = struct.pack("<HHHH", 0x3001, 0xF140, 0x0005, 0x4770)
        adc_ora = Thumb2Oracle(adc_code)
        assert adc_ora.call(0, [0xFFFFFFFF]) == 6, "Thumb2Oracle dp_op=0xA (ADC) carry-in check failed"
        assert adc_ora.call(0, [0x00000001]) == 7, "Thumb2Oracle dp_op=0xA (ADC) C=0 check failed"

        t2_16b = sum(1 for i in t2_insns if i["len"] == 2)
        t2_32b = sum(1 for i in t2_insns if i["len"] == 4)
        t2_it = sum(1 for i in t2_insns if i["mnem"].startswith("it"))
        t2_push_pop = sum(1 for i in t2_insns if i["mnem"].startswith(("push", "pop")))
        assert t2_16b > 0 and t2_32b > 0 and t2_it > 0 and t2_push_pop > 0

        # 6. Wasm32 (Clang 21 --target=wasm32-unknown-unknown -mcpu=mvp -O2 + live Node V8!)
        wasm_obj = tdir / "wasm_kernels.o"
        _run([
            CLANG_BIN, "--target=wasm32-unknown-unknown", "-mcpu=mvp", "-O2",
            "-ffreestanding", "-fno-builtin", "-nostdlib", f"-I{C_DIR}", "-c", str(src_c), "-o", str(wasm_obj),
        ])
        wasm_bytes = wasm_linker.link_wasm_objects(
            [wasm_obj],
            exports=["omni_crc32_bench", "omni_mat_vec_dot", "omni_state_fsm_crc", "omni_bitmanip_mix", "omni_run_all"],
        )
        wasm_path = tdir / "omni_kernels.wasm"
        wasm_path.write_bytes(wasm_bytes)
        v8_out = json.loads(_run([
            NODE_BIN, "-e",
            "const fs=require('fs');const b=fs.readFileSync(process.argv[1]);"
            "if(!WebAssembly.validate(b))throw new Error('Wasm invalid');"
            "const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;"
            "console.log(JSON.stringify({"
            "crc32:(e.omni_crc32_bench(64,0x12345678)>>>0),"
            "matvec:(e.omni_mat_vec_dot(8)>>>0),"
            "fsm:(e.omni_state_fsm_crc(128,0x87654321)>>>0),"
            "bitmix:(e.omni_bitmanip_mix(64,0x0F1E2D3C)>>>0),"
            "all:BigInt.asUintN(64,e.omni_run_all()).toString(16)"
            "}));",
            str(wasm_path),
        ]).stdout.strip())
        assert v8_out["crc32"] == golden["crc32"]
        assert v8_out["matvec"] == golden["matvec"]
        assert v8_out["fsm"] == golden["fsm"]
        assert v8_out["bitmix"] == golden["bitmix"]
        assert int(v8_out["all"], 16) == golden["all"]
        wasm_stats = wasm_linker.analyze_wasm_opcodes(wasm_bytes)

        clang_ver = _run([CLANG_BIN, "--version"]).stdout.splitlines()[0].strip()
        gcc_ver = _run([RISCV_GCC, "--version"]).stdout.splitlines()[0].strip()
        node_ver = _run([NODE_BIN, "--version"]).stdout.strip()

        return {
            "c_source": str(src_c.relative_to(REPO_ROOT)),
            "c_source_sha256": hashlib.sha256(src_c.read_bytes()).hexdigest(),
            "compilers": {
                "clang": clang_ver,
                "riscv64_gcc": gcc_ver,
                "node": node_ver,
                "spike_isa": "rv64gc_zba_zbb_zbs",
            },
            "golden_outputs": golden,
            "golden_outputs_hex": golden_hex,
            "targets": {
                "rva23": {
                    "target_id": "T01",
                    "mode_val": "0x00",
                    "text_bytes": len(rv_k_elf["text"]),
                    "text_hex": rv_k_elf["text"].hex(),
                    "insn_count": len(rv_insns),
                    "rvc_16b_insns": rvc_count,
                    "rv_32b_insns": len(rv_insns) - rvc_count,
                    "spike_minstret_total": sig_words[3],
                    "spike_verified": True,
                },
                "x86_64": {
                    "target_id": "T07",
                    "mode_val": "0x0A",
                    "text_bytes": len(x86_linked["text"]),
                    "text_hex": x86_linked["text"].hex(),
                    "rodata_bytes": len(x86_linked["rodata"]),
                    "rodata_offset": x86_linked["rodata_offset"],
                    "rodata_hex": x86_linked["rodata"].hex(),
                    "flat_image_bytes": len(x86_linked["flat_image"]),
                    "flat_image_hex": x86_linked["flat_image"].hex(),
                    "relocs_resolved": x86_linked["relocs_resolved"],
                    "unresolved_relocs": x86_linked["unresolved_relocs"],
                    "live_exec_verified": True,
                    "insn_count": len(x86_insns),
                    "insns": x86_insns,
                    "avx_sse_insns": sum(1 for i in x86_insns if i["mnem"].startswith("vp") or i["mnem"].startswith("vm")),
                    "functions": x86_linked["functions"],
                },
                "aarch64": {
                    "target_id": "T02",
                    "mode_val": "0x0B",
                    "text_bytes": len(a64_linked["text"]),
                    "text_hex": a64_linked["text"].hex(),
                    "rodata_bytes": len(a64_linked["rodata"]),
                    "rodata_offset": a64_linked["rodata_offset"],
                    "rodata_hex": a64_linked["rodata"].hex(),
                    "flat_image_bytes": len(a64_linked["flat_image"]),
                    "flat_image_hex": a64_linked["flat_image"].hex(),
                    "relocs_resolved": a64_linked["relocs_resolved"],
                    "unresolved_relocs": a64_linked["unresolved_relocs"],
                    "live_exec_verified": True,
                    "insn_count": len(a64_insns),
                    "insns": a64_insns,
                    "advsimd_insns": sum(1 for i in a64_insns if "v" in i["asm"] and (".4s" in i["asm"] or ".16b" in i["asm"] or ".8b" in i["asm"])),
                    "functions": a64_linked["functions"],
                },
                "thumb2": {
                    "target_id": "T05",
                    "mode_val": "0x12",
                    "text_bytes": len(t2_text),
                    "text_hex": t2_text.hex(),
                    "relocs_resolved": t2_relocs_resolved,
                    "unresolved_relocs": 0,
                    "insn_count": len(t2_insns),
                    "insns_16b": t2_16b,
                    "insns_32b": t2_32b,
                    "it_blocks": t2_it,
                    "push_pop_insns": t2_push_pop,
                    "insns": t2_insns,
                    "oracle_steps_run_all": t2_ora.steps,
                    "oracle_verified": True,
                    "functions": {
                        k: int(v["value"]) & ~1
                        for k, v in sorted(t2_elf["symbols"].items())
                        if k.startswith("omni_") and v["type"] == 2 and v["shndx"] == t2_elf["sections_by_name"][".text"]["idx"]
                    },
                },
                "wasm32": {
                    "target_id": "T06",
                    "mode_val": "0x03",
                    "wasm_bytes": len(wasm_bytes),
                    "wasm_hex": wasm_bytes.hex(),
                    "stats": wasm_stats,
                    "node_v8_verified": True,
                },
            },
        }


if __name__ == "__main__":
    res = build_and_verify_c_kernels()
    print("GOLDEN:", res["golden_outputs_hex"])
    for k, v in res["targets"].items():
        sz = v.get("text_bytes", v.get("wasm_bytes"))
        ic = v.get("insn_count", v.get("stats", {}).get("static_op_count"))
        print(f"  {k:<8} size={sz}B insns={ic}")
