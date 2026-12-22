#!/usr/bin/env python3
"""Injected-fault reset AND mid-run snapshot replay for CASE=p0.prototype_gate.

    python3 tools/run_p0_replay.py                 # the registered bundle
    python3 tools/run_p0_replay.py --minimize      # V-038 + minimal-image V-039/ROI

SCOPE BOUNDARY: the default mode proves the registered four-program gate
against the fixed injection. `--minimize` ADDS the V-038 reduction of the
p01_addsub image plus a full reset/snapshot/waveform replay of the MINIMAL
image as a single-image COMPONENT. A component run's records never claim the
full prototype_gate or any finite-suite acceptance; the scope field of
minimize.json states this explicitly.

    python3 tools/run_p0_replay.py

The card asks for the V-039 injected-fault reset/snapshot replay record. This
tool delivers BOTH paths against the same activated RTL injection
(`-DMOSAIC_FAB_MUTANT_DYN_SWAP_SRC`, the dynamic route's operand-value wires
crossed), and the exit status is 0 only when every link of the chain held:

  * reset path -- a real injected build from an empty directory, with its `-D`
    on the build-command record and a binary hash that differs from the
    shipping build; the no-injection positive passes; the injected negative
    fails; its FIRST DIVERGENCE is the first retire event whose canonical event
    line differs from the positive run's; and every reset replay (separate
    processes) reproduces that divergence identically.
  * snapshot path -- dedicated single-model-thread `--savable` builds
    (Verilator Save/Restore, called on the main thread only; no fork, no
    LightSSS, no threading workaround):
      1. each savable binary first runs the whole gate unchanged while
         recording every *settled* cycle (no instruction/data transaction in
         flight) of the dynamic runs, and its event streams must be identical
         to the plain builds' -- the savable build is proven not to change the
         behaviour before anything is trusted to it;
      2. the NEAREST settled checkpoint before the first divergence is chosen
         from the injected build's own scan, and captured with the tb's
         `--checkpoint-save`: one VerilatedSave file holding the generated
         model's full RTL state plus an explicit portable envelope with the
         memory model, bus queues with remaining delays, retire/event cursors,
         invariants, seeds and schedule accumulators;
      3. a FRESH PROCESS resumes that snapshot with `--checkpoint-load`: the
         model and envelope are restored, no reset is run, and the injected
         resume must fail with the SAME first divergence and the same event
         hash prefix as the reset-path injected run -- indeed with byte-identical
         event streams for every program at and after the checkpoint;
      4. the shipping build's snapshot, captured before the same divergence,
         must resume to a full gate PASS.
  * the original inputs and records of every phase are retained; nothing in
    the comparator or the event tap is masked or copied.

A snapshot is rejected, never silently reset around: wrong/truncated file,
wrong Verilator version, wrong ELF hash, wrong geometry/config, wrong seed,
wrong injection token, wrong schedule position. A capture run answers
`RESULT SNAPSHOT` and exits 1 by harness convention (Finish maps every
verdict except PASS/BLOCKED to nonzero); the runner accepts only that exact
spelling from a capture.

V-038 reduction and minimal-image V-039/ROI evidence are produced by
`--minimize`; the default mode retains the four-program replay contract.
Package acceptance stays with the parent's ledger, not this tool's exit code.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import run_core_controls as controls  # noqa: E402
import run_unit  # noqa: E402
from mosaic import build_identity  # noqa: E402
from mosaic import p0_replay_minimize as minimizer  # noqa: E402
from mosaic import p0_snapshot_controls  # noqa: E402

REPO_ROOT = run_unit.REPO_ROOT
CASE = "p0.prototype_gate"
DEFAULT_DEFINE = "MOSAIC_FAB_MUTANT_DYN_SWAP_SRC"
CHECKPOINT_CFLAGS = "-DMOSAIC_TB_CHECKPOINT=1"

# The programs the gate runs, in the order its driver writes them.
PROGRAMS = ["p01_addsub", "p06_shiftlogic", "p11_bigmuldiv", "p12_memwalk"]

SNAPSHOT_MAGIC_HEADER = b"verilatorsave02\n"
SNAPSHOT_MAGIC_TRAILER = b"vltsaved"


def die(message: str) -> None:
    print("REPLAY FAILED: %s" % message)
    sys.exit(1)


def guard() -> None:
    """The frozen-case guard, before every build and every run."""
    entry = run_unit.load_registry()["cases"][CASE]
    run_unit.enforce_acceptance_stop(CASE, entry)


def run_case(binary: str, out_dir: str, max_cycles: int, extra: list,
             case: str = CASE) -> subprocess.CompletedProcess:
    """One run with the exact identity argv controls.run_case uses, plus the
    checkpoint flags when the phase needs them. Same cwd, same capture mode."""
    os.makedirs(out_dir, exist_ok=True)
    cmd = [binary, "--case", case, "--out", out_dir, "--seed", "1",
           "--max-cycles", str(max_cycles)] + extra
    result = subprocess.run(cmd, cwd=REPO_ROOT, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT)
    with open(os.path.join(out_dir, "run.log"), "wb") as handle:
        handle.write(result.stdout)
    with open(os.path.join(out_dir, "command.json"), "w") as handle:
        json.dump({"command": cmd, "exit": result.returncode}, handle, indent=2)
        handle.write("\n")
    return result


def build_savable(entry: dict, defines: list, build_dir: str,
                  trace_format: str = None, reference_sha256: str = None) -> dict:
    """Build a --savable configuration from an empty directory, with the same
    identity discipline as run_unit.build_case: the command and the build-time
    identity are recorded, and the binary digest is attached after the build.
    The global run_unit.VERILATOR_FLAGS list is copied, never mutated.
    `trace_format` ("fst"/"vcd") adds the Verilator trace API and the matching
    -DMOSAIC_TB_TRACE_* define; the trace flag is part of the recorded command
    and therefore of the checkpoint build identity."""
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
    cmd = ["verilator"] + list(run_unit.VERILATOR_FLAGS)
    # Single-model-thread is already in VERILATOR_FLAGS (--threads 1); the
    # compile stays on its bounded --build-jobs. Save/restore is not
    # thread-safe, so nothing here may raise either number. The trace API is
    # main-thread by construction in this harness, so --savable + trace is a
    # supported combination; no fork and no LightSSS anywhere.
    cmd += ["--savable"]
    if trace_format is not None:
        if trace_format == "fst":
            cmd += ["--trace-fst"]
            trace_define = "MOSAIC_TB_TRACE_FST"
        elif trace_format == "vcd":
            cmd += ["--trace"]
            trace_define = "MOSAIC_TB_TRACE_VCD"
        else:
            die("unsupported trace format %r" % trace_format)
        cmd += ["-CFLAGS", "-D" + trace_define]
    cmd += ["--top-module", entry["top"], "-Mdir", os.path.join(build_dir, "obj_dir")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", s) for s in ("common", "core/sram", "core/frontend", "core/chimera", "core/mmu", "core/backend", "core/fpu_vpu", "core/lsu_cache", "soc")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "rtl", "common")]
    cmd += ["-I%s" % os.path.join(REPO_ROOT, "build", "p0", "rtl")]
    cmd += ["-CFLAGS", "-I%s" % run_unit.SIM_COMMON]
    cmd += ["-CFLAGS", "-I%s" % os.path.join(REPO_ROOT, "build", "p0", "sim")]
    cmd += ["-CFLAGS", CHECKPOINT_CFLAGS]
    if reference_sha256 is not None:
        if len(reference_sha256) != 64 or any(
                char not in "0123456789abcdef" for char in reference_sha256):
            die("reference facts identity must be a SHA256 hexadecimal digest")
        cmd += ["-CFLAGS", "-DMOSAIC_TB_REFERENCE_INPUT_SHA256=" + reference_sha256]
    for define in defines:
        cmd += ["-D%s" % define]
        # RTL injection and C++ attestation must name the same compiled fault.
        cmd += ["-CFLAGS", "-D%s" % define]
    binary = os.path.join(build_dir, CASE)
    cmd += ["-o", binary]
    cmd += sources

    # The compiled token binds source/config/generated identity AND the fault,
    # without a self-referential digest of the command that contains the token.
    provisional = run_unit._case_identity("p0", CASE, entry, " ".join(cmd))
    checkpoint_identity = hashlib.sha256(json.dumps({
        "design_build_id": provisional["design_build_id"],
        "config_inputs": provisional["config_inputs"],
        "generated_rtl": provisional["generated_rtl"],
        "source_sha256": provisional["source_sha256"],
        "flags": cmd[1:],
        "reference_input_sha256": reference_sha256,
    }, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    cmd[1:1] = ["-CFLAGS", "-DMOSAIC_TB_CHECKPOINT_BUILD_ID=" + checkpoint_identity]

    with open(os.path.join(build_dir, "build_command.txt"), "w") as handle:
        handle.write(" ".join(cmd))

    identity = run_unit._case_identity("p0", CASE, entry, " ".join(cmd))
    result = run_unit.run(cmd)
    log = result.stdout.decode("utf-8", "replace")
    if result.returncode != 0 or not os.path.exists(binary):
        raise RuntimeError("savable build failed (%s)\n%s" % (defines, log))
    identity["test_binary_sha256"] = build_identity.sha256_file(binary)
    identity["savable"] = True
    identity["checkpoint_support"] = CHECKPOINT_CFLAGS
    identity["checkpoint_build_id"] = checkpoint_identity
    if reference_sha256 is not None:
        identity["reference_input_sha256"] = reference_sha256
    if trace_format is not None:
        identity["trace_format"] = trace_format
        identity["trace_support"] = "-D%s" % (
            "MOSAIC_TB_TRACE_FST" if trace_format == "fst"
            else "MOSAIC_TB_TRACE_VCD")
    with open(os.path.join(build_dir, "build_identity.json"), "w") as handle:
        json.dump(identity, handle, indent=1)
    return identity


def read_lines(path: str):
    if not os.path.exists(path):
        return None
    with open(path) as handle:
        return handle.read().splitlines()


def first_divergence(shipping_dir: str, other_dir: str, programs: list = None):
    """The first retire event that differs, across the given programs."""
    for program in (programs if programs is not None else PROGRAMS):
        name = "events.%s.txt" % program
        a = read_lines(os.path.join(shipping_dir, name))
        b = read_lines(os.path.join(other_dir, name))
        if a is None or b is None:
            continue
        limit = min(len(a), len(b))
        for i in range(limit):
            if a[i] != b[i]:
                return {
                    "program": program,
                    "event_index": i,
                    "positive": a[i],
                    "injected": b[i],
                }
        if len(a) != len(b):
            at = limit
            return {
                "program": program,
                "event_index": at,
                "positive": a[at] if at < len(a) else "(stream ended)",
                "injected": b[at] if at < len(b) else "(stream ended)",
            }
    return None


def events_equal(dir_a: str, dir_b: str, programs: list) -> bool:
    for program in programs:
        a = read_lines(os.path.join(dir_a, "events.%s.txt" % program))
        b = read_lines(os.path.join(dir_b, "events.%s.txt" % program))
        if a is None or b is None or a != b:
            return False
    return True


def event_prefix_sha256(events_dir: str, program: str, index: int):
    """Hash of the canonical event lines strictly before the divergence."""
    lines = read_lines(os.path.join(events_dir, "events.%s.txt" % program))
    if lines is None:
        return None
    return hashlib.sha256("\n".join(lines[:index]).encode("utf-8")).hexdigest()


def result_document(out_dir: str) -> dict:
    path = os.path.join(out_dir, "result.json")
    if not os.path.exists(path):
        return {}
    try:
        with open(path) as handle:
            return json.load(handle)
    except ValueError:
        return {}


def load_scan(path: str) -> dict:
    if not os.path.exists(path):
        die("the settle scan file is missing: %s" % path)
    try:
        with open(path) as handle:
            scan = json.load(handle)
    except ValueError as exc:
        die("the settle scan file is not valid JSON (%s): %s" % (path, exc))
    points = scan.get("points")
    if not isinstance(points, list):
        die("the settle scan file has no points list: %s" % path)
    for point in points:
        if not isinstance(point, dict) or "program" not in point \
                or "cycle" not in point or "events" not in point:
            die("the settle scan has a malformed point: %s" % path)
    return scan


def choose_capture_point(scan: dict, program: str, max_events: int):
    """The settled point of `program`'s dynamic run nearest before the first
    difference: the largest retire count not past the divergence, and the
    latest cycle carrying it."""
    best = None
    for point in scan["points"]:
        if point["program"] != program or point["events"] > max_events:
            continue
        key = (point["events"], point["cycle"])
        if best is None or key > (best["events"], best["cycle"]):
            best = point
    return best


def snapshot_file_ok(path: str) -> bool:
    try:
        size = os.path.getsize(path)
        if size < len(SNAPSHOT_MAGIC_HEADER) + len(SNAPSHOT_MAGIC_TRAILER):
            return False
        with open(path, "rb") as handle:
            if handle.read(len(SNAPSHOT_MAGIC_HEADER)) != SNAPSHOT_MAGIC_HEADER:
                return False
            handle.seek(-len(SNAPSHOT_MAGIC_TRAILER), os.SEEK_END)
            return handle.read(len(SNAPSHOT_MAGIC_TRAILER)) == SNAPSHOT_MAGIC_TRAILER
    except OSError:
        return False


def expect_capture_run(label: str, result, out_dir: str, snapshot_path: str) -> dict:
    log = result.stdout.decode("utf-8", "replace")
    document = result_document(out_dir)
    if result.returncode != 1 or "RESULT SNAPSHOT" not in log:
        die("%s capture did not answer RESULT SNAPSHOT (exit %d): %s"
            % (label, result.returncode, controls.first_result_line(log)))
    if document.get("verdict") != "SNAPSHOT" or document.get("failures") != 0:
        die("%s capture's own record is not a clean SNAPSHOT verdict: %s"
            % (label, json.dumps(document.get("verdict"))))
    record_path = os.path.join(out_dir, "checkpoint.json")
    if not os.path.exists(record_path):
        die("%s capture wrote no checkpoint.json" % label)
    with open(record_path) as handle:
        capture = json.load(handle)
    if not snapshot_file_ok(snapshot_path):
        die("%s snapshot file is missing, truncated, or lacks the Verilated "
            "header/trailer: %s" % (label, snapshot_path))
    with open(snapshot_path, "rb") as handle:
        snapshot_sha = hashlib.sha256(handle.read()).hexdigest()
    capture["snapshot_sha256"] = snapshot_sha
    capture["exit"] = result.returncode
    capture["result_line"] = controls.first_result_line(log)
    capture["out_dir"] = os.path.relpath(out_dir, REPO_ROOT)
    return capture


def expect_resume_run(label: str, result, out_dir: str, want_pass: bool) -> dict:
    log = result.stdout.decode("utf-8", "replace")
    document = result_document(out_dir)
    verdict = document.get("verdict")
    if want_pass:
        if result.returncode != 0 or verdict != "PASS" or document.get("failures") != 0:
            die("%s resume was expected to complete the gate as PASS and did "
                "not (exit %d, verdict %r, failures %r)"
                % (label, result.returncode, verdict, document.get("failures")))
    else:
        if result.returncode != 1 or verdict != "FAIL":
            die("%s resume was expected to FAIL under the injection and did "
                "not (exit %d, verdict %r)" % (label, result.returncode, verdict))
    return {
        "exit": result.returncode,
        "result_line": controls.first_result_line(log),
        "verdict": verdict,
        "checks": document.get("checks"),
        "failures": document.get("failures"),
        "out_dir": os.path.relpath(out_dir, REPO_ROOT),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--define", default=DEFAULT_DEFINE)
    parser.add_argument("--runs", type=int, default=3,
                        help="reset replays of the injected build that must agree")
    parser.add_argument("--minimize", action="store_true",
                        help="V-038: reduce the %s image, then replay the "
                             "minimal image (reset, snapshot, waveform ROI) as "
                             "a single-image component. Never claims the full "
                             "gate." % MINIMIZE_PROGRAM)
    parser.add_argument("--trace-format", default="vcd", choices=["fst", "vcd"],
                        help="waveform ROI format for --minimize (installed "
                             "Verilator trace API; FST additionally needs the "
                             "lz4 headers on this host's include path)")
    parser.add_argument("--out", default=os.path.join(REPO_ROOT, "results", "replays"))
    args = parser.parse_args()

    if args.define != DEFAULT_DEFINE:
        die("the snapshot path can only attest the fixed injection define %s "
            "(the tb's compiled-in token); refusing %s" % (DEFAULT_DEFINE, args.define))
    if args.runs < 1:
        die("--runs must be at least 1")

    registry = run_unit.load_registry()["cases"]
    entry = registry[CASE]
    if args.minimize:
        design = build_identity.design_description(REPO_ROOT, "p0")
        return run_minimize(args, entry, design)
    max_cycles = entry.get("max_cycles", 4000000)

    root = os.path.join(REPO_ROOT, "build", "p0", "p0_gate_replay")
    shipping_dir = os.path.join(root, "shipping")
    injected_dir = os.path.join(root, "injected")
    shipping_savable_dir = os.path.join(root, "shipping_savable")
    injected_savable_dir = os.path.join(root, "injected_savable")
    out_root = os.path.join(args.out, CASE)
    snapshots_dir = os.path.join(out_root, "snapshots")
    os.makedirs(snapshots_dir, exist_ok=True)

    design = build_identity.design_description(REPO_ROOT, "p0")
    record = {
        "schema_version": 2,
        "case": CASE,
        "injection": {
            "define": args.define,
            "token_in_binary": args.define,
            "note": "the tb attests the compiled-in injection token inside "
                    "every snapshot; other defines are refused above",
        },
        "identity": {
            "design_build_id": build_identity.description_id(design),
            "config_inputs": design["config_inputs"],
            "generated_rtl": design["generated_rtl"],
            "production_rtl": design["production_rtl"],
            "source_sha256": build_identity.case_source_hashes(REPO_ROOT, entry,
                                                               run_unit.SHARED_CPP),
        },
        "builds": {},
        "reset_path": {},
        "savable_identity": {},
        "snapshot_path": {},
        "state_inventory": {
            "rtl_model": "the generated model's complete state via Verilated "
                         "Save/Restore (--savable): every register of every "
                         "instance, including whatever the injection define "
                         "adds; captured as one stream, not a hand-picked subset",
            "memory": "every materialized RAM/ROM page, exit protocol "
                      "(finished/passed/exit_code), FROMHOST input word, "
                      "access-fault counter, UART buffer, device-event record; "
                      "region-map fingerprinted and versioned",
            "bus_ports": "instruction and data outstanding queues with "
                         "remaining delays, pending responses, fixed "
                         "latencies, transaction audit trail; bus-reset "
                         "counters validated zero, negative-control knobs "
                         "validated off",
            "cursors": "DUT context time (constant: this harness never "
                       "advances it), run cycle count, stall watchdog, "
                       "retire stream, per-ROB-index cluster/grant tables, "
                       "in-flight counters, trace-condition event cursors",
            "invariants": "violation count and first-violation text; "
                          "checking resumes with the run",
            "seeds": "--seed recorded and compared; the gate harness draws no "
                     "PRNG samples (imem/dmem latencies are fixed), so that "
                     "domain is genuinely empty, not skipped",
            "reference": "the independent reference is the host oracle, a "
                         "stateless subprocess re-run by the resumed process; "
                         "the in-harness transaction audit trail is serialized",
            "schedule": "program index/name, completed fixed-run record of the "
                        "checkpoint program, gate accumulators, remote-route "
                        "cursor; earlier programs stay with the capture "
                        "process's own retained records",
        },
        "boundaries": {
            "v038": "minimization is a separate gate (V-038); this bundle "
                    "replays the registered gate corpus against the fixed "
                    "injection and claims no minimization",
            "waveform_roi": "these builds carry no Verilator trace support, so "
                            "no waveform is captured; the ROI is recorded as "
                            "program/event-index/cycle windows in this record",
            "v039_ledger": "V-039 acceptance is the parent's ledger decision; "
                           "this tool delivers the reset+snapshot evidence "
                           "bundle only",
        },
    }

    # ---------------------------------------------------------------- reset
    print("building the shipping case from an empty directory...")
    guard()
    controls.build(entry, CASE, [], shipping_dir)
    shipping = os.path.join(shipping_dir, CASE)
    shipping_hash = controls.sha256_of(shipping)
    shipping_out = os.path.join(out_root, "shipping")
    guard()
    result = controls.run_case(shipping, CASE, shipping_out, max_cycles)
    shipping_log = result.stdout.decode("utf-8", "replace")
    record["builds"]["shipping"] = {
        "binary_sha256": shipping_hash,
        "savable": False,
        "build_command": os.path.relpath(
            os.path.join(shipping_dir, "build_command.txt"), REPO_ROOT),
    }
    record["reset_path"]["shipping"] = {
        "exit": result.returncode,
        "result_line": controls.first_result_line(shipping_log),
        "out_dir": os.path.relpath(shipping_out, REPO_ROOT),
    }
    print("  shipping exit=%d %s" % (
        result.returncode, controls.first_result_line(shipping_log)))
    if result.returncode != 0 or "RESULT PASS" not in shipping_log:
        die("BASELINE FAILED: the no-injection positive must pass before the "
            "injected build means anything")

    print("building the injected case from an empty directory with -D%s..." % args.define)
    guard()
    controls.build(entry, CASE, [args.define], injected_dir)
    injected = os.path.join(injected_dir, CASE)
    injected_hash = controls.sha256_of(injected)
    differs = shipping_hash != injected_hash
    print("  shipping sha256: %s" % shipping_hash)
    print("  injected sha256: %s (differs=%s)" % (injected_hash, differs))
    if not differs:
        die("the injected binary is identical to the shipping one: the define "
            "did not reach the build")
    record["builds"]["injected"] = {
        "binary_sha256": injected_hash,
        "savable": False,
        "differs_from_shipping": differs,
        "build_command": os.path.relpath(
            os.path.join(injected_dir, "build_command.txt"), REPO_ROOT),
    }

    divergences = []
    injected_reset_runs = []
    for run_index in range(1, args.runs + 1):
        run_out = os.path.join(out_root, "injected-run%d" % run_index)
        guard()
        result = controls.run_case(injected, CASE, run_out, max_cycles)
        log = result.stdout.decode("utf-8", "replace")
        document = result_document(run_out)
        if (result.returncode != 1 or document.get("verdict") != "FAIL"
                or document.get("failures", 0) <= 0):
            die("reset replay %d did not produce the required injected FAIL "
                "(exit %d, verdict %r)" %
                (run_index, result.returncode, document.get("verdict")))
        div = first_divergence(shipping_out, run_out)
        divergences.append(div)
        injected_reset_runs.append({
            "run": run_index,
            "exit": result.returncode,
            "result_line": controls.first_result_line(log),
            "out_dir": os.path.relpath(run_out, REPO_ROOT),
            "first_divergence": div,
        })
        print("  reset replay %d: exit=%d %s" % (
            run_index, result.returncode, controls.first_result_line(log)))
        if div is None:
            die("reset replay %d shows NO DIVERGENCE: the injection is not "
                "observable" % run_index)
        print("    first divergence: %s event %d" % (div["program"], div["event_index"]))
        print("      positive: %s" % div["positive"])
        print("      injected: %s" % div["injected"])

    reproducible = all(d == divergences[0] for d in divergences)
    if not reproducible:
        die("the injected build's first divergence is not reproducible across "
            "reset replays")
    divergence = divergences[0]
    record["reset_path"]["runs"] = injected_reset_runs
    record["reset_path"]["first_divergence"] = divergence
    record["reset_path"]["reproducible"] = True

    # ------------------------------------------------------------- savable
    print("building the savable shipping case (--savable %s, single model "
          "thread, bounded build jobs)..." % CHECKPOINT_CFLAGS)
    guard()
    build_savable(entry, [], shipping_savable_dir)
    shipping_savable = os.path.join(shipping_savable_dir, CASE)
    shipping_savable_hash = controls.sha256_of(shipping_savable)
    print("  shipping savable sha256: %s" % shipping_savable_hash)
    print("building the savable injected case...")
    guard()
    build_savable(entry, [args.define], injected_savable_dir)
    injected_savable = os.path.join(injected_savable_dir, CASE)
    injected_savable_hash = controls.sha256_of(injected_savable)
    print("  injected savable sha256: %s" % injected_savable_hash)
    if len({shipping_hash, injected_hash, shipping_savable_hash,
            injected_savable_hash}) != 4:
        die("the four builds do not have four distinct binaries; the savable "
            "flag or the define did not reach one of them")
    record["builds"]["shipping_savable"] = {
        "binary_sha256": shipping_savable_hash,
        "savable": True,
        "checkpoint_support": CHECKPOINT_CFLAGS,
        "build_command": os.path.relpath(
            os.path.join(shipping_savable_dir, "build_command.txt"), REPO_ROOT),
        "build_identity": os.path.relpath(
            os.path.join(shipping_savable_dir, "build_identity.json"), REPO_ROOT),
    }
    record["builds"]["injected_savable"] = {
        "binary_sha256": injected_savable_hash,
        "savable": True,
        "differs_from_injected": injected_savable_hash != injected_hash,
        "checkpoint_support": CHECKPOINT_CFLAGS,
        "build_command": os.path.relpath(
            os.path.join(injected_savable_dir, "build_command.txt"), REPO_ROOT),
        "build_identity": os.path.relpath(
            os.path.join(injected_savable_dir, "build_identity.json"), REPO_ROOT),
    }

    # The scan limit: every settled cycle whose retire count is within the
    # first divergence's event index, in every dynamic run.
    scan_limit = divergence["event_index"]
    shipping_scan_out = os.path.join(out_root, "shipping_savable_scan")
    injected_scan_out = os.path.join(out_root, "injected_savable_scan")

    print("running the savable shipping build in full with the settle scan...")
    guard()
    shipping_scan_result = run_case(shipping_savable, shipping_scan_out, max_cycles,
                                    ["--scan-settled", str(scan_limit)])
    shipping_scan = load_scan(os.path.join(shipping_scan_out, "settle_scan.json"))
    if shipping_scan.get("injection") != "none":
        die("the shipping settle scan does not attest injection 'none': %r"
            % shipping_scan.get("injection"))
    shipping_scan_ok = (shipping_scan_result.returncode == 0 and
                        events_equal(shipping_out, shipping_scan_out, PROGRAMS))
    print("  exit=%d %s; events identical to the plain shipping build: %s"
          % (shipping_scan_result.returncode, controls.first_result_line(
              shipping_scan_result.stdout.decode("utf-8", "replace")), shipping_scan_ok))
    if not shipping_scan_ok:
        die("the savable shipping build is not behaviourally identical to the "
            "plain shipping build, so nothing may be trusted to its snapshot")

    print("running the savable injected build in full with the settle scan...")
    guard()
    injected_scan_result = run_case(injected_savable, injected_scan_out, max_cycles,
                                    ["--scan-settled", str(scan_limit)])
    injected_scan = load_scan(os.path.join(injected_scan_out, "settle_scan.json"))
    if injected_scan.get("injection") != args.define:
        die("the injected settle scan does not attest the injection define: %r"
            % injected_scan.get("injection"))
    injected_scan_div = first_divergence(shipping_out, injected_scan_out)
    injected_reset_dir = os.path.join(REPO_ROOT, injected_reset_runs[0]["out_dir"])
    injected_scan_ok = (events_equal(injected_reset_dir, injected_scan_out, PROGRAMS)
                        and injected_scan_div == divergence)
    print("  exit=%d %s; first divergence matches the reset path: %s"
          % (injected_scan_result.returncode, controls.first_result_line(
              injected_scan_result.stdout.decode("utf-8", "replace")), injected_scan_ok))
    if not injected_scan_ok:
        die("the savable injected build's behaviour differs from the plain "
            "injected build; the snapshot path would replay a different fault")

    if shipping_scan.get("capped") or injected_scan.get("capped"):
        die("a settle scan hit its point cap before covering the divergence; "
            "refusing to choose a checkpoint from a truncated scan")
    if not injected_scan.get("points") or not shipping_scan.get("points"):
        die("a settle scan recorded no settled cycle at all; the harness "
            "definition of settled needs review before any snapshot is taken")

    record["savable_identity"] = {
        "shipping_events_equal_plain": True,
        "injected_events_equal_plain": True,
        "injected_first_divergence": injected_scan_div,
        "scan_limit_events": scan_limit,
        "scan_points": {"shipping": len(shipping_scan["points"]),
                        "injected": len(injected_scan["points"])},
    }
    record["builds"]["scan_runs"] = {
        "shipping": {
            "exit": shipping_scan_result.returncode,
            "result_line": controls.first_result_line(
                shipping_scan_result.stdout.decode("utf-8", "replace")),
            "out_dir": os.path.relpath(shipping_scan_out, REPO_ROOT),
            "settle_scan": os.path.relpath(
                os.path.join(shipping_scan_out, "settle_scan.json"), REPO_ROOT),
        },
        "injected": {
            "exit": injected_scan_result.returncode,
            "result_line": controls.first_result_line(
                injected_scan_result.stdout.decode("utf-8", "replace")),
            "out_dir": os.path.relpath(injected_scan_out, REPO_ROOT),
            "settle_scan": os.path.relpath(
                os.path.join(injected_scan_out, "settle_scan.json"), REPO_ROOT),
        },
    }

    # ------------------------------------------------------------ capture
    inj_point = choose_capture_point(injected_scan, divergence["program"],
                                     divergence["event_index"])
    ship_point = choose_capture_point(shipping_scan, divergence["program"],
                                      divergence["event_index"])
    if inj_point is None:
        die("the injected scan has no settled cycle at or before event %d of "
            "%s; no honest checkpoint exists before the first difference"
            % (divergence["event_index"], divergence["program"]))
    if ship_point is None:
        die("the shipping scan has no settled cycle at or before event %d of "
            "%s; the positive snapshot path has no capture point"
            % (divergence["event_index"], divergence["program"]))
    print("capture points before the first difference (%s event %d): injected "
          "cycle %d at %d events, shipping cycle %d at %d events"
          % (divergence["program"], divergence["event_index"],
             inj_point["cycle"], inj_point["events"],
             ship_point["cycle"], ship_point["events"]))

    injected_snapshot = os.path.join(snapshots_dir, "injected.vlt")
    injected_capture_out = os.path.join(out_root, "injected_capture")
    guard()
    result = run_case(injected_savable, injected_capture_out, max_cycles,
                      ["--checkpoint-save", injected_snapshot,
                       "--checkpoint-program", divergence["program"],
                       "--checkpoint-cycle", str(inj_point["cycle"]),
                       "--checkpoint-events", str(inj_point["events"])])
    injected_capture = expect_capture_run("injected", result, injected_capture_out,
                                          injected_snapshot)
    if injected_capture.get("injection") != args.define:
        die("the injected capture record does not attest the injection define")
    if injected_capture["program"] != divergence["program"] \
            or injected_capture["cycle"] != inj_point["cycle"] \
            or injected_capture["events"] != inj_point["events"]:
        die("the injected capture record does not name the chosen point")
    print("  injected snapshot: %s (sha256 %s)"
          % (injected_snapshot, injected_capture["snapshot_sha256"]))

    shipping_snapshot = os.path.join(snapshots_dir, "shipping.vlt")
    shipping_capture_out = os.path.join(out_root, "shipping_capture")
    guard()
    result = run_case(shipping_savable, shipping_capture_out, max_cycles,
                      ["--checkpoint-save", shipping_snapshot,
                       "--checkpoint-program", divergence["program"],
                       "--checkpoint-cycle", str(ship_point["cycle"]),
                       "--checkpoint-events", str(ship_point["events"])])
    shipping_capture = expect_capture_run("shipping", result, shipping_capture_out,
                                          shipping_snapshot)
    print("  shipping snapshot: %s (sha256 %s)"
          % (shipping_snapshot, shipping_capture["snapshot_sha256"]))

    # ------------------------------------------------------------- resume
    injected_resume_out = os.path.join(out_root, "injected_resume")
    guard()
    result = run_case(injected_savable, injected_resume_out, max_cycles,
                      ["--checkpoint-load", injected_snapshot,
                       "--checkpoint-program", divergence["program"],
                       "--checkpoint-index", str(program_index_of(divergence["program"]))])
    injected_resume = expect_resume_run("injected", result, injected_resume_out,
                                        want_pass=False)
    resume_div = first_divergence(shipping_out, injected_resume_out)
    if resume_div != divergence:
        die("the injected snapshot resume diverges differently than the reset "
            "path: first divergence %r, expected %r" % (resume_div, divergence))
    # State completeness: everything at and after the checkpoint must come out
    # byte-identical to the reset-path run. Programs before the checkpoint are
    # covered by the capture process's own retained event files.
    cursor = program_index_of(divergence["program"])
    union_ok = True
    missing = []
    for program in PROGRAMS:
        position = program_index_of(program)
        source = injected_capture_out if position < cursor else injected_resume_out
        if position >= cursor and not os.path.exists(
                os.path.join(source, "events.%s.txt" % program)):
            missing.append(program)
            continue
        if not events_equal(injected_reset_dir, source, [program]):
            union_ok = False
    if missing:
        die("the injected resume did not produce event streams for %s; the "
            "checkpoint did not cover the schedule tail" % ", ".join(missing))
    if not union_ok:
        die("the injected snapshot resume's event streams differ from the "
            "reset-path run: the snapshot state is incomplete somewhere "
            "after the checkpoint")

    shipping_resume_out = os.path.join(out_root, "shipping_resume")
    guard()
    result = run_case(shipping_savable, shipping_resume_out, max_cycles,
                      ["--checkpoint-load", shipping_snapshot,
                       "--checkpoint-program", divergence["program"],
                       "--checkpoint-index", str(cursor)])
    shipping_resume = expect_resume_run("shipping", result, shipping_resume_out,
                                        want_pass=True)
    shipping_union_ok = True
    for program in PROGRAMS:
        position = program_index_of(program)
        source = shipping_capture_out if position < cursor else shipping_resume_out
        if not events_equal(shipping_out, source, [program]):
            shipping_union_ok = False
    if not shipping_union_ok:
        die("the shipping snapshot resume's event streams differ from the "
            "positive run")

    prefix_index = divergence["event_index"]
    prefix_reset = event_prefix_sha256(injected_reset_dir, divergence["program"],
                                       prefix_index)
    prefix_snapshot = event_prefix_sha256(injected_resume_out,
                                          divergence["program"], prefix_index)
    prefix_shipping = event_prefix_sha256(shipping_out, divergence["program"],
                                          prefix_index)
    if prefix_reset is None or prefix_snapshot is None or prefix_shipping is None:
        die("an event stream needed for the prefix hash is missing")
    if prefix_reset != prefix_snapshot:
        die("the injected snapshot path's event hash prefix does not match "
            "the reset path's")
    if prefix_reset != prefix_shipping:
        die("the reset-path injected prefix differs before the declared first "
            "difference; the first-divergence witness is inconsistent")

    record["snapshot_path"] = {
        "delivered": True,
        "tool": "Verilator --savable Save/Restore (VerilatedSave/VerilatedRestore), "
                "single-model-thread build (--threads 1), main-thread calls only; "
                "no fork and no LightSSS",
        "scan": {
            "shipping": {"out_dir": os.path.relpath(shipping_scan_out, REPO_ROOT),
                         "points": len(shipping_scan["points"])},
            "injected": {"out_dir": os.path.relpath(injected_scan_out, REPO_ROOT),
                         "points": len(injected_scan["points"])},
        },
        "capture": {
            "injected": injected_capture,
            "shipping": shipping_capture,
        },
        "resume": {
            "injected": dict(injected_resume, first_divergence=resume_div,
                             events_equal_plain=True),
            "shipping": dict(shipping_resume, events_equal_plain=True),
        },
        "event_hash_prefix": {
            "program": divergence["program"],
            "event_index": prefix_index,
            "definition": "sha256 over the canonical event lines strictly "
                          "before the first difference, newline-joined",
            "shipping": prefix_shipping,
            "injected_reset": prefix_reset,
            "injected_snapshot": prefix_snapshot,
            "prefix_equal": True,
        },
    }
    print("checking malformed and mismatched snapshot inputs...")
    guard()
    input_controls = p0_snapshot_controls.run_snapshot_input_controls(
        shipping_savable, shipping_snapshot, shipping_savable_hash, out_root)
    input_controls_path = os.path.join(out_root, "snapshot_input_controls.json")
    with open(input_controls_path, "w") as handle:
        json.dump(input_controls, handle, indent=2, sort_keys=True)
        handle.write("\n")
    record["snapshot_input_controls"] = input_controls
    if not input_controls.get("accepted") or not input_controls.get("all_caught"):
        die("snapshot input controls failed; see %s"
            % os.path.relpath(input_controls_path, REPO_ROOT))
    print("  all %d snapshot input controls refused without resume or reset fallback"
          % len(input_controls["controls"]))


    with open(os.path.join(out_root, "replay.json"), "w") as handle:
        json.dump(record, handle, indent=2, sort_keys=True)
        handle.write("\n")
    print("wrote %s" % os.path.relpath(os.path.join(out_root, "replay.json"), REPO_ROOT))
    print("the injected build diverges at the same first event in all %d reset "
          "replays, and the snapshot path reproduces that divergence from a "
          "mid-run checkpoint in a fresh process" % args.runs)
    return 0


def program_index_of(program: str) -> int:
    return PROGRAMS.index(program)


# ===========================================================================
# V-038 minimization + minimal-image component replay (--minimize).
# SCOPE: a single-image COMPONENT bundle. Nothing here claims the full
# prototype_gate acceptance or any finite-suite acceptance; minimize.json's
# `scope` field is explicit and the parent's ledger owns the promotion.
# ===========================================================================

COMPONENT_CASE = CASE + ".component"
MINIMIZE_PROGRAM = "p01_addsub"
ROI_PAD_CYCLES = 256


def expect_component_run(label: str, result, out_dir: str, want_pass: bool,
                         want_snapshot: bool = False):
    log = result.stdout.decode("utf-8", "replace")
    document = result_document(out_dir)
    if want_snapshot:
        if result.returncode != 1 or "RESULT SNAPSHOT" not in log:
            die("%s capture did not answer RESULT SNAPSHOT (exit %d): %s"
                % (label, result.returncode, controls.first_result_line(log)))
        return document
    if want_pass:
        if result.returncode != 0 or document.get("verdict") != "PASS" \
                or document.get("failures", 1) != 0:
            die("%s was expected to PASS and did not (exit %d, verdict %r, "
                "failures %r): %s" % (label, result.returncode,
                                      document.get("verdict"),
                                      document.get("failures"),
                                      controls.first_result_line(log)))
    else:
        if result.returncode != 1 or document.get("verdict") != "FAIL":
            die("%s was expected to FAIL under the injection and did not "
                "(exit %d, verdict %r): %s" % (label, result.returncode,
                                               document.get("verdict"),
                                               controls.first_result_line(log)))
    return document


def run_component(binary: str, out_dir: str, max_cycles: int, image_path: str,
                  reference_input: str, extra: list = None):
    """Run actual RTL against independently executed per-image reference facts."""
    return run_case(binary, out_dir, max_cycles,
                    ["--single-image", str(image_path),
                     "--reference-input", str(reference_input),
                     "--program-name", MINIMIZE_PROGRAM] + list(extra or []),
                    case=COMPONENT_CASE)


def inspect_vcd_roi(path, target, meta, requested_cycles):
    """Check emitted clock phases and the actual failing retirement, not source text."""
    target_fields = dict(field.split("=", 1) for field in target["injected"].split()
                         if "=" in field)
    wanted = {"pc": int(target_fields["pc"], 16),
              "insn": int(target_fields["insn"], 16),
              "rd": int(target_fields["rd"][1:]),
              "value": int(target_fields["val"], 16)}
    names = {"clk": "clk", "ev_valid_o": "valid", "ev_pc_o": "pc",
             "ev_insn_o": "insn", "ev_reg_we_o": "reg_we",
             "ev_rd_o": "rd", "ev_value_o": "value"}
    scopes, symbols, widths, values = [], {}, {}, {}
    header = True
    tick = None
    first_tick = last_tick = None
    ticks = clock_edges = 0
    previous_clock = None
    clock_values = set()
    first_target = None

    def sample():
        nonlocal first_target
        if tick is None or any(values.get(field) is None for field in names.values()):
            return
        for lane in range(widths["valid"]):
            if not ((values["valid"] & values["reg_we"]) >> lane) & 1:
                continue
            actual = {"pc": (values["pc"] >> (64 * lane)) & ((1 << 64) - 1),
                      "insn": (values["insn"] >> (32 * lane)) & 0xffffffff,
                      "rd": (values["rd"] >> (5 * lane)) & 31,
                      "value": (values["value"] >> (64 * lane)) & ((1 << 64) - 1)}
            if actual == wanted and first_target is None:
                first_target = {"tick": tick, "clock": values["clk"],
                                "lane": lane, **actual}

    with open(path) as stream:
        for row in stream:
            row = row.strip()
            if header:
                fields = row.split()
                if fields[:1] == ["$scope"]:
                    scopes.append(fields[2])
                elif fields[:1] == ["$upscope"]:
                    scopes.pop()
                elif fields[:1] == ["$var"] and scopes == ["TOP"] and fields[4] in names:
                    name = names[fields[4]]
                    symbols[fields[3]] = name
                    widths[name] = int(fields[2])
                elif fields[:1] == ["$enddefinitions"]:
                    header = False
                    if set(widths) != set(names.values()):
                        die("ROI_REQUIRED_SIGNALS_MISSING: clock/retirement ports")
                continue
            if row.startswith("#"):
                sample()
                current = int(row[1:])
                if last_tick is not None and current <= last_tick:
                    die("ROI_NONMONOTONIC_TIMESTAMP")
                tick = last_tick = current
                if first_tick is None:
                    first_tick = current
                ticks += 1
            elif row and row[0] in "01bxz":
                if row[0] == "b":
                    bits, identity = row[1:].split()
                else:
                    bits, identity = row[0], row[1:]
                if identity not in symbols:
                    continue
                name = symbols[identity]
                value = None if any(bit in bits.lower() for bit in "xz") else int(bits, 2)
                values[name] = value
                if name == "clk" and value is not None:
                    clock_values.add(value)
                    if previous_clock is not None and value != previous_clock:
                        clock_edges += 1
                    previous_clock = value
                    if value != (tick & 1):
                        die("ROI_CLOCK_PHASE_MISMATCH: odd rising/even falling tick")
    sample()
    if clock_values != {0, 1} or clock_edges == 0:
        die("ROI_CLOCK_CONSTANT: both emitted clock phases are required")
    if first_target is None:
        die("ROI_FIRST_DIFFERENCE_ABSENT: failing retirement payload not visible")
    if (meta.get("ticks_per_cycle") != 2 or ticks != meta.get("dumps")
            or first_tick != meta.get("first_tick") or last_tick != meta.get("last_tick")
            or first_tick < 2 * requested_cycles[0] - 1
            or last_tick >= 2 * requested_cycles[1]):
        die("ROI_ACTUAL_WINDOW_MISMATCH: emitted ticks disagree with receipt/cycle ROI")
    return {"clock_values": sorted(clock_values), "clock_transitions": clock_edges,
            "ticks": ticks, "first_tick": first_tick, "last_tick": last_tick,
            "first_difference_sample": first_target}


def run_minimize(args, entry: dict, design: dict) -> int:
    if args.runs < 3:
        die("V038 requires at least three fresh controlled-error runs")
    max_cycles = entry.get("max_cycles", 4000000)
    root = os.path.join(REPO_ROOT, "build", "p0", "p0_gate_minimize")
    out_root = os.path.join(args.out, CASE + ".minimize")
    original_dir = os.path.join(out_root, "original")
    os.makedirs(original_dir, exist_ok=True)
    original_path = os.path.join(REPO_ROOT, "tests", "programs", "build",
                                 MINIMIZE_PROGRAM + ".i0.elf")
    original_elf = os.path.join(original_dir, MINIMIZE_PROGRAM + ".i0.elf")
    shutil.copyfile(original_path, original_elf)
    builder = minimizer.SourceBuilder(REPO_ROOT, MINIMIZE_PROGRAM, 0,
                                      os.path.join(root, "assembly"))
    for relative in builder.dependency_hashes:
        retained = os.path.join(original_dir, relative)
        os.makedirs(os.path.dirname(retained), exist_ok=True)
        shutil.copyfile(os.path.join(REPO_ROOT, relative), retained)
    record = {
        "schema_version": 2, "case": COMPONENT_CASE,
        "scope": {"processor_testbench": True, "full_prototype_gate": False,
                  "finite_suite": False, "reduction_space": "main assembly statements",
                  "frozen_preconditions": "runtime, input values, platform, seed1 and RTL error site"},
        "identity": {"design_build_id": build_identity.description_id(design),
                     "source_sha256": build_identity.case_source_hashes(
                         REPO_ROOT, entry, run_unit.SHARED_CPP)},
        "original": {"elf": os.path.relpath(original_elf, REPO_ROOT),
                     "elf_sha256": minimizer.file_sha256(original_elf),
                     "dependencies": builder.dependency_hashes},
    }

    def save_record():
        with open(os.path.join(out_root, "minimize.json"), "w") as handle:
            json.dump(record, handle, indent=2, sort_keys=True)
            handle.write("\n")

    def execute(binary, label, image, facts, want_pass, extra=None, capture=False):
        guard()
        output = os.path.join(out_root, label)
        result = run_component(binary, output, max_cycles, image, facts["file"], extra)
        document = expect_component_run(label, result, output, want_pass,
                                        want_snapshot=capture)
        return output, document

    def named_semantic(document):
        return any("REFERENCE_EVENT_MISMATCH:" in text
                   for text in document.get("failed_checks", []))

    print("[processor replay] building normal and controlled-error component models")
    shipping_dir = os.path.join(root, "shipping_component")
    error_dir = os.path.join(root, "error_component")
    guard()
    shipping_identity = build_savable(entry, [], shipping_dir)
    guard()
    error_identity = build_savable(entry, [args.define], error_dir)
    shipping = os.path.join(shipping_dir, CASE)
    error = os.path.join(error_dir, CASE)
    if shipping_identity["test_binary_sha256"] == error_identity["test_binary_sha256"]:
        die("controlled RTL error must produce a distinct binary")
    record["component_builds"] = {"normal": shipping_identity, "error": error_identity}
    original_facts = minimizer.generate_reference(
        REPO_ROOT, original_elf, os.path.join(out_root, "original_reference"))
    record["original"]["independent_reference"] = original_facts
    original_positive, _ = execute(shipping, "original_normal", original_elf,
                                   original_facts, True)
    original_error, error_document = execute(error, "original_error", original_elf,
                                             original_facts, False)
    target = first_divergence(original_positive, original_error, [MINIMIZE_PROGRAM])
    if target is None or not named_semantic(error_document):
        die("original controlled-error run must fail a named architectural comparison")
    record["original"]["first_divergence"] = target
    save_record()

    # Recompilation must preserve the original loaded image before deletions.
    rebuilt = builder.build([], "unchanged")
    def loaded_image(path):
        image = minimizer.nemu.parse_elf64(str(path))
        return image["entry"], [(seg["vaddr"], seg["memsz"], seg["data"])
                                for seg in image["segments"]]
    if loaded_image(rebuilt.elf) != loaded_image(original_elf):
        die("unchanged assembly rebuild does not preserve original PT_LOAD image")

    attempts_path = os.path.join(out_root, "reduction_attempts.jsonl")
    attempts_file = open(attempts_path, "w")
    counter = 0
    def log_attempt(attempt):
        attempts_file.write(json.dumps(attempt) + "\n")
        attempts_file.flush()
    def verify(candidate):
        nonlocal counter
        counter += 1
        base = "candidate.%04d" % counter
        facts = minimizer.generate_reference(
            REPO_ROOT, candidate.elf, os.path.join(out_root, base + ".reference"))
        normal_out = os.path.join(out_root, base + ".normal")
        error_out = os.path.join(out_root, base + ".error")
        guard()
        normal_result = run_component(shipping, normal_out, max_cycles,
                                      candidate.elf, facts["file"])
        normal_doc = result_document(normal_out)
        detail = {"reference": facts, "normal_exit": normal_result.returncode,
                  "normal_result": normal_doc}
        if normal_result.returncode != 0 or normal_doc.get("verdict") != "PASS" \
                or normal_doc.get("failures", 1) != 0:
            return False, "normal RTL did not match independent reference", detail
        guard()
        error_result = run_component(error, error_out, max_cycles,
                                     candidate.elf, facts["file"])
        error_doc = result_document(error_out)
        difference = first_divergence(normal_out, error_out, [MINIMIZE_PROGRAM])
        detail.update(error_exit=error_result.returncode, error_result=error_doc,
                      first_divergence=difference)
        accepted = (error_result.returncode == 1 and error_doc.get("verdict") == "FAIL"
                    and named_semantic(error_doc) and difference == target)
        return accepted, ("same controlled architectural difference" if accepted
                           else "changed difference, timeout or ineffective RTL error"), detail
    try:
        reduction = minimizer.reduce_source(builder, verify, log_attempt)
    finally:
        attempts_file.close()
    minimal_elf = os.path.join(out_root, "minimal.elf")
    minimal_source = os.path.join(out_root, "minimal.S")
    shutil.copyfile(reduction.candidate.elf, minimal_elf)
    shutil.copyfile(reduction.candidate.source, minimal_source)
    minimal_facts = minimizer.generate_reference(
        REPO_ROOT, minimal_elf, os.path.join(out_root, "minimal_reference"))
    record["reduction"] = reduction.provenance
    record["reduction"].update(elf=os.path.relpath(minimal_elf, REPO_ROOT),
                               source=os.path.relpath(minimal_source, REPO_ROOT),
                               original_sha256=minimizer.file_sha256(original_elf),
                               attempts_log=os.path.relpath(attempts_path, REPO_ROOT))
    record["minimal_reference"] = minimal_facts
    save_record()

    # Snapshot build identity now includes the immutable reference facts.
    print("[processor replay] binding reduced-image expectations into saved-state models")
    bound_shipping_dir = os.path.join(root, "normal_bound")
    bound_error_dir = os.path.join(root, "error_bound")
    guard()
    bound_shipping_identity = build_savable(
        entry, [], bound_shipping_dir, reference_sha256=minimal_facts["sha256"])
    guard()
    bound_error_identity = build_savable(
        entry, [args.define], bound_error_dir, reference_sha256=minimal_facts["sha256"])
    bound_shipping = os.path.join(bound_shipping_dir, CASE)
    bound_error = os.path.join(bound_error_dir, CASE)
    record["bound_builds"] = {"normal": bound_shipping_identity,
                              "error": bound_error_identity}
    positive_out, _ = execute(bound_shipping, "minimal_normal", minimal_elf,
                               minimal_facts, True)
    negatives = []
    for index in range(args.runs):
        error_out, document = execute(bound_error, "minimal_error%d" % (index + 1),
                                      minimal_elf, minimal_facts, False)
        difference = first_divergence(positive_out, error_out, [MINIMIZE_PROGRAM])
        if difference != target or not named_semantic(document):
            die("reduced controlled-error run changed the first architectural difference")
        negatives.append({"out_dir": os.path.relpath(error_out, REPO_ROOT),
                          "exit": 1, "first_divergence": difference})
    record["fresh_runs"] = {"normal": os.path.relpath(positive_out, REPO_ROOT),
                            "controlled_errors": negatives}
    save_record()

    limit = target["event_index"]
    normal_scan_out, _ = execute(bound_shipping, "normal_scan", minimal_elf,
                                 minimal_facts, True, ["--scan-settled", str(limit)])
    error_scan_out, _ = execute(bound_error, "error_scan", minimal_elf,
                                minimal_facts, False, ["--scan-settled", str(limit)])
    scan_records = {
        "normal": load_scan(os.path.join(normal_scan_out, "settle_scan.json")),
        "error": load_scan(os.path.join(error_scan_out, "settle_scan.json")),
    }
    replay = {}
    for name, binary, baseline, want_pass in (
            ("normal", bound_shipping, positive_out, True),
            ("error", bound_error, os.path.join(REPO_ROOT, negatives[0]["out_dir"]), False)):
        scan = scan_records[name]
        if scan.get("capped"):
            die("saved-state observation scan was truncated")
        point = choose_capture_point(scan, MINIMIZE_PROGRAM, limit)
        if point is None or point["events"] > limit:
            die("no observed settled state before the architectural difference")
        snapshot = os.path.join(out_root, name + ".vlt")
        execute(binary, name + "_capture", minimal_elf, minimal_facts, False,
                ["--checkpoint-save", snapshot, "--checkpoint-program", MINIMIZE_PROGRAM,
                 "--checkpoint-cycle", str(point["cycle"]),
                 "--checkpoint-events", str(point["events"])], capture=True)
        if not snapshot_file_ok(snapshot):
            die("saved-state file framing is invalid")
        restored, _ = execute(binary, name + "_restored", minimal_elf, minimal_facts,
                               want_pass, ["--checkpoint-load", snapshot,
                                           "--checkpoint-program", MINIMIZE_PROGRAM,
                                           "--checkpoint-index", "0"])
        if not events_equal(baseline, restored, [MINIMIZE_PROGRAM]):
            die("complete restored event stream differs from reset run")
        replay[name] = {"point": point, "snapshot": os.path.relpath(snapshot, REPO_ROOT),
                        "snapshot_sha256": minimizer.file_sha256(snapshot),
                        "restored": os.path.relpath(restored, REPO_ROOT)}
    restored_error = os.path.join(REPO_ROOT, replay["error"]["restored"])
    if first_divergence(positive_out, restored_error, [MINIMIZE_PROGRAM]) != target:
        die("saved-state replay changed the architectural difference")
    prefixes = {
        "normal_reset": event_prefix_sha256(positive_out, MINIMIZE_PROGRAM, limit),
        "error_reset": event_prefix_sha256(
            os.path.join(REPO_ROOT, negatives[0]["out_dir"]), MINIMIZE_PROGRAM, limit),
        "normal_restored": event_prefix_sha256(
            os.path.join(REPO_ROOT, replay["normal"]["restored"]), MINIMIZE_PROGRAM, limit),
        "error_restored": event_prefix_sha256(restored_error, MINIMIZE_PROGRAM, limit),
    }
    if len(set(prefixes.values())) != 1 or None in prefixes.values():
        die("event prefixes strictly before the difference are not identical")
    record["saved_state_replay"] = {
        "paths": replay, "prefixes": prefixes, "no_reset_fallback": True,
        "reference_state": "compile-bound immutable events/RAM plus serialized retire cursor/prefix",
    }
    replay_args = ["--single-image", minimal_elf, "--reference-input",
                   minimal_facts["file"], "--program-name", MINIMIZE_PROGRAM]
    input_controls = p0_snapshot_controls.run_snapshot_input_controls(
        bound_shipping, os.path.join(REPO_ROOT, replay["normal"]["snapshot"]),
        bound_shipping_identity["test_binary_sha256"], out_root, replay_args)
    record["snapshot_input_controls"] = input_controls
    save_record()
    if not input_controls.get("accepted") or not input_controls.get("all_caught"):
        die("reduced-image saved-state input checks did not all detect their intended error")

    print("[processor replay] building bounded waveform model")
    trace_dir = os.path.join(root, "error_trace_" + args.trace_format)
    guard()
    trace_identity = build_savable(
        entry, [args.define], trace_dir, trace_format=args.trace_format,
        reference_sha256=minimal_facts["sha256"])
    trace_binary = os.path.join(trace_dir, CASE)
    plain_trace_out, _ = execute(trace_binary, "trace_without_dump", minimal_elf,
                                 minimal_facts, False)
    error_baseline = os.path.join(REPO_ROOT, negatives[0]["out_dir"])
    if not events_equal(error_baseline, plain_trace_out, [MINIMIZE_PROGRAM]):
        die("waveform support changed the actual event stream")
    center = replay["error"]["point"]["cycle"]
    begin, end = max(1, center - ROI_PAD_CYCLES), center + ROI_PAD_CYCLES
    waveform = os.path.join(out_root, "reduced_error_roi." + args.trace_format)
    roi_out, _ = execute(trace_binary, "waveform_roi", minimal_elf, minimal_facts,
                         False, ["--trace-" + args.trace_format, waveform,
                                 "--trace-begin", str(begin), "--trace-end", str(end)])
    if not events_equal(error_baseline, roi_out, [MINIMIZE_PROGRAM]):
        die("waveform capture changed the actual event stream")
    with open(waveform + ".meta.json") as handle:
        meta = json.load(handle)
    waveform_hash = minimizer.file_sha256(waveform)
    if meta.get("sha256") != waveform_hash or meta.get("dumps", 0) <= 0:
        die("actual waveform receipt is missing, empty or has the wrong hash")
    inspection = (inspect_vcd_roi(waveform, target, meta, [begin, end])
                  if args.trace_format == "vcd" else None)
    record["waveform_roi"] = {"build": trace_identity,
                               "file": os.path.relpath(waveform, REPO_ROOT),
                               "sha256": waveform_hash, "actual": meta,
                               "requested_cycles": [begin, end],
                               "signal_inspection": inspection,
                               "trace_vs_nontrace_events_equal": True}
    record["verdict"] = "PASS"
    save_record()
    print("RESULT PASS processor reduced-program/reset/saved-state/waveform component")
    print("record: %s" % os.path.relpath(os.path.join(out_root, "minimize.json"), REPO_ROOT))
    return 0


if __name__ == "__main__":
    sys.exit(main())
