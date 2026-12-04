#!/usr/bin/env python3
"""Generate canonical SKU-locked MosaicRV W4-Chimera-MPU build manifests.

Single source of truth:
  products/w4_chimera_mpu/config/w4_chimera_mpu_std.json     (SKU=W4_STD, W4_STD_SQ32)
  products/w4_chimera_mpu/config/w4_chimera_mpu_n1.json      (SKU=W4_N1)
  products/w4_chimera_mpu/config/w4_chimera_mpu_smt.json     (SKU=W4_SMT)
  products/w4_chimera_mpu/sku/w4_chimera_mpu_130nm.json      (SKU=W4_130NM)
  products/w4_chimera_mpu/sku/w4_chimera_mpu_std_prod.json   (SKU=W4_STD_PROD)

Synthesizes a sandboxed config overlay mirroring root `config/` with
`geometry/p3.json` derived directly from the selected SKU JSON, runs the
canonical `tools/gen_manifest.py --profile p3` configuration-legality gate,
and emits deterministic SKU identity + C++ expectation headers so RTL
elaboration and simulation testbenches can never silently drift to 2-wide p3.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
PROD_DIR = SCRIPT_DIR.parent
REPO_ROOT = PROD_DIR.parents[1]

SKU_SPECS = {
    "W4_STD": {
        "config_file": PROD_DIR / "config" / "w4_chimera_mpu_std.json",
        "sku_enum_val": 0,
        "sku_enum_name": "SKU_STANDARD",
        "sq_override": None,
    },
    "W4_STD_SQ32": {
        "config_file": PROD_DIR / "config" / "w4_chimera_mpu_std.json",
        "sku_enum_val": 0,
        "sku_enum_name": "SKU_STANDARD",
        "sq_override": 32,
    },
    "W4_N1": {
        "config_file": PROD_DIR / "config" / "w4_chimera_mpu_n1.json",
        "sku_enum_val": 1,
        "sku_enum_name": "SKU_N1",
        "sq_override": None,
    },
    "W4_SMT": {
        "config_file": PROD_DIR / "config" / "w4_chimera_mpu_smt.json",
        "sku_enum_val": 2,
        "sku_enum_name": "SKU_SMT",
        "sq_override": None,
    },
    "W4_130NM": {
        "config_file": PROD_DIR / "sku" / "w4_chimera_mpu_130nm.json",
        "sku_enum_val": 3,
        "sku_enum_name": "SKU_130NM",
        "sku_profile_val": 3,
        "sq_override": None,
    },
    "W4_STD_PROD": {
        "config_file": PROD_DIR / "sku" / "w4_chimera_mpu_std_prod.json",
        "sku_enum_val": 0,
        "sku_enum_name": "SKU_STD_PROD",
        "sku_profile_val": 4,
        "sq_override": None,
    },
}


def build_p3_geometry_from_sku(sku_name: str, sku_cfg: dict, sq_override: int | None) -> dict:
    uarch = sku_cfg["microarchitecture"]
    caches = sku_cfg["caches"]
    sq_entries = int(sq_override) if sq_override is not None else int(uarch["sq_entries"])
    cfg_rel = os.path.relpath(SKU_SPECS[sku_name]["config_file"], REPO_ROOT)
    return {
        "schema_version": 1,
        "profile": "p3",
        "source": (
            f"Generated from {cfg_rel} "
            f"for SKU {sku_name} (4-wide W4-Chimera-MPU full RVA23U64+RVA23S64+RVV 1.0)"
        ),
        "frontend": {
            "fetch_outstanding": 4,
            "btb_entries": 128,
            "bpu_entries": 1024,
            "ras_entries": 16,
            "decode_width": int(uarch["decode_width"]),
            "idec_queue_entries": int(uarch.get("idec_queue_entries", 32)),
            "target_quantum": 32,
        },
        "rename": {
            "rename_width": int(uarch["rename_width"]),
            "dispatch_width": int(uarch["dispatch_width"]),
        },
        "rob": {
            "entries": int(uarch["rob_entries"]),
            "commit_width": int(uarch["retire_width"]),
            "max_uops_per_macro": 8,
        },
        "int_prf": {
            "entries": int(uarch["prf_entries"]),
            "banks": 4,
            "ports_per_bank": 1,
        },
        "fabric": {
            "clusters": int(uarch["clusters"]),
            "iq_entries_per_cluster": int(uarch.get("iq_entries_per_cluster", 16)),
            "alu_per_cluster": int(uarch["alu_per_cluster"]),
            "mul_div_units": int(uarch["muldiv_units"]),
            "fp_units": int(uarch["fpu_units"]),
            "vec_units": 1,
            "result_fifo_per_cluster": 4,
            "remote_link_latency": 2,
        },
        "lsu": {
            "units": int(uarch["lsu_units"]),
            "lq_entries": int(uarch["lq_entries"]),
            "sq_entries": sq_entries,
        },
        "caches": {
            "line_bytes": int(caches["line_bytes"]),
            "l1i_sets": int(caches["l1i"]["sets"]),
            "l1i_ways": int(caches["l1i"]["ways"]),
            "l1d_sets": int(caches["l1d"]["sets"]),
            "l1d_ways": int(caches["l1d"]["ways"]),
            "mshrs": 4,
        },
        "vector": {
            "vlen": int(uarch["vlen_bits"]),
            "elen": int(uarch["elen_bits"]),
            "lanes": int(uarch["vpu_lanes"]),
            "vrf_banks": 32,
            "vrf_bank_bytes": 16,
            "lane_groups_small": 2,
            "lane_groups_medium": 4,
            "lane_groups_large": 8,
            "max_eu64_per_group": 16,
        },
        "pmp": {
            "entries": int(uarch["pmp_entries"]),
            "granularity_bytes": 4,
        },
    }


def prepare_config_overlay(overlay_dir: pathlib.Path, geom_dict: dict) -> None:
    if overlay_dir.exists():
        shutil.rmtree(overlay_dir)
    shutil.copytree(REPO_ROOT / "config", overlay_dir)
    geom_path = overlay_dir / "geometry" / "p3.json"
    geom_path.write_text(json.dumps(geom_dict, indent=2) + "\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sku", default="W4_STD", choices=sorted(SKU_SPECS.keys()))
    parser.add_argument("--out", default="", help="Output build directory (default: build/sku_<SKU>)")
    args = parser.parse_args()

    spec = SKU_SPECS[args.sku]
    sku_cfg = json.loads(spec["config_file"].read_text(encoding="utf-8"))
    out_dir = pathlib.Path(args.out) if args.out else (PROD_DIR / "build" / f"sku_{args.sku}")
    out_dir = out_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    lock_path = out_dir / ".manifest.lock"
    with lock_path.open("w", encoding="utf-8") as lock_f:
        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
        return _run_locked(args, spec, sku_cfg, out_dir)


def _run_locked(args: argparse.Namespace, spec: dict, sku_cfg: dict, out_dir: pathlib.Path) -> int:
    geom_dict = build_p3_geometry_from_sku(args.sku, sku_cfg, spec["sq_override"])
    with tempfile.TemporaryDirectory(prefix=f"cfg_overlay_{args.sku}_", dir=str(out_dir)) as tmp_dir:
        overlay_dir = pathlib.Path(tmp_dir) / "config"
        prepare_config_overlay(overlay_dir, geom_dict)

        cmd = [
            sys.executable,
            str(REPO_ROOT / "tools" / "gen_manifest.py"),
            "--profile", "p3",
            "--config-root", str(overlay_dir),
            "--out", str(out_dir),
        ]
        proc = subprocess.run(cmd, cwd=str(REPO_ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if proc.returncode != 0:
            sys.stderr.write(proc.stdout)
            return proc.returncode

    manifest_path = out_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    hash_payload = json.dumps(
        {
            "sku": args.sku,
            "sku_enum_name": spec["sku_enum_name"],
            "geometry": manifest["geometry"],
            "isa_string": manifest["isa_string"],
            "misa_reset": manifest["misa_reset"],
        },
        sort_keys=True,
    ).encode("utf-8")
    full_sha256 = hashlib.sha256(hash_payload).hexdigest()
    cfg_hash64 = full_sha256[:16]

    identity = {
        "sku": args.sku,
        "sku_enum_name": spec["sku_enum_name"],
        "sku_enum_val": spec["sku_enum_val"],
        "sku_profile_val": spec.get("sku_profile_val", spec["sku_enum_val"]),
        "config_source": os.path.relpath(spec["config_file"], REPO_ROOT),
        "cfg_sha256": full_sha256,
        "cfg_hash64_hex": f"0x{cfg_hash64}",
        "expected_geometry": {
            "decode_width": geom_dict["frontend"]["decode_width"],
            "rename_width": geom_dict["rename"]["rename_width"],
            "dispatch_width": geom_dict["rename"]["dispatch_width"],
            "retire_width": geom_dict["rob"]["commit_width"],
            "rob_entries": geom_dict["rob"]["entries"],
            "prf_entries": geom_dict["int_prf"]["entries"],
            "lq_entries": geom_dict["lsu"]["lq_entries"],
            "sq_entries": geom_dict["lsu"]["sq_entries"],
            "lsu_units": geom_dict["lsu"]["units"],
            "fpu_units": geom_dict["fabric"]["fp_units"],
            "vpu_lanes": geom_dict["vector"]["lanes"],
            "clusters": geom_dict["fabric"]["clusters"],
            "alu_per_cluster": geom_dict["fabric"]["alu_per_cluster"],
            "muldiv_units": geom_dict["fabric"]["mul_div_units"],
            "idec_queue_entries": geom_dict["frontend"]["idec_queue_entries"],
            "iq_entries_per_cluster": geom_dict["fabric"]["iq_entries_per_cluster"],
            "br_ckpts": int(sku_cfg["microarchitecture"].get("br_ckpts", 16)),
            "vec_compact_pipe128": int(bool(sku_cfg["microarchitecture"].get("vec_compact_pipe128", False))),
            "generate_unconv": int(bool(sku_cfg["microarchitecture"].get("generate_unconv", True))),
            "fe_lbuf_lines": int(sku_cfg["microarchitecture"].get(
                "fe_lbuf_lines", 4 if args.sku == "W4_130NM" else 128
            )),
        },
    }
    (out_dir / "sku_identity.json").write_text(json.dumps(identity, indent=2) + "\n", encoding="utf-8")

    sim_dir = out_dir / "sim"
    sim_dir.mkdir(parents=True, exist_ok=True)
    eg = identity["expected_geometry"]
    hdr = f"""// GENERATED FILE - do not edit.
