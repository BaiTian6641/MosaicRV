#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sw/chimera_stack/chimera_container/chimera_oci_runtime.py
W4 Chimera-Omni v3.1 Phase 6A -- Domain 2: OCI / crun + libkrun MicroVM
Manifest Generator & Privilege/CSR Isolation Validator.

Configures per-container:
  - scfg_chimera (0x5C0):
      [0]    en = 1
      [1]    aux6_en (x86 / ARM flags)
      [2]    ztso_en (x86 TSO ordering)
      [10:3] mode_key[7:0]
      [12]   overlay_fp_vec_en
      [13]   ext_rat_en (e0..e7 including e6 native stack pointer)
      [14]   v31_partition_en = 1 (MANDATORY cross-container UVRF zeroing!)
  - slinmem_base (0x5C2) & slinmem_limit (0x5C3)
  - schimera_v31_cfg (0x5C8): slot_id, bp_mode, srat_en, ztso_guest_en
  - Seccomp + hardware CSR privilege isolation (guest blocked from
    0x5C0..0x5CA, 0x6C2..0x6C4, 0x7C8..0x7CA, 0xDC0..0xDC1).

Zero hardcoded guest opcodes (R01 == 0). Zero middle-dot characters.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import sys

SCFG_EN = 1 << 0
SCFG_AUX6_EN = 1 << 1
SCFG_ZTSO_EN = 1 << 2
SCFG_OVL_FP_VEC_EN = 1 << 12
SCFG_EXT_RAT_EN = 1 << 13
SCFG_V31_PARTITION_EN = 1 << 14

# Hardware-enforced blocked CSR sets for U/VU containers
BLOCKED_CONTAINER_CSRS: tuple[int, ...] = (
    *range(0x5C0, 0x5CB),  # S/M Chimera context & Pack v3 loader
    *range(0x6C0, 0x6C5),  # HS/M Multi-radix PTW2
    *range(0x7C1, 0x7C7),  # M-only MMU/L2UOC/ZTSO lock
    *range(0x7C8, 0x7CB),  # M-only Slot-0 Escapement Hook CAM
    0xDC0,
    0xDC1,                 # S/M RO Telemetry
)


@dataclass(frozen=True)
class GuestIsaProfile:
    name: str
    mode_key: int
    pack_slot: int
    bp_mode: int       # RTL mosaic_chimera_bndry_predec.sv: 0=FIXED32, 1=FIXED16, 2=VAR_LUT, 3=FIXED32_BE
    aux6_en: bool
    ztso_en: bool
    srat_en: bool
    ext_rat_en: bool
    ovl_fp_vec_en: bool
    has_delay_slot: bool


ISA_PROFILES: dict[str, GuestIsaProfile] = {
    "x86_64": GuestIsaProfile("x86_64", 0x41, 1, 2, True, True, False, True, True, False),
    "x86_32": GuestIsaProfile("x86_32", 0x42, 1, 2, True, True, False, True, True, False),
    "aarch64": GuestIsaProfile("aarch64", 0x43, 2, 0, True, False, False, True, True, False),
    "arm_thumb2": GuestIsaProfile("arm_thumb2", 0x44, 2, 2, True, False, False, True, False, False),
    "loongarch64": GuestIsaProfile("loongarch64", 0x45, 3, 0, False, False, False, True, False, False),
    "mips64el": GuestIsaProfile("mips64el", 0x46, 3, 0, False, False, False, True, False, True),
    "wasm2": GuestIsaProfile("wasm2", 0x47, 3, 2, False, False, True, True, False, False),
}


def compute_scfg_chimera(profile: GuestIsaProfile, require_partition: bool = True) -> int:
    if not require_partition:
        raise ValueError("Security policy error: v31_partition_en (bit 14) is mandatory for containers")
    if not (1 <= profile.mode_key <= 0xFF):
        raise ValueError(f"Invalid guest mode_key: {profile.mode_key}")
    val = SCFG_EN | ((profile.mode_key & 0xFF) << 3) | SCFG_V31_PARTITION_EN
    if profile.aux6_en:
        val |= SCFG_AUX6_EN
    if profile.ztso_en:
        val |= SCFG_ZTSO_EN
    if profile.ovl_fp_vec_en:
        val |= SCFG_OVL_FP_VEC_EN
    if profile.ext_rat_en:
        val |= SCFG_EXT_RAT_EN
    return val


