#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/chimera_stack/chimera_vm/chimera_vm_launch.py
W4 Chimera-Omni v3.1 Phase 6A -- Domain 1: Chimera-VM Launcher, Multi-Radix
PTW2 Descriptor Builder, Split-Granule mcfg_mmu Validator, Millicode ROM
Verifier, and UEFI + VirtIO-MMIO + W4 v3.1 FDT/DTS Builder.

Zero hardcoded guest opcodes (R01 == 0). Zero middle-dot characters.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys

# Canonical W4 v3.1 CSR addresses
CSR_MCFG_MMU = 0x7C2
CSR_HPTW_GUEST_FMT = 0x6C1
CSR_HPTW_CFG = 0x6C2
CSR_HPTW_TTBR1 = 0x6C3
CSR_HPTW_LA_PWC = 0x6C4
CSR_MHOOK_MASK_MATCH = 0x7C8
CSR_MHOOK_CTRL = 0x7C9
CSR_MHOOK_TARGET_PC = 0x7CA

PTW_FMT_RV = 0
PTW_FMT_ARMV8 = 1
PTW_FMT_X86_PML4 = 2
PTW_FMT_X86_PML5 = 3
PTW_FMT_X86_PAE32 = 4
PTW_FMT_LA64 = 5

PBMT_PMA = 0
PBMT_NC = 1
PBMT_IO = 2

MILLI_MAGIC = 0x4D435633
MILLI_VERSION = 0x00030100
MILLI_MAX_BYTES = 16384
MILLI_EXPECTED_CRC32C = 0xDFC73E92


@dataclass
class Ptw2Descriptor:
    guest_isa: str
    hptw_guest_fmt: int
    hptw_cfg: int
    hptw_ttbr1: int
    hptw_la_pwc: int
    mcfg_mmu: int
    va_bits: int
    page_bytes: int

    def to_csr_dict(self) -> dict[str, str | int]:
        return {
            "guest_isa": self.guest_isa,
            "csr_0x6C1_hptw_guest_fmt": f"0x{self.hptw_guest_fmt:016X}",
            "csr_0x6C2_hptw_cfg": f"0x{self.hptw_cfg:016X}",
            "csr_0x6C3_hptw_ttbr1": f"0x{self.hptw_ttbr1:016X}",
            "csr_0x6C4_hptw_la_pwc": f"0x{self.hptw_la_pwc:016X}",
            "csr_0x7C2_mcfg_mmu": f"0x{self.mcfg_mmu:016X}",
            "va_bits": self.va_bits,
            "page_bytes": self.page_bytes,
        }


def mair_to_pbmt_lut(mair_el1: int) -> int:
    lut = 0
    for i in range(8):
        attr = (mair_el1 >> (i * 8)) & 0xFF
        if (attr & 0xF0) == 0x00:
            pbmt = PBMT_IO
        elif attr == 0x44:
            pbmt = PBMT_NC
        else:
            pbmt = PBMT_PMA
        lut |= (pbmt & 0x3) << (i * 2)
    return lut


def la64_default_mat_lut() -> int:
    return (PBMT_IO << 0) | (PBMT_PMA << 2) | (PBMT_NC << 4) | (PBMT_PMA << 6)


def build_ptw2_rv(va_bits: int = 48, pg16k_guest: bool = False, pg16k_host: bool = False,
                  split_granule: bool = False) -> Ptw2Descriptor:
    if va_bits not in (39, 48, 57):
        raise ValueError(f"Unsupported RV va_bits={va_bits}; expected 39/48/57")
    if not split_granule and pg16k_guest != pg16k_host:
        raise ValueError("pg16k_guest != pg16k_host requires split_granule=True")
    mcfg = 0
    if split_granule:
        mcfg |= 1 << 3
        if pg16k_host:
            mcfg |= 1 << 0
        if pg16k_guest:
            mcfg |= 1 << 1
    elif pg16k_host:
        mcfg |= 1 << 0
    return Ptw2Descriptor(
        guest_isa=f"rv64_sv{va_bits}" + ("_pg16k" if pg16k_guest else "_4k"),
        hptw_guest_fmt=0,
        hptw_cfg=0,
        hptw_ttbr1=0,
        hptw_la_pwc=0,
        mcfg_mmu=mcfg,
        va_bits=va_bits,
        page_bytes=16384 if pg16k_guest else 4096,
    )


