#!/usr/bin/env python3
"""Calibrate the strict pinned NEMU artifact against the frozen p0 finite
random seeds 0..3 (scalar-random-v1), whole program, actual Core vs NEMU.

    python3 tools/run_finite_reference_calibration.py \
        --abi-manifest results/reference/nemu_p0_strict/abi/abi_manifest.json \
        [--out results/reference/p0_finite_calibration]

Scope is deliberately narrow: this is GENERATOR CALIBRATION on the four
explicit seeds 0/1/2/3 of scalar-random-v1 -- no redraw, no skip, no sample
of the 1000-seed denominator.  The full 1000-seed Core positives remain a
separate result and are neither claimed nor weakened here.

Phases (every one fail-closed by named reason):
  1. Bind the reference identity from the REQUIRED strict ABI manifest
     (--abi-manifest).  The artifact hash is READ from the manifest and
     recorded verbatim -- this tool never pins a hash, never substitutes the
     default nemu_v004 binding, and refuses a manifest whose commit is not
     the strict source commit, or one missing any required field.
  2. Verify the full 1320-instance finite denominator (256 directed +
     1000 random + 64 meta) with the existing producer pattern
     (`tools/host_oracle.py --check-golden-only --p0-finite`), plus the
     build/buildmanifest.json entry inventory, BEFORE any calibration runs.
  3. Per seed: verify that seed's manifest row, golden text hash, source
     hash and linked-ELF hash against the recorded producer records, then
     launch the actual DUT capture + strict NEMU replay through
     tools/run_nemu_difftest.py as an explicit CLI child with an isolated
     case id and output directory:
       --profile p0 --elf <immutable ELF> --case-id <isolated>
       --abi-manifest <strict manifest> --ref-source <declared source key>
       --out-dir <out>/seed_NNNN
     Concurrency is bounded (--concurrency, default 1).  The child's own
     run.json records the full PC/store/CSR/trap per-event comparison and
     the strict reference-RAM byte compare.
  4. Independently re-verify the evidence against the ORIGINAL golden --
     a forwarded child PASS is never accepted on its own: native harness
     PASS, defined termination, nonempty trace, golden signature words vs
     the capture's own signature window bytes, golden trap-cause bins vs
     the captured trap stream, tohost == pass code, memory compare strict
     with no first mismatch, and the child bound to the declared source
     key and manifest artifact hash.

Failed seeds stay failures and their artifacts are retained.  The summary
(calibration.json) records the immutable ELF/input/golden/source/artifact
hashes, the exact commands and observed exits, and the FIRST named failure.
This tool never edits the corpus, the manifests, the goldens or any
tests/programs file; it writes only under --out.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import shlex
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
sys.path.insert(0, HERE)
import run_nemu_difftest as nemu

DIFFTEST_TOOL = os.path.join(HERE, "run_nemu_difftest.py")
HOST_ORACLE = os.path.join(HERE, "host_oracle.py")
FINITE_DIR_DEFAULT = os.path.join(REPO, "tests", "programs", "p0_finite",
                                  "generated")
OUT_DEFAULT = os.path.join(REPO, "results", "reference",
                           "p0_finite_calibration")
REF_SOURCE_DEFAULT = "nemu_p0_strict_v004"
STRICT_NEMU_COMMIT = "f39e3077d7bac3cd9a3a853a9300a5f8f0293a2c"

# Frozen calibration set.  Explicit, complete, not a sample: no redraw,
# no skip, no claim over the remaining 996 seeds of the denominator.
CALIBRATION_SEEDS = (0, 1, 2, 3)
RANDOM_SUITE = "scalar-random-v1"
DENOMINATOR = {"directed": 256, "random": 1000, "meta": 64}


class Blocked(Exception):
    """Named refusal with a stable reason string for calibration.json."""

    def __init__(self, reason, detail):
        super().__init__("%s: %s" % (reason, detail))
        self.reason = reason
        self.detail = detail


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_json(path):
    if not os.path.exists(path):
        raise Blocked("FILE_MISSING", path)
    try:
        with open(path) as handle:
            return json.load(handle)
    except (OSError, json.JSONDecodeError) as exc:
        raise Blocked("FILE_UNREADABLE", "%s: %s" % (path, exc))




# ---------------------------------------------------------------------------
# Phase 1: strict reference binding (fail closed, never pinned here)
# ---------------------------------------------------------------------------
def load_strict_reference(manifest_path, ref_source):
    if not os.path.exists(manifest_path):
        raise Blocked("ABI_MANIFEST_MISSING", manifest_path)
    manifest = read_json(manifest_path)
    for key in ("reg_size", "offsets", "reference_so", "reference_so_sha256",
                "nemu_commit"):
        if key not in manifest:
            raise Blocked("ABI_MANIFEST_INCOMPLETE",
                          "missing %s in %s" % (key, manifest_path))
    if manifest["nemu_commit"] != STRICT_NEMU_COMMIT:
        raise Blocked(
            "REF_COMMIT_MISMATCH",
            "manifest pins %s, the strict source key binds %s"
            % (manifest["nemu_commit"], STRICT_NEMU_COMMIT),
        )
    if ref_source != REF_SOURCE_DEFAULT:
        raise Blocked("REF_SOURCE_FORBIDDEN", "the strict artifact requires its explicit source key")
    flags = set(manifest.get("config_flags", []))
    if "CONFIG_AC_SOFT" not in flags or flags & {"CONFIG_AC_NONE", "CONFIG_AC_HOST"}:
        raise Blocked("REF_ALIGNMENT_MISMATCH", "strict scalar alignment configuration required")
    try:
        nemu.bind_reference(manifest, ref_source)
    except nemu.Blocked as failure:
        raise Blocked(failure.reason, failure.detail)
    # The library lives in the guest. Its bytes are checked by the native
    # constructor on every run, not by pretending this is a host-side path.
    return {
        "source": ref_source,
        "commit": manifest["nemu_commit"],
        "artifact_sha256": manifest["reference_so_sha256"],
        "artifact_path": manifest["reference_so"],
        "reg_size": int(manifest["reg_size"]),
        "abi_manifest": os.path.relpath(manifest_path, REPO),
        "abi_manifest_sha256": sha256_file(manifest_path),
    }


# ---------------------------------------------------------------------------
# Phase 2: full 1320 denominator verification (existing producer pattern)
# ---------------------------------------------------------------------------
def verify_corpus(finite_dir):
    """Run the producer's own check over the whole denominator, then the
    manifest/buildmanifest inventory counts this calibration depends on."""
    cmd = [sys.executable, HOST_ORACLE, "--check-golden-only", "--p0-finite",
           "--finite-dir", finite_dir]
    proc = subprocess.run(cmd, cwd=REPO, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT)
    record = {
        "command": cmd,
        "command_printable": " ".join(shlex.quote(part) for part in cmd),
        "exit": proc.returncode,
        "output_tail": (proc.stdout or b"").decode("utf-8", "replace")[-2000:],
    }
    if proc.returncode != 0:
        raise Blocked("CORPUS_CHECK_FAILED",
                      "producer check exited %d: %s"
                      % (proc.returncode, record["output_tail"]))

    manifests = {}
    for suite, expected in DENOMINATOR.items():
        manifest = read_json(os.path.join(finite_dir, suite, "manifest.json"))
        rows = manifest.get("rows")
        if not isinstance(rows, list) or len(rows) != expected:
            raise Blocked(
                "DENOMINATOR_REDUCED",
                "%s manifest has %s rows; the denominator is %d"
                % (suite, len(rows) if isinstance(rows, list) else None,
                   expected),
            )
        if manifest.get("suite") == RANDOM_SUITE and suite != "random":
            raise Blocked("SUITE_LAYOUT_UNEXPECTED", suite)
        manifests[suite] = manifest
    total = sum(len(m["rows"]) for m in manifests.values())
    if total != 1320:
        raise Blocked("DENOMINATOR_REDUCED",
                      "combined rows %d, expected 1320" % total)

    build_manifest = read_json(os.path.join(finite_dir, "build",
                                            "buildmanifest.json"))
    entries = build_manifest.get("entries")
    if not isinstance(entries, list) or build_manifest.get("instance_count") \
            != len(entries):
        raise Blocked("BUILD_MANIFEST_INCOMPLETE", finite_dir)
    by_case = {}
    for entry in entries:
        if entry["case_id"] in by_case:
            raise Blocked("BUILD_MANIFEST_DUPLICATE", entry["case_id"])
        by_case[entry["case_id"]] = entry
    if len(by_case) != 1320:
        raise Blocked("DENOMINATOR_REDUCED",
                      "buildmanifest covers %d distinct instances" % len(by_case))

    return {
        "producer_check": record,
        "rows": {suite: m["rows"] for suite, m in manifests.items()},
        "build_entries": by_case,
        "instance_count": total,
    }


def random_row_for_seed(rows, seed):
    matches = [row for row in rows if row.get("seed") == seed]
    if len(matches) != 1:
        raise Blocked("SEED_ROW_MISSING",
                      "seed %d matched %d random rows" % (seed, len(matches)))
    row = matches[0]
    if not str(row.get("case_id", "")).startswith("rnd."):
        raise Blocked("SUITE_LAYOUT_UNEXPECTED", row.get("case_id"))
    if row.get("schedule") != seed % 4:
        raise Blocked("SCHEDULE_RULE_VIOLATION",
                      "seed %d declares schedule %r" % (seed, row.get("schedule")))
    return row


# ---------------------------------------------------------------------------
# Phase 3: one seed, end to end
# ---------------------------------------------------------------------------
def verify_seed_inputs(finite_dir, row, build_entry, seed):
    """The seed's immutable inputs must match the recorded producer hashes
    before the DUT is ever launched."""
    rel = lambda p: os.path.join(finite_dir, p)
    elf_path = rel(row["elf"])
    golden_path = rel(row["golden"])
    source_path = rel(row["source"])
    inputs_path = rel(row["inputs_doc"])
    for kind, path in (("elf", elf_path), ("golden", golden_path),
                       ("source", source_path), ("inputs", inputs_path)):
        if not os.path.exists(path):
            raise Blocked("SEED_INPUT_MISSING", "%s: %s" % (kind, path))

    golden = read_json(golden_path)
    golden_sha = sha256_file(golden_path)
    if golden_sha != row["golden_sha256"]:
        raise Blocked("GOLDEN_HASH_DRIFT",
                      "seed %d golden hashes %s, manifest records %s"
                      % (seed, golden_sha, row["golden_sha256"]))
    source_sha = sha256_file(source_path)
    if source_sha != row["source_sha256"]:
        raise Blocked("SOURCE_HASH_DRIFT",
                      "seed %d source hashes %s, manifest records %s"
                      % (seed, source_sha, row["source_sha256"]))
    if golden.get("case_id") != row["case_id"] or \
            golden.get("suite") != RANDOM_SUITE or \
            golden.get("seed") != seed:
        raise Blocked("GOLDEN_IDENTITY_MISMATCH",
                      "seed %d golden identity %s/%s/%r"
                      % (seed, golden.get("case_id"), golden.get("suite"),
                         golden.get("seed")))

    elf_sha = sha256_file(elf_path)
    if build_entry["elf_sha256"] != elf_sha:
        raise Blocked("ELF_HASH_DRIFT",
                      "seed %d ELF hashes %s, buildmanifest records %s"
                      % (seed, elf_sha, build_entry["elf_sha256"]))
    if build_entry["source_sha256"] != source_sha:
        raise Blocked("SOURCE_HASH_DRIFT",
                      "seed %d buildmanifest/source disagreement" % seed)
    if os.path.relpath(golden_path, finite_dir) != build_entry["golden"]:
        raise Blocked("BUILD_MANIFEST_BINDING_MISMATCH",
                      "seed %d golden path disagrees with buildmanifest" % seed)

    return {
        "case_id": row["case_id"],
        "seed": seed,
        "generator_seeds": row.get("seeds"),
        "inputs": row["inputs"],
        "schedule": row.get("schedule"),
        "schedule_name": row.get("schedule_name"),
        "target_count": row.get("target_count"),
        "elf": os.path.relpath(elf_path, REPO),
        "elf_sha256": elf_sha,
        "source": os.path.relpath(source_path, REPO),
        "source_sha256": source_sha,
        "golden": os.path.relpath(golden_path, REPO),
        "golden_sha256": golden_sha,
        "inputs_doc": os.path.relpath(inputs_path, REPO),
        "inputs_doc_sha256": sha256_file(inputs_path),
        "golden_document": golden,
    }


def run_difftest(seed, case_id, elf_path, args, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    cmd = [sys.executable, DIFFTEST_TOOL,
           "--profile", args.profile,
           "--elf", elf_path,
           "--case-id", case_id,
           "--abi-manifest", args.abi_manifest,
           "--ref-source", args.ref_source,
           "--mode", "trace",
           "--guest", args.guest,
           "--transport", args.transport,
           "--guest-timeout", str(args.guest_timeout),
           "--max-cycles", str(args.max_cycles),
           "--max-events", str(args.max_events),
           "--out-dir", out_dir]
    if args.ssh_target:
        cmd += ["--ssh-target", args.ssh_target]
    printable = " ".join(shlex.quote(part) for part in cmd)
    started = time.time()
    try:
        proc = subprocess.run(cmd, cwd=REPO, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE,
                              timeout=args.guest_timeout + 600)
        stdout = proc.stdout.decode("utf-8", "replace")
        stderr = proc.stderr.decode("utf-8", "replace")
        exit_code = proc.returncode
    except subprocess.TimeoutExpired as exc:
        stdout = (exc.stdout or b"").decode("utf-8", "replace")
        stderr = (exc.stderr or b"").decode("utf-8", "replace")
        exit_code = None
    return {
        "case_id": case_id,
        "command_printable": printable,
        "exit": exit_code,
        "elapsed_s": round(time.time() - started, 1),
        "stdout_tail": stdout[-2000:],
        "stderr_tail": stderr[-2000:],
    }


def _window_bytes(capture, address):
    for window in capture.get("windows", []):
        if int(window["addr"], 0) == address:
            import base64
            return base64.b64decode(window["data_b64"])
    return None


def verify_seed_evidence(seed, binding, inputs, run_record, capture, protocol):
    """Independent golden re-verification.  A forwarded child PASS is never
    sufficient: every check below is computed here from the ORIGINAL golden
    and the ACTUAL capture, and any gap is a named failure."""
    failures = []

    def fail(reason, detail):
        failures.append({"reason": reason, "detail": detail})

    golden = inputs["golden_document"]

    if run_record is None:
        fail("DIFFTEST_NO_RUN_JSON",
             "the child exited without a readable run.json")
        return failures
    if run_record.get("verdict") != "PASS" or run_record.get("failures"):
        first = (run_record.get("failure_reasons") or [{}])[0]
        fail("DIFFTEST_FAIL",
             "child verdict %r failures=%r first=%s"
             % (run_record.get("verdict"), run_record.get("failures"),
                json.dumps(first, sort_keys=True)))
    if run_record.get("reference", {}).get("source") != binding["source"]:
        fail("REF_SOURCE_MISMATCH",
             "child bound %r, calibration declares %r"
             % (run_record.get("reference", {}).get("source"),
                binding["source"]))
    if run_record.get("reference", {}).get("build_sha256") \
            != binding["artifact_sha256"]:
        fail("REF_ARTIFACT_MISMATCH",
             "child artifact %r, strict manifest declares %r"
             % (run_record.get("reference", {}).get("build_sha256"),
                binding["artifact_sha256"]))
    memory = run_record.get("memory_compare") or {}
    if not memory or memory.get("first_mismatch") is not None \
            or not memory.get("strict"):
        fail("REFERENCE_RAM_UNVERIFIED", json.dumps(memory, sort_keys=True))
    tohost = run_record.get("tohost_compare") or {}
    pass_code = int(protocol["pass_code"])
    if not tohost.get("match") or tohost.get("dut") != pass_code:
        fail("PROGRAM_EXIT_NOT_PASS", json.dumps(tohost, sort_keys=True))

    # native whole-program PASS from the capture harness itself
    result = capture.get("_capture_result") or {}
    if result.get("verdict") != "PASS" or int(result.get("failures", 1)) != 0:
        fail("NATIVE_CAPTURE_NOT_PASS", json.dumps(result, sort_keys=True))
    if not (capture.get("termination") or {}).get("defined"):
        fail("NATIVE_TERMINATION_UNDEFINED",
             json.dumps(capture.get("termination"), sort_keys=True))
    if not capture.get("events"):
        fail("TRACE_EMPTY", "capture carries no events; a nonempty trace is "
                            "the minimum evidence, an empty one is nothing")

    # golden signature words vs the capture's own signature window bytes
    signature_addr = int(protocol["signature"])
    signature_words_n = int(protocol["signature_words"])
    raw = _window_bytes(capture, signature_addr)
    if raw is None or len(raw) < signature_words_n * 8:
        fail("SIGNATURE_WINDOW_UNOBSERVED",
             "no capture RAM window at %#x" % signature_addr)
    else:
        observed = ["0x%016x" % int.from_bytes(raw[i * 8:(i + 1) * 8], "little")
                    for i in range(signature_words_n)]
        if observed != list(golden["sig"]):
            fail("GOLDEN_SIGNATURE_MISMATCH",
                 "window %s vs golden %s" % (observed, golden["sig"]))
    read_words = capture.get("signature_words")
    if not isinstance(read_words, list) or \
            [str(w).lower() for w in read_words] != \
            [w.lower() for w in golden["sig"]]:
        fail("GOLDEN_SIGNATURE_MISMATCH",
             "capture signature_words %r vs golden %s"
             % (read_words, golden["sig"]))

    # golden trap-cause bins vs the captured trap stream, exact counts
    causes = {}
    for event in capture.get("events", []):
        if str(event.get("kind")) == "TRAP":
            cause = int(event["trap_cause"], 16) \
                if isinstance(event["trap_cause"], str) \
                else int(event["trap_cause"])
            causes["cause_%d" % cause] = causes.get("cause_%d" % cause, 0) + 1
    expected = {key: int(value) for key, value in golden["cause_counts"].items()}
    if causes != expected:
        fail("GOLDEN_TRAP_BIN_MISMATCH",
             "captured %s vs golden %s" % (causes, expected))

    if int(str(capture.get("tohost")), 0) != pass_code:
        fail("NATIVE_TOHOST_NOT_PASS",
             "capture tohost %r, pass code %#x"
             % (capture.get("tohost"), pass_code))
    return failures


def calibrate_seed(seed, binding, corpus, args):
    finite_dir = os.path.join(REPO, args.finite_dir) \
        if not os.path.isabs(args.finite_dir) else args.finite_dir
    record = {"seed": seed}
    try:
        row = random_row_for_seed(corpus["rows"]["random"], seed)
        build_entry = corpus["build_entries"].get(row["case_id"])
        if build_entry is None:
            raise Blocked("BUILD_MANIFEST_ENTRY_MISSING", row["case_id"])
        inputs = verify_seed_inputs(finite_dir, row, build_entry, seed)
        record["inputs"] = {key: value for key, value in inputs.items()
                            if key != "golden_document"}
        case_id = "%s.seed_%04d" % (args.case_prefix, seed)
        out_dir = os.path.join(args.out, "seed_%04d" % seed)
        child = run_difftest(seed, case_id,
                             os.path.join(REPO, inputs["elf"]),
                             args, out_dir)
        record["difftest"] = child
        if child["exit"] != 0:
            record["verdict"] = "FAIL"
            record["first_failure"] = {
                "reason": "DIFFTEST_EXIT_NONZERO",
                "detail": "exit=%s stderr_tail=%r"
                          % (child["exit"], child["stderr_tail"][-400:]),
            }
            return record
        run_record = read_json(os.path.join(out_dir, "run.json"))
        capture = read_json(os.path.join(out_dir, "capture.json"))
        result_path = os.path.join(out_dir, "result.json")
        capture["_capture_result"] = \
            read_json(result_path) if os.path.exists(result_path) else {}
        profile_config = read_json(os.path.join(REPO, "config", "profiles",
                                                "%s.json" % args.profile))
        protocol = profile_config["test_protocol"]
        failures = verify_seed_evidence(seed, binding, inputs, run_record,
                                        capture, protocol)
        record["checks"] = {
            "difftest_verdict": run_record.get("verdict"),
            "native_capture_pass":
                (capture.get("_capture_result") or {}).get("verdict"),
            "golden_signature_vs_window": "GOLDEN_SIGNATURE_MISMATCH" not in
                {f["reason"] for f in failures},
            "golden_trap_bins_vs_events": "GOLDEN_TRAP_BIN_MISMATCH" not in
                {f["reason"] for f in failures},
            "memory_compare": run_record.get("memory_compare"),
            "tohost_compare": run_record.get("tohost_compare"),
            "event_count": capture.get("event_count"),
            "events_compared": (run_record.get("reference_run") or {}).get("events_compared"),
        }
        if failures:
            record["verdict"] = "FAIL"
            record["failures"] = failures
            record["first_failure"] = failures[0]
        else:
            record["verdict"] = "PASS"
        return record
    except Blocked as exc:
        record["verdict"] = "FAIL"
        record["first_failure"] = {"reason": exc.reason, "detail": exc.detail}
        return record


# ---------------------------------------------------------------------------
# Driver
# ---------------------------------------------------------------------------
def run(args):
    binding = load_strict_reference(args.abi_manifest, args.ref_source)
    finite_dir = args.finite_dir if os.path.isabs(args.finite_dir) \
        else os.path.join(REPO, args.finite_dir)
    corpus = verify_corpus(finite_dir)

    os.makedirs(args.out, exist_ok=True)
    seeds = list(CALIBRATION_SEEDS)
    workers = max(1, min(args.concurrency, len(seeds)))
    records = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        futures = [pool.submit(calibrate_seed, seed, binding, corpus, args)
                   for seed in seeds]
        for future in futures:
            records.append(future.result())
    records.sort(key=lambda record: record["seed"])

    overall = "PASS" if all(r["verdict"] == "PASS" for r in records) else "FAIL"
    first_failure = next((r["first_failure"] for r in records
                          if r.get("first_failure")), None)
    summary = {
        "schema_version": 1,
        "tool": "tools/run_finite_reference_calibration.py",
        "scope": ("generator calibration on the frozen scalar-random-v1 "
                  "seeds %s only; the full 1000-seed Core positives remain "
                  "a separate denominator, unclaimed here"
                  % list(CALIBRATION_SEEDS)),
        "seeds": list(CALIBRATION_SEEDS),
        "redraw": "forbidden",
        "corpus": {
            "finite_dir": os.path.relpath(finite_dir, REPO),
            "instance_count": corpus["instance_count"],
            "denominator": DENOMINATOR,
            "producer_check": corpus["producer_check"],
        },
        "reference": binding,
        "profile": args.profile,
        "mode": "trace",
        "concurrency": workers,
        "seed_records": records,
        "verdict": overall,
        "failures": sum(1 for r in records if r["verdict"] == "FAIL"),
        "first_failure": first_failure,
    }
    out_path = os.path.join(args.out, "calibration.json")
    with open(out_path, "w") as handle:
        json.dump(summary, handle, indent=2, sort_keys=True)
        handle.write("\n")
    for record in records:
        print("RESULT %s seed_%04d%s"
              % (record["verdict"], record["seed"],
                 "" if record["verdict"] == "PASS"
                 else " first_failure=%s"
                      % record["first_failure"]["reason"]))
    print("calibration.json: %s" % out_path)
    return 0 if overall == "PASS" else 1


def main():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--abi-manifest", required=True,
                        help="strict NEMU ABI manifest (required); its "
                             "artifact hash is recorded, never pinned here")
    parser.add_argument("--out", default=OUT_DEFAULT,
                        help="output directory (default "
                             "results/reference/p0_finite_calibration)")
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--finite-dir", default=FINITE_DIR_DEFAULT,
                        help="generated p0 finite corpus directory")
    parser.add_argument("--ref-source", default=REF_SOURCE_DEFAULT,
                        help="declared reference source key for the strict "
                             "artifact (nemu_v004 is refused)")
    parser.add_argument("--case-prefix", default="nemu.finite_calib",
                        help="isolated DUT case-id prefix; each seed gets "
                             "<prefix>.seed_NNNN")
    parser.add_argument("--concurrency", type=int, default=1,
                        help="bounded number of simultaneous calibration "
                             "processes (default 1, hard cap 4)")
    parser.add_argument("--guest", default="mosaic-x86")
    parser.add_argument("--transport", choices=("ssh", "limactl"),
                        default="limactl")
    parser.add_argument("--ssh-target", default=None)
    parser.add_argument("--guest-timeout", type=int, default=1800)
    parser.add_argument("--max-cycles", type=lambda v: int(v, 0),
                        default=2000000)
    parser.add_argument("--max-events", type=int, default=262144)
    args = parser.parse_args()
    if args.concurrency < 1 or args.concurrency > len(CALIBRATION_SEEDS):
        parser.error("--concurrency must be 1..%d" % len(CALIBRATION_SEEDS))
    try:
        return run(args)
    except Blocked as exc:
        print("BLOCKED %s: %s" % (exc.reason, exc.detail), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
