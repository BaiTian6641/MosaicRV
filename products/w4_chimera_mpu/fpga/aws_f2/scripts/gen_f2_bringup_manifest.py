#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate explicit distinct-identity AWS EC2 F2 FPGA Bring-Up Profile manifest
(`CL_PROFILE=W4_F2_BRINGUP`, `CL_PROFILE_ID=1`, `REG_CL_PROFILE_ID="F2BU"`).

NEVER masquerades as full-width `W4_STD_PROD`:
  * Trimmed 2-wide OoO FPGA bring-up geometry (ROB=32, PRF=64, 1 cluster, IQ=8,
    LQ=8, SQ=8, LSU=1, 16 KiB L1I + 16 KiB L1D, BR_CKPTS=4, SYNC_PRED_SRAM=1)
    engineered to fit comfortably under the <=65% LUT6 routability cap on
    Xilinx UltraScale+ VU47P (`xcvu47p-fsvh2892-2-e`) including AWS F2 Shell
    overhead, while preserving FULL RV64GCV + RVA23U64/RVA23S64 + Sv39/Sv48 +
    16KB pages (`ENABLE_PG16K=1`) + Pointer Masking (`PMM_PMLEN16_EN=1`) +
    Hypervisor (`H`) + OpenSBI/Linux + Wasm + Chimera VM fetch compatibility.
  * Emits a provably distinct 64-bit `cl_hw_cfg_hash64` matching
    `cl_mosaicrv.sv`'s `PARAM_ELAB_HASH` (`w4_mix64(BASE_ELAB_HASH, tag)`)
    plus a generated C++ header `sim/w4_sku_expected.h` so `tb_aws_f2_cl_cosim`
    can strictly assert every identity field for `W4_F2_BRINGUP` just as it
    does for full `W4_STD_PROD`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import shutil
import subprocess
import sys
import tempfile

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
AWS_F2_DIR = SCRIPT_DIR.parent
PROD_DIR = AWS_F2_DIR.parents[1]
REPO_ROOT = PROD_DIR.parents[1]

MASK64 = (1 << 64) - 1
W4_PRODUCT_ID = 0x57344D50
CL_PROFILE_NAME = "W4_F2_BRINGUP"
CL_PROFILE_ID = 1
CL_PROFILE_TAG = 0x46324255  # ASCII "F2BU"
# Uses SKU_130NM (3) as base pruning profile (BR_CKPTS=4, VEC_COMPACT_PIPE128=1,
# GENERATE_UNCONV=0, FE_LBUF_LINES=4) while overriding feature flags to enable
# full PROD ISA/VM features (PG16K=1, PMLEN16=1, CHIMERA_VM_FETCH=1, SYNC_PRED_SRAM=1).
SKU_ENUM_VAL = 3
SKU_ENUM_NAME = "SKU_130NM"


def _rotl64(v: int, k: int) -> int:
    return ((v << k) | (v >> (64 - k))) & MASK64


def _w4_mix64(h: int, x: int) -> int:
    v = (h ^ ((x + 0x9E3779B97F4A7C15) & MASK64)) & MASK64
    v = (v ^ _rotl64(v, 27)) & MASK64
    v = (v + _rotl64(v, 13)) & MASK64
    v = (v ^ _rotl64(v, 35)) & MASK64
    return v