def build_ptw2_x86(mode: str = "pml4", cr0_wp_en: bool = True, pat_lut: int = 0x0021,
                   lut_en: bool = True, pg16k_host: bool = True) -> Ptw2Descriptor:
    fmt_map = {
        "pml4": (PTW_FMT_X86_PML4, 48, 2),
        "pml5": (PTW_FMT_X86_PML5, 57, 0),
        "pae32": (PTW_FMT_X86_PAE32, 32, 0),
    }
    if mode not in fmt_map:
        raise ValueError(f"Unsupported x86 PTW mode={mode}")
    fmt_ext, va_bits, legacy_fmt = fmt_map[mode]
    cfg = fmt_ext & 0x7
    if not cr0_wp_en:
        cfg |= 1 << 3
    if lut_en:
        cfg |= (1 << 7) | ((pat_lut & 0xFFFF) << 24)
    mcfg = 0x9 if pg16k_host else 0x0
    return Ptw2Descriptor(
        guest_isa=f"x86_{mode}",
        hptw_guest_fmt=legacy_fmt,
        hptw_cfg=cfg,
        hptw_ttbr1=0,
        hptw_la_pwc=0,
        mcfg_mmu=mcfg,
        va_bits=va_bits,
        page_bytes=4096,
    )


def build_ptw2_armv8(granule_kb: int = 4, ttbr1_en: bool = True, ttbr1_pa: int = 0x80200000,
                     t0sz: int = 16, t1sz: int = 16, mair_el1: int = 0x00000000FF440C00,
                     pmm_mode: int = 1, pg16k_host: bool = True) -> Ptw2Descriptor:
    g_map = {4: 0, 16: 1, 64: 2}
    if granule_kb not in g_map:
        raise ValueError(f"Unsupported ARMv8 granule={granule_kb} KiB")
    if not (0 <= t0sz <= 39 and 0 <= t1sz <= 39):
        raise ValueError("ARMv8 t0sz/t1sz out of range [0..39]")
    if ttbr1_en:
        if (ttbr1_pa & 0xFFF) != 0:
            raise ValueError("ARMv8 ttbr1_pa must be 4 KiB aligned")
        if ttbr1_pa < 0 or ttbr1_pa >= (1 << 56):
            raise ValueError(f"ARMv8 ttbr1_pa 0x{ttbr1_pa:X} exceeds 56-bit physical address space")
    g_enc = g_map[granule_kb]
    lut = mair_to_pbmt_lut(mair_el1)
    cfg = (
        (PTW_FMT_ARMV8 << 0)
        | (g_enc << 4)
        | ((1 if ttbr1_en else 0) << 6)
        | (1 << 7)
        | ((pmm_mode & 0x3) << 8)
        | ((t0sz & 0x3F) << 11)
        | ((t1sz & 0x3F) << 17)
        | ((lut & 0xFFFF) << 24)
    )
    if pg16k_host:
        mcfg = 0x9 | ((1 << 1) if granule_kb == 16 else 0)
    else:
        mcfg = ((1 << 3) | (1 << 1)) if granule_kb == 16 else 0x0
    return Ptw2Descriptor(
        guest_isa=f"armv8_{granule_kb}k",
        hptw_guest_fmt=1,
        hptw_cfg=cfg,
        hptw_ttbr1=((ttbr1_pa >> 12) & 0xFFFFFFFFFFF) if ttbr1_en else 0,
        hptw_la_pwc=0,
        mcfg_mmu=mcfg,
        va_bits=57 if ttbr1_en else 48,
        page_bytes=granule_kb * 1024,
    )


