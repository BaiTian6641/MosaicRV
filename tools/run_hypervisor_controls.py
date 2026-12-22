#!/usr/bin/env python3
"""Negative controls for CASE=hypervisor.csr_block (I-093, the H CSR block).

Each control builds the case once from an empty directory with one defect
injected, runs it, and requires the run to

  * exit 1,
  * print ``RESULT FAIL``, and
  * name the check it breaks on the *first* ``MISMATCH`` line.

The last is deliberately stricter than "the expected substring appears
somewhere in the log": a mutant is only evidence if the failure it produces is
the failure the control is about, and the first mismatch is the one the case
reports. The binary is also compared byte-for-byte against the shipping build,
so a control that changed nothing cannot be counted as caught.

The defects mirror the ways this block can be wrong:

  * HGATP_MODES        hgatp pretends to hold a G-stage mode it cannot execute
  * HEDELEG_MASK       the hedeleg writable bits cannot be set
  * HSTATUS_NO_MASK    hstatus read-only fields (VSXL/VGEIN/VSBE) become writable
  * NO_HGATP_TVM       the mstatus.TVM intercept on hgatp is removed
  * HIP_NO_ALIAS       hip.VSSIP stops aliasing hvip.VSSIP
  * H_HS_DENIED        HS-mode can no longer reach the H/VS CSRs
  * HGATP_EXPECT_RW    a driver-side control: the checker accepts a writable hgatp

and, for the Sha sub-items this case now covers:

  * HCOUNTEREN_NO_HPM_BITS      the implemented counters' hcounteren enables are RO
  * VSTVEC_NO_DIRECT            vstvec.MODE cannot hold Direct (0)
  * MSTATEEN_NO_WARL            mstateen0's WARL mask is dropped
  * STATEEN_NO_ENVCFG_GATE      mstateen0.ENVCFG stops gating senvcfg
  * STATEEN_NO_SE_GATE          mstateen bit 63 stops gating sstateen/hstateen
  * HTVAL_NO_TRAP_WRITE         a trap into HS-mode stops writing htval

Usage:
    python3 tools/run_hypervisor_controls.py
    python3 tools/run_hypervisor_controls.py --only HGATP_MODES
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_unit  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT
CASE = "hypervisor.csr_block"
PROFILE = "p3"

# (define, kind, fail mode, defect, text the first MISMATCH must contain)
MUTANTS = [
    (
        "MOSAIC_CSR_MUTANT_HGATP_MODES",
        "rtl",
        "hgatp stores a translation mode the machine cannot execute",
        "the hgatp write arm is made a plain writable register, so writing "
        "Sv39x4 (MODE=8) reads back as a guest address translation this machine "
        "has no walker for. The case's hgatp check -- a write of Sv39x4 must "
        "read back Bare -- fails first.",
        "hgatp",
    ),
    (
        "MOSAIC_CSR_MUTANT_HEDELEG_MASK",
        "rtl",
        "the hedeleg bits the specification requires to be writable are not",
        "the hedeleg write mask is dropped, so bits 1..8, 12, 13 and 15 stay "
        "read-only zero. The case's hedeleg writable-set check fails first.",
        "hedeleg",
    ),
    (
        "MOSAIC_CSR_MUTANT_HSTATUS_NO_MASK",
        "rtl",
        "hstatus read-only fields become writable",
        "the hstatus write drops the generated field mask, so VSXL (33:32), "
        "VGEIN (17:12) and VSBE (5) take a value written by software. VSXL=2 is "
        "the field that guarantees VSXLEN=HSXLEN; the case's hstatus check "
        "fails first.",
        "hstatus",
    ),
    (
        "MOSAIC_CSR_MUTANT_NO_HGATP_TVM",
        "rtl",
        "mstatus.TVM does not intercept an HS-mode hgatp access",
        "the hgatp TVM term is forced to zero, so an HS-mode read or write of "
        "hgatp succeeds with TVM=1, against src/hypervisor.tex L1145-L1147. The "
        "case's TVM check fails first.",
        "tvm",
    ),
    (
        "MOSAIC_CSR_MUTANT_HIP_NO_ALIAS",
        "rtl",
        "hip.VSSIP stops being the writable alias of hvip.VSSIP",
        "a write to hip bit 2 is dropped instead of updating hvip, so the two "
        "registers disagree about the VS software interrupt. The case's alias "
        "check fails first.",
        "alias",
    ),
    (
        "MOSAIC_CSR_MUTANT_H_HS_DENIED",
        "rtl",
        "HS-mode cannot reach the H and VS CSRs",
        "the effective-privilege elevation is dropped, so the nominal S mode "
        "cannot arm guest entry through hstatus. The first HS hstatus write "
        "must be refused by the real permission defect and named directly.",
        "hs-hstatus-write",
    ),
    (
        "MOSAIC_HCSR_MUTANT_HGATP_EXPECT_BARE",
        "driver",
        "the checker itself expects a Bare-only hgatp",
        "the driver is compiled to expect hgatp to read back Bare after a "
        "Sv39x4 write -- the pre-Shgatpa contract. This is the mirror of "
        "MOSAIC_CSR_MUTANT_HGATP_MODES and proves the mode-parity check can "
        "fail, on the correct DUT, with the hgatp name. It replaced "
        "MOSAIC_HCSR_MUTANT_HGATP_EXPECT_RW, which became a no-op once Shgatpa "
        "made hgatp MODE/PPN writable: a driver expecting a writable hgatp then "
        "agreed with the DUT by construction and produced an identical binary.",
        "hgatp",
    ),
    (
        "MOSAIC_CSR_MUTANT_HCOUNTEREN_NO_HPM_BITS",
        "rtl",
        "hcounteren's implemented-hpmcounter enables are not writable",
        "the HPM3..HPM7 bits are dropped from the hcounteren write mask, so the "
        "bits that must be writable for the implemented hpmcounter3..7 are "
        "read-only zero. Shcounterenw requires them writable, and the case's "
        "hcounteren check fails first.",
        "hcounteren",
    ),
    (
        "MOSAIC_CSR_MUTANT_VSTVEC_NO_DIRECT",
        "rtl",
        "vstvec.MODE cannot hold Direct (0)",
        "a write of MODE=0 is canonicalised to Vectored while every other "
        "encoding keeps its own canonical form, so the reserved-encoding check "
        "still passes and only Shvstvecd's 'MODE must be capable of holding 0 "
        "(Direct)' fails first.",
        "vstvec",
    ),
    (
        "MOSAIC_CSR_MUTANT_MSTATEEN_NO_WARL",
        "rtl",
        "mstateen0 loses its WARL mask",
        "the mstateen0 write becomes a plain writable register, so the bits that "
        "control state this hart does not implement stick instead of reading "
        "back zero. The case's mstateen0 WARL check fails first.",
        "mstateen0",
    ),
    (
        "MOSAIC_CSR_MUTANT_STATEEN_NO_ENVCFG_GATE",
        "rtl",
        "mstateen0.ENVCFG stops gating senvcfg",
        "the ENVCFG term is removed, so an HS-mode access to senvcfg succeeds "
        "while the bit is clear. The case's 'senvcfg is gated by "
        "mstateen0.ENVCFG' check fails first.",
        "senvcfg",
    ),
    (
        "MOSAIC_CSR_MUTANT_STATEEN_NO_SE_GATE",
        "rtl",
        "mstateen bit 63 stops gating the matching sstateen/hstateen CSRs",
        "the SE0/bit-63 term is removed, so an HS-mode access to sstateen0 "
        "succeeds while mstateen0.SE0 is clear. The case's 'sstateen0 is gated "
        "by mstateen0.SE0' check fails first.",
        "sstateen0",
    ),
    (
        "MOSAIC_CSR_MUTANT_HTVAL_NO_TRAP_WRITE",
        "rtl",
        "a trap into HS-mode stops writing htval",
        "the htval write on the HS-mode trap path is removed, so a stale "
        "software value survives a trap. The base hypervisor rule ('for other "
        "traps, htval is set to zero') and the write RVA23S64's Shtvala depends "
        "on are both violated, and the case's htval check fails first.",
        "htval",
    ),
    (
        "MOSAIC_CSR_MUTANT_MTINST_NO_TRAP_WRITE",
        "rtl",
        "a trap into M-mode stops writing mtinst/mtval2",
        "the mtinst/mtval2 write on the M-mode trap path is removed, so the "
        "implicit VS-stage PTE read pseudoinstruction 0x3000 and the shifted GPA "
        "of a guest-page fault taken into M-mode are lost to M-mode software, and "
        "a stale software value survives every trap. The case's "
        "'mtinst must record the implicit VS PTE read pseudoinstruction' check "
        "fails first.",
        "mtinst",
    ),
    (
        "MOSAIC_CSR_MUTANT_VU_TRAP_STAYS_U",
        "rtl",
        "a delegated virtual interrupt enters the VS handler without raising privilege",
        "the VS trap-entry privilege remains the interrupted VU mode, preventing "
        "the handler from accessing supervisor CSRs and allowing immediate "
        "repeated interrupts even though vsstatus.SIE was cleared",
        "VU interrupt must enter VS privilege",
    ),
    (
        "MOSAIC_CSR_MUTANT_SD_ZERO", "rtl",
        "Dirty extension state is not summarized in SD",
        "the software status view leaves SD zero when FS or VS is Dirty",
        "Dirty FS must read SD=1",
    ),
    (
        "MOSAIC_CSR_MUTANT_GUEST_FS_DIRTY_MISSING", "rtl",
        "a guest FP modifier does not dirty its guest FS bank",
        "HS FS becomes Dirty while vsstatus.FS remains Initial after real FP state modification",
        "guest FP CSR modification must dirty VS FS",
    ),
    (
        "MOSAIC_CSR_MUTANT_GUEST_VS_DIRTY_MISSING", "rtl",
        "a guest vector modifier does not dirty its guest VS bank",
        "HS VS becomes Dirty while vsstatus.VS remains Initial after a retiring vector modifier",
        "guest retired FP/vector modifiers must dirty both guest fields",
    ),
    (
        "MOSAIC_CSR_MUTANT_FP_OFF_ALLOWED", "rtl",
        "FP CSR accesses ignore an Off HS or guest FS bank",
        "a guest may access and modify fflags/frm/fcsr despite FS=Off in an effective state bank",
        "CSR 0x1 was accepted in V=1 but must be refused",
    ),
]


def build(entry: dict, case_id: str, mutants: list, build_dir: str) -> str:
    """Build one configuration from an empty directory; returns the log.

    The directory is deleted first, so a stale obj_dir can never make a mutant
    run the shipping binary: the mutant is a fresh Verilator build with the
    injected defines in the recorded command.
    """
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
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", PROFILE, "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", PROFILE, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", PROFILE, "sim")]
    for define, kind, _mode, _defect, _expected in mutants:
        if kind == "rtl":
            cmd += ["-D%s" % define]
        else:
            cmd += ["-CFLAGS", "-D%s" % define]
    cmd += ["-o", os.path.join(build_dir, case_id)]
    cmd += sources

    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0:
        raise RuntimeError("build failed for %s\n%s" % (mutants, log))
    return log


def run_case(binary: str, out_dir: str, max_cycles: int) -> subprocess.CompletedProcess:
    os.makedirs(out_dir, exist_ok=True)
    return subprocess.run(
        [binary, "--case", CASE, "--out", out_dir, "--seed", "1",
         "--max-cycles", str(max_cycles)],
        cwd=REPO_ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )


def first_line(log: str, prefix: str) -> str:
    for line in log.splitlines():
        if line.startswith(prefix):
            return line
    return "(no %s line)" % prefix


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", default=None)
    args = parser.parse_args()

    registry = run_unit.load_registry()["cases"]
    if CASE not in registry:
        print("no such case: %s" % CASE)
        return 2
    entry = registry[CASE]
    max_cycles = entry.get("max_cycles", 200000)

    root = os.path.join(REPO_ROOT, "build", PROFILE, "hypervisor_controls")
    shipping_dir = os.path.join(root, "shipping")
    print("building the shipping case from an empty directory...")
    build(entry, CASE, [], shipping_dir)
    shipping = os.path.join(shipping_dir, CASE)
    result = run_case(shipping, os.path.join(root, "out-shipping"), max_cycles)
    log = result.stdout.decode("utf-8", "replace")
    baseline_ok = result.returncode == 0 and "RESULT PASS" in log
    print("  baseline exit=%d %s" % (result.returncode, first_line(log, "RESULT ")))
    if not baseline_ok:
        print("BASELINE FAILED: the shipping build must pass before mutants mean "
              "anything")
        return 1

    print()
    print("%-42s %-7s %-5s %s" % ("mutant", "kind", "exit", "result"))
    print("-" * 112)
    failures = 0
    ran = 0
    for define, kind, mode, defect, expected in MUTANTS:
        if args.only is not None and args.only not in define:
            continue
        ran += 1
        mutant_dir = os.path.join(root, define)
        try:
            build(entry, CASE, [(define, kind, mode, defect, expected)], mutant_dir)
        except RuntimeError as error:
            print("%-42s %-7s BUILD FAILED" % (define, kind))
            print(error)
            failures += 1
            continue
        mutant = os.path.join(mutant_dir, CASE)
        differs = subprocess.run(["cmp", "-s", shipping, mutant]).returncode != 0
        result = run_case(mutant, os.path.join(root, "out-" + define), max_cycles)
        mlog = result.stdout.decode("utf-8", "replace")
        first = first_line(mlog, "MISMATCH ")
        # Strict: exit 1, a RESULT FAIL line, and the *first* mismatch must name
        # the check the control is about.
        caught = (result.returncode == 1 and "RESULT FAIL" in mlog
                  and expected in first)
        status = "OK" if (differs and caught) else "MISS"
        if not differs:
            status += " (binary identical to shipping)"
        if result.returncode == 0:
            status += " (exit 0: unobservable)"
        elif result.returncode != 1:
            status += " (exit %d)" % result.returncode
        if result.returncode == 1 and expected not in first:
            status += " (first mismatch does not name %r)" % expected
        print("%-42s %-7s %-5d %s" % (define, kind, result.returncode, status))
        print("    fail mode: %s" % mode)
        print("    injects:   %s" % defect)
        print("    build:     %s" % os.path.relpath(
            os.path.join(mutant_dir, "build_command.txt"), REPO_ROOT))
        print("    %s" % first_line(mlog, "RESULT "))
        print("    first:     %s" % first)
        if not (differs and caught):
            failures += 1

    print("-" * 112)
    if failures:
        print("%d of %d mutant(s) were not caught as required" % (failures, ran))
        return 1
    print("all %d mutants mutate the binary, exit 1 and name the check they break "
          "on the first mismatch" % ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