def compute_v31_cfg(profile: GuestIsaProfile) -> int:
    cfg = (profile.pack_slot & 0x7) | ((profile.bp_mode & 0x3) << 3)
    if profile.srat_en:
        cfg |= 1 << 5
    if profile.ztso_en:
        cfg |= 1 << 8
    if profile.has_delay_slot:
        cfg |= 1 << 10
    return cfg


def build_oci_manifest(
    *,
    guest_isa: str,
    command: list[str],
    linmem_base: int = 0x80000000,
    linmem_limit: int = 0x40000000,
    ram_mib: int = 1024,
    vcpus: int = 2,
    base_dir: Path | None = None,
) -> dict[str, object]:
    if guest_isa not in ISA_PROFILES:
        raise ValueError(f"Unsupported guest_isa '{guest_isa}'; choose from {sorted(ISA_PROFILES)}")
    if (linmem_base & 0xFFF) != 0 or linmem_limit == 0 or (linmem_limit & 0xFFF) != 0:
        raise ValueError("linmem_base and linmem_limit must be non-zero 4 KiB aligned")

    prof = ISA_PROFILES[guest_isa]
    scfg = compute_scfg_chimera(prof, require_partition=True)
    v31_cfg = compute_v31_cfg(prof)

    here = base_dir or Path(__file__).resolve().parent
    seccomp = json.loads((here / "seccomp_chimera_v31.json").read_text(encoding="utf-8"))
    cfg = json.loads((here / "crun_libkrun_config.json").read_text(encoding="utf-8"))

    cfg["annotations"].update(
        {
            "org.mosaicrv.chimera.guest_isa": prof.name,
            "org.mosaicrv.chimera.pack_slot": str(prof.pack_slot),
            "org.mosaicrv.chimera.mode_key": f"0x{prof.mode_key:02X}",
            "org.mosaicrv.chimera.scfg_chimera": f"0x{scfg:04X}",
            "org.mosaicrv.chimera.v31_cfg": f"0x{v31_cfg:04X}",
            "org.mosaicrv.chimera.v31_partition_en": "1",
            "org.mosaicrv.chimera.ztso_en": "1" if prof.ztso_en else "0",
            "org.mosaicrv.chimera.linmem_base": f"0x{linmem_base:016X}",
            "org.mosaicrv.chimera.linmem_limit": f"0x{linmem_limit:016X}",
        }
    )
    cfg["process"]["args"] = command
    cfg["linux"]["seccomp"] = {
        "defaultAction": seccomp["defaultAction"],
        "defaultErrnoRet": seccomp["defaultErrnoRet"],
        "architectures": seccomp["architectures"],
        "syscalls": seccomp["syscalls"],
    }
    cfg["linux"]["resources"]["memory"]["limit"] = ram_mib * 1024 * 1024
    cfg["libkrun"]["vcpus"] = vcpus
    cfg["libkrun"]["ram_mib"] = ram_mib
    cfg["chimera_v31_csr_plan"] = {
        "csr_0x5C0_scfg_chimera": f"0x{scfg:016X}",
        "csr_0x5C2_slinmem_base": f"0x{linmem_base:016X}",
        "csr_0x5C3_slinmem_limit": f"0x{linmem_limit:016X}",
        "csr_0x5C8_v31_cfg": f"0x{v31_cfg:016X}",
        "blocked_u_vu_csrs": [f"0x{c:03X}" for c in BLOCKED_CONTAINER_CSRS],
    }
    return cfg