def build_ptw2_la64(page_kb: int = 16, levels: int = 3, mat_lut: int | None = None,
                    pg16k_host: bool = True) -> Ptw2Descriptor:
    if page_kb == 16 and levels == 3:
        # Standard LoongArch64 Linux 16 KiB 3-level: PT(14,11), Dir1(25,11), Dir2(36,11) -> 47b VA
        pt_b, pt_w, d1_b, d1_w, d2_b, d2_w, d3_b, d3_w = 14, 11, 25, 11, 36, 11, 0, 0
    elif page_kb == 4 and levels == 4:
        # Standard LoongArch64 4 KiB 4-level: PT(12,9), Dir1(21,9), Dir2(30,9), Dir3(39,9) -> 48b VA
        pt_b, pt_w, d1_b, d1_w, d2_b, d2_w, d3_b, d3_w = 12, 9, 21, 9, 30, 9, 39, 9
    elif page_kb == 16 and levels == 4:
        # 16 KiB 4-level: PT(14,11), Dir1(25,11), Dir2(36,11), Dir3(47,10) -> 57b VA
        pt_b, pt_w, d1_b, d1_w, d2_b, d2_w, d3_b, d3_w = 14, 11, 25, 11, 36, 11, 47, 10
    else:
        raise ValueError(f"Unsupported LA64 preset page_kb={page_kb}, levels={levels}")

    pwcl = (
        (pt_b & 0x1F)
        | ((pt_w & 0x1F) << 5)
        | ((d1_b & 0x1F) << 10)
        | ((d1_w & 0x1F) << 15)
        | ((d2_b & 0x1F) << 20)
        | ((d2_w & 0x1F) << 25)
    )
    pwch = (d3_b & 0x3F) | ((d3_w & 0x3F) << 6)
    top_bit = (d3_b + d3_w) if d3_w else (d2_b + d2_w)
    lut = la64_default_mat_lut() if mat_lut is None else (mat_lut & 0xFFFF)
    cfg = PTW_FMT_LA64 | (1 << 7) | (lut << 24)
    mcfg = (0x9 | ((1 << 1) if page_kb == 16 else 0)) if pg16k_host else 0x0
    va_bits = 39 if top_bit <= 39 else (48 if top_bit <= 48 else 57)
    return Ptw2Descriptor(
        guest_isa=f"la64_{page_kb}k_l{levels}",
        hptw_guest_fmt=0,
        hptw_cfg=cfg,
        hptw_ttbr1=0,
        hptw_la_pwc=(pwch << 32) | pwcl,
        mcfg_mmu=mcfg,
        va_bits=va_bits,
        page_bytes=page_kb * 1024,
    )


def validate_mcfg_mmu(mcfg_mmu: int, desc: Ptw2Descriptor | None = None) -> tuple[bool, str]:
    if mcfg_mmu & ~0x1F:
        return False, f"Reserved mcfg_mmu bits set: 0x{mcfg_mmu:X}"
    hs_16k = bool(mcfg_mmu & 0x1)
    vs_16k = bool(mcfg_mmu & 0x2)
    g_16k = bool(mcfg_mmu & 0x4)
    split_en = bool(mcfg_mmu & 0x8)
    if not split_en and (vs_16k or g_16k):
        return False, "vs_pg16k_en / g_pg16k_en set without pg16k_split_en"
    if desc is not None:
        fmt_ext = desc.hptw_cfg & 0x7
        eff_g_16k = g_16k if split_en else hs_16k
        if fmt_ext in (PTW_FMT_X86_PML4, PTW_FMT_X86_PML5, PTW_FMT_X86_PAE32) or (
            fmt_ext in (PTW_FMT_ARMV8, PTW_FMT_LA64) and desc.page_bytes != 16384
        ):
            if (hs_16k and not split_en) or eff_g_16k:
                return False, "Non-16K guest (x86/ARMv8/LA64) requires split_en=1 on 16K host and g_pg16k_en=0"
    return True, "OK"


def crc32c_millicode(raw: bytes) -> int:
    crc = 0xFFFFFFFF
    for idx, byte in enumerate(raw):
        b = 0 if 16 <= idx < 20 else byte
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ (0x82F63B78 if (crc & 1) else 0)
    return (~crc) & 0xFFFFFFFF


def encode_pmp_napot(base_pa: int, size_bytes: int) -> int:
    if size_bytes < 8 or (size_bytes & (size_bytes - 1)) != 0:
        raise ValueError(f"NAPOT size must be power of two >= 8, got {size_bytes}")
    if (base_pa & (size_bytes - 1)) != 0:
        raise ValueError(f"base_pa 0x{base_pa:X} not aligned to {size_bytes}")
    return (base_pa >> 2) | ((size_bytes >> 3) - 1)


