#!/usr/bin/env python3
"""Negative controls for the integer ALU (work package I-093).

CASE=alu.boundaries claims that every `mosaic_pkg::alu_op_e` operation answers
the ISA's value; CASE=core.zicond_program and the five I-093 scalar cases
(`core.b_program`, `core.zimop_program`, `core.zcmop_program`,
`core.zawrs_program`, `core.zihint_program`) claim that their instructions
execute through the integrated core. A claim like that is evidence only if the
defect it excludes would be caught, so this tool rebuilds a case with exactly
one defect injected through a `-DMOSAIC_*_MUTANT_*` define -- from an empty
build directory, so a mutant can never reuse the shipping object files -- and
runs it. Every mutant must:

  * build cleanly into its own directory;
  * produce a binary that differs from the shipping one (`cmp`), so a stale
    build cannot masquerade as a mutant;
  * exit 1, with the named check the mutation breaks as the first failure.

A mutant that exits 0 is either an unobservable defect or a check that cannot
fail; this tool reports it as NOT MET rather than counting it.

The shipping build is built and run first, from an empty directory: mutants mean
nothing if the case does not pass in the first place.

Usage: run_alu_controls.py [--case alu.boundaries]
       run_alu_controls.py --case core.zicond_program
       run_alu_controls.py --case core.b_program [--profile p1]
"""

from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT

# CASE=alu.boundaries and CASE=core.zicond_program both consume the ALU, so the
# Zicond ALU mutant breaks both. Each entry: the define, the defect it injects,
# and the text of the first failure the mutation must produce.
ZICOND_CZERO_WIDTH = (
    "MOSAIC_ALU_MUTANT_6",
    "czero.eqz/czero.nez test only the low 32 bits of rs2, so a condition of "
    "0x1_0000_0000 reads as zero and the wrong operand is selected",
)
ZICOND_RESERVED_FUNCT3 = (
    "MOSAIC_CORE_MUTANT_ZICOND_FUNCT3",
    "the core's Zicond recognition drops the funct3 test, so funct7 0000111 "
    "with a reserved funct3 executes as czero.eqz instead of being refused as "
    "an illegal instruction",
)

# I-093's B/Zimop/Zcmop/Zawrs/hint groups. Each entry is one defect, the define
# that injects it, and the text of the first failure it must produce.
ZBS_INDEX_5BIT = (
    "MOSAIC_ALU_MUTANT_7",
    "the Zbs single-bit operations take their bit index from five bits of the "
    "second operand instead of log2(XLEN)=6, so bclri/bexti/binvi/bseti with "
    "shamt 32..63 (all legal on RV64) address the wrong bit",
)
CLZ_CTZ_ZERO = (
    "MOSAIC_ALU_MUTANT_8",
    "clz/ctz of a zero operand answer XLEN-1 (63) instead of the XLEN (64) the "
    "B specification requires",
)
ROTATE_SHIFTS_ZEROS = (
    "MOSAIC_ALU_MUTANT_9",
    "rol/ror shift zeros in instead of wrapping the shifted-out bits around, so "
    "they are not rotations at all",
)
ORCB_RS2_IGNORED = (
    "MOSAIC_CORE_MUTANT_ORCB_RS2_IGNORED",
    "the core's OP-IMM orc.b recognition drops the exact immediate selector, "
    "so a reserved selector executes instead of being refused",
)
MOP_RESERVED_LEGAL = (
    "MOSAIC_CORE_MUTANT_MOP_RESERVED_LEGAL",
    "the Zimop MOP recognition drops the MOP.R/MOP.RR pattern test, so reserved "
    "SYSTEM funct3-100 sub-encodings execute (writing zero) instead of being "
    "refused",
)
WRS_RESERVED_LEGAL = (
    "MOSAIC_CORE_MUTANT_WRS_RESERVED_LEGAL",
    "the Zawrs recognition drops the rs1 = rd = x0 requirement, so a reserved "
    "WRS encoding executes instead of being refused",
)
ZCMOP_EVEN_LEGAL = (
    "MOSAIC_CORE_MUTANT_ZCMOP_EVEN_LEGAL",
    "the Zcmop recognition drops the odd-N test, so the reserved even c.mop "
    "code points execute instead of being refused",
)
HINT_RD_IGNORED = (
    "MOSAIC_CORE_MUTANT_HINT_RD_IGNORED",
    "the Zihintntl recognition drops the rd = x0 test, so `add x5, x0, x2` -- a "
    "real add, not a HINT -- executes as a no-op and never writes x5",
)
HINT_ILLEGAL = (
    "MOSAIC_CORE_MUTANT_HINT_ILLEGAL",
    "the front end refuses every HINT it recognises as an illegal instruction "
    "instead of executing it as a no-op",
)

