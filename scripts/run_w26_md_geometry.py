"""Run the multiply/writeback scoreboard with p3 and W4 product identity widths."""
import argparse
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TB = ROOT / "archive/sim_prototypes/tb_w26_mul_bpu_unit.cpp"


def run(args):
    subprocess.run(args, cwd=ROOT, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build/w26_md_geometry")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    run(["make", "PROFILE=p3", "manifest"])
    run(["python3", "-B", "products/w4_chimera_mpu/scripts/gen_product_manifest.py",
         "--sku", "W4_STD_PROD", "--out", out / "sku"])
    for name, rtl in (("p3", ROOT / "build/p3/rtl"), ("W4_STD_PROD", out / "sku/rtl")):
        ids = (rtl / "mosaic_id_pkg.svh").read_text()
        cfg = (rtl / "mosaic_cfg_pkg.svh").read_text()
        flags = ["-std=c++17", "-O1", "-DTB_W26_MD_UNIT_MODE"]
        for key, symbol in (("ROB_W", "ID_W_ROB_INDEX"), ("RGEN_W", "ID_W_ROB_GEN"),
                            ("UOP_W", "ID_W_UOP_INDEX"), ("TAG_W", "ID_W_PRF_TAG"),
                            ("PGEN_W", "ID_W_PRF_GEN"), ("PRF_ENTRIES", "INT_PRF_ENTRIES")):
            m = re.search(rf"\bMOSAIC_{symbol}\s*=\s*(\d+)\s*;", cfg if key == "PRF_ENTRIES" else ids)
            if not m:
                raise ValueError(f"{name}: missing generated MOSAIC_{symbol}")
            flags.append(f"-DW26_MD_{key}={m.group(1)}")
        obj = out / name
        print(name, *flags[3:], flush=True)
        run(["verilator", "--cc", "--exe", "--build", "-j", "2", "-Wno-fatal",
             f"-I{rtl}", "-Irtl/common", "-Irtl/core", "-y", "rtl/core", "-y", "rtl/common",
             "--top-module", "mosaic_md_unit", "--Mdir", obj, "-CFLAGS", " ".join(flags),
             "rtl/common/mosaic_pkg.sv", "rtl/common/mosaic_uop_pkg.sv", "rtl/core/backend/mosaic_md_unit.sv", TB])
        run([obj / "Vmosaic_md_unit"])


if __name__ == "__main__":
    main()