// Produced by products/w4_chimera_mpu/scripts/gen_product_manifest.py --sku {args.sku}
#ifndef W4_SKU_EXPECTED_H_
#define W4_SKU_EXPECTED_H_

#include <cstdint>

namespace w4_sku_expected {{
inline constexpr const char* kSkuName       = "{args.sku}";
inline constexpr const char* kSkuEnumName   = "{spec['sku_enum_name']}";
inline constexpr uint32_t    kSkuEnumVal    = {spec['sku_enum_val']}u;
inline constexpr uint32_t    kSkuProfileVal = {identity['sku_profile_val']}u;
inline constexpr const char* kCfgSha256     = "{full_sha256}";
inline constexpr uint64_t    kCfgHash64     = 0x{cfg_hash64}ULL;
inline constexpr uint32_t    kDecodeWidth   = {eg['decode_width']}u;
inline constexpr uint32_t    kRenameWidth   = {eg['rename_width']}u;
inline constexpr uint32_t    kRetireWidth   = {eg['retire_width']}u;
inline constexpr uint32_t    kRobEntries    = {eg['rob_entries']}u;
inline constexpr uint32_t    kPrfEntries    = {eg['prf_entries']}u;
inline constexpr uint32_t    kLqEntries     = {eg['lq_entries']}u;
inline constexpr uint32_t    kSqEntries     = {eg['sq_entries']}u;
inline constexpr uint32_t    kLsuUnits      = {eg['lsu_units']}u;
inline constexpr uint32_t    kFpuUnits      = {eg['fpu_units']}u;
inline constexpr uint32_t    kVpuLanes      = {eg['vpu_lanes']}u;
inline constexpr uint32_t    kIdecQueueN    = {eg['idec_queue_entries']}u;
inline constexpr uint32_t    kIqEntries     = {eg['iq_entries_per_cluster']}u;
inline constexpr uint32_t    kBrCkpts       = {eg['br_ckpts']}u;
inline constexpr uint32_t    kVecCompact128 = {eg['vec_compact_pipe128']}u;
inline constexpr uint32_t    kGenUnconv     = {eg['generate_unconv']}u;
inline constexpr uint32_t    kFeLbufLines   = {eg['fe_lbuf_lines']}u;
}}  // namespace w4_sku_expected

#endif  // W4_SKU_EXPECTED_H_
"""
    (sim_dir / "w4_sku_expected.h").write_text(hdr, encoding="utf-8")

    print(
        f"SKU {args.sku} ({spec['sku_enum_name']}): "
        f"W={eg['decode_width']}/{eg['rename_width']}/{eg['retire_width']} "
        f"ROB={eg['rob_entries']} PRF={eg['prf_entries']} "
        f"LQ={eg['lq_entries']} SQ={eg['sq_entries']} "
        f"LSU={eg['lsu_units']} FPU={eg['fpu_units']} VPU_LANES={eg['vpu_lanes']} "
        f"cfg_hash=0x{cfg_hash64}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