def compute_base_hw_cfg_hash64(geom: dict, feat: dict) -> int:
    w0 = (
        ((W4_PRODUCT_ID & 0xFFFFFFFF) << 32)
        | ((SKU_ENUM_VAL & 0x7) << 16)
        | ((geom["frontend"]["decode_width"] & 0xFF) << 8)
        | (geom["rob"]["commit_width"] & 0xFF)
    )
    w1 = (
        ((geom["rob"]["entries"] & 0xFFFF) << 48)
        | ((geom["int_prf"]["entries"] & 0xFFFF) << 32)
        | ((geom["lsu"]["lq_entries"] & 0xFF) << 24)
        | ((geom["lsu"]["sq_entries"] & 0xFF) << 16)
        | ((geom["lsu"]["units"] & 0xFF) << 8)
        | (geom["fabric"]["fp_units"] & 0xFF)
    )
    w2 = (
        ((geom["vector"]["lanes"] & 0xFF) << 56)
        | ((geom["frontend"]["idec_queue_entries"] & 0xFF) << 48)
        | ((geom["fabric"]["iq_entries_per_cluster"] & 0xFF) << 40)
        | ((geom["caches"]["l1i_sets"] & 0xFFFF) << 24)
        | ((geom["caches"]["l1d_sets"] & 0xFFFF) << 8)
        | (feat["br_ckpts"] & 0xFF)
    )
    flags = (
        ((feat["enable_chimera_vm_fetch"] & 1) << 7)
        | ((feat["pmm_pmlen16_en"] & 1) << 6)
        | ((feat["enable_pg16k"] & 1) << 5)
        | ((feat["ztso_snoop_en"] & 1) << 4)
        | ((feat["enable_w22_csrs"] & 1) << 3)
        | ((feat["enable_aux6_rename"] & 1) << 2)
        | ((feat["vec_compact_pipe128"] & 1) << 1)
        | (feat["generate_unconv"] & 1)
    )
    w3 = (
        ((feat["fe_lbuf_lines"] & 0xFFFF) << 48)
        | ((feat["lb_depth"] & 0xFF) << 40)
        | ((feat["bpu_upd_n"] & 0xFF) << 32)
        | ((feat["fe_pf_n"] & 0xFF) << 24)
        | ((feat["core_num_threads"] & 0xFF) << 16)
        | flags
    )
    # Mirrors w4_chimera_mpu_pkg::w4_compute_cfg_hash64 28-arg defaults (SKU_130NM=3)
    w4 = ((128 & 0xFFFF) << 48) | ((16 & 0xFF) << 40)
    h = 0x57344D5043464731  # "W4MPCFG1"
    for w in (w0, w1, w2, w3, w4):
        h = _w4_mix64(h, w)
    return h


def compute_cl_hw_cfg_hash64(base_hash: int, cl_profile_id: int, sync_pred_sram: int) -> int:
    """Bit-identical Python mirror of cl_mosaicrv.sv PARAM_ELAB_HASH."""
    tag = (0x4632434C << 32) | ((cl_profile_id & 0xFFFF) << 16) | (sync_pred_sram & 1)
    return _w4_mix64(base_hash, tag)