MUTANTS_BY_CASE = {
    "alu.boundaries": [
        (
            ZICOND_CZERO_WIDTH[0],
            ZICOND_CZERO_WIDTH[1],
            "czero.eqz tests all 64 bits of rs2",
        ),
        (ZBS_INDEX_5BIT[0], ZBS_INDEX_5BIT[1], "bclr bit 63 clears bit 63"),
        (CLZ_CTZ_ZERO[0], CLZ_CTZ_ZERO[1], "clz(0) is XLEN"),
        (ROTATE_SHIFTS_ZEROS[0], ROTATE_SHIFTS_ZEROS[1],
         "rol(INT64_MIN, 1) wraps the shifted-out bit"),
    ],
    "core.zicond_program": [
        (
            ZICOND_CZERO_WIDTH[0],
            ZICOND_CZERO_WIDTH[1],
            "retire 13 carries the ISA's value",
        ),
        (
            ZICOND_RESERVED_FUNCT3[0],
            ZICOND_RESERVED_FUNCT3[1],
            "czero.* with reserved funct3 0 takes exactly two traps",
        ),
    ],
    "core.b_program": [
        (ZBS_INDEX_5BIT[0], ZBS_INDEX_5BIT[1], "bclr x10, x2, x7 (index 63)"),
        (CLZ_CTZ_ZERO[0], CLZ_CTZ_ZERO[1], "clz x18, x0"),
        (ROTATE_SHIFTS_ZEROS[0], ROTATE_SHIFTS_ZEROS[1], "ror x31, x3, x3"),
        (ORCB_RS2_IGNORED[0], ORCB_RS2_IGNORED[1],
         "OP-IMM orc.b selector != 000111 (reserved) raises a precise illegal-instruction exception"),
        ("MOSAIC_CORE_MUTANT_ROL_UNARY_ALIAS",
         "ROL rs2=x0 is misdecoded as CLZ",
         "rol x10, x3, x0"),
        ("MOSAIC_CORE_MUTANT_RORIW_BIT5_LEGAL",
         "reserved RORIW shamt bit5 is ignored",
         "roriw shamt[5]=1 (reserved) raises a precise illegal-instruction exception"),
        ("MOSAIC_ALU_MUTANT_WORD_ROTATE_FULL_WIDTH",
         "word rotation uses the full64-bit operand and shift",
         "rolw x10, x3, x7"),
        ("MOSAIC_ALU_MUTANT_WORD_ROTATE_ZERO_EXT",
         "word rotation result is zero-extended instead of sign-extended",
         "rolw x10, x3, x7"),
        ("MOSAIC_ALU_MUTANT_WORD_COUNTS_FULL_WIDTH",
         "word counts inspect high32 DATA bits",
         "clzw x13, x5"),
        ("MOSAIC_ALU_MUTANT_SHADD_UW_FULL_WIDTH",
         "unsigned-word shift-add uses full64-bit rs1",
         "sh1add.uw x10, x2, x3"),
    ],
    "core.zihint_program": [
        (HINT_RD_IGNORED[0], HINT_RD_IGNORED[1],
         "add x5, x0, x2 (real add, not a HINT)"),
        (HINT_ILLEGAL[0], HINT_ILLEGAL[1], "no retire within"),
    ],
    "core.zimop_program": [
        (MOP_RESERVED_LEGAL[0], MOP_RESERVED_LEGAL[1],
         "reserved sub-encoding 0x80004073"),
    ],
    "core.zcmop_program": [
        (ZCMOP_EVEN_LEGAL[0], ZCMOP_EVEN_LEGAL[1], "c.mop.0"),
    ],
    "core.zawrs_program": [
        (WRS_RESERVED_LEGAL[0], WRS_RESERVED_LEGAL[1], "wrs.nto with rs1 != x0"),
    ],
}