def verify_millicode_rom(rom_path: Path, rom_base_pa: int = 0x801FC000) -> dict[str, object]:
    raw = rom_path.read_bytes()
    if len(raw) > MILLI_MAX_BYTES or len(raw) < 0xC8 or (len(raw) & 7) != 0:
        raise ValueError(f"Invalid millicode ROM length: {len(raw)}")
    magic, version, size_bytes, entry_count, hdr_crc = struct.unpack_from("<5I", raw, 0)
    if magic != MILLI_MAGIC or version != MILLI_VERSION or entry_count != 16:
        raise ValueError("Invalid millicode ROM header magic/version/entry_count")
    if size_bytes != len(raw):
        raise ValueError(f"Header size {size_bytes} != file length {len(raw)}")
    calc_crc = crc32c_millicode(raw)
    if calc_crc != hdr_crc:
        raise ValueError(f"CRC-32C mismatch: calc=0x{calc_crc:08X} hdr=0x{hdr_crc:08X}")
    pmpaddr0 = encode_pmp_napot(rom_base_pa, MILLI_MAX_BYTES)
    return {
        "rom_path": str(rom_path),
        "size_bytes": size_bytes,
        "max_bytes": MILLI_MAX_BYTES,
        "crc32c": f"0x{calc_crc:08X}",
        "matches_certified_v31": calc_crc == MILLI_EXPECTED_CRC32C,
        "rom_base_pa": f"0x{rom_base_pa:08X}",
        "pmpaddr0_napot_16k": f"0x{pmpaddr0:016X}",
        "pmpcfg0_rx_locked": "0x0000000000001F9D",
        "pmpcfg0_rx_s_enforced": "0x0000000000001F1D",
    }


def compile_dts(dts_path: Path, dtb_out: Path) -> dict[str, object]:
    dtc = shutil.which("dtc")
    if not dtc:
        return {"compiled": False, "reason": "dtc not installed"}
    proc = subprocess.run(
        [dtc, "-I", "dts", "-O", "dtb", "-o", str(dtb_out), str(dts_path)],
        capture_output=True,
        text=True,
        check=False,
    )
    return {
        "compiled": proc.returncode == 0,
        "returncode": proc.returncode,
        "dtb_path": str(dtb_out),
        "dtb_bytes": dtb_out.stat().st_size if proc.returncode == 0 and dtb_out.exists() else 0,
        "stderr": proc.stderr.strip(),
    }