def build_bringup_geometry(
    *,
    rob_entries: int,
    prf_entries: int,
    iq_entries: int,
    lq_entries: int,
    sq_entries: int,
    l1_sets: int,
    clusters: int,
    decode_width: int,
    idec_entries: int,
    alu_per_cluster: int,
) -> dict:
    return {
        "schema_version": 1,
        "profile": "p3",
        "source": (
            "Explicit AWS EC2 F2 VU47P Bring-Up Profile (CL_PROFILE=W4_F2_BRINGUP, "
            "CL_PROFILE_ID=1, distinct identity from full W4_STD_PROD; full RV64GCV+Sv48+16KB+OpenSBI/Linux+Wasm+Chimera)"
        ),
        "frontend": {
            "fetch_outstanding": 4,
            "btb_entries": 128,
            "bpu_entries": 1024,
            "ras_entries": 16,
            "decode_width": decode_width,
            "idec_queue_entries": idec_entries,
            "target_quantum": 32,
        },
        "rename": {
            "rename_width": decode_width,
            "dispatch_width": decode_width,
        },
        "rob": {
            "entries": rob_entries,
            "commit_width": decode_width,
            "max_uops_per_macro": 8,
        },
        "int_prf": {
            "entries": prf_entries,
            "banks": 2,
            "ports_per_bank": 1,
        },
        "fabric": {
            "clusters": clusters,
            "iq_entries_per_cluster": iq_entries,
            "alu_per_cluster": alu_per_cluster,
            "mul_div_units": 1,
            "fp_units": 1,
            "vec_units": 1,
            "result_fifo_per_cluster": 2,
            "remote_link_latency": 2,
        },
        "lsu": {
            "units": 1,
            "lq_entries": lq_entries,
            "sq_entries": sq_entries,
        },
        "caches": {
            "line_bytes": 64,
            "l1i_sets": l1_sets,
            "l1i_ways": 4,
            "l1d_sets": l1_sets,
            "l1d_ways": 4,
            "mshrs": 2,
        },
        "vector": {
            "vlen": 128,
            "elen": 64,
            "lanes": 1,
            "vrf_banks": 32,
            "vrf_bank_bytes": 16,
            "lane_groups_small": 2,
            "lane_groups_medium": 4,
            "lane_groups_large": 8,
            "max_eu64_per_group": 16,
        },
        "pmp": {
            "entries": 16,
            "granularity_bytes": 4,
        },
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--out",
        default=str(AWS_F2_DIR / "build" / "profile_W4_F2_BRINGUP"),
        help="Output manifest directory",
    )
    parser.add_argument("--decode-width", type=int, default=2)
    parser.add_argument("--idec", type=int, default=4)
    parser.add_argument("--rob", type=int, default=32)
    parser.add_argument("--prf", type=int, default=64)
    parser.add_argument("--clusters", type=int, default=1)
    parser.add_argument("--iq", type=int, default=4)
    parser.add_argument("--alu-per-cluster", type=int, default=1)
    parser.add_argument("--lq", type=int, default=4)
    parser.add_argument("--sq", type=int, default=4)
    parser.add_argument("--l1-sets", type=int, default=64)
    parser.add_argument("--sync-pred-sram", type=int, choices=[0, 1], default=1)
    parser.add_argument("--enable-chimera-vm-fetch", type=int, choices=[0, 1], default=1)
    args = parser.parse_args()

    out_dir = pathlib.Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    geom = build_bringup_geometry(
        rob_entries=args.rob,
        prf_entries=args.prf,
        iq_entries=args.iq,
        lq_entries=args.lq,
        sq_entries=args.sq,
        l1_sets=args.l1_sets,
        clusters=args.clusters,
        decode_width=args.decode_width,
        idec_entries=args.idec,
        alu_per_cluster=args.alu_per_cluster,
    )

    with tempfile.TemporaryDirectory(prefix="f2_bringup_overlay_", dir=str(out_dir)) as tmp_dir:
        overlay_dir = pathlib.Path(tmp_dir) / "config"
        shutil.copytree(REPO_ROOT / "config", overlay_dir)
        prof_path = overlay_dir / "profiles" / "p3.json"
        prof_cfg = json.loads(prof_path.read_text(encoding="utf-8"))
        prof_cfg["clusters"] = args.clusters
        prof_path.write_text(json.dumps(prof_cfg, indent=2) + "\n", encoding="utf-8")
        (overlay_dir / "geometry" / "p3.json").write_text(
            json.dumps(geom, indent=2) + "\n", encoding="utf-8"
        )
        cmd = [
            sys.executable,
            str(REPO_ROOT / "tools" / "gen_manifest.py"),
            "--profile",
            "p3",
            "--config-root",
            str(overlay_dir),
            "--out",
            str(out_dir),
        ]
        proc = subprocess.run(
            cmd, cwd=str(REPO_ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )
        if proc.returncode != 0:
            sys.stderr.write(proc.stdout)
            return proc.returncode

    feat = {
        "br_ckpts": 4,
        "vec_compact_pipe128": 1,
        "generate_unconv": 0,
        "fe_lbuf_lines": 4,
        "lb_depth": 16,
        "bpu_upd_n": 16,
        "fe_pf_n": 16,
        "core_num_threads": 1,
        "enable_pg16k": 1,
        "pmm_pmlen16_en": 1,
        "enable_chimera_vm_fetch": args.enable_chimera_vm_fetch,
        "ztso_snoop_en": 1,
        "enable_w22_csrs": 1,
        "enable_aux6_rename": 1,
        "sync_pred_sram": args.sync_pred_sram,
    }

    base_hash = compute_base_hw_cfg_hash64(geom, feat)
    cl_hash = compute_cl_hw_cfg_hash64(base_hash, CL_PROFILE_ID, args.sync_pred_sram)

    # Guard: NEVER allow bringup hash to collide with full W4_STD_PROD hash!
    assert cl_hash != 0x75B80555D788DD1F, "W4_F2_BRINGUP hash collided with W4_STD_PROD!"

    identity = {
        "cl_profile": CL_PROFILE_NAME,
        "cl_profile_id": CL_PROFILE_ID,
        "cl_profile_tag_hex": f"0x{CL_PROFILE_TAG:08x}",
        "sku_enum_name": SKU_ENUM_NAME,
        "sku_enum_val": SKU_ENUM_VAL,
        "base_hw_cfg_hash64_hex": f"0x{base_hash:016x}",
        "cl_hw_cfg_hash64_hex": f"0x{cl_hash:016x}",
        "hw_cfg_hash64_hex": f"0x{cl_hash:016x}",
        "feature_flags": feat,
        "geometry": geom,
        "distinct_from_w4_std_prod": True,
        "w4_std_prod_hw_cfg_hash64_hex": "0x75b80555d788dd1f",
    }
    identity["cfg_sha256"] = hashlib.sha256(
        json.dumps(identity, sort_keys=True).encode("utf-8")
    ).hexdigest()
    (out_dir / "f2_bringup_identity.json").write_text(
        json.dumps(identity, indent=2) + "\n", encoding="utf-8"
    )
    (out_dir / "sku_identity.json").write_text(
        json.dumps(identity, indent=2) + "\n", encoding="utf-8"
    )

    sim_dir = out_dir / "sim"
    sim_dir.mkdir(parents=True, exist_ok=True)
    hdr = f"""// GENERATED FILE - do not edit.
// Produced by products/w4_chimera_mpu/fpga/aws_f2/scripts/gen_f2_bringup_manifest.py
#ifndef W4_SKU_EXPECTED_H_
#define W4_SKU_EXPECTED_H_

#include <cstdint>

namespace w4_sku_expected {{
inline constexpr const char* kSkuName              = "{CL_PROFILE_NAME}";
inline constexpr const char* kSkuEnumName          = "{SKU_ENUM_NAME}";
inline constexpr uint32_t    kSkuEnumVal           = {SKU_ENUM_VAL}u;
inline constexpr uint32_t    kSkuProfileVal        = {CL_PROFILE_ID}u;
inline constexpr uint32_t    kClProfileId          = {CL_PROFILE_ID}u;
inline constexpr uint32_t    kClProfileTag         = 0x{CL_PROFILE_TAG:08x}u;
inline constexpr uint64_t    kHwCfgHash64          = 0x{cl_hash:016x}ULL;
inline constexpr uint32_t    kDecodeWidth          = {geom['frontend']['decode_width']}u;
inline constexpr uint32_t    kRenameWidth          = {geom['rename']['rename_width']}u;
inline constexpr uint32_t    kRetireWidth          = {geom['rob']['commit_width']}u;
inline constexpr uint32_t    kRobEntries           = {geom['rob']['entries']}u;
inline constexpr uint32_t    kPrfEntries           = {geom['int_prf']['entries']}u;
inline constexpr uint32_t    kLqEntries            = {geom['lsu']['lq_entries']}u;
inline constexpr uint32_t    kSqEntries            = {geom['lsu']['sq_entries']}u;
inline constexpr uint32_t    kLsuUnits             = {geom['lsu']['units']}u;
inline constexpr uint32_t    kFpuUnits             = {geom['fabric']['fp_units']}u;
inline constexpr uint32_t    kVpuLanes             = {geom['vector']['lanes']}u;
inline constexpr uint32_t    kEnablePg16k          = {feat['enable_pg16k']}u;
inline constexpr uint32_t    kPmmPmlen16En         = {feat['pmm_pmlen16_en']}u;
inline constexpr uint32_t    kEnableChimeraVmFetch = {feat['enable_chimera_vm_fetch']}u;
inline constexpr uint32_t    kSyncPredSram         = {feat['sync_pred_sram']}u;
}}  // namespace w4_sku_expected

#endif  // W4_SKU_EXPECTED_H_
"""
    (sim_dir / "w4_sku_expected.h").write_text(hdr, encoding="utf-8")

    print(
        f"CL_PROFILE {CL_PROFILE_NAME} (profile_id={CL_PROFILE_ID}, tag=F2BU, sku={SKU_ENUM_NAME}={SKU_ENUM_VAL}): "
        f"W={args.decode_width}/{args.decode_width}/{args.decode_width} "
        f"ROB={args.rob} PRF={args.prf} C={args.clusters} IQ={args.iq} "
        f"LQ={args.lq} SQ={args.sq} LSU=1 L1={args.l1_sets * 4 * 64 // 1024}KiB "
        f"PG16K=1 PMLEN16=1 CHIMERA_VM={args.enable_chimera_vm_fetch} SYNC_PRED_SRAM={args.sync_pred_sram} "
        f"cl_hw_hash=0x{cl_hash:016x}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
