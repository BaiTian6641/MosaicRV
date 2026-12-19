#!/usr/bin/env python3
"""Generate canonical SKU-locked MosaicRV W4-Chimera-MPU build manifests.

Single source of truth:
  products/w4_chimera_mpu/config/w4_chimera_mpu_std.json     (SKU=W4_STD, W4_STD_SQ32)
  products/w4_chimera_mpu/config/w4_chimera_mpu_n1.json      (SKU=W4_N1)
  products/w4_chimera_mpu/config/w4_chimera_mpu_smt.json     (SKU=W4_SMT)
  products/w4_chimera_mpu/sku/w4_chimera_mpu_130nm.json      (SKU=W4_130NM)
  products/w4_chimera_mpu/sku/w4_chimera_mpu_std_prod.json   (SKU=W4_STD_PROD)
  products/w4_chimera_mpu/config/w2_chimera_mcu.json         (SKU=W2_CHIMERA_MCU)

Synthesizes a sandboxed config overlay mirroring root `config/` with
`geometry/p3.json` (or `geometry/p2.json` for `W2_CHIMERA_MCU`) derived directly
from the selected SKU JSON, runs the canonical `tools/gen_manifest.py`
configuration-legality gate, and emits deterministic SKU identity + C++
expectation headers so RTL elaboration and simulation testbenches can never
silently drift to mismatched widths (e.g., 2-wide p3 or 1-wide decode p2).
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
        "sku_enum_val": 4,
        "sku_enum_name": "SKU_STD_PROD",
        "sku_profile_val": 4,
        "sq_override": None,
    },
    "W2_CHIMERA_MCU": {
        "config_file": PROD_DIR / "config" / "w2_chimera_mcu.json",
        "profile": "p2",
        "sku_enum_val": 5,
        "sku_enum_name": "SKU_W2_CHIMERA_MCU",
        "sku_profile_val": 5,
        "sq_override": None,
    },
}

MASK64 = (1 << 64) - 1
W4_PRODUCT_ID = 0x57344D50


def _rotl64(v: int, k: int) -> int:
    return ((v << k) | (v >> (64 - k))) & MASK64


def _w4_mix64(h: int, x: int) -> int:
    v = (h ^ ((x + 0x9E3779B97F4A7C15) & MASK64)) & MASK64
    v = (v ^ _rotl64(v, 27)) & MASK64
    v = (v + _rotl64(v, 13)) & MASK64
    v = (v ^ _rotl64(v, 35)) & MASK64
    return v


def compute_hw_cfg_hash64(
    *,
    sku_enum_val: int,
    decode_w: int,
    retire_w: int,
    rob_n: int,
    prf_n: int,
    lq_n: int,
    sq_n: int,
    lsu_n: int,
    fpu_n: int,
    vpu_lanes: int,
    idec_n: int,
    iq_n: int,
    l1i_sets: int,
    l1d_sets: int,
    br_ckpts: int,
    fe_lbuf_lines: int,
    lb_depth: int,
    bpu_upd_n: int,
    fe_pf_n: int,
    core_threads: int,
    enable_chimera_vm_fetch: int,
    pmm_pmlen16_en: int,
    enable_pg16k: int,
    ztso_snoop_en: int,
    enable_w22_csrs: int,
    enable_aux6_rename: int,
    vec_compact_pipe128: int,
    generate_unconv: int,
    sync_pred_sram: int = 0,
    enable_tile_l0: int = 0,
    btb_entries: int = 128,
    ras_entries: int = 16,
) -> int:
    """Bit-identical Python mirror of w4_chimera_mpu_pkg::w4_compute_cfg_hash64."""
    w0 = (
        ((W4_PRODUCT_ID & 0xFFFFFFFF) << 32)
        | ((sku_enum_val & 0x7) << 16)
        | ((decode_w & 0xFF) << 8)
        | (retire_w & 0xFF)
    )
    w1 = (
        ((rob_n & 0xFFFF) << 48)
        | ((prf_n & 0xFFFF) << 32)
        | ((lq_n & 0xFF) << 24)
        | ((sq_n & 0xFF) << 16)
        | ((lsu_n & 0xFF) << 8)
        | (fpu_n & 0xFF)
    )
    w2 = (
        ((vpu_lanes & 0xFF) << 56)
        | ((idec_n & 0xFF) << 48)
        | ((iq_n & 0xFF) << 40)
        | ((l1i_sets & 0xFFFF) << 24)
        | ((l1d_sets & 0xFFFF) << 8)
        | (br_ckpts & 0xFF)
    )
    flags = (
        ((enable_chimera_vm_fetch & 1) << 7)
        | ((pmm_pmlen16_en & 1) << 6)
        | ((enable_pg16k & 1) << 5)
        | ((ztso_snoop_en & 1) << 4)
        | ((enable_w22_csrs & 1) << 3)
        | ((enable_aux6_rename & 1) << 2)
        | ((vec_compact_pipe128 & 1) << 1)
        | (generate_unconv & 1)
    )
    w3 = (
        ((fe_lbuf_lines & 0xFFFF) << 48)
        | ((lb_depth & 0xFF) << 40)
        | ((bpu_upd_n & 0xFF) << 32)
        | ((fe_pf_n & 0xFF) << 24)
        | ((core_threads & 0xFF) << 16)
        | flags
    )
    w4 = (
        ((btb_entries & 0xFFFF) << 48)
        | ((ras_entries & 0xFF) << 40)
        | ((enable_tile_l0 & 1) << 1)
        | (sync_pred_sram & 1)
    )
    h = 0x57344D5043464731  # "W4MPCFG1"
    for w in (w0, w1, w2, w3, w4):
        h = _w4_mix64(h, w)
    return h


def enrich_isa_string(base_isa_string: str, sku_cfg: dict) -> str:
    """Merge SKU JSON mandatory multi-letter extensions (Zacas/Zabha/Zalasr/Ztso/Smnpm)
    into the manifest isa_string while preserving canonical lowercase ordering."""
    parts = base_isa_string.split("_")
    head = parts[0]
    tokens = set(parts[1:])
    for ext in sku_cfg.get("isa", {}).get("mandatory_extensions", []):
        tok = str(ext).strip().lower()
        if len(tok) > 1:
            tokens.add(tok)
    return "_".join([head] + sorted(tokens))


def enrich_misa_reset(base_misa: int, sku_cfg: dict) -> int:
    """Set truthful architectural H (bit 7), S (bit 18), U (bit 20) privilege bits
    matching mosaic_csr.sv MISA_EFF for full-stack H-capable W4 SKUs."""
    privs = {str(p).upper() for p in sku_cfg.get("isa", {}).get("privilege_modes", [])}
    misa = int(base_misa)
    if "H" in privs:
        misa |= 1 << 7
        if "S" in privs:
            misa |= 1 << 18
        if "U" in privs:
            misa |= 1 << 20
    return misa


def build_p3_geometry_from_sku(
    sku_name: str,
    sku_cfg: dict,
    sq_override: int | None,
    btb_override: int | None = None,
    ras_override: int | None = None,
    l1i_ways_override: int | None = None,
    l1d_ways_override: int | None = None,
) -> dict:
    uarch = sku_cfg["microarchitecture"]
    caches = sku_cfg["caches"]
    sq_entries = int(sq_override) if sq_override is not None else int(uarch["sq_entries"])
    btb_entries = int(btb_override) if btb_override is not None else int(uarch.get("btb_entries", 128))
    ras_entries = int(ras_override) if ras_override is not None else int(uarch.get("ras_entries", 16))
    l1i_ways = int(l1i_ways_override) if l1i_ways_override is not None else int(caches["l1i"]["ways"])
    l1d_ways = int(l1d_ways_override) if l1d_ways_override is not None else int(caches["l1d"]["ways"])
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
            "btb_entries": btb_entries,
            "bpu_entries": 1024,
            "ras_entries": ras_entries,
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
            "l1i_ways": l1i_ways,
            "l1d_sets": int(caches["l1d"]["sets"]),
            "l1d_ways": l1d_ways,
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


def build_p2_geometry_from_sku(
    sku_name: str,
    sku_cfg: dict,
    sq_override: int | None,
    btb_override: int | None = None,
    ras_override: int | None = None,
    l1i_ways_override: int | None = None,
    l1d_ways_override: int | None = None,
) -> dict:
    """Build explicit 2-wide decode p2 geometry for W2_CHIMERA_MCU without mutating shared config/geometry/p2.json."""
    base = json.loads((REPO_ROOT / "config" / "geometry" / "p2.json").read_text(encoding="utf-8"))
    uarch = sku_cfg["microarchitecture"]
    sq_entries = int(sq_override) if sq_override is not None else int(uarch["sq_entries"])
    btb_entries = int(btb_override) if btb_override is not None else int(base["frontend"]["btb_entries"])
    ras_entries = int(ras_override) if ras_override is not None else int(base["frontend"]["ras_entries"])
    cfg_rel = os.path.relpath(SKU_SPECS[sku_name]["config_file"], REPO_ROOT)

    geom = json.loads(json.dumps(base))
    geom["profile"] = "p2"
    geom["source"] = (
        f"Generated from {cfg_rel} "
        f"for SKU {sku_name} (2-wide W2-MCU with explicit decode_width=2 and mandatory VLEN=128 VPU)"
    )
    geom["frontend"]["btb_entries"] = btb_entries
    geom["frontend"]["ras_entries"] = ras_entries
    geom["frontend"]["decode_width"] = int(uarch["decode_width"])
    geom["frontend"]["idec_queue_entries"] = int(uarch.get("idec_queue_entries", 16))
    geom["rename"]["rename_width"] = int(uarch["rename_width"])
    geom["rename"]["dispatch_width"] = int(uarch["dispatch_width"])
    geom["rob"]["entries"] = int(uarch["rob_entries"])
    geom["rob"]["commit_width"] = int(uarch["retire_width"])
    geom["int_prf"]["entries"] = int(uarch["prf_entries"])
    geom["fabric"]["clusters"] = int(uarch.get("iq_clusters", geom["fabric"]["clusters"]))
    geom["fabric"]["iq_entries_per_cluster"] = int(uarch["iq_entries_per_cluster"])
    geom["fabric"]["fp_units"] = int(uarch.get("fpu_units", geom["fabric"].get("fp_units", 1)))
    geom["fabric"]["vec_units"] = int(uarch.get("vec_units", 1))
    geom["lsu"]["lq_entries"] = int(uarch["lq_entries"])
    geom["lsu"]["sq_entries"] = sq_entries
    geom["vector"]["vlen"] = int(uarch["vlen_bits"])
    geom["vector"]["elen"] = int(uarch["elen_bits"])
    geom["vector"]["lanes"] = int(uarch["vpu_lanes"])
    if l1i_ways_override is not None:
        geom["caches"]["l1i_ways"] = int(l1i_ways_override)
    if l1d_ways_override is not None:
        geom["caches"]["l1d_ways"] = int(l1d_ways_override)
    return geom


def prepare_config_overlay(
    overlay_dir: pathlib.Path,
    geom_dict: dict,
    profile: str = "p3",
    memory_map_path: str = "",
) -> None:
    if overlay_dir.exists():
        shutil.rmtree(overlay_dir)
    shutil.copytree(REPO_ROOT / "config", overlay_dir)
    geom_path = overlay_dir / "geometry" / f"{profile}.json"
    geom_path.write_text(json.dumps(geom_dict, indent=2) + "\n", encoding="utf-8")
    if memory_map_path:
        src_mm = pathlib.Path(memory_map_path)
        if not src_mm.is_absolute():
            src_mm = (REPO_ROOT / src_mm).resolve()
        dst_mm = overlay_dir / "memory" / f"{profile}.json"
        shutil.copyfile(src_mm, dst_mm)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sku", default="W4_STD", choices=sorted(SKU_SPECS.keys()))
    parser.add_argument("--out", default="", help="Output build directory (default: build/sku_<SKU>)")
    parser.add_argument("--enable-pg16k", type=int, choices=[0, 1], default=None)
    parser.add_argument("--pmm-pmlen16-en", type=int, choices=[0, 1], default=None)
    parser.add_argument("--enable-chimera-vm-fetch", type=int, choices=[0, 1], default=None)
    parser.add_argument("--ztso-snoop-en", type=int, choices=[0, 1], default=None)
    parser.add_argument("--enable-w22-csrs", type=int, choices=[0, 1], default=None)
    parser.add_argument("--enable-aux6-rename", type=int, choices=[0, 1], default=None)
    parser.add_argument("--br-ckpts", type=int, default=None)
    parser.add_argument("--sync-pred-sram", type=int, choices=[0, 1], default=None)
    parser.add_argument("--enable-tile-l0", type=int, choices=[0, 1], default=None)
    parser.add_argument("--btb-entries", type=int, default=None)
    parser.add_argument("--ras-entries", type=int, default=None)
    parser.add_argument("--l1i-ways", type=int, default=None)
    parser.add_argument("--l1d-ways", type=int, default=None)
    parser.add_argument(
        "--memory-map",
        default="",
        help="Optional platform memory map JSON override (e.g. config/memory/vcu1525_ddr4.json).",
    )
    parser.add_argument(
        "--check-cfg-hash",
        default="",
        help="Optional 64-bit hex hash (matches cfg_hash64 or hw_cfg_hash64); exits non-zero on mismatch.",
    )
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
    profile = spec.get("profile", "p3")
    if profile == "p2":
        geom_dict = build_p2_geometry_from_sku(
            args.sku,
            sku_cfg,
            spec["sq_override"],
            btb_override=args.btb_entries,
            ras_override=args.ras_entries,
            l1i_ways_override=args.l1i_ways,
            l1d_ways_override=args.l1d_ways,
        )
    else:
        geom_dict = build_p3_geometry_from_sku(
            args.sku,
            sku_cfg,
            spec["sq_override"],
            btb_override=args.btb_entries,
            ras_override=args.ras_entries,
            l1i_ways_override=args.l1i_ways,
            l1d_ways_override=args.l1d_ways,
        )
    with tempfile.TemporaryDirectory(prefix=f"cfg_overlay_{args.sku}_", dir=str(out_dir)) as tmp_dir:
        overlay_dir = pathlib.Path(tmp_dir) / "config"
        prepare_config_overlay(overlay_dir, geom_dict, profile=profile, memory_map_path=args.memory_map)

        cmd = [
            sys.executable,
            str(REPO_ROOT / "tools" / "gen_manifest.py"),
            "--profile", profile,
            "--config-root", str(overlay_dir),
            "--out", str(out_dir),
        ]
        proc = subprocess.run(cmd, cwd=str(REPO_ROOT), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if proc.returncode != 0:
            sys.stderr.write(proc.stdout)
            return proc.returncode

    manifest_path = out_dir / "manifest.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest["isa_string"] = enrich_isa_string(manifest["isa_string"], sku_cfg)
    manifest["misa_reset"] = enrich_misa_reset(manifest["misa_reset"], sku_cfg)
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    uarch = sku_cfg["microarchitecture"]
    is_prod = args.sku == "W4_STD_PROD"
    is_130nm = args.sku == "W4_130NM"
    is_w2 = args.sku == "W2_CHIMERA_MCU"
    br_ckpts = int(args.br_ckpts if args.br_ckpts is not None else uarch.get("br_ckpts", 8 if is_prod else (4 if (is_130nm or is_w2) else 16)))
    vec_compact_pipe128 = int(bool(uarch.get("vec_compact_pipe128", is_prod or is_130nm or is_w2)))
    generate_unconv = int(bool(uarch.get("generate_unconv", not (is_prod or is_130nm or is_w2))))
    fe_lbuf_lines = int(uarch.get("fe_lbuf_lines", 4 if (is_prod or is_130nm or is_w2) else 128))
    lb_depth = int(uarch.get("lb_depth", 16))
    bpu_upd_n = int(uarch.get("bpu_upd_n", 16 if (is_prod or is_130nm or is_w2) else 32))
    fe_pf_n = int(uarch.get("fe_pf_n", 16 if (is_prod or is_130nm or is_w2) else 32))
    core_threads = int(uarch.get("smt_threads", 2 if args.sku == "W4_SMT" else 1))
    enable_pg16k = int(args.enable_pg16k if args.enable_pg16k is not None else bool(uarch.get("enable_pg16k", not is_w2)))
    pmm_pmlen16_en = int(args.pmm_pmlen16_en if args.pmm_pmlen16_en is not None else bool(uarch.get("pmm_pmlen16_en", is_prod)))
    enable_chimera_vm_fetch = int(
        args.enable_chimera_vm_fetch if args.enable_chimera_vm_fetch is not None else bool(uarch.get("enable_chimera_vm_fetch", is_prod))
    )
    ztso_snoop_en = int(args.ztso_snoop_en if args.ztso_snoop_en is not None else bool(uarch.get("ztso_snoop_en", not is_w2)))
    enable_w22_csrs = int(args.enable_w22_csrs if args.enable_w22_csrs is not None else bool(uarch.get("enable_w22_csrs", not is_w2)))
    enable_aux6_rename = int(args.enable_aux6_rename if args.enable_aux6_rename is not None else bool(uarch.get("enable_aux6_rename", not is_w2)))
    sync_pred_sram = int(args.sync_pred_sram if args.sync_pred_sram is not None else bool(uarch.get("sync_pred_sram", is_prod)))
    enable_tile_l0 = int(args.enable_tile_l0 if args.enable_tile_l0 is not None else bool(uarch.get("enable_tile_l0", (is_prod or bool(generate_unconv)) and not is_w2)))
    btb_entries = int(geom_dict["frontend"]["btb_entries"])
    ras_entries = int(geom_dict["frontend"]["ras_entries"])

    feature_flags = {
        "br_ckpts": br_ckpts,
        "vec_compact_pipe128": vec_compact_pipe128,
        "generate_unconv": generate_unconv,
        "fe_lbuf_lines": fe_lbuf_lines,
        "lb_depth": lb_depth,
        "bpu_upd_n": bpu_upd_n,
        "fe_pf_n": fe_pf_n,
        "core_num_threads": core_threads,
        "enable_pg16k": enable_pg16k,
        "pmm_pmlen16_en": pmm_pmlen16_en,
        "enable_chimera_vm_fetch": enable_chimera_vm_fetch,
        "ztso_snoop_en": ztso_snoop_en,
        "enable_w22_csrs": enable_w22_csrs,
        "enable_aux6_rename": enable_aux6_rename,
        "sync_pred_sram": sync_pred_sram,
        "enable_tile_l0": enable_tile_l0,
        "btb_entries": btb_entries,
        "ras_entries": ras_entries,
    }

    hw_cfg_hash64 = compute_hw_cfg_hash64(
        sku_enum_val=spec["sku_enum_val"],
        decode_w=geom_dict["frontend"]["decode_width"],
        retire_w=geom_dict["rob"]["commit_width"],
        rob_n=geom_dict["rob"]["entries"],
        prf_n=geom_dict["int_prf"]["entries"],
        lq_n=geom_dict["lsu"]["lq_entries"],
        sq_n=geom_dict["lsu"]["sq_entries"],
        lsu_n=geom_dict["lsu"]["units"],
        fpu_n=geom_dict["fabric"]["fp_units"],
        vpu_lanes=geom_dict["vector"]["lanes"],
        idec_n=geom_dict["frontend"]["idec_queue_entries"],
        iq_n=geom_dict["fabric"]["iq_entries_per_cluster"],
        l1i_sets=geom_dict["caches"]["l1i_sets"],
        l1d_sets=geom_dict["caches"]["l1d_sets"],
        br_ckpts=br_ckpts,
        fe_lbuf_lines=fe_lbuf_lines,
        lb_depth=lb_depth,
        bpu_upd_n=bpu_upd_n,
        fe_pf_n=fe_pf_n,
        core_threads=core_threads,
        enable_chimera_vm_fetch=enable_chimera_vm_fetch,
        pmm_pmlen16_en=pmm_pmlen16_en,
        enable_pg16k=enable_pg16k,
        ztso_snoop_en=ztso_snoop_en,
        enable_w22_csrs=enable_w22_csrs,
        enable_aux6_rename=enable_aux6_rename,
        vec_compact_pipe128=vec_compact_pipe128,
        generate_unconv=generate_unconv,
        sync_pred_sram=sync_pred_sram,
        enable_tile_l0=enable_tile_l0,
        btb_entries=btb_entries,
        ras_entries=ras_entries,
    )

    hash_payload = json.dumps(
        {
            "sku": args.sku,
            "sku_enum_name": spec["sku_enum_name"],
            "sku_enum_val": spec["sku_enum_val"],
            "geometry": manifest["geometry"],
            "feature_flags": feature_flags,
            "isa_string": manifest["isa_string"],
            "misa_reset": manifest["misa_reset"],
            "hw_cfg_hash64": f"0x{hw_cfg_hash64:016x}",
        },
        sort_keys=True,
    ).encode("utf-8")
    full_sha256 = hashlib.sha256(hash_payload).hexdigest()
    cfg_hash64 = full_sha256[:16]

    if args.check_cfg_hash:
        want = args.check_cfg_hash.strip().lower()
        if not want.startswith("0x"):
            want = "0x" + want
        got_sha = f"0x{cfg_hash64}"
        got_hw = f"0x{hw_cfg_hash64:016x}"
        if want not in (got_sha, got_hw):
            sys.stderr.write(
                f"ERROR [cfg_hash mismatch]: expected {want}, computed cfg_hash64={got_sha} hw_cfg_hash64={got_hw}\n"
            )
            return 2

    identity = {
        "sku": args.sku,
        "sku_enum_name": spec["sku_enum_name"],
        "sku_enum_val": spec["sku_enum_val"],
        "sku_profile_val": spec.get("sku_profile_val", spec["sku_enum_val"]),
        "config_source": os.path.relpath(spec["config_file"], REPO_ROOT),
        "cfg_sha256": full_sha256,
        "cfg_hash64_hex": f"0x{cfg_hash64}",
        "hw_cfg_hash64_hex": f"0x{hw_cfg_hash64:016x}",
        "isa_string": manifest["isa_string"],
        "misa_reset_hex": f"0x{manifest['misa_reset']:016x}",
        "feature_flags": feature_flags,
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
            "br_ckpts": br_ckpts,
            "vec_compact_pipe128": vec_compact_pipe128,
            "generate_unconv": generate_unconv,
            "fe_lbuf_lines": fe_lbuf_lines,
            "lb_depth": lb_depth,
            "bpu_upd_n": bpu_upd_n,
            "fe_pf_n": fe_pf_n,
            "sync_pred_sram": sync_pred_sram,
            "enable_tile_l0": enable_tile_l0,
            "btb_entries": btb_entries,
            "ras_entries": ras_entries,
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
inline constexpr const char* kSkuName              = "{args.sku}";
inline constexpr const char* kSkuEnumName          = "{spec['sku_enum_name']}";
inline constexpr uint32_t    kSkuEnumVal           = {spec['sku_enum_val']}u;
inline constexpr uint32_t    kSkuProfileVal        = {identity['sku_profile_val']}u;
inline constexpr const char* kCfgSha256            = "{full_sha256}";
inline constexpr uint64_t    kCfgHash64            = 0x{cfg_hash64}ULL;
inline constexpr uint64_t    kHwCfgHash64          = 0x{hw_cfg_hash64:016x}ULL;
inline constexpr const char* kIsaString            = "{manifest['isa_string']}";
inline constexpr uint64_t    kMisaReset            = 0x{manifest['misa_reset']:016x}ULL;
inline constexpr uint32_t    kDecodeWidth          = {eg['decode_width']}u;
inline constexpr uint32_t    kRenameWidth          = {eg['rename_width']}u;
inline constexpr uint32_t    kRetireWidth          = {eg['retire_width']}u;
inline constexpr uint32_t    kRobEntries           = {eg['rob_entries']}u;
inline constexpr uint32_t    kPrfEntries           = {eg['prf_entries']}u;
inline constexpr uint32_t    kLqEntries            = {eg['lq_entries']}u;
inline constexpr uint32_t    kSqEntries            = {eg['sq_entries']}u;
inline constexpr uint32_t    kLsuUnits             = {eg['lsu_units']}u;
inline constexpr uint32_t    kFpuUnits             = {eg['fpu_units']}u;
inline constexpr uint32_t    kVpuLanes             = {eg['vpu_lanes']}u;
inline constexpr uint32_t    kIdecQueueN           = {eg['idec_queue_entries']}u;
inline constexpr uint32_t    kIqEntries            = {eg['iq_entries_per_cluster']}u;
inline constexpr uint32_t    kBrCkpts              = {eg['br_ckpts']}u;
inline constexpr uint32_t    kVecCompact128        = {eg['vec_compact_pipe128']}u;
inline constexpr uint32_t    kGenUnconv            = {eg['generate_unconv']}u;
inline constexpr uint32_t    kFeLbufLines          = {eg['fe_lbuf_lines']}u;
inline constexpr uint32_t    kLbDepth              = {eg['lb_depth']}u;
inline constexpr uint32_t    kBpuUpdN              = {eg['bpu_upd_n']}u;
inline constexpr uint32_t    kFePfN                = {eg['fe_pf_n']}u;
inline constexpr uint32_t    kEnablePg16k          = {enable_pg16k}u;
inline constexpr uint32_t    kPmmPmlen16En         = {pmm_pmlen16_en}u;
inline constexpr uint32_t    kEnableChimeraVmFetch = {enable_chimera_vm_fetch}u;
inline constexpr uint32_t    kZtsoSnoopEn          = {ztso_snoop_en}u;
inline constexpr uint32_t    kEnableW22Csrs        = {enable_w22_csrs}u;
inline constexpr uint32_t    kEnableAux6Rename     = {enable_aux6_rename}u;
inline constexpr uint32_t    kSyncPredSram         = {sync_pred_sram}u;
inline constexpr uint32_t    kEnableTileL0         = {enable_tile_l0}u;
inline constexpr uint32_t    kBtbEntries           = {btb_entries}u;
inline constexpr uint32_t    kRasEntries           = {ras_entries}u;
}}  // namespace w4_sku_expected

#endif  // W4_SKU_EXPECTED_H_
"""
    (sim_dir / "w4_sku_expected.h").write_text(hdr, encoding="utf-8")

    print(
        f"SKU {args.sku} ({spec['sku_enum_name']}={spec['sku_enum_val']}): "
        f"W={eg['decode_width']}/{eg['rename_width']}/{eg['retire_width']} "
        f"ROB={eg['rob_entries']} PRF={eg['prf_entries']} "
        f"LQ={eg['lq_entries']} SQ={eg['sq_entries']} "
        f"LSU={eg['lsu_units']} FPU={eg['fpu_units']} VPU_LANES={eg['vpu_lanes']} "
        f"PG16K={enable_pg16k} PMLEN16={pmm_pmlen16_en} CHIMERA_VM={enable_chimera_vm_fetch} "
        f"cfg_hash=0x{cfg_hash64} hw_hash=0x{hw_cfg_hash64:016x}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
