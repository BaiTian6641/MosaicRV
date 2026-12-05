#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate products/w4_chimera_mpu/pnr/icsprout55_w4_prod/pdk_lock.json with
SHA256 checksums for every ICsprout55 v2 PDK and official ics55_ecos_sram file
used in Track B1, plus exact tool versions and honest evidence-tier boundaries.
"""

from __future__ import annotations

import hashlib
import json
import subprocess
from datetime import datetime, timezone
from pathlib import Path

OUT_DIR = Path(__file__).resolve().parent
PDK_ROOT = Path("/Users/flare/mosaic-ref/pdk/icsprout55-pdk")
SRAM_ROOT = Path("/Users/flare/mosaic-ref/pdk/ics55_ecos_sram")
SLANG_SO = Path("/Users/flare/mosaic-ref/eda/yosys-slang/build/slang.so")


def sha256_file(path: Path) -> dict:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return {
        "path": str(path),
        "bytes": path.stat().st_size,
        "sha256": h.hexdigest(),
    }


def run_out(cmd: list[str]) -> str:
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        return (r.stdout.strip() or r.stderr.strip()).splitlines()[0]
    except Exception as exc:
        return f"error: {exc}"


def main() -> None:
    pdk_commit = run_out(["git", "-C", str(PDK_ROOT), "rev-parse", "HEAD"])
    pdk_tag = run_out(["git", "-C", str(PDK_ROOT), "describe", "--tags", "--always"])
    sram_commit = run_out(["git", "-C", str(SRAM_ROOT), "rev-parse", "HEAD"])
    ecc_pdk = json.loads((PDK_ROOT / "ecc-pdk.json").read_text())

    pdk_files = [
        PDK_ROOT / "prtech/techLEF/N551P6M_ecos.lef",
        PDK_ROOT / "prtech/techLEF/N551P6M.lef",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/lef/ICsprout55_9TSVT_basic.lef",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/lef/ICsprout55_9TLVT_basic.lef",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/lef/ICsprout55_9THVT_basic.lef",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_tt_v1p2_25c_basic_nldm.lib",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ss_v1p08_125c_basic_nldm.lib",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_SVT/liberty/ICsprout55_9TSVT_ff_v1p32_-40c_basic_nldm.lib",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/liberty/ICsprout55_9TLVT_tt_v1p2_25c_basic_nldm.lib",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_LVT/liberty/ICsprout55_9TLVT_ss_v1p08_125c_basic_nldm.lib",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/liberty/ICsprout55_9THVT_tt_v1p2_25c_basic_nldm.lib",
        PDK_ROOT / "IP/STD_cell/ICsprout55_SC9T_BASIC_HVT/liberty/ICsprout55_9THVT_ss_v1p08_125c_basic_nldm.lib",
        PDK_ROOT / "IP/IO/lef/IC055L_GPIO3P3V_CDG_6M.lef",
        PDK_ROOT / "IP/IO/lef/IC055L_PAD_1P6M_5IM_T4M2.lef",
        PDK_ROOT / "IP/IO/liberty/ic055l_gpio3p3v_cdg_tt_v1p20_v2p50_25c_nldm.lib",
        PDK_ROOT / "IP/IO/liberty/ic055l_gpio3p3v_cdg_ss_v1p08_v2p25_125c_nldm.lib",
        PDK_ROOT / "techfile/icsprout55.layermap",
    ]
    pdk_manifest = {}
    for p in pdk_files:
        assert p.is_file(), f"Missing PDK file: {p}"
        rel = str(p.relative_to(PDK_ROOT))
        pdk_manifest[rel] = sha256_file(p)

    macro_names = [
        "ics55_ecos_sram_256x128_m4",
        "ics55_ecos_sram_128x64_m4_vt2",
        "ics55_ecos_sram_64x128_m4",
        "ics55_ecos_sram_32x128_m4_vt2",
        "ics55_ecos_sram_128x32_m4_ww",
        "ics55_ecos_sram_256x64_m4_ww",
        "ics55_ecos_sram_256x32_m4_lp",
        "ics55_ecos_sram_512x64_m4",
        "ics55_ecos_sram_64x64_m4_ww",
    ]
    sram_manifest = {}
    for m in macro_names:
        mdir = SRAM_ROOT / "macros" / m / m
        assert mdir.is_dir(), f"Missing SRAM macro dir: {mdir}"
        files = {}
        for sub in ("lef", "lib", "verilog", "power", "doc"):
            sdir = mdir / sub
            if sdir.is_dir():
                for fp in sorted(sdir.iterdir()):
                    if fp.is_file():
                        files[f"{sub}/{fp.name}"] = sha256_file(fp)
        has_gds = any(mdir.rglob("*.gds*"))
        has_cdl = any(mdir.rglob("*.cdl*")) or any(mdir.rglob("*.sp"))
        sram_manifest[m] = {
            "macro_dir": str(mdir),
            "gds_present": has_gds,
            "cdl_present": has_cdl,
            "file_count": len(files),
            "files": files,
        }

    orfs_digest = run_out([
        "limactl", "shell", "mosaic-rosetta", "--", "docker",
        "image", "inspect", "openroad/orfs:latest",
        "--format", "{{.Id}} {{.RepoDigests}} {{.Created}}",
    ])

    lock = {
        "schema_version": 1,
        "generated_utc": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "target_sku": "W4_STD_PROD",
        "sku_wire_val": 4,
        "hw_cfg_hash64": "0x75b80555d788dd1f",
        "pdk": {
            "name": "ICsprout55 v2 (55nm 9-track 1P6M: MET1-MET5 + T4M2 + RDL)",
            "root": str(PDK_ROOT),
            "git_commit": pdk_commit,
            "git_tag": pdk_tag,
            "ecc_pdk_release": ecc_pdk.get("release"),
            "core_voltage_v": 1.20,
            "io_voltage_v": 2.50,
            "stdcell_track_height": "9T (SC9T_site 0.200 x 1.800 um)",
            "files": pdk_manifest,
        },
        "sram_macros": {
            "root": str(SRAM_ROOT / "macros"),
            "git_commit": sram_commit,
            "compiler_family": "TMHDSPZ055ABA (ICsprout55 ECOS SRAM)",
            "macros": sram_manifest,
        },
        "tools": {
            "yosys": run_out(["yosys", "-V"]),
            "yosys_slang_so": sha256_file(SLANG_SO),
            "verilator": run_out(["verilator", "--version"]),
            "slang_tidy": run_out(["slang-tidy", "--version"]),
            "openroad_container": {
                "lima_vm": "mosaic-rosetta",
                "image": "openroad/orfs:latest",
                "inspect": orfs_digest,
                "binary": "/OpenROAD-flow-scripts/tools/install/OpenROAD/bin/openroad",
            },
        },
        "evidence_tier": {
            "tier_label": "public_pdk_lef_liberty_behavioral_pnr_and_floorplan",
            "verified_on_disk": [
                "ICsprout55 v2 public tech LEF (N551P6M_ecos.lef) & 9T SVT/LVT/HVT stdcell LEF + NLDM Liberty",
                "ICsprout55 IO pad LEF & NLDM Liberty (IC055L_GPIO3P3V_CDG_6M, IC055L_PAD_1P6M_5IM_T4M2)",
                "Official ics55_ecos_sram_* LEF abstracts, 8-corner NLDM Liberty, CPF power intent, and behavioral Verilog models (*.v, *_core.v, *_stub.v)",
                "Verilator behavioral equivalence + negative-control verification against official SRAM Verilog models",
                "Yosys + OpenROAD physical placement, PDN, CTS, TritonRoute detailed routing, STA, and VCD-annotated OpenSTA power",
            ],
            "shuttle_signoff_gates_open": [
                {
                    "gate": "foundry_shuttle_pdk_revision",
                    "status": "OPEN_NOT_CLAIMED",
                    "detail": "Public icsprout55-pdk v2-2026.10.28-r1 README marks this PDK as preview/engineering-shuttle only; tapeout requires frozen foundry shuttle PDK revision.",
                },
                {
                    "gate": "signoff_parasitic_rcx_deck",
                    "status": "OPEN_NOT_CLAIMED",
                    "detail": "No calibrated foundry QRC/StarRC/OpenRCX signoff RCX extraction rules ship in public icsprout55-pdk; STA uses N551P6M_ecos.lef nominal layer R/C estimates (explicitly labeled estimated_lef_rc, not foundry extracted SPEF).",
                },
                {
                    "gate": "calibre_drc_lvs_antenna_signoff",
                    "status": "OPEN_NOT_CLAIMED",
                    "detail": "Public pv/DRC and pv/LVS preview rules exist, but licensed Calibre full-chip DRC/LVS/ANT signoff on merged GDSII is not run here.",
                },
                {
                    "gate": "sram_gds_cdl_merge_owner",
                    "status": "OPEN_NOT_CLAIMED",
                    "detail": "Public ics55_ecos_sram packages ship doc/lef/lib/verilog/power only (gds_present=false, cdl_present=false); foundry/ECOS shuttle owner must merge SRAM GDSII and CDL for final tapeout stream-out and LVS.",
                },
            ],
        },
    }

    out_path = OUT_DIR / "pdk_lock.json"
    out_path.write_text(json.dumps(lock, indent=2) + "\n")
    print(f"Wrote {out_path} ({out_path.stat().st_size} bytes)")
    print(f"  PDK files locked : {len(pdk_manifest)}")
    print(f"  SRAM macros locked: {len(sram_manifest)} ({sum(v['file_count'] for v in sram_manifest.values())} files)")


if __name__ == "__main__":
    main()
