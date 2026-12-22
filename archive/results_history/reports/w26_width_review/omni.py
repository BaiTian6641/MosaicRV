#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Run the W4 code-layout control on the two cache indexes with archived inputs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import tempfile

from replay import HERE, PROD, ROOT, configure, run


def expand_layouts(src):
    """Add six strides, a deliberately colliding layout and a long-branch diagnostic."""
    header = "for (unsigned layout=0; layout<2; ++layout)"
    start, end = src.index(header), src.index("// Group E1:", src.index(header))
    block = src[start:end]
    if block.count("if (layout) {") != 1:
        raise RuntimeError("Unexpected layout control")
    block = block.replace("layout<2", "layout<10").replace("if (layout) {", """if (layout == 9) {
        // For these PCs, bits [19:13] XOR [26:20] are constant.
        // Visit 0,1,2,4,3 to keep the back edge in the pack's 0x17 range.
        constexpr unsigned order[] = {0, 1, 2, 4, 3};
        for (unsigned b=1; b<5; ++b) {
          const unsigned i = order[b];
          blk_va[b] = (i << 24) | ((i ^ 2u) << 17);
        }
      } else if (layout >= 2) {
        constexpr unsigned kib[] = {128, 256, 512, 2048, 4096, 8192, 16384};
        for (unsigned b=1; b<5; ++b) blk_va[b] = blk_va[0] + b * kib[layout-2] * 1024u;
      } else if (layout == 1) {""")
    mark = '        std::printf("CONTROL layout='
    if block.count(mark) != 1:
        raise RuntimeError("Missing layout control")
    block = block.replace(mark, r'''        if (layout == 8) {
          std::printf("LONG disable=%u insn=%08x halted=%u hash=%u cause=%llu epc=%llx tval=%llx inst=%llu\n",
             disable, EncodeA64B(blk_va[4]+8, blk_va[0]), unsigned(rD.halted), unsigned(rD.x[28]),
             (unsigned long long)rD.trap_cause, (unsigned long long)rD.trap_epc,
             (unsigned long long)rD.trap_tval, (unsigned long long)rD.retired_uops);
          if (!rD.halted || rD.trap_epc != blk_va[4]+8) return 3;
          continue;
        }
''' + mark)
    return src[:start] + block + src[end:]


def main():
    os.chdir(ROOT)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", choices=["stock", "pc20"])
    parser.add_argument("--inputs", type=Path, default=Path("build/w26_arch_accept"))
    parser.add_argument("-j", type=int, default=3)
    args = parser.parse_args()
    inputs = args.inputs.resolve()
    receipt = json.loads((HERE.parent / "w26_mosaic_acceptance.json").read_text())
    for file, digest in receipt["chimera"]["inputs"].items():
        path = Path(file) if file.startswith("build/") else inputs / file
        if hashlib.sha256(path.read_bytes()).hexdigest() != digest:
            raise RuntimeError(f"Wrong Omni workload or pack header: {path}")
    out = Path(tempfile.mkdtemp(dir="build", prefix=f"review_omni_{args.index}_")).resolve().relative_to(ROOT)
    print(out, flush=True)
    configure(out, "w4")
    tb = out / "contrast.cpp"
    shutil.copyfile("sim/tb/tb_w25_chimera_omni_real_workloads.cpp", tb)
    patch = (HERE.parent / "w26_mosaic_probes.patch").read_bytes()
    run(out, "apply.log", ["git", "apply", f"--directory={out}"],
        input=patch[patch.index(b"--- a/contrast.cpp"):patch.index(b"--- a/hard_omni.cpp")])
    tb.write_text(expand_layouts(tb.read_text()))
    cache = Path("rtl/core/mosaic_chimera_uop_cache.sv")
    if args.index == "pc20":
        src = cache.read_text()
        old = "3:       skew_v = pc32_i[(TAG_PC_LO + 6) +: SET_W];"
        if src.count(old) != 1:
            raise RuntimeError("Unexpected skew function")
        cache = out / cache.name
        cache.write_text(src.replace(old, old[:-1] + " ^ pc32_i[20 +: SET_W];"))
    signals = {
        "mosaic_chimera_ctrl": ["reject_ctr_q", "pack_state_q", "active_valid_q",
                                "chimera_entered_q", "active_pack_hash_q"],
        "mosaic_chimera_v25_fe": ["guest_uc_hit_fire_c", "af_commit_q", "uoc_hit_o"],
        "mosaic_core": ["*cvm_uoc_probing_q", "*cvm_uoc_lk_hold_c", "*cvm_redir_valid_c",
                        "*cvm_eff_emit_valid_c", "o_unconv_l0_hit_cnt", "o_unconv_l0_inv_cnt"],
    }
    vlt = out / "observe.vlt"
    vlt.write_text("`verilator_config\n" + "".join(
        f'public_flat_rd -module "{module}" -var "{pin}"\n'
        for module, pins in signals.items() for pin in pins))
    flags = (f"-O1 -std=c++17 -DTB_MAINLINE_MODE -I{inputs}/omni -I{ROOT}/build/w25_omni_workloads "
             f"-I{out.resolve()}/sku/sim -I{ROOT / PROD}/verify")
    obj = out / "obj"
    run(out, "compile.log", ["verilator", "--cc", "--exe", "--build", "-j", str(args.j),
        "--output-split", "15000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0", "-Wno-fatal", "-Wno-DECLFILENAME",
        "-Wno-VARHIDDEN", "-DW4_ENFORCE_SKU_GEOM", "-DW4_DEFAULT_SKU_STD_PROD", "-GENABLE_TILE_L0=1",
        f"-I{out}/sku/rtl", "-Irtl/core", "-Irtl/common", f"-I{PROD}/rtl",
        "-y", "rtl/core", "-y", "rtl/common", PROD / "verify/mosaic_core_lint.vlt", vlt,
        "--top-module", "w4_chimera_mpu_top", "--Mdir", obj, "-CFLAGS", flags,
        "rtl/core/mosaic_pkg.sv", "rtl/core/mosaic_uop_pkg.sv", PROD / "rtl/w4_chimera_mpu_pkg.sv",
        "rtl/core/mosaic_ztso_snoop.sv", cache, "rtl/core/mosaic_core.sv",
        PROD / "rtl/w4_chimera_mpu_top.sv", tb.resolve()])
    files = (obj / "Vw4_chimera_mpu_top__verFiles.dat").read_text()
    units = {Path(shlex.split(s)[-1]).resolve() for s in files.splitlines() if s.startswith("S ")}
    if {u for u in units if u.name == cache.name} != {cache.resolve()}:
        raise RuntimeError("Wrong uop cache source")
    run(out, "run.log", [obj / "Vw4_chimera_mpu_top", "--elf", inputs / "native/omni_rva23.elf",
                         "--json-out", out / "result.json"])
    lines = (out / "run.log").read_text().splitlines()
    controls = [s for s in lines if s.startswith("CONTROL ")]
    limits = [s for s in lines if s.startswith("LONG ")]
    if len(controls) != 18 or len(limits) != 2 or any("inst=1920" not in s for s in controls):
        raise RuntimeError("Missing layout controls")
    print(*controls, *limits, sep="\n")


if __name__ == "__main__":
    main()
