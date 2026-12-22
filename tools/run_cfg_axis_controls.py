#!/usr/bin/env python3
"""Structural controls for real fabric geometry bounds (S-4/S-5).

Cluster topology remains fixed pending its cutover.
ALU count is a real physical pool: two is supported, zero and a count beyond
the issue queue's distinct candidate capacity are not. The schema/semantic
half is checked by check_profile --negative; this tool exercises the owning
RTL elaboration contract, including acceptance of the supported second ALU.

Each control rewrites one constant in a throwaway copy of the generated
configuration package, elaborates the module that owns the corresponding
hardware with that package first on the include path, and requires the
elaboration to fail at the generate branch's named contract module.  The
shipping value must elaborate clean, so a control cannot pass for the wrong
reason (a package that never loads, say).

    python3 tools/run_cfg_axis_controls.py
    python3 tools/run_cfg_axis_controls.py --profile p1
"""

from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import config_check  # noqa: E402

REPO_ROOT = config_check.REPO_ROOT

# The include directories a leaf module needs, in the same order lint_rtl.py uses.
INCLUDE_DIRS = ("core", "common", "fabric", "vector", "soc")

VERILATOR_FLAGS = ["--lint-only", "-Wall", "-Wno-DECLFILENAME"]

# key: the geometry key the control is about. constant: the generated
# localparam the control rewrites. module/top: the RTL that owns the hardware
# and carries the refusal. mutants: values the constant must not take. token:
# the instance name of the undefined contract module the failed elaboration must
# name, which is what distinguishes one refusal from another in the same file.
AXES = [
    {
        # The topology axis: the shipping count must elaborate, every legal
        # count 1..6 must elaborate as a real instance set, and only counts
        # outside the implemented range must hit the named refusal.
        "key": "fabric.clusters",
        "constant": "MOSAIC_CLUSTERS",
        "module": "rtl/core/backend/mosaic_core.sv",
        "top": "mosaic_core",
        "shipping": 2,
        "mutants": [0, 7],
        "accepted": [1, 3, 4, 5, 6],
        "token": "u_clusters",
    },
    {
        "key": "fabric.alu_per_cluster",
        "constant": "MOSAIC_ALU_PER_CLUSTER",
        "module": "rtl/core/backend/mosaic_cluster.sv",
        "top": "mosaic_cluster",
        "shipping": 1,
        "mutants": [0],
        "accepted": [2],
        "token": "u_alu_units",
    },
    {
        "key": "fabric.mul_div_units",
        "constant": "MOSAIC_MULDIV_UNITS",
        "module": "rtl/core/backend/mosaic_core.sv",
        "top": "mosaic_core",
        "shipping": 1,
        "mutants": [0, 5],
        "accepted": [2],
        "token": "u_muldiv_units",
    },
    {
        "key": "lsu.units",
        "constant": "MOSAIC_LSU_UNITS",
        "module": "rtl/core/backend/mosaic_core.sv",
        "top": "mosaic_core",
        "shipping": 1,
        "mutants": [0, 5],
        "accepted": [2, 3, 4],
        "token": "u_lsu_units",
    },
    {
        "key": "fabric.vec_units",
        "constant": "MOSAIC_VEC_UNITS",
        "module": "rtl/core/backend/mosaic_core.sv",
        "top": "mosaic_core",
        "shipping": 1,
        "mutants": [0, 5],
        "token": "u_vec_units",
    },
    {
        "key": "vector.lanes",
        "constant": "MOSAIC_VEC_LANES",
        "module": "rtl/core/backend/mosaic_core.sv",
        "top": "mosaic_core",
        "shipping": 1,
        "mutants": [0, 9],
        "token": "u_vec_units_high",
    },
]


def generated_dir(profile: str) -> str:
    return os.path.join(REPO_ROOT, "build", profile, "rtl")


