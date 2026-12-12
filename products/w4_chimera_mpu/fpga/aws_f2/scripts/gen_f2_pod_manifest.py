#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Generate explicit distinct-identity AWS EC2 F2 Tri-Mode Pod Profile manifests:
  * `W4_POD_F2` (`CL_PROFILE_ID=2`, `REG_CL_PROFILE_ID="W4PD"`, `BASE_WIDTH=2`:
    `2xW2 Split <-> 1xW4 Fused <-> D=2 MR-S-DCLS Lockstep`, engineered to fit
    `<= 65%` of `1x XCVU47P` on AWS EC2 `f2.6xlarge` Day-1).
  * `W8_POD_F2` (`CL_PROFILE_ID=3`, `REG_CL_PROFILE_ID="W8PD"`, `BASE_WIDTH=4`:
    `2xW4 Split <-> 1xW8 Fused <-> D=2 MR-S-DCLS Lockstep`, sharing 100% of the
    parameterized Pod RTL for Verilator Co-Sim + honest Yosys xcup & 55 nm sizing).

Emits a provably distinct 64-bit `hw_cfg_hash64` matching `cl_mosaicrv.sv`
`gen_pod_axi4.POD_ELAB_HASH` bit-for-bit, plus `sim/w4_sku_expected.h`.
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
SKU_ENUM_VAL = 3
SKU_ENUM_NAME = "SKU_130NM"

PROFILES = {
    "W4_POD_F2": {
        "cl_profile_id": 2,
        "cl_profile_tag": 0x57345044,  # "W4PD"
        "pod_product_id": 0x57345044,
        "base_width": 2,
        "decode_width": 4,
        "idec": 16,
        "rob": 32,
        "prf": 64,
        "prf_banks": 2,
        "clusters": 2,
        "iq": 4,
        "alu_per_cluster": 2,
        "muldiv_units": 1,
        "lsu_units": 1,
        "lq": 4,
        "sq": 4,
        "l1_sets": 32,
        "btb_entries": 32,
        "bpu_entries": 128,
        "pmp_entries": 0,
        "lb_depth": 4,
        "bpu_upd_n": 4,
        "fe_pf_n": 4,
        "tlb_sets": 2,
        "tlb_ways": 2,
        "pod_l0_bank_lines": 64,
    },
    "W8_POD_F2": {
        "cl_profile_id": 3,
        "cl_profile_tag": 0x57385044,  # "W8PD"
        "pod_product_id": 0x57385044,
        "base_width": 4,
        "decode_width": 8,
        "idec": 64,
        "rob": 64,
        "prf": 128,
        "prf_banks": 4,
        "clusters": 4,
        "iq": 8,
        "alu_per_cluster": 2,
        "muldiv_units": 2,
        "lsu_units": 3,
        "lq": 16,
        "sq": 16,
        "l1_sets": 64,
        "btb_entries": 128,
        "bpu_entries": 512,
        "pmp_entries": 16,
        "lb_depth": 16,
        "bpu_upd_n": 16,
        "fe_pf_n": 16,
        "tlb_sets": 4,
        "tlb_ways": 2,
        "pod_l0_bank_lines": 128,
    },
}


def _rotl64(v: int, k: int) -> int:
    return ((v << k) | (v >> (64 - k))) & MASK64


def _w4_mix64(h: int, x: int) -> int:
    v = (h ^ ((x + 0x9E3779B97F4A7C15) & MASK64)) & MASK64
    v = (v ^ _rotl64(v, 27)) & MASK64
    v = (v + _rotl64(v, 13)) & MASK64
    v = (v ^ _rotl64(v, 35)) & MASK64
    return v


def compute_pod_base_hash64(geom: dict, feat: dict) -> int:
    vec_lanes_eff = geom["vector"]["lanes"] if feat["pod_vec_enable"] else 0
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
        ((vec_lanes_eff & 0xFF) << 56)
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
        | ((feat["pod_vec_enable"] & 1) << 1)
        | (feat["generate_unconv"] & 1)
    )
    w3 = (
        ((feat["fe_lbuf_lines"] & 0xFFFF) << 48)
        | ((feat["lb_depth"] & 0xFF) << 40)
        | ((feat["bpu_upd_n"] & 0xFF) << 32)
        | ((feat["fe_pf_n"] & 0xFF) << 24)
        | ((2 & 0xFF) << 16)
        | flags
    )
    # Mirrors w4_chimera_mpu_pkg::w4_compute_cfg_hash64 28-arg defaults (SKU_130NM=3)
    w4 = ((128 & 0xFFFF) << 48) | ((16 & 0xFF) << 40)
    h = 0x57344D5043464731  # "W4MPCFG1"
    for w in (w0, w1, w2, w3, w4):
        h = _w4_mix64(h, w)
    return h


def compute_pod_cl_hash64(
    base_hash: int,
    *,
    pod_base_w: int,
    cl_profile_id: int,
    pod_tlb_sets: int,
    pod_tlb_ways: int,
    pod_vec_enable: int,
    sync_pred_sram: int,
) -> int:
    """Bit-identical Python mirror of cl_mosaicrv.sv gen_pod_axi4.POD_ELAB_HASH."""
    tag = (
        (0x504F4446 << 32)
        | ((pod_base_w & 0xFF) << 24)
        | ((cl_profile_id & 0xFF) << 16)
        | ((pod_tlb_sets & 0x7F) << 9)
        | ((pod_tlb_ways & 0xF) << 5)
        | ((pod_vec_enable & 1) << 4)
        | (sync_pred_sram & 1)
    )
    return _w4_mix64(base_hash, tag)


def build_pod_geometry(cfg: dict) -> dict:
    w = cfg["decode_width"]
    return {
        "schema_version": 1,
        "profile": "p3",
        "source": (
            f"Explicit AWS EC2 F2 Tri-Mode Pod Profile ({cfg['name']}, "
            f"CL_PROFILE_ID={cfg['cl_profile_id']}, BASE_WIDTH={cfg['base_width']})"
        ),
        "frontend": {
            "fetch_outstanding": 4,
            "btb_entries": cfg["btb_entries"],
            "bpu_entries": cfg["bpu_entries"],
            "ras_entries": 16,
            "decode_width": w,
            "idec_queue_entries": cfg["idec"],
            "target_quantum": 32,
        },
        "rename": {
            "rename_width": w,
            "dispatch_width": w,
        },
        "rob": {
            "entries": cfg["rob"],
            "commit_width": w,
            "max_uops_per_macro": 8,
        },
        "int_prf": {
            "entries": cfg["prf"],
            "banks": cfg["prf_banks"],
            "ports_per_bank": 1,
        },
        "fabric": {
            "clusters": cfg["clusters"],
            "iq_entries_per_cluster": cfg["iq"],
            "alu_per_cluster": cfg["alu_per_cluster"],
            "mul_div_units": cfg["muldiv_units"],
            "fp_units": 1,
            "vec_units": 1,
            "result_fifo_per_cluster": 2,
            "remote_link_latency": 2,
        },
        "lsu": {
            "units": cfg["lsu_units"],
            "lq_entries": cfg["lq"],
            "sq_entries": cfg["sq"],
        },
        "caches": {
            "line_bytes": 64,
            "l1i_sets": cfg["l1_sets"],
            "l1i_ways": 4,
            "l1d_sets": cfg["l1_sets"],
            "l1d_ways": 4,
            "mshrs": cfg.get("mshrs", 2),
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
            "entries": cfg["pmp_entries"],
            "granularity_bytes": 4,
        },
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=sorted(PROFILES.keys()), default="W4_POD_F2")
    parser.add_argument("--out", default="", help="Output manifest directory")
    parser.add_argument("--rob", type=int, default=0)
    parser.add_argument("--prf", type=int, default=0)
    parser.add_argument("--iq", type=int, default=0)
    parser.add_argument("--lq", type=int, default=0)
    parser.add_argument("--sq", type=int, default=0)
    parser.add_argument("--l1-sets", type=int, default=0)
    parser.add_argument("--mshrs", type=int, default=0)
    parser.add_argument("--idec", type=int, default=0)
    parser.add_argument("--lsu-units", type=int, default=0)
    parser.add_argument("--muldiv-units", type=int, default=0)
    parser.add_argument("--tlb-sets", type=int, default=0)
    parser.add_argument("--tlb-ways", type=int, default=0)
    parser.add_argument("--br-ckpts", type=int, default=4)
    parser.add_argument("--vec-enable", type=int, choices=[0, 1], default=0)
    parser.add_argument("--enable-pg16k", type=int, choices=[0, 1], default=0)
    parser.add_argument("--pmm-pmlen16", type=int, choices=[0, 1], default=0)
    parser.add_argument("--enable-chimera-vm-fetch", type=int, choices=[0, 1], default=0)
    parser.add_argument("--sync-pred-sram", type=int, choices=[0, 1], default=1)
    args = parser.parse_args()

    cfg = dict(PROFILES[args.profile])
    cfg["name"] = args.profile
    tlb_sets = args.tlb_sets if args.tlb_sets > 0 else cfg["tlb_sets"]
    tlb_ways = args.tlb_ways if args.tlb_ways > 0 else cfg["tlb_ways"]
    if args.rob > 0:
        cfg["rob"] = args.rob
    if args.prf > 0:
        cfg["prf"] = args.prf
    if args.iq > 0:
        cfg["iq"] = args.iq
    if args.lq > 0:
        cfg["lq"] = args.lq
    if args.sq > 0:
        cfg["sq"] = args.sq
    if args.l1_sets > 0:
        cfg["l1_sets"] = args.l1_sets
    if args.mshrs > 0:
        cfg["mshrs"] = args.mshrs
    if args.idec > 0:
        cfg["idec"] = args.idec
    if args.lsu_units > 0:
        cfg["lsu_units"] = args.lsu_units
    if args.muldiv_units > 0:
        cfg["muldiv_units"] = args.muldiv_units

    out_dir = (
        pathlib.Path(args.out).resolve()
        if args.out
        else (AWS_F2_DIR / "build" / f"profile_{args.profile}").resolve()
    )
    out_dir.mkdir(parents=True, exist_ok=True)
    geom = build_pod_geometry(cfg)

    with tempfile.TemporaryDirectory(prefix="f2_pod_overlay_", dir=str(out_dir)) as tmp_dir:
        overlay_dir = pathlib.Path(tmp_dir) / "config"
        shutil.copytree(REPO_ROOT / "config", overlay_dir)
        prof_path = overlay_dir / "profiles" / "p3.json"
        prof_cfg = json.loads(prof_path.read_text(encoding="utf-8"))
        prof_cfg["clusters"] = cfg["clusters"]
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

    if cfg["lsu_units"] == 1:
        cfg_svh = out_dir / "rtl" / "mosaic_cfg_pkg.svh"
        svh_txt = cfg_svh.read_text(encoding="utf-8")
        lean_defs = (
            "\n`ifndef MOSAIC_FORCE_SINGLE_LSU\n"
            "`define MOSAIC_FORCE_SINGLE_LSU 1\n"
            "`endif\n"
        )
        if "MOSAIC_FORCE_SINGLE_LSU" not in svh_txt:
            cfg_svh.write_text(lean_defs + svh_txt, encoding="utf-8")

    feat = {
        "br_ckpts": args.br_ckpts,
        "pod_vec_enable": args.vec_enable,
        "vec_compact_pipe128": args.vec_enable,
        "generate_unconv": 0,
        "fe_lbuf_lines": 4,
        "lb_depth": cfg["lb_depth"],
        "bpu_upd_n": cfg["bpu_upd_n"],
        "fe_pf_n": cfg["fe_pf_n"],
        "core_num_threads": 2,
        "enable_pg16k": args.enable_pg16k,
        "pmm_pmlen16_en": args.pmm_pmlen16,
        "enable_chimera_vm_fetch": args.enable_chimera_vm_fetch,
        "ztso_snoop_en": 1,
        "enable_w22_csrs": args.enable_chimera_vm_fetch,
        "enable_aux6_rename": args.enable_chimera_vm_fetch,
        "sync_pred_sram": args.sync_pred_sram,
        "pod_tlb_sets": tlb_sets,
        "pod_tlb_ways": tlb_ways,
    }

    base_hash = compute_pod_base_hash64(geom, feat)
    cl_hash = compute_pod_cl_hash64(
        base_hash,
        pod_base_w=cfg["base_width"],
        cl_profile_id=cfg["cl_profile_id"],
        pod_tlb_sets=tlb_sets,
        pod_tlb_ways=tlb_ways,
        pod_vec_enable=args.vec_enable,
        sync_pred_sram=args.sync_pred_sram,
    )
    assert cl_hash != 0x75B80555D788DD1F, "Pod hash collided with W4_STD_PROD!"

    tag_ascii = "W4PD" if cfg["cl_profile_id"] == 2 else "W8PD"
    identity = {
        "cl_profile": args.profile,
        "cl_profile_id": cfg["cl_profile_id"],
        "cl_profile_tag_hex": f"0x{cfg['cl_profile_tag']:08x}",
        "cl_profile_tag_ascii": tag_ascii,
        "pod_product_id_hex": f"0x{cfg['pod_product_id']:08x}",
        "pod_base_width": cfg["base_width"],
        "pod_fused_width": 2 * cfg["base_width"],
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
    (out_dir / "f2_pod_identity.json").write_text(
        json.dumps(identity, indent=2) + "\n", encoding="utf-8"
    )
    (out_dir / "sku_identity.json").write_text(
        json.dumps(identity, indent=2) + "\n", encoding="utf-8"
    )

    sim_dir = out_dir / "sim"
    sim_dir.mkdir(parents=True, exist_ok=True)
    hdr = f"""// GENERATED FILE - do not edit.
// Produced by products/w4_chimera_mpu/fpga/aws_f2/scripts/gen_f2_pod_manifest.py
#ifndef W4_SKU_EXPECTED_H_
#define W4_SKU_EXPECTED_H_

#include <cstdint>

namespace w4_sku_expected {{
inline constexpr const char* kSkuName              = "{args.profile}";
inline constexpr const char* kSkuEnumName          = "{SKU_ENUM_NAME}";
inline constexpr uint32_t    kSkuEnumVal           = {SKU_ENUM_VAL}u;
inline constexpr uint32_t    kSkuProfileVal        = {cfg['cl_profile_id']}u;
inline constexpr uint32_t    kClProfileId          = {cfg['cl_profile_id']}u;
inline constexpr uint32_t    kClProfileTag         = 0x{cfg['cl_profile_tag']:08x}u;
inline constexpr uint32_t    kExpectedProductId    = 0x{cfg['pod_product_id']:08x}u;
inline constexpr uint32_t    kPodBaseWidth         = {cfg['base_width']}u;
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
inline constexpr uint32_t    kVpuLanes             = {feat['pod_vec_enable']}u;
inline constexpr uint32_t    kEnablePg16k          = {feat['enable_pg16k']}u;
inline constexpr uint32_t    kPmmPmlen16En         = {feat['pmm_pmlen16_en']}u;
inline constexpr uint32_t    kEnableChimeraVmFetch = {feat['enable_chimera_vm_fetch']}u;
inline constexpr uint32_t    kSyncPredSram         = {feat['sync_pred_sram']}u;
}}  // namespace w4_sku_expected

#endif  // W4_SKU_EXPECTED_H_
"""
    (sim_dir / "w4_sku_expected.h").write_text(hdr, encoding="utf-8")

    print(
        f"CL_PROFILE {args.profile} (profile_id={cfg['cl_profile_id']}, tag={tag_ascii}, "
        f"2xW{cfg['base_width']}<->1xW{2*cfg['base_width']}<->DCLS): "
        f"ROB={cfg['rob']} PRF={cfg['prf']} C={cfg['clusters']} IQ={cfg['iq']} "
        f"LQ={cfg['lq']} SQ={cfg['sq']} L1={cfg['l1_sets']*4*64//1024}KiB "
        f"TLB={tlb_sets}x{tlb_ways} VEC={args.vec_enable} CHIMERA_VM={args.enable_chimera_vm_fetch} "
        f"cl_hw_hash=0x{cl_hash:016x}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