def mutants_for(case_id: str) -> list:
    return MUTANTS_BY_CASE.get(case_id, [])


def build(entry: dict, case_id: str, defines: list, build_dir: str,
          profile: str = "p0") -> str:
    """Build one configuration from an empty directory; returns the log."""
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)

    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    sources = [
        os.path.join(REPO_ROOT, p)
        for p in (packages + rest + entry.get("sv", []) + entry.get("cpp", [])
                  + run_unit.SHARED_CPP)
    ]
    cmd = ["verilator"] + run_unit.VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    for define in defines:
        # The mutation is in the RTL, so the define goes to Verilator and not to
        # the generated C++.
        cmd += ["-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, case_id)]
    cmd += sources

    # The directory was deleted above, so this build cannot reuse a shipping
    # object; the command is written next to it so a mutant's `-D` is on the
    # record for whoever reads the evidence later.
    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0:
        raise RuntimeError("build failed for %s\n%s" % (defines, log))
    return log


def run_case(binary: str, case_id: str, out_dir: str, max_cycles: int):
    os.makedirs(out_dir, exist_ok=True)
    return subprocess.run(
        [binary, "--case", case_id, "--out", out_dir, "--seed", "1",
         "--max-cycles", str(max_cycles)],
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def sha256_of(path: str) -> str:
    import hashlib
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def first_result_line(log: str) -> str:
    for line in log.splitlines():
        if line.startswith("RESULT "):
            return line
    return "(no RESULT line)"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", default="alu.boundaries")
    parser.add_argument("--only", default=None)
    parser.add_argument("--profile", default=None,
                        help="profile to build (default: the case's first "
                             "registered profile, else p0)")
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    if args.case not in registry:
        print("no such case: %s" % args.case)
        return 2
    entry = registry[args.case]
    max_cycles = entry.get("max_cycles", 200000)
    registered = entry.get("profiles") or ["p0"]
    profile = args.profile or registered[0]

    root = os.path.join(REPO_ROOT, "build", profile, "alu_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory (profile %s)..."
          % profile)
    build(entry, args.case, [], shipping_dir, profile)
    shipping = os.path.join(shipping_dir, args.case)
    result = run_case(shipping, args.case, os.path.join(root, "out-shipping"),
                      max_cycles)
    baseline_ok = result.returncode == 0 and b"RESULT PASS" in result.stdout
    print("  baseline exit=%d %s" % (
        result.returncode,
        first_result_line(result.stdout.decode("utf-8", "replace"))))
    if not baseline_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        return 1

    mutants = mutants_for(args.case)
    failures = 0
    print("shipping binary sha256: %s" % sha256_of(shipping))
    print()
    print("%-46s %-5s %s" % ("mutant", "exit", "result"))
    print("-" * 110)
    for define, defect, expected in mutants:
        if args.only is not None and args.only not in define:
            continue
        mutant_dir = os.path.join(root, args.case, define)
        try:
            build(entry, args.case, [define], mutant_dir, profile)
        except RuntimeError as error:
            print("%-46s BUILD FAILED" % define)
            print(error)
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, args.case)
        differs = subprocess.run(["cmp", "-s", shipping, mutant]).returncode != 0
        mutant_hash = sha256_of(mutant)
        result = run_case(mutant, args.case, os.path.join(root, "out-" + define),
                          max_cycles)
        log = result.stdout.decode("utf-8", "replace")
        caught = result.returncode == 1 and expected in log
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical to shipping)"
        if result.returncode == 0:
            status += " (exit 0: unobservable or no check can fail)"
        elif result.returncode != 1:
            status += " (exit %d)" % result.returncode
        if result.returncode == 1 and not caught:
            status += " (expected %r)" % expected
        print("%-46s %-5d %s" % (define, result.returncode, status))
        print("    injects: %s" % defect)
        print("    sha256:  %s" % mutant_hash)
        print("    build:   %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_result_line(log))
        if not (differs and caught):
            failures += 1

    print("-" * 110)
    if failures:
        print("%d mutant(s) were not caught as required" % failures)
        return 1
    print("all %d mutants mutate the binary, exit 1 and name the check they break"
          % (len(mutants) if args.only is None else 1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