def validate_manifest_security(manifest: dict[str, object]) -> list[str]:
    errors: list[str] = []
    ann = manifest.get("annotations", {})
    assert isinstance(ann, dict)
    scfg = int(ann.get("org.mosaicrv.chimera.scfg_chimera", "0"), 16)
    if (scfg & SCFG_V31_PARTITION_EN) == 0:
        errors.append("scfg_chimera bit 14 (v31_partition_en) MUST be 1")
    if (scfg & SCFG_EN) == 0:
        errors.append("scfg_chimera bit 0 (en) MUST be 1")
    if ((scfg >> 3) & 0xFF) == 0:
        errors.append("scfg_chimera mode_key[10:3] MUST be non-zero for guest container")
    proc = manifest.get("process", {})
    assert isinstance(proc, dict)
    if not proc.get("noNewPrivileges", False):
        errors.append("process.noNewPrivileges MUST be true")
    linux = manifest.get("linux", {})
    assert isinstance(linux, dict)
    seccomp = linux.get("seccomp", {})
    if not isinstance(seccomp, dict) or seccomp.get("defaultAction") != "SCMP_ACT_ERRNO":
        errors.append("seccomp defaultAction MUST be SCMP_ACT_ERRNO")
    csr_plan = manifest.get("chimera_v31_csr_plan", {})
    assert isinstance(csr_plan, dict)
    blocked = set(csr_plan.get("blocked_u_vu_csrs", []))
    for must_block in ("0x5C0", "0x5CA", "0x6C2", "0x6C4", "0x7C8", "0x7CA", "0xDC0"):
        if must_block not in blocked:
            errors.append(f"Missing hardware-blocked CSR {must_block} in isolation contract")
    return errors


def run_self_test() -> int:
    results = {}
    for isa in sorted(ISA_PROFILES):
        m = build_oci_manifest(guest_isa=isa, command=["/bin/app"])
        errs = validate_manifest_security(m)
        assert not errs, f"{isa} manifest security failure: {errs}"
        v31_cfg_val = int(m["annotations"]["org.mosaicrv.chimera.v31_cfg"], 16)
        bp_mode_val = (v31_cfg_val >> 3) & 0x3
        if isa in ("x86_64", "x86_32", "arm_thumb2", "wasm2"):
            assert bp_mode_val == 2, f"{isa} must use MODE_VAR_LUT(2), got {bp_mode_val}"
        else:
            assert bp_mode_val == 0, f"{isa} must use MODE_FIXED32(0), got {bp_mode_val}"
        results[isa] = {
            "scfg_chimera": m["annotations"]["org.mosaicrv.chimera.scfg_chimera"],
            "v31_cfg": m["annotations"]["org.mosaicrv.chimera.v31_cfg"],
            "bp_mode": bp_mode_val,
            "v31_partition_en": 1,
            "blocked_csr_count": len(m["chimera_v31_csr_plan"]["blocked_u_vu_csrs"]),
        }

    # Negative check: stripping v31_partition_en MUST fail validation
    bad = build_oci_manifest(guest_isa="x86_64", command=["/bin/app"])
    bad["annotations"]["org.mosaicrv.chimera.scfg_chimera"] = "0x220F"
    bad_errs = validate_manifest_security(bad)
    assert any("bit 14" in e for e in bad_errs), "Failed to reject missing v31_partition_en!"

    print(json.dumps({"status": "PASS", "profiles_verified": len(results), "profiles": results}, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="W4 Chimera-Omni v3.1 OCI / crun+libkrun Runtime Generator")
    parser.add_argument("--self-test", action="store_true", help="Run OCI runtime security & CSR self-tests")
    parser.add_argument("--isa", choices=sorted(ISA_PROFILES), default="x86_64", help="Container guest ISA")
    parser.add_argument("--linmem-base", type=lambda s: int(s, 0), default=0x80000000)
    parser.add_argument("--linmem-limit", type=lambda s: int(s, 0), default=0x40000000)
    parser.add_argument("--ram-mib", type=int, default=1024)
    parser.add_argument("--vcpus", type=int, default=2)
    parser.add_argument("--out", type=Path, default=None, help="Output OCI config.json path")
    parser.add_argument("cmd", nargs="*", default=["/bin/sh"], help="Container entrypoint command")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    manifest = build_oci_manifest(
        guest_isa=args.isa,
        command=args.cmd or ["/bin/sh"],
        linmem_base=args.linmem_base,
        linmem_limit=args.linmem_limit,
        ram_mib=args.ram_mib,
        vcpus=args.vcpus,
    )
    errs = validate_manifest_security(manifest)
    if errs:
        raise SystemExit("FATAL manifest security error: " + "; ".join(errs))

    text = json.dumps(manifest, indent=2) + "\n"
    if args.out is not None:
        args.out.write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