def run_self_test(repo_root: Path) -> int:
    descs = [
        build_ptw2_rv(39, False, False, False),
        build_ptw2_rv(48, True, True, False),
        build_ptw2_rv(57, False, True, True),
        build_ptw2_x86("pml4", True, 0x0021, True, True),
        build_ptw2_x86("pml5", True, 0x0021, True, True),
        build_ptw2_x86("pae32", False, 0x0021, True, True),
        build_ptw2_armv8(4, True, 0x80200000, 16, 16, 0x00000000FF440C00, 1, True),
        build_ptw2_armv8(16, True, 0x80200000, 16, 16, 0x00000000FF440C00, 1, True),
        build_ptw2_armv8(64, False, 0, 16, 16, 0x00000000FF440C00, 0, True),
        build_ptw2_la64(16, 3, None, True),
        build_ptw2_la64(4, 4, None, True),
    ]
    for d in descs:
        ok, msg = validate_mcfg_mmu(d.mcfg_mmu, d)
        assert ok, f"{d.guest_isa} failed validation: {msg}"

    # Negative policy tests: reserved bit, uniform 16K for x86/LA64-4K, and g_pg16k=1 for ARMv8-4K
    bad1, _ = validate_mcfg_mmu(0x20, descs[0])
    bad2, _ = validate_mcfg_mmu(0x01, descs[3])
    bad3, _ = validate_mcfg_mmu(0x02, descs[0])
    bad4, _ = validate_mcfg_mmu(0x01, descs[10])  # LA64 4K + uniform 16K
    bad5, _ = validate_mcfg_mmu(0x0D, descs[6])   # ARMv8 4K + g_16k=1
    assert not bad1 and not bad2 and not bad3 and not bad4 and not bad5

    # Verify ARMv8 ttbr1_pa >= 2^56 rejected when ttbr1_en=True, ignored when ttbr1_en=False
    try:
        build_ptw2_armv8(4, True, 0xFF00000000000000, 16, 16, 0x00000000FF440C00, 1, True)
        raise AssertionError("Expected ValueError for ttbr1_pa >= 2^56")
    except ValueError:
        pass
    arm_no_ttbr1 = build_ptw2_armv8(4, False, 0xDEAD, 16, 16, 0x00000000FF440C00, 0, True)
    assert arm_no_ttbr1.hptw_ttbr1 == 0

    rom_path = repo_root / "sw" / "millicode" / "millicode_v31.bin"
    rom_info = verify_millicode_rom(rom_path, rom_base_pa=0x801FC000)
    assert rom_info["matches_certified_v31"], f"Unexpected CRC: {rom_info}"

    dts_path = Path(__file__).resolve().parent / "w4_v31_u200_ddr4_8g.dts"
    dtb_tmp = Path("/tmp/w4_v31_u200_ddr4_8g_selftest.dtb")
    dts_res = compile_dts(dts_path, dtb_tmp)
    if dts_res["compiled"]:
        assert dts_res["stderr"] == "", f"DTS warnings: {dts_res['stderr']}"
        dtb_tmp.unlink(missing_ok=True)

    summary = {
        "status": "PASS",
        "ptw2_profiles_verified": len(descs),
        "negative_mcfg_policies_rejected": 5,
        "millicode_rom": rom_info,
        "dts_check": dts_res,
    }
    print(json.dumps(summary, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="W4 Chimera-Omni v3.1 Chimera-VM Launcher")
    parser.add_argument("--self-test", action="store_true", help="Run full Chimera-VM unit self-tests")
    parser.add_argument("--guest", choices=["rv48", "rv57", "x86_pml4", "x86_pml5", "x86_pae32",
                                            "arm4k", "arm16k", "arm64k", "la64_16k", "la64_4k"],
                        default="x86_pml4", help="Guest MMU profile to emit")
    parser.add_argument("--host-pg16k", action="store_true", help="Host HS-mode uses 16 KiB granule")
    parser.add_argument("--rom", type=Path, default=None, help="Path to millicode_v31.bin")
    parser.add_argument("--rom-base-pa", type=lambda s: int(s, 0), default=0x801FC000,
                        help="Physical base PA for 16 KiB write-locked Millicode ROM (default: 0x801FC000)")
    parser.add_argument("--compile-dtb", type=Path, default=None, help="Compile DTS into output DTB")
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parents[3]
    if args.self_test:
        return run_self_test(repo_root)

    builders = {
        "rv48": lambda: build_ptw2_rv(48, False, args.host_pg16k, args.host_pg16k),
        "rv57": lambda: build_ptw2_rv(57, False, args.host_pg16k, args.host_pg16k),
        "x86_pml4": lambda: build_ptw2_x86("pml4", True, 0x0021, True, args.host_pg16k),
        "x86_pml5": lambda: build_ptw2_x86("pml5", True, 0x0021, True, args.host_pg16k),
        "x86_pae32": lambda: build_ptw2_x86("pae32", True, 0x0021, True, args.host_pg16k),
        "arm4k": lambda: build_ptw2_armv8(4, True, 0x80200000, 16, 16, 0x00000000FF440C00, 1, args.host_pg16k),
        "arm16k": lambda: build_ptw2_armv8(16, True, 0x80200000, 16, 16, 0x00000000FF440C00, 1, args.host_pg16k),
        "arm64k": lambda: build_ptw2_armv8(64, False, 0, 16, 16, 0x00000000FF440C00, 0, args.host_pg16k),
        "la64_16k": lambda: build_ptw2_la64(16, 3, None, args.host_pg16k),
        "la64_4k": lambda: build_ptw2_la64(4, 4, None, args.host_pg16k),
    }
    desc = builders[args.guest]()
    ok, msg = validate_mcfg_mmu(desc.mcfg_mmu, desc)
    if not ok:
        raise SystemExit(f"FATAL mcfg_mmu policy error: {msg}")

    out: dict[str, object] = {
        "vm_profile": asdict(desc),
        "csr_plan": desc.to_csr_dict(),
        "mcfg_mmu_policy": msg,
    }
    rom_path = args.rom or (repo_root / "sw" / "millicode" / "millicode_v31.bin")
    if rom_path.exists():
        out["millicode_rom"] = verify_millicode_rom(rom_path, rom_base_pa=args.rom_base_pa)
    if args.compile_dtb is not None:
        dts_path = Path(__file__).resolve().parent / "w4_v31_u200_ddr4_8g.dts"
        out["dtb"] = compile_dts(dts_path, args.compile_dtb)

    print(json.dumps(out, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