def ensure_manifest(profile: str) -> bool:
    path = os.path.join(generated_dir(profile), "mosaic_cfg_pkg.svh")
    if os.path.exists(path):
        return True
    print("generating the manifest for %s..." % profile)
    result = subprocess.run(
        [sys.executable, os.path.join(REPO_ROOT, "tools", "gen_manifest.py"),
         "--profile", profile],
        cwd=REPO_ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    if result.returncode != 0 or not os.path.exists(path):
        print(result.stdout.decode("utf-8", "replace"), file=sys.stderr)
        return False
    return True


def rewrite_constant(package_path: str, constant: str, value: int) -> None:
    with open(package_path) as handle:
        text = handle.read()
    pattern = re.compile(
        r"(?m)^(\s*localparam int unsigned %s\s*=\s*)\d+(;)" % re.escape(constant))
    new_text, count = pattern.subn(r"\g<1>%d\g<2>" % value, text)
    if count != 1:
        raise RuntimeError(
            "expected exactly one declaration of %s in %s, found %d"
            % (constant, package_path, count))
    with open(package_path, "w") as handle:
        handle.write(new_text)


def lint(module: str, top: str, include_override: str, profile: str):
    """Elaborate one module; returns (returncode, combined output)."""
    cmd = ["verilator"] + VERILATOR_FLAGS + ["--top-module", top]
    cmd += ["-I%s" % include_override]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", d) for d in INCLUDE_DIRS]
    cmd.append(os.path.join(REPO_ROOT, module))
    result = subprocess.run(
        cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return result.returncode, result.stdout.decode("utf-8", "replace")


def check_mutant(axis: dict, value: int, token: str, shipping_pkg: str,
                 profile: str):
    """Elaborate `axis`'s module with `axis`'s constant set to `value`.

    Returns ("clean"|"refused"|"wrong-reason", output). `token` is the instance
    name the error must name; it is a parameter so the self-test can hand in a
    token that must NOT appear and require the wrong-reason verdict.
    """
    workdir = tempfile.mkdtemp(prefix="mosaic-axis-")
    try:
        shutil.copytree(os.path.dirname(shipping_pkg), workdir + "/rtl")
        rewrite_constant(os.path.join(workdir, "rtl", "mosaic_cfg_pkg.svh"),
                         axis["constant"], value)
        code, output = lint(axis["module"], axis["top"],
                            os.path.join(workdir, "rtl"), profile)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    if code == 0:
        return "clean", output
    if token not in output:
        return "wrong-reason", output
    return "refused", output


def self_test(profile: str, shipping_pkg: str) -> int:
    """Prove the control can fail: a wrong expected token must be reported as a
    wrong reason, and the shipping value must be seen to elaborate clean. A
    control that called every build a pass would report both as passes."""
    axis = AXES[0]
    verdict, _ = check_mutant(axis, axis["mutants"][0], "u_not_a_branch",
                              shipping_pkg, profile)
    if verdict != "wrong-reason":
        print("SELF-TEST FAILED: a mutated package with a wrong expected token "
              "was reported as %r, not 'wrong-reason'" % verdict, file=sys.stderr)
        return 1
    code, _ = lint(axis["module"], axis["top"],
                   os.path.dirname(shipping_pkg), profile)
    if code != 0:
        print("SELF-TEST FAILED: the shipping value did not elaborate",
              file=sys.stderr)
        return 1
    print("self-test: a wrong expected token is reported as a wrong reason, "
          "and the shipping value elaborates clean")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.profile not in config_check.PROFILE_ORDER:
        print("unknown profile %r" % args.profile, file=sys.stderr)
        return 2
    if not ensure_manifest(args.profile):
        print("cannot generate %s's configuration package" % args.profile,
              file=sys.stderr)
        return 1

    shipping_pkg = os.path.join(generated_dir(args.profile), "mosaic_cfg_pkg.svh")

    if args.self_test:
        return self_test(args.profile, shipping_pkg)

    bundle = config_check.load(args.profile)
    if not bundle.ok:
        for problem in bundle.problems:
            print(problem, file=sys.stderr)
        return 1
    axes = [dict(axis) for axis in AXES]
    for axis in axes:
        if axis["key"] == "fabric.alu_per_cluster":
            axis["mutants"] = [0, bundle.geometry["fabric"]["iq_entries_per_cluster"] + 1]
        section, key = axis["key"].split(".")
        axis["shipping"] = (bundle.geometry.get(section) or {}).get(key, 1)
        if axis["key"] == "fabric.vec_units":
            lanes = (bundle.geometry.get("vector") or {}).get("lanes", 1)
            axis["accepted"] = [value for value in (2, 3, 4) if value * lanes <= 8]
        elif axis["key"] == "vector.lanes":
            units = bundle.geometry["fabric"].get("vec_units", 1)
            axis["accepted"] = [value for value in (1, 2, 3, 4, 8)
                                if value != axis["shipping"] and value * units <= 8]

    failures = []
    total = 0

    # A refusal of every value is not a correct geometry gate. The shipping
    # configuration and each newly supported structural value must elaborate.
    print("shipping values (must elaborate clean):")
    for axis in axes:
        total += 1
        code, output = lint(axis["module"], axis["top"],
                            os.path.dirname(shipping_pkg), args.profile)
        if code != 0:
            failures.append("%s shipping" % axis["key"])
            print("  FAIL          %-28s %s did not elaborate"
                  % (axis["key"], axis["constant"]))
            print(output)
        else:
            print("  ok            %-28s %s=%d"
                  % (axis["key"], axis["constant"], axis["shipping"]))
        for value in axis.get("accepted", []):
            total += 1
            verdict, output = check_mutant(axis, value, axis["token"],
                                           shipping_pkg, args.profile)
            if verdict != "clean":
                failures.append("%s supported=%d" % (axis["key"], value))
                print("  FAIL          %-28s supported value %d did not elaborate"
                      % (axis["key"], value))
                print(output)
            else:
                print("  ok            %-28s supported value %d" % (axis["key"], value))

    print()
    print("illegal values (must fail elaboration):")
    print("%-28s %-24s %-6s %s" % ("axis", "constant", "value", "result"))
    print("-" * 96)
    for axis in axes:
        for value in axis["mutants"]:
            total += 1
            verdict, output = check_mutant(axis, value, axis["token"],
                                           shipping_pkg, args.profile)
            if verdict == "clean":
                failures.append("%s=%d" % (axis["key"], value))
                print("%-28s %-24s %-6d NOT REJECTED (elaborated clean)"
                      % (axis["key"], axis["constant"], value))
            elif verdict == "wrong-reason":
                failures.append("%s=%d (wrong reason)" % (axis["key"], value))
                print("%-28s %-24s %-6d WRONG REASON (no %r in the error)"
                      % (axis["key"], axis["constant"], value, axis["token"]))
                for line in output.splitlines()[:6]:
                    print("      %s" % line)
            else:
                print("%-28s %-24s %-6d rejected: %s"
                      % (axis["key"], axis["constant"], value, axis["token"]))

    print()
    if failures:
        print("axis controls: %d of %d failed: %s"
              % (len(failures), total, ", ".join(failures)), file=sys.stderr)
        return 1
    print("axis controls: %d/%d controls hold (legal values elaborate, "
          "illegal values are refused)" % (total, total))
    return 0


if __name__ == "__main__":
    sys.exit(main())
