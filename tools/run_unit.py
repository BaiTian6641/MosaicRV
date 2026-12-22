#!/usr/bin/env python3
"""Build and run unit testbench cases listed in tests/unit/registry.json.

    python3 tools/run_unit.py --case fifo.backpressure
    python3 tools/run_unit.py --profile p0 --all

Each case is a self-contained Verilator build: a SystemVerilog top-level
wrapper plus a C++ testbench, compiled into ``build/<profile>/unit/<case-id>``.

Exit status is 0 only when every requested case builds, runs, prints a matching
``RESULT`` line, and exits 0. A case that hangs, crashes, prints no RESULT line,
or prints FAIL is a failure -- never a silent pass.

Packages frozen by the user-controlled acceptance retry stop are refused before
compilation or cached execution. The ledger's explicit retry_authorized=false
applies to every case of that owner and any specifically named blocked case;
there is no command-line override. BLOCKED requests exit nonzero without
executing the simulator.

Before each compile the runner captures a build-time identity (design inputs,
generated RTL, every RTL/SV/C++ case source, the exact command) and persists it
with the actual binary digest after a successful compile
(``build/<profile>/unit/<case>/build_identity.json``); a cached binary is
reused only against that recorded identity. After each observed run the runner
stamps that identity into the result record (``provenance``, plus
``input_drift`` when anything changed between build and run). The RVA23
acceptance gate counts a recorded result only when this provenance is present
and still matches the tree; runs before this stamping are raw verdicts the
gate names as unaccepted.
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from typing import Any, Dict, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import build_identity  # noqa: E402
from mosaic import config_check  # noqa: E402

REPO_ROOT = config_check.REPO_ROOT
REGISTRY = os.path.join(REPO_ROOT, "tests", "unit", "registry.json")
SIM_COMMON = os.path.join(REPO_ROOT, "sim", "common")

# Support code every testbench needs. It is added by the runner rather than
# listed per case, so a new case cannot forget it and end up with a link error,
# and cannot list it twice and end up with duplicate symbols.
SHARED_CPP = ["sim/common/sim_common.cpp"]

BUILD_IDENTITY_FILE = "build_identity.json"
HOST_CPUS = os.cpu_count() or 1
DEFAULT_CASE_JOBS = min(2, HOST_CPUS)
DEFAULT_BUILD_JOBS = min(8, max(1, HOST_CPUS // DEFAULT_CASE_JOBS))

VERILATOR_FLAGS = [
    "--cc",
    "--exe",
    "--build",
    "--build-jobs",
    str(DEFAULT_BUILD_JOBS),
    "--threads",
    "1",
    "-O2",
    # Only -Wall reaches the simulator build: Verilator's own runtime headers are
    # compiled with the same flags and are not warning-clean under -Wextra. Our
    # sources are held to the stricter standard by the `lint-cpp` make target,
    # which compiles them on their own without the generated runtime.
    "-CFLAGS",
    "-O2 -std=c++17 -Wall",
    "--x-assign",
    "unique",
    "--x-initial",
    "unique",
]


def load_registry() -> dict:
    with open(REGISTRY) as handle:
        return json.load(handle)


def run(cmd, cwd=REPO_ROOT):
    return subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)


def _case_identity(profile: str, case_id: str, entry: dict,
                   build_command: str) -> Dict[str, Any]:
    """Identity of what is ABOUT to be compiled: the design inputs, the
    generated RTL packages, the case's own sources (RTL/SV/C++, including the
    shared support code) and the exact command. Callers capture this BEFORE
    verilator runs, so a source or config edit that lands during the compile
    can never be described as part of the produced binary."""
    description = build_identity.design_description(REPO_ROOT, profile)
    return {
        "schema_version": 1,
        "tool": "tools/run_unit.py",
        "profile": profile,
        "case": case_id,
        "design_build_id": build_identity.description_id(description),
        "config_inputs": description["config_inputs"],
        "generated_rtl": description["generated_rtl"],
        "production_rtl": description["production_rtl"],
        "source_sha256": build_identity.case_source_hashes(REPO_ROOT, entry,
                                                           SHARED_CPP),
        "build_command": build_command,
    }


def _identity_drift(recorded: Dict[str, Any], current: Dict[str, Any]) -> Dict[str, Any]:
    """Per-file drift between a recorded identity and a fresh observation,
    covering design inputs, generated RTL and case sources alike."""
    drift: Dict[str, Any] = {}
    for section in ("config_inputs", "generated_rtl", "production_rtl", "source_sha256"):
        old = recorded.get(section) or {}
        new = current.get(section) or {}
        for rel in sorted(set(old) | set(new)):
            if old.get(rel) != new.get(rel):
                drift[rel] = {"at_build": old.get(rel), "now": new.get(rel)}
    return drift


class AcceptanceFrozenError(RuntimeError):
    """The owning package reached its user-controlled acceptance retry stop."""


def enforce_acceptance_stop(case_id: str, entry: dict) -> None:
    """Reject every alias of a frozen owner before compiling or running it."""
    status_path = os.path.join(REPO_ROOT, "config", "status", "implementation_status.json")
    with open(status_path) as handle:
        blocked = json.load(handle).get("blocked_tasks", {})
    owner = entry.get("task")
    for stopped_owner, block in blocked.items():
        named = case_id == block.get("case") or case_id in block.get("cases", [])
        if block.get("retry_authorized") is False and (owner == stopped_owner or named):
            raise AcceptanceFrozenError(
                "%s is frozen by %s; explicit user retry authorization required"
                % (case_id, stopped_owner))


def build_case(profile: str, case_id: str, entry: dict) -> Tuple[str, Dict[str, Any]]:
    """Compile one case; returns (log, build-time identity). Raises
    RuntimeError on failure.

    The identity is captured BEFORE verilator runs and persisted (with the
    actual binary digest) after a successful compile, so a result can never
    attribute the binary to sources newer than the compile. A cached binary is
    reused ONLY when its recorded identity still matches the tree -- same
    command, same design inputs, same generated RTL, same every RTL/SV/C++
    case source, same binary digest; anything else is wiped and rebuilt, never
    silently attached to the old binary."""
    enforce_acceptance_stop(case_id, entry)
    build_dir = os.path.join(REPO_ROOT, "build", profile, "unit", case_id)
    binary = os.path.join(build_dir, case_id)
    os.makedirs(build_dir, exist_ok=True)

    # Packages are listed before the files that use them. Verilator reads sources
    # in command-line order, so a package declared after the module that imports it
    # makes every package type look undeclared -- the same failure the linter had,
    # and for the same reason.
    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) in (
        "mosaic_pkg.sv", "mosaic_uop_pkg.sv", "mosaic_htlb_pkg.sv")]
    rest = [p for p in rtl if p not in packages]
    sources = [os.path.join(REPO_ROOT, p)
               for p in (packages + rest + entry.get("sv", [])
                         + entry.get("cpp", []) + SHARED_CPP)]
    missing = [p for p in sources if not os.path.exists(p)]
    if missing:
        raise RuntimeError("case %s lists missing sources: %s" % (case_id, ", ".join(missing)))

    cmd = ["verilator"] + VERILATOR_FLAGS
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    # Every core testbench includes mosaic_pkg.sv; it is part of the shared
    # sources rather than of any one case, for the same reason sim_common.cpp is.
    for sub in ("common", "soc"):
        cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", sub)]
    for sub in ("sram", "frontend", "chimera", "mmu", "backend", "fpu_vpu", "lsu_cache"):
        cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "core", sub)]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "archive", "rtl_legacy_chimera")]
    # The generated RTL config package. Verilator does NOT search the including
    # file's own directory, so an RTL file that does `include "mosaic_cfg_pkg.svh"`
    # cannot find it unless the generated directory is on the include path. The
    # linter and lint-slang already pass this directory; the runner did not, which
    # pushed RTL toward hardcoding sizes the geometry file controls. Reported by an
    # agent rather than diagnosed here.
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", profile, "rtl")]
    cmd += ["-CFLAGS", "-I%s" % SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", profile, "sim")]
    cmd += ["-o", binary]
    cmd += sources

    # A stale build directory is a verification hazard, not a speed feature.
    # Verilator generates its own makefile for the C++ half, and when only a
    # `-D` changes -- which is exactly what a mutant run does -- the generated
    # sources can look up to date and the *previous* binary is kept. One lane
    # saw a mutant's behaviour survive what looked like a clean rebuild, and a
    # mutant table built that way is not evidence. So: record the command that
    # produced the directory AND the full build-time identity, and wipe the
    # directory when either the command or any identity component (design
    # inputs, generated RTL, case sources) drifts from the recorded one. A
    # cached binary is reused only against its own recorded build identity.
    stamp_path = os.path.join(build_dir, "build_command.txt")
    identity_path = os.path.join(build_dir, BUILD_IDENTITY_FILE)
    stamp = " ".join(cmd)
    recorded_stamp = None
    if os.path.exists(stamp_path):
        with open(stamp_path) as handle:
            recorded_stamp = handle.read().strip()
    recorded: Optional[Dict[str, Any]] = None
    if os.path.isfile(identity_path):
        try:
            with open(identity_path) as handle:
                recorded = json.load(handle)
        except ValueError:
            recorded = None

    # Captured BEFORE any compilation: this snapshot is what the binary is
    # built from as far as this runner can observe.
    identity = _case_identity(profile, case_id, entry, stamp)
    reusable = (
        recorded_stamp == stamp
        and isinstance(recorded, dict)
        and recorded.get("build_command") == stamp
        and not _identity_drift(recorded, identity)
        and os.path.exists(binary)
        and recorded.get("test_binary_sha256") is not None
        and build_identity.sha256_file(binary) == recorded["test_binary_sha256"]
    )
    if reusable:
        return "", recorded

    if os.path.isdir(os.path.join(build_dir, "obj_dir")):
        shutil.rmtree(os.path.join(build_dir, "obj_dir"), ignore_errors=True)
    if os.path.exists(binary):
        os.remove(binary)
    with open(stamp_path, "w") as handle:
        handle.write(stamp)

    result = run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("build failed for case %s\n%s" % (case_id, log))
    identity["test_binary_sha256"] = build_identity.sha256_file(binary)
    with open(identity_path, "w") as handle:
        json.dump(identity, handle, indent=1)
    return log, identity


def stamp_provenance(profile: str, case_id: str, out_dir: str, binary: str,
                     observed_exit: int, identity: Dict[str, Any]) -> None:
    """Attach the BUILD-TIME identity to the observed run, written only AFTER
    the run and never instead of it. The harness-written result fields
    (verdict, failures, checks, ...) are preserved untouched; this only adds
    the `provenance` object the acceptance gate requires:

      - design_build_id, per-case source hashes, build command and test binary
        digest come from the build-time identity recorded by build_case, so a
        binary is never described by sources newer than its compile;
      - `input_drift` rechecks the design inputs, generated RTL and case
        sources after the run against that build-time record (and the binary
        against its recorded digest), so an edit during the compile or during
        the run is recorded, never absorbed.

    A harness that wrote no result.json (crash, timeout, FAIL) gets a
    provenance.json sidecar next to run.log: an observed failure is evidence
    about a specific build too.
    """
    provenance = {
        "schema_version": 1,
        "tool": identity.get("tool", "tools/run_unit.py"),
        "profile": profile,
        "case": case_id,
        "design_build_id": identity.get("design_build_id"),
        "config_inputs": identity.get("config_inputs", {}),
        "generated_rtl": identity.get("generated_rtl", {}),
        "production_rtl": identity.get("production_rtl", {}),
        "source_sha256": identity.get("source_sha256", {}),
        "test_binary_sha256": identity.get("test_binary_sha256"),
        "build_command": identity.get("build_command", ""),
        "observed_exit": observed_exit,
    }
    description = build_identity.design_description(REPO_ROOT, profile)
    current = {
        "config_inputs": description["config_inputs"],
        "generated_rtl": description["generated_rtl"],
        "production_rtl": description["production_rtl"],
        "source_sha256": build_identity.case_source_hashes(
            REPO_ROOT, load_registry()["cases"].get(case_id, {}),
            SHARED_CPP),
    }
    drift = _identity_drift(identity, current)
    if os.path.isfile(binary):
        actual = build_identity.sha256_file(binary)
        if actual != identity.get("test_binary_sha256"):
            drift["<test-binary>"] = {"at_build": identity.get("test_binary_sha256"),
                                      "now": actual}
    if drift:
        provenance["input_drift"] = drift
        print("WARN %-28s inputs changed since the build (%d files); "
              "recorded in provenance.input_drift" % (case_id, len(drift)))

    result_path = os.path.join(out_dir, "result.json")
    target = result_path if os.path.isfile(result_path) \
        else os.path.join(out_dir, "provenance.json")
    document: Dict[str, Any] = {}
    if os.path.isfile(target):
        try:
            with open(target) as handle:
                document = json.load(handle)
        except ValueError:
            document = {}
    document["provenance"] = provenance
    with open(target, "w") as handle:
        json.dump(document, handle, indent=1)


def execute_case(profile: str, case_id: str, entry: dict, out_root: str,
                  seed_override=None, identity: Optional[Dict[str, Any]] = None) -> bool:
    try:
        enforce_acceptance_stop(case_id, entry)
    except AcceptanceFrozenError as exc:
        print("BLOCKED %-28s %s" % (case_id, exc))
        return False
    build_dir = os.path.join(REPO_ROOT, "build", profile, "unit", case_id)
    binary = os.path.join(build_dir, case_id)
    # The run may only be attributed to a binary whose build-time identity is
    # on record. A binary without one (legacy directory, wiped record) is not
    # stampable: attaching the live tree to it would claim sources the binary
    # was never built from, so the case fails named instead.
    if identity is None and os.path.isfile(os.path.join(build_dir, BUILD_IDENTITY_FILE)):
        try:
            with open(os.path.join(build_dir, BUILD_IDENTITY_FILE)) as handle:
                identity = json.load(handle)
        except ValueError:
            identity = None
    if not isinstance(identity, dict) or not identity.get("design_build_id") \
            or not identity.get("test_binary_sha256"):
        print("FAIL %-28s has no build-time identity record (%s); rebuild "
              "before running" % (case_id, BUILD_IDENTITY_FILE))
        return False
    # Results are per profile. p0 keeps the historical path
    # (`results/unit/<case>/result.json`) because the delivery ledger, the
    # exclusion ledger and several reports cite it; every other profile gets its
    # own subdirectory under the same case. Before this, a p1 run of a case
    # overwrote the p0 verdict that other packages cite as their evidence --
    # which is how a record stops being a record.
    if profile == "p0":
        out_dir = os.path.join(out_root, case_id)
    else:
        out_dir = os.path.join(out_root, case_id, profile)
    os.makedirs(out_dir, exist_ok=True)

    seed = seed_override if seed_override is not None else entry.get("seed", 1)
    max_cycles = entry.get("max_cycles", 100000)
    cmd = [binary, "--case", case_id, "--out", out_dir,
           "--seed", str(seed), "--max-cycles", str(max_cycles)]
    log_path = os.path.join(out_dir, "run.log")

    # Recheck after compile, before run: if the tree already drifted from the
    # binary's build-time identity, say so now; stamp_provenance records the
    # same drift into provenance.input_drift, and the gate rejects on it.
    _description = build_identity.design_description(REPO_ROOT, profile)
    _pre_drift = _identity_drift(identity, {
        "config_inputs": _description["config_inputs"],
        "production_rtl": _description["production_rtl"],
        "generated_rtl": _description["generated_rtl"],
        "source_sha256": build_identity.case_source_hashes(
            REPO_ROOT, entry, SHARED_CPP)})
    if _pre_drift:
        print("WARN %-28s drifted from its build-time identity before the run "
              "(%d files); the run proceeds but the provenance records it"
              % (case_id, len(_pre_drift)))

    try:
        result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                timeout=max(60, int(max_cycles / 1000)))
    except subprocess.TimeoutExpired as exc:
        with open(log_path, "wb") as handle:
            handle.write((exc.output or b"") + b"\nHARNESS TIMEOUT\n")
        stamp_provenance(profile, case_id, out_dir, binary, 124, identity)
        print("FAIL %-28s harness timed out" % case_id)
        return False

    log = result.stdout.decode("utf-8", "replace")
    with open(log_path, "w") as handle:
        # The profile is part of the evidence, not just of the path. `result.json`
        # is written by the harness, which is handed an output directory and never
        # told which profile built it, so a p1 verdict and a stale p0 verdict of
        # the same case were indistinguishable once copied out of the tree -- which
        # is exactly how an ACT4 PASS and an ACT4 FAIL came to look like a
        # contradiction when they were two different profiles. The log now says
        # which one it measured, on the line above the command.
        handle.write("# profile %s\n$ %s\n%s"
                     % (profile, " ".join(shlex.quote(part) for part in cmd), log))

    # Build provenance is stamped here and only here: after an observed run of
    # this binary, with the exit the run actually returned, attributed to the
    # binary's BUILD-TIME identity (never to the live tree). A result without
    # it is a raw verdict the acceptance gate will not count.
    stamp_provenance(profile, case_id, out_dir, binary,
                     result.returncode, identity)

    verdict = None
    for line in log.splitlines():
        if line.startswith("RESULT "):
            parts = line.split(None, 3)
            verdict = parts[1] if len(parts) > 1 else None
            if len(parts) > 2 and parts[2] != case_id:
                print("FAIL %-28s RESULT line names %r, expected %r"
                      % (case_id, parts[2], case_id))
                return False

    if verdict is None:
        print("FAIL %-28s printed no RESULT line (exit %d)" % (case_id, result.returncode))
        return False
    if result.returncode != 0 or verdict != "PASS":
        print("FAIL %-28s verdict=%s exit=%d  see %s"
              % (case_id, verdict, result.returncode, os.path.relpath(log_path, REPO_ROOT)))
        return False

    print("PASS %-28s task=%s" % (case_id, entry.get("task", "?")))
    return True


def check_parallel_settings(jobs: int, threads: int, build_jobs: int) -> None:
    """Bound aggregate per-command CPU fanout; memory is measured, not assumed."""
    if min(jobs, threads, build_jobs) < 1:
        raise ValueError("jobs, threads and build-jobs must be positive")
    cpus = HOST_CPUS
    if jobs * max(threads, build_jobs) > cpus:
        raise ValueError("jobs * max(threads, build-jobs) exceeds %d host CPUs" % cpus)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--case", action="append", default=[])
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--seed", type=int)
    parser.add_argument("--out", default=os.path.join(REPO_ROOT, "results", "unit"))
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--jobs", type=int, default=DEFAULT_CASE_JOBS,
                        help="concurrent isolated case processes")
    parser.add_argument("--threads", type=int, default=1, help="Verilator evaluation threads per model")
    parser.add_argument("--build-jobs", type=int, default=DEFAULT_BUILD_JOBS,
                        help="C++ compile jobs per case; separate from evaluation threads")
    args = parser.parse_args()

    registry = load_registry()
    cases = registry["cases"]

    if args.list:
        for case_id in sorted(cases):
            print("%-28s %s" % (case_id, cases[case_id].get("task", "?")))
        return 0

    if args.all:
        selected = sorted(cases)
    elif args.case:
        selected = args.case
    else:
        parser.error("one of --case or --all is required")
    if len(selected) != len(set(selected)):
        parser.error("duplicate case IDs would share build/result paths")
    try:
        check_parallel_settings(args.jobs, args.threads, args.build_jobs)
    except ValueError as exc:
        parser.error(str(exc))
    VERILATOR_FLAGS[VERILATOR_FLAGS.index("--threads") + 1] = str(args.threads)
    VERILATOR_FLAGS[VERILATOR_FLAGS.index("--build-jobs") + 1] = str(args.build_jobs)
    print("verification: jobs=%d threads=%d build-jobs=%d"
          % (args.jobs, args.threads, args.build_jobs), flush=True)

    def run_selected(case_id: str) -> int:
        if case_id not in cases:
            print("FAIL %-28s not registered in tests/unit/registry.json" % case_id)
            return 1
        entry = cases[case_id]
        # A case may declare the profiles it belongs to (`"profiles": ["p0"]`).
        # Some cases are machine-mode-only by construction -- their reference
        # model, their expected CSR table and their standing invariants are p0's
        # -- and running one against a profile whose DUT owns S/U privilege does
        # not test the DUT, it tests a model that does not exist. Asking for it
        # explicitly is an error; asking for `--all` skips it with a line, so the
        # suite's exit code stays meaningful.
        profiles = entry.get("profiles")
        if profiles and args.profile not in profiles:
            if args.all:
                print("skip %-28s registered for %s only" % (case_id, "/".join(profiles)))
                return 0
            print("FAIL %-28s is registered for %s only, not %s"
                  % (case_id, "/".join(profiles), args.profile))
            return 1
        try:
            _build_log, build_identity_record = build_case(args.profile, case_id, entry)
        except AcceptanceFrozenError as exc:
            print("BLOCKED %-28s %s" % (case_id, exc))
            return 1
        except RuntimeError as exc:
            print("FAIL %-28s %s" % (case_id, exc))
            return 1
        return 0 if execute_case(args.profile, case_id, entry, args.out, args.seed,
                                 build_identity_record) else 1

    if args.jobs == 1:
        return max(map(run_selected, selected), default=0)
    with ThreadPoolExecutor(max_workers=args.jobs) as workers:
        return max(workers.map(run_selected, selected), default=0)


if __name__ == "__main__":
    sys.exit(main())