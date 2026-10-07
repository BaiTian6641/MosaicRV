#!/usr/bin/env python3
"""Sweep the core topology acceptance across configured cluster counts 1..4.

    python3 tools/run_cluster_topology.py
    python3 tools/run_cluster_topology.py --counts 1,2 --threads 2
    python3 tools/run_cluster_topology.py --control none
    python3 tools/run_cluster_topology.py --dry-run

CASE=core.configured_topology (registered by Main in tests/unit/registry.json)
is built and run ONCE per configured cluster count, exactly as
tools/run_unit.py would, but in an isolated profile sandbox per count: the
count is a property of the elaborated geometry, so each count needs its own
generated configuration, its own build directory and its own binary. The
source tree's config/, build/ and results/ are never touched: every sandbox is
a fresh copy under build/cluster_topology/, counts run sequentially (never
overlapping writes or builds to shared case paths), and all observation
records land under build/cluster_topology/observations.

Per count the runner:

  1. copies the repository (minus .git, build, results) into
     build/cluster_topology/sandbox_c<count>;
  2. patches BOTH topology inputs the way tools/check_profile.py's
     TopologySweep does -- config/profiles/<p>.json "clusters" and
     config/geometry/<p>.json "fabric"."clusters" -- and nothing else;
  3. regenerates the profile with tools/gen_manifest.py (which refuses an
     illegal configuration, so the 1..4 contract is re-proven per count);
  4. builds and runs the case through tools/run_unit.py, forwarding the
     supported build/model thread settings (--jobs, --build-jobs, --threads)
     and recording the real configuration, the build-time identity
     (build_identity.json: design inputs, generated RTL, per-source hashes,
     exact build command, binary digest), the exact commands, the binary's
     sha256 recomputed from the file, and the run's exit code and result;
  5. unless --control none, at the first requested count >= 2 re-runs that
     count's recorded binary directly with --control-fixed-is-dynamic: the
     fixed configuration is then run through the dynamic path, the
     measurable-difference demand must fail, and the acceptance's real,
     consumer-visible failure injection is thereby proven live. The control's
     command, exit code and evidence are recorded like any other run; a
     control that does NOT fail fails the sweep. At clusters=1 the control is
     not applicable (no difference demand exists there) and the record says
     so.

Exit status is 0 only when every requested count's run_unit exits 0 with a
RESULT PASS line naming this case and the requested cluster count, and the
control (when run) demonstrably failed the acceptance. Every observation is
written even on failure: a failed count is evidence about a specific
configuration, not a reason to write nothing.

--dry-run performs steps 1-2, checks the registry entry exists, prints the
exact commands steps 3-5 would run, and stops (no generation, no build, no
run); the sandbox is left in place for inspection.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import time

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CASE_ID = "core.configured_topology"
SANDBOX_IGNORE = shutil.ignore_patterns(
    ".git", "results", ".cache", "__pycache__", "*.pyc",
    "integration", "compile_commands.json", "docs", "*.md")
# The phrase the case's measurable-difference check must print, and must then
# fail under --control-fixed-is-dynamic.
CONTROL_PHRASE = "changed something measurable"


def sandbox_ignore(directory: str, names: list[str]) -> set[str]:
    ignored = set(SANDBOX_IGNORE(directory, names))
    if os.path.abspath(directory) == REPO_ROOT:
        ignored.add("build")
    # Nested tests/programs/build contains the frozen ELF inputs, not simulator
    # build state. Preserve them rather than regenerate corpus/golden artifacts.
    return ignored


def read_json(path: str) -> dict:
    with open(path) as handle:
        return json.load(handle)


def write_json(path: str, document: object) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        json.dump(document, handle, indent=2)
        handle.write("\n")


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def sh(cmd, cwd, timeout=None):
    return subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=timeout)


def log_tail(result, limit: int = 8000) -> str:
    text = result.stdout.decode("utf-8", "replace")
    return text[-limit:] if len(text) > limit else text


def patch_sandbox(sandbox: str, profile: str, count: int) -> dict:
    """Patch both topology inputs, TopologySweep-style. Returns the record."""
    profile_rel = os.path.join("config", "profiles", "%s.json" % profile)
    profile_doc = read_json(os.path.join(sandbox, profile_rel))
    geometry_rel = os.path.join("config", profile_doc["geometry_file"])
    geometry_doc = read_json(os.path.join(sandbox, geometry_rel))
    before = {
        "profile_clusters": profile_doc.get("clusters"),
        "geometry_fabric_clusters": geometry_doc.get("fabric", {}).get("clusters"),
    }
    profile_doc["clusters"] = count
    geometry_doc.setdefault("fabric", {})["clusters"] = count
    with open(os.path.join(sandbox, profile_rel), "w") as handle:
        json.dump(profile_doc, handle, indent=2)
        handle.write("\n")
    with open(os.path.join(sandbox, geometry_rel), "w") as handle:
        json.dump(geometry_doc, handle, indent=2)
        handle.write("\n")
    return {
        "profile_file": profile_rel,
        "geometry_file": geometry_rel,
        "before": before,
        "after": {"profile_clusters": count, "geometry_fabric_clusters": count},
        "profile_sha256": sha256_file(os.path.join(sandbox, profile_rel)),
        "geometry_sha256": sha256_file(os.path.join(sandbox, geometry_rel)),
    }


def observed_clusters(result_document: dict) -> int:
    """The cluster count the binary itself reported in its RESULT detail."""
    detail = str(result_document.get("detail", ""))
    marker = "clusters="
    at = detail.find(marker)
    if at < 0:
        return -1
    digits = ""
    for char in detail[at + len(marker):]:
        if char.isdigit():
            digits += char
        else:
            break
    return int(digits) if digits else -1


def result_paths(sandbox: str, profile: str) -> dict:
    """Where run_unit wrote this case's evidence inside the sandbox (the same
    per-profile convention run_unit itself uses)."""
    unit = os.path.join(sandbox, "results", "unit", CASE_ID)
    result = os.path.join(unit, "result.json") if profile == "p0" \
        else os.path.join(unit, profile, "result.json")
    run_log = os.path.join(unit, "run.log") if profile == "p0" \
        else os.path.join(unit, profile, "run.log")
    return {"result": result, "run_log": run_log}


def control_record(args, sandbox: str, binary: str, count: int, seed: int,
                   max_cycles: int, observation_dir: str) -> dict:
    """Run the recorded binary through the dynamic path while it is the fixed
    configuration (--control-fixed-is-dynamic). At clusters >= 2 the
    measurable-difference demand must FAIL: that is the acceptance's real,
    consumer-visible failure injection, exercised against the same binary the
    acceptance just passed with, not a fabricated catch. At clusters=1 there
    is no difference demand and the control is recorded as not applicable."""
    if count < 2:
        return {"applicable": False,
                "reason": "clusters=1 makes no measurable-difference demand; "
                          "--control-fixed-is-dynamic cannot trip anything real there"}
    if not os.path.isfile(binary):
        return {"applicable": True, "caught": False,
                "failure": "no binary to run the control against"}

    out_dir = os.path.join(observation_dir, "control")
    cmd = [binary, "--case", CASE_ID, "--out", out_dir,
           "--seed", str(seed), "--max-cycles", str(max_cycles),
           "--control-fixed-is-dynamic"]
    try:
        result = sh(cmd, sandbox, timeout=args.timeout)
    except subprocess.TimeoutExpired as exc:
        return {"applicable": True, "caught": False,
                "command": cmd, "failure": "control run timed out",
                "log_tail": (exc.output or b"").decode("utf-8", "replace")[-4000:]}
    log = result.stdout.decode("utf-8", "replace")
    record = {
        "applicable": True,
        "command": cmd,
        "cwd": os.path.relpath(sandbox, REPO_ROOT),
        "note": "direct rerun of the recorded build-identity binary; the exact "
                "command and exit are recorded here rather than in run_unit's "
                "provenance",
        "exit": result.returncode,
        "log_tail": log[-4000:],
    }
    first_failed = next((line for line in log.splitlines()
                         if line.startswith("CHECK FAILED:")), "")
    record["first_failed_check"] = first_failed
    caught = result.returncode == 1 and CONTROL_PHRASE in first_failed
    control_result = os.path.join(out_dir, "result.json")
    if os.path.isfile(control_result):
        document = read_json(control_result)
        record["result"] = {key: document.get(key)
                            for key in ("verdict", "failures", "checks")}
        failed = document.get("failed_checks") or []
        record["failed_check"] = next(
            (text for text in failed if CONTROL_PHRASE in text), None)
        caught = caught and record["failed_check"] is not None
    record["caught"] = caught
    if not caught:
        record["failure"] = ("the control did not produce the expected "
                             "consumer-visible failure (exit %d, phrase %r)"
                             % (result.returncode, CONTROL_PHRASE))
    print("control clusters=%d exit=%s caught=%s"
          % (count, record.get("exit"), caught), flush=True)
    return record


def run_count(args, count: int, entry: dict, run_control: bool) -> dict:
    sandbox = os.path.join(args.sandbox_root, "sandbox_c%d" % count)
    observation_dir = os.path.join(args.out, "count%d" % count)
    os.makedirs(observation_dir, exist_ok=True)
    seed = entry.get("seed", 1)
    max_cycles = entry.get("max_cycles", 100000)

    observation = {
        "schema_version": 1,
        "tool": "tools/run_cluster_topology.py",
        "case": CASE_ID,
        "profile": args.profile,
        "clusters": count,
        "parallel": {"jobs": args.jobs, "build_jobs": args.build_jobs,
                     "threads": args.threads},
        "sandbox": os.path.relpath(sandbox, REPO_ROOT),
    }
    print("=" * 72)
    print("clusters=%d sandbox=%s" % (count, os.path.relpath(sandbox, REPO_ROOT)),
          flush=True)

    # -- the isolated profile sandbox -----------------------------------------
    if os.path.isdir(sandbox):
        shutil.rmtree(sandbox)
    os.makedirs(os.path.dirname(sandbox), exist_ok=True)
    shutil.copytree(REPO_ROOT, sandbox, ignore=sandbox_ignore, symlinks=True)
    observation["configuration"] = patch_sandbox(sandbox, args.profile, count)
    # The patched inputs are part of the evidence.
    for rel in (observation["configuration"]["profile_file"],
                observation["configuration"]["geometry_file"]):
        shutil.copy2(os.path.join(sandbox, rel),
                     os.path.join(observation_dir, os.path.basename(rel)))

    gen_cmd = [sys.executable, "tools/gen_manifest.py", "--profile", args.profile]
    unit_cmd = [sys.executable, "tools/run_unit.py", "--profile", args.profile,
                "--case", CASE_ID,
                "--jobs", str(args.jobs), "--build-jobs", str(args.build_jobs),
                "--threads", str(args.threads)]
    observation["commands"] = {
        "gen_manifest": gen_cmd,
        "run_unit": unit_cmd,
        "control": "see the control record; the binary is rerun directly in the "
                   "sandbox with --control-fixed-is-dynamic",
        "note": "cwd for every command is the sandbox above",
    }
    if args.dry_run:
        observation["dry_run"] = True
        observation["verdict"] = "DRY-RUN"
        print("dry run: would execute, cwd=%s" % sandbox)
        print("  $ %s" % " ".join(gen_cmd))
        print("  $ %s" % " ".join(unit_cmd))
        if run_control:
            print("  $ [first count >= 2] %s --control-fixed-is-dynamic "
                  "(after the run above)" % binary_rel(CASE_ID, args.profile))
        write_json(os.path.join(observation_dir, "observation.json"), observation)
        print("dry run: sandbox left in place; no generation, build or run")
        return observation

    # -- regenerate the profile (refuses an illegal configuration) ------------
    try:
        generation = sh(gen_cmd, sandbox, timeout=args.timeout)
    except subprocess.TimeoutExpired as exc:
        observation["verdict"] = "FAIL"
        observation["failure"] = "gen_manifest timed out after %ds" % args.timeout
        observation["gen_manifest"] = {
            "exit": None,
            "log_tail": (exc.output or b"").decode("utf-8", "replace")[-4000:]}
        write_json(os.path.join(observation_dir, "observation.json"), observation)
        print("FAIL gen_manifest timed out for clusters=%d" % count)
        return observation
    observation["gen_manifest"] = {"exit": generation.returncode,
                                   "log_tail": log_tail(generation)}
    if generation.returncode != 0:
        observation["verdict"] = "FAIL"
        observation["failure"] = "gen_manifest refused clusters=%d" % count
        write_json(os.path.join(observation_dir, "observation.json"), observation)
        print("FAIL gen_manifest for clusters=%d (config gate)" % count)
        return observation

    # -- build and run the case through the common runner ----------------------
    try:
        unit = sh(unit_cmd, sandbox, timeout=args.timeout)
    except subprocess.TimeoutExpired as exc:
        observation["verdict"] = "FAIL"
        observation["failure"] = "run_unit timed out after %ds" % args.timeout
        observation["run_unit"] = {"exit": None,
                                   "log_tail": (exc.output or b"").decode(
                                       "utf-8", "replace")[-4000:]}
        write_json(os.path.join(observation_dir, "observation.json"), observation)
        print("FAIL run_unit timed out for clusters=%d" % count)
        return observation
    observation["run_unit"] = {"exit": unit.returncode, "log_tail": log_tail(unit)}

    build_dir = os.path.join(sandbox, "build", args.profile, "unit", CASE_ID)
    binary = os.path.join(build_dir, CASE_ID)
    identity_path = os.path.join(build_dir, "build_identity.json")
    paths = result_paths(sandbox, args.profile)

    observation["identity"] = read_json(identity_path) \
        if os.path.isfile(identity_path) else None
    if observation["identity"] is None:
        observation["failure"] = "no build_identity.json was recorded for the binary"
    observation["binary"] = None
    if os.path.isfile(binary):
        observation["binary"] = {
            "path": os.path.relpath(binary, REPO_ROOT),
            "sha256": sha256_file(binary),
        }

    result_document = None
    if os.path.isfile(paths["result"]):
        result_document = read_json(paths["result"])
        observation["result"] = result_document
        shutil.copy2(paths["result"], os.path.join(observation_dir, "result.json"))
    if os.path.isfile(paths["run_log"]):
        shutil.copy2(paths["run_log"], os.path.join(observation_dir, "run.log"))
        observation["run_log_sha256"] = sha256_file(paths["run_log"])

    ok = unit.returncode == 0
    if result_document is not None:
        verdict = result_document.get("verdict")
        seen = observed_clusters(result_document)
        observation["observed_clusters"] = seen
        ok = ok and verdict == "PASS" and result_document.get("case") == CASE_ID
        if seen != count:
            ok = False
            observation["failure"] = (
                "the binary elaborated clusters=%d, requested %d (stale build or "
                "patch lost?)" % (seen, count))
        print("run_unit clusters=%d exit=%d verdict=%s checks=%s failures=%s"
              % (count, unit.returncode, verdict, result_document.get("checks"),
                 result_document.get("failures")))
    else:
        ok = False
        observation["failure"] = observation.get(
            "failure", "run_unit wrote no result.json")
        print("FAIL clusters=%d run_unit exit=%d wrote no result.json"
              % (count, unit.returncode))

    # -- the real failure injection -------------------------------------------
    if run_control:
        observation["control"] = control_record(args, sandbox, binary, count,
                                                seed, max_cycles, observation_dir)
        control = observation["control"]
        if control.get("applicable") and not control.get("caught", False):
            ok = False
            observation["failure"] = observation.get(
                "failure", "the fixed-is-dynamic control did not fail the acceptance")
    else:
        observation["control"] = {
            "applicable": False,
            "reason": "the control runs once, at the first requested count >= 2",
        }

    observation["verdict"] = "PASS" if ok else "FAIL"
    write_json(os.path.join(observation_dir, "observation.json"), observation)
    if not args.keep_sandboxes:
        shutil.rmtree(sandbox, ignore_errors=True)
        observation["sandbox_removed"] = True
        write_json(os.path.join(observation_dir, "observation.json"), observation)
    print("clusters=%d %s" % (count, observation["verdict"]), flush=True)
    return observation


def binary_rel(case_id: str, profile: str) -> str:
    return os.path.join("build", profile, "unit", case_id, case_id)


def source_identity() -> dict:
    """The source tree identity the sandboxes were copied from."""
    identity = {"repo_root": REPO_ROOT}
    try:
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        identity["git_head"] = head.stdout.decode().strip() \
            if head.returncode == 0 else None
    except OSError:
        identity["git_head"] = None
    identity["python"] = sys.version.split()[0]
    identity["host"] = platform.platform()
    verilator = subprocess.run(["verilator", "--version"], stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT)
    identity["verilator"] = verilator.stdout.decode().strip() \
        if verilator.returncode == 0 else None
    return identity


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Sweep CASE=%s across cluster counts 1..4 in isolated "
                    "profile sandboxes." % CASE_ID)
    # The same adaptive defaults run_unit itself derives (caseworkers 2,
    # buildjobs 8, modelthreads 1), so a smaller host cannot ask run_unit for a
    # fanout its own bound would refuse.
    host_cpus = os.cpu_count() or 1
    default_jobs = min(2, host_cpus)
    default_build_jobs = min(8, max(1, host_cpus // default_jobs))
    parser.add_argument("--profile", default="p0")
    parser.add_argument("--counts", default="1,2,3,4",
                        help="comma-separated cluster counts, each 1..4")
    parser.add_argument("--jobs", type=int, default=default_jobs,
                        help="concurrent isolated case processes inside run_unit")
    parser.add_argument("--build-jobs", type=int, default=default_build_jobs,
                        help="C++ compile jobs per case inside run_unit")
    parser.add_argument("--threads", type=int, default=1,
                        help="Verilator evaluation threads per model (2 is the "
                             "proven opt-in)")
    parser.add_argument("--out", default=os.path.join(REPO_ROOT, "build",
                                                      "cluster_topology",
                                                      "observations"))
    parser.add_argument("--sandbox-root", default=os.path.join(REPO_ROOT, "build",
                                                              "cluster_topology"))
    parser.add_argument("--control", choices=["auto", "none"], default="auto",
                        help="auto: inject the fixed-is-dynamic control at the "
                             "first requested count >= 2")
    parser.add_argument("--timeout", type=int, default=7200,
                        help="per-subprocess timeout in seconds")
    parser.add_argument("--keep-sandboxes", action="store_true",
                        help="keep each count's sandbox after its observation")
    parser.add_argument("--dry-run", action="store_true",
                        help="copy + patch + print the commands; no generation, "
                             "build or run")
    args = parser.parse_args()

    try:
        counts = [int(part) for part in args.counts.split(",")]
    except ValueError:
        parser.error("--counts wants comma-separated integers")
    if not counts or any(count < 1 or count > 4 for count in counts):
        parser.error("every cluster count must be inside the implemented 1..4 range")
    if len(set(counts)) != len(counts):
        parser.error("duplicate counts would share sandbox paths")
    if min(args.jobs, args.threads, args.build_jobs, args.timeout) < 1:
        parser.error("jobs, threads, build-jobs and timeout must be positive")
    cpus = os.cpu_count() or 1
    if args.jobs * max(args.threads, args.build_jobs) > cpus:
        parser.error("jobs * max(threads, build-jobs) exceeds %d host CPUs" % cpus)

    registry_path = os.path.join(REPO_ROOT, "tests", "unit", "registry.json")
    entry = read_json(registry_path).get("cases", {}).get(CASE_ID)
    if entry is None:
        print("FAIL %s is not registered in tests/unit/registry.json yet; Main "
              "registers the case, the runner only sweeps it" % CASE_ID)
        return 2

    control_count = next((count for count in counts if count >= 2), None)
    observation_root = os.path.abspath(args.out)
    os.makedirs(observation_root, exist_ok=True)
    summary = {
        "schema_version": 1,
        "tool": "tools/run_cluster_topology.py",
        "case": CASE_ID,
        "profile": args.profile,
        "counts": counts,
        "parallel": {"jobs": args.jobs, "build_jobs": args.build_jobs,
                     "threads": args.threads},
        "control": ("at clusters=%d" % control_count
                    if args.control == "auto" and control_count is not None
                    else ("disabled" if args.control == "none"
                          else "not run (no requested count >= 2)")),
        "source_identity": source_identity(),
        "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "counts_results": [],
    }
    ok = True
    for count in counts:
        observation = run_count(args, count, entry,
                                run_control=(args.control == "auto"
                                             and count == control_count))
        if observation.get("verdict") not in ("PASS", "DRY-RUN"):
            ok = False
        summary["counts_results"].append({
            "clusters": count,
            "verdict": observation.get("verdict"),
            "observed_clusters": observation.get("observed_clusters"),
            "failure": observation.get("failure"),
            "control": observation.get("control"),
            "observation": os.path.join("count%d" % count, "observation.json"),
        })
    summary["verdict"] = "DRY-RUN" if args.dry_run and ok else ("PASS" if ok else "FAIL")
    summary["finished"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    write_json(os.path.join(observation_root, "summary.json"), summary)
    print("%s %s across clusters %s (records: %s)"
          % (summary["verdict"], CASE_ID, counts,
             os.path.relpath(observation_root, REPO_ROOT)))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
