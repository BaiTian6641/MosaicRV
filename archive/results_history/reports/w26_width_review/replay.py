#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Reproduce a single review point. All experiments and generated RTL stay under build/."""
import argparse
import itertools
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
PROD = Path("products/w4_chimera_mpu")
BENCHES = ("ilp4", "coremark", "dhrystone", "fp_vec", "general_stress")
POINTS = ("w4", "w4_32", "w4_2way", "w4_i32", "w4_d32", "w4_m8", "w4_trade", "w4_small",
          "w4_drain", "w8",
          "w4pod", "w8pod", "w8pod_64", "w2", "w2_d2", "bridge")
WINDOW_POINTS = ("w4", "w4_drain", "w8pod", "w8pod_64")


def run(out, name, argv, **kw):
    with (out / "commands.txt").open("a") as history:
        print(shlex.join(map(str, argv)), file=history)
    with (out / name).open("w") as log:
        result = subprocess.run(argv, stdout=log, stderr=subprocess.STDOUT, **kw)
    if result.returncode:
        print((out / name).read_text()[-1200:])
        raise SystemExit(result.returncode)


def configure(out, point):
    sku = out / "sku"
    if point.startswith("w8") or point == "bridge":
        run(out, "gen.log", ["python3", "-B", PROD / "fpga/aws_f2/scripts/gen_f2_pod_manifest.py",
            "--profile", "W8_POD_F2", "--rob", "128", "--prf", "192", "--iq", "16",
            "--lq", "32", "--sq", "24", "--l1-sets", "128", "--mshrs", "8", "--vec-enable", "1",
            "--br-ckpts", "8", "--tlb-sets", "16", "--tlb-ways", "4", "--enable-pg16k", "1",
            "--out", sku])
        return
    profile = "p2" if point.startswith("w2") else "p3"
    if profile == "p3":
        ref = sku if point in ("w4", "w4pod", "w4_drain") else out / "ref"
        run(out, "ref.log", ["python3", "-B", PROD / "scripts/gen_product_manifest.py",
                             "--sku", "W4_STD_PROD", "--out", ref])
        if ref == sku:
            return
        g = json.loads((ref / "manifest.json").read_text())["geometry"]
    else:
        g = json.loads(Path("config/geometry/p2.json").read_text())
    if point == "w2_d2":
        g["frontend"]["decode_width"] = 2
    if point == "w4_32":
        g["caches"].update(l1d_sets=128, l1i_sets=128)
    if point == "w4_m8":
        g["caches"]["mshrs"] = 8
    if point == "w4_trade":
        g["frontend"].update(btb_entries=512, ras_entries=32)
    if point in ("w4_small", "w4_2way", "w4_trade", "w4_i32"):
        g["caches"]["l1i_ways"] = 2
    if point in ("w4_small", "w4_2way", "w4_trade", "w4_d32"):
        g["caches"]["l1d_ways"] = 2
    if point == "w4_small":
        g["rob"]["entries"] = 64
        g["int_prf"]["entries"] = 96
        g["fabric"]["iq_entries_per_cluster"] = 12
    cfg = out / "config"
    shutil.copytree("config", cfg)
    if point != "w2":
        g["source"] = "native review experiment " + point
        (cfg / "geometry" / f"{profile}.json").write_text(json.dumps(g, indent=2) + "\n")
    run(out, "gen.log", ["python3", "-B", "tools/gen_manifest.py", "--profile", profile,
                          "--config-root", cfg, "--out", sku])


def prepare(out, point, top):
    core = Path("rtl/core/mosaic_core.sv")
    if point == "w4_drain":
        before = core.read_text()
        old = "assign sq_drain_urgent_c = (st_fifo_cnt_q >= CORE_SQ_CNT_W'((CORE_SQ_N * 3) / 4))"
        if before.count(old) != 1:
            raise RuntimeError("Unexpected store drain threshold")
        core = out / "mosaic_core.sv"
        core.write_text(before.replace(old, old.replace("(CORE_SQ_N * 3) / 4", "CORE_SQ_N / 2")))
    if point == "w8pod_64":
        before = core.read_text()
        old = "(pod_br_thrash_q >= 8'd127) ? 8'd255 : (pod_br_thrash_q + 8'd128)"
        new = "(pod_br_thrash_q >= 8'd191) ? 8'd255 : (pod_br_thrash_q + 8'd64)"
        if before.count(old) != 1:
            raise RuntimeError("Unexpected branch counter implementation")
        core = out / "mosaic_core.sv"
        core.write_text(before.replace(old, new))
    if point.startswith("w2"):
        shutil.copyfile("sim/tb/tb_w25_5_mcu_family.cpp", out / "w2.cpp")
        run(out, "apply.log", ["git", "apply", f"--directory={out}", HERE / "w2_guest.patch"])
        return core, (out / "w2.cpp").resolve()
    tb = Path("sim/tb/tb_w25_5_perf_profiler.cpp").read_text()
    start = tb.index("    if (monolithic_mode) {")
    end = tb.index("\n  }\n#else\n  ClusterProfSim", start)
    tb = tb[:start] + """    const std::string mode(std::getenv("REVIEW_MODE"));
    TmaProfileRecord sample;
    if (!RunPodProfilePoint(sim, target_label, b, mode, mode != "mono" && mode != "split",
                            mode != "mono" && mode != "fused_off",
                            mode != "mono" && mode != "fused_no_l0",
                            dmem_latency, &sample)) return 1;
    results.push_back(sample);""" + tb[end:]
    if point in WINDOW_POINTS:
        tb = f'#include "V{top}___024root.h"\n' + tb
        tb = tb.replace("bool RunPodProfilePoint(",
                        '#include "window.hpp"\nbool RunPodProfilePoint(', 1)
        hook = "  while (sim.cycle < kMaxCyc && !sim.ram0.tohost_written) {"
        if tb.count(hook) != 1:
            raise RuntimeError("Expected one Pod profiling loop")
        tb = tb.replace(hook, "  Window window;\n" + hook + "\n    window.observe(sim);")
        shutil.copyfile(HERE / "window.hpp", out / "window.hpp")
    (out / "profiler.cpp").write_text(tb)
    return core, (out / "profiler.cpp").resolve()


def build(out, point, jobs):
    width = int(point[1])
    pod = "pod" in point
    top = "w2_chimera_mcu_top" if width == 2 else f"w{width}_pod_top"
    core, tb = prepare(out, point, top)
    flags = "-O1 -std=c++17"
    generics = {}
    if width == 2:
        flags += " -DTARGET_W2_MCU"
    else:
        if width == 8:
            flags += " -DPROF_TARGET_W8_POD"
            if pod:
                flags += " -DREVIEW_DONOR"
        generics.update(ENABLE_TMA_PMU=1, VEC_ENABLE=1, ENABLE_CHIMERA_VM_FETCH=int(width == 4 and not pod))
        if not pod:
            generics.update(BASE_WIDTH=width, TRUE_DONOR_POD_EN=0, BR_CKPTS=8,
                            PMM_PMLEN16_EN=int(width == 4), ENABLE_PG16K=1,
                            ENABLE_W22_CSRS=1, ENABLE_AUX6_RENAME=1, SYNC_PRED_SRAM=1)
    obj = out / "obj"
    run(out, "build.log", ["verilator", "--cc", "--exe", "--build", "-j", str(jobs),
        "--output-split", "18000", "--output-split-cfuncs", "500",
        "-MAKEFLAGS", "OPT_FAST=-O1 OPT_SLOW=-O0", "-Wno-fatal", "-Wno-DECLFILENAME",
        "-Wno-VARHIDDEN", f"-I{out}/sku/rtl", "-Irtl/core", "-Irtl/common", f"-I{PROD}/rtl",
        "-y", "rtl/core", "-y", "rtl/common", "-y", "rtl/soc", "-y", PROD / "rtl",
        "-y", PROD / "cluster", PROD / "verify/mosaic_core_lint.vlt", "--top-module", top,
        "--Mdir", obj, *(f"-G{k}={v}" for k, v in generics.items()), "-CFLAGS", flags,
        "rtl/core/mosaic_pkg.sv", "rtl/core/mosaic_uop_pkg.sv", PROD / "rtl/w4_chimera_mpu_pkg.sv",
        core, PROD / f"rtl/{top}.sv", tb])
    files = (obj / f"V{top}__verFiles.dat").read_text()
    sources = {Path(shlex.split(s)[-1]).resolve() for s in files.splitlines() if s.startswith("S ")}
    if {f for f in sources if f.name == "mosaic_core.sv"} != {core.resolve()}:
        raise RuntimeError("Unexpected core source")
    return obj / f"V{top}"


def window(log, cycles):
    rows = [list(map(int, line.split()[1:])) for line in log.splitlines() if line.startswith("WIN ")]
    pairs = [(a, b) for a, b in itertools.combinations(rows, 2) if b[0] - a[0] == cycles]
    if len(pairs) != 1:
        raise RuntimeError("No unique pair of mcycle reads matching the benchmark timer")
    a, b = pairs[0]
    delta = [y - x for x, y in zip(a, b, strict=True)]
    core = delta[1:29]
    core[1] = a[2]  # effective width is a gauge
    if (len(delta) != 46 or core[0] != cycles or a[2] != b[2] or
            core[2] != core[1] * cycles or core[2] != sum(core[i] for i in (3, 5, 6, 7))):
        raise RuntimeError("Counter, width or slot mismatch")
    extra = ("sq_at_24", "st_fifo_at_24", "sq_not_ready", "br_rec_fire", "sq_sum", "st_fifo_sum",
             "serial", "donor_insert", "serial_insert", "serial_with_room")
    return {"start": a[0], "end": b[0], "core": core, "pod": delta[29:36],
            **dict(zip(extra, delta[36:], strict=True))}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("point", choices=POINTS)
    ap.add_argument("--benches", nargs="+", choices=BENCHES, default=BENCHES)
    ap.add_argument("--modes", nargs="+", choices=["split", "fused", "fused_off", "fused_no_l0"])
    ap.add_argument("-j", type=int, default=3)
    ap.add_argument("--area", action="store_true", help="Only elaborate the W4 hard SRAM hierarchy")
    ap.add_argument("--recovery", action="store_true", help="Also run stock W8 Pod recovery and dual-hart tests")
    args = ap.parse_args()
    point = args.point
    if (args.j < 1 or (args.modes and "pod" not in point) or
            (args.area and point not in ("w4", "w4_32", "w4_2way", "w4_i32", "w4_d32", "w4_trade", "w4_small"))):
        ap.error("Use positive jobs, Pod modes with a Pod, and --area with W4")
    if args.recovery and (point != "w8pod" or "ilp4" not in args.benches or
                          (args.modes and "fused" not in args.modes)):
        ap.error("--recovery requires w8pod, ilp4 and fused")
    os.chdir(ROOT)
    Path("build").mkdir(exist_ok=True)
    out = Path(tempfile.mkdtemp(dir="build", prefix=f"review_{point}_")).resolve().relative_to(ROOT)
    print(out, flush=True)
    configure(out, point)
    if args.area:
        run(out, "area.log", ["bash", HERE / "area.sh", out])
        print((out / "area.log").read_text())
        return
    if point == "bridge":
        probes = (HERE.parent / "w26_mosaic_probes.patch").read_bytes()
        run(out, "apply.log", ["git", "apply", f"--directory={out}"],
            input=probes[probes.index(b"--- /dev/null\n+++ b/bridge.sv"):])
        for w, variant in ((4, ""), (8, "candidate"), (8, "")):
            tag = ("fixed" if variant else "bridge") + str(w)
            rc = subprocess.run(["bash", out / "bridge.sh", str(w), variant]).returncode
            print((out / tag / "run.log").read_text())
            if rc:
                raise SystemExit(rc)
        return
    binary = build(out, point, args.j)
    if point.startswith("w2"):
        run(out, "w2.log", [binary])
        print((out / "w2.log").read_text())
        return
    modes = args.modes or (["fused"] if point == "w8pod_64" else
                           ["split", "fused"] if "pod" in point else ["mono"])
    for mode in dict.fromkeys(modes):
        for bench in dict.fromkeys(args.benches):
            tag = f"{mode}_{bench}"
            path = out / (tag + ".json")
            run(out, tag + ".log", [binary, "--label", point, "--bench", bench, "--dmem-latency",
                                    "18", "--work-dir", out, "--json-out", path],
                env=dict(os.environ, REVIEW_MODE=mode))
            row, = json.loads(path.read_text())["runs"]
            width = int(point[1]) // (2 if mode in ("split", "fused_off") else 1)
            if row["eff_width"] != width or row["config"] != mode or bench not in row["bench"]:
                raise RuntimeError(f"Unexpected point {tag}")
            if point in WINDOW_POINTS:
                counters = window((out / (tag + ".log")).read_text(), row["timed_cycles"])
                (out / (tag + ".window.json")).write_text(json.dumps(counters, indent=2) + "\n")
            print(tag, row["timed_cycles"], row["timed_instret"], flush=True)
    if args.recovery:
        sys.path.insert(0, str(ROOT / "scripts"))
        from run_w26_mosaic_acceptance import check_recovery
        dest = out / "fused_ilp4_18"
        dest.mkdir()
        for suffix in ("elf", "spike.sig"):
            shutil.copy(out / f"ilp4_matvec_rva23.{suffix}", dest)
        args.model = "w8"
        check_recovery(out, args)


if __name__ == "__main__":
    main()
