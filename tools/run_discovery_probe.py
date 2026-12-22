#!/usr/bin/env python3
"""Run the software discovery probe (CASE=core.discovery) and reconcile what
the hardware observed against what the same-build manifest advertises.

    python3 tools/run_discovery_probe.py                     # build, run, report
    python3 tools/run_discovery_probe.py --profile p3
    python3 tools/run_discovery_probe.py --parse-only        # re-evaluate the
                                                             # recorded run
    python3 tools/run_discovery_probe.py --negative          # sandboxed report
                                                             # tamper controls
    python3 tools/run_discovery_probe.py --emit-ledger-bindings
    python3 tools/run_discovery_probe.py --emit-registry-entry

Roles. The probe testbench (sim/unit/tb_core_discovery.cpp) runs a finite,
table-driven set of firmware probes and prints affirmative software facts
(`MISA I=1`, `CSR satp rw=1 bare=1 mode8=1`, `MEM zicclsm sd=1`, ...). This
driver:

  1. builds and runs the probe through the SHARED runner machinery
     (tools/run_unit.py build_case/execute_case), so the recorded result at
     results/unit/core.discovery/<profile>/ carries the same build provenance
     (design_build_id, source hashes, binary digest) every other case gets --
     exactly what the acceptance gate's check_observed_probe leg requires;
  2. parses the probe lines and checks each clause's (probe, contains) pairs
     from config/discovery/probes.json: a clause is discovery-covered only
     when every pair it names is affirmative in the evidence;
  3. reconciles ADVERTISEMENT with OBSERVATION in both directions -- a
     capability the manifest advertises without an affirmative probe is
     `advertised_unobserved`; an affirmative probe for a capability the
     manifest does not advertise is `unadvertised_observed` -- and binds the
     report to the same design identity (a drifted design_build_id or binary
     digest is `stale_design_token`; evidence recorded at any other profile
     is `wrong_probe_profile`);
  4. separates the CAPABILITY INVENTORY (every observed fact, present or
     absent) from the STRICT FULL-TARGET RELEASE VERDICT: the RVA23S64 target
     stays UNACCEPTED while any mandatory clause lacks an affirmative probe,
     any advertisement disagrees, or any provenance leg fails. Nothing here
     passes automatically for unimplemented or unsupported capability, and
     nothing here claims an independent oracle (config/discovery/probes.json
     marks every probe independent=false).

`--negative` copies the evidence into a sandbox and requires four tampering
mutations to be rejected BY NAME (a flipped MISA fact behind an advertised
token, an affirmative probe deleted from the evidence, a stale design token,
and a record moved to the wrong profile). These are this lane's biting
controls; the gate-side equivalents are proposed in the lane report.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import sys
import tempfile
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import build_identity  # noqa: E402

REPO_ROOT = build_identity.REPO_ROOT if hasattr(build_identity, "REPO_ROOT") else \
    os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

PROBE_CONFIG = os.path.join("config", "discovery", "probes.json")
CASE = "core.discovery"
DEFAULT_PROFILE = "p3"
REPORT_DIR = os.path.join("results", "discovery_probe")

# The canonical denominator this lane probes for. Owned by
# tools/check_rva23_acceptance.py; reproduced here only to NAME what a missing
# clause means for the claim.
MANDATORY_CLAUSES = ["M%02d" % i for i in range(1, 61)]


def load_json(path: str) -> Any:
    with open(path, "r", encoding="utf-8") as handle:
        return json.load(handle)


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# ---------------------------------------------------------------------------
# Running the probe through the shared runner
# ---------------------------------------------------------------------------

def run_probe(profile: str, seed: Optional[int]) -> Tuple[bool, str]:
    """Build and run CASE=core.discovery via tools/run_unit.py, so the record
    carries the shared provenance stamping. Returns (ok, detail)."""
    import run_unit  # noqa: E402  (tools/ is on sys.path)

    registry = run_unit.load_registry()
    if CASE not in registry["cases"]:
        return False, (
            "case %s is not registered in tests/unit/registry.json; the parent "
            "lane owns the registry -- the exact entry is emitted by "
            "`--emit-registry-entry`" % CASE)
    entry = registry["cases"][CASE]
    profiles = entry.get("profiles")
    if profiles and profile not in profiles:
        return False, ("case %s is registered for %s only, not %s"
                       % (CASE, "/".join(profiles), profile))
    try:
        _log, identity = run_unit.build_case(profile, CASE, entry)
    except RuntimeError as exc:
        return False, "build failed: %s" % exc
    out_root = os.path.join(REPO_ROOT, "results", "unit")
    if not run_unit.execute_case(profile, CASE, entry, out_root, seed, identity):
        return False, "run failed; see results/unit/%s/%s/run.log" % (CASE, profile)
    return True, ""


def record_paths(profile: str) -> Tuple[str, str]:
    if profile == "p0":
        base = os.path.join(REPO_ROOT, "results", "unit", CASE)
    else:
        base = os.path.join(REPO_ROOT, "results", "unit", CASE, profile)
    return os.path.join(base, "result.json"), os.path.join(base, "run.log")


# ---------------------------------------------------------------------------
# Evidence parsing
# ---------------------------------------------------------------------------

def probe_ids_in_config(config: Dict[str, Any]) -> List[Dict[str, Any]]:
    """Expand the config's probe entries (exact ids and id_pattern stars)."""
    return config["probes"]


def matching_entries(config: Dict[str, Any], probe_id: str) -> List[Dict[str, Any]]:
    hits = []
    for entry in config["probes"]:
        if "id" in entry and entry["id"] == probe_id:
            hits.append(entry)
        elif "id_pattern" in entry:
            pattern = entry["id_pattern"]
            if pattern.endswith("*") and probe_id.startswith(pattern[:-1]):
                hits.append(entry)
            elif pattern == probe_id:
                hits.append(entry)
    return hits


def parse_evidence(run_log: str, result_json: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """Extract the probe lines, the composed fact lines and the RESULT line."""
    probe_lines: Dict[str, str] = {}
    facts: List[str] = []
    verdict = None
    for line in run_log.splitlines():
        if line.startswith("PROBE "):
            parts = line.split(None, 3)
            if len(parts) >= 3:
                probe_lines[parts[1]] = line
        elif line.startswith(("MISA ", "INSN ", "CSR ", "MMU ", "MEM ", "FP ",
                              "VEC ", "PRIV ", "FACT ", "SUMMARY ")):
            facts.append(line)
        elif line.startswith("RESULT "):
            parts = line.split(None, 3)
            if len(parts) > 1:
                verdict = parts[1]
    if result_json:
        for key in ("detail", "expect", "first_mismatch"):
            text = str(result_json.get(key) or "")
            if text:
                facts.append(text)
    return {
        "probe_lines": probe_lines,
        "facts": facts,
        "haystack": "\n".join([run_log] + facts),
        "verdict": verdict,
    }


def probe_status(line: str) -> str:
    for part in line.split():
        if part.startswith("status="):
            return part.split("=", 1)[1]
    return "unknown"


# ---------------------------------------------------------------------------
# Evaluation: the pure layer the negative controls also exercise
# ---------------------------------------------------------------------------

def evaluate(config: Dict[str, Any], manifest: Dict[str, Any],
             evidence: Optional[Dict[str, Any]], provenance: Optional[Dict[str, Any]],
             profile: str, design_id: Optional[str],
             binary_path: Optional[str]) -> Dict[str, Any]:
    """Reconcile observation with advertisement. Never raises: every problem
    becomes a named defect, and the strict verdict stays unaccepted.

    A probe's OBSERVATION is affirmative when its composed fact substring is
    present in the recorded evidence. This is what makes trap probes
    (Svade's store fault, the gated U-mode counter read) work: their
    affirmative fact IS the recorded trap, which the testbench prints only
    when the trap carried the expected cause and tval."""
    defects: List[str] = []
    inventory: List[Dict[str, Any]] = []
    clause_pairs: Dict[str, List[Dict[str, Any]]] = {}
    token_requirements: Dict[str, List[Dict[str, Any]]] = {}
    token_probe_presence: Dict[str, List[str]] = {}
    covered_probe_ids = set()

    haystack = evidence["haystack"] if evidence else ""
    probe_lines = evidence["probe_lines"] if evidence else {}

    def expand_ids(entry: Dict[str, Any]) -> List[str]:
        if "id" in entry:
            return [entry["id"]]
        pattern = entry["id_pattern"]
        star = pattern.endswith("*")
        prefix = pattern[:-1] if star else pattern
        if probe_lines:
            return [pid for pid in probe_lines
                    if pid == prefix or (star and pid.startswith(prefix))]
        return [pattern]

    for entry in config["probes"]:
        ids = expand_ids(entry)
        for pid in ids:
            covered_probe_ids.add(pid)
            line = probe_lines.get(pid)
            status = probe_status(line) if line else "absent"
            inventory.append({
                "probe": pid,
                "observed": status,
                "affirmative": status == "ok",
                "clauses": sorted(
                    set(list(entry.get("clauses", {}).keys()) +
                        list(entry.get("contains_extra", {}).keys()))),
                "advertisements": entry.get("advertisements", []),
            })
            for clause, substring in entry.get("clauses", {}).items():
                clause_pairs.setdefault(clause, []).append(
                    {"probe": pid, "contains": substring})
            for clause, substrings in entry.get("contains_extra", {}).items():
                for substring in substrings:
                    clause_pairs.setdefault(clause, []).append(
                        {"probe": pid, "contains": substring})
            for token in entry.get("advertisements", []):
                token_probe_presence.setdefault(token, []).append(pid)
                for substring in list(entry.get("clauses", {}).values()) + \
                        [s for ss in entry.get("contains_extra", {}).values()
                         for s in ss]:
                    token_requirements.setdefault(token, []).append(
                        {"probe": pid, "contains": substring})

    # Probe ids the binary printed but the config does not describe: the
    # config would silently under-describe the run.
    for pid in sorted(set(probe_lines) - covered_probe_ids):
        defects.append("config_missing_probe:%s" % pid)

    # Clause coverage: every named (probe, contains) pair must appear in the
    # recorded evidence. A pair missing from the evidence is a clause the
    # same-build target does not currently have.
    clauses: Dict[str, Dict[str, Any]] = {}
    for clause in MANDATORY_CLAUSES:
        pairs = clause_pairs.get(clause, [])
        missing = ["%s(no-evidence %r)" % (p["probe"], p["contains"])
                   for p in pairs if p["contains"] not in haystack]
        clauses[clause] = {
            "covered": bool(pairs) and not missing,
            "pairs": pairs,
            "missing": missing,
        }
    for clause in sorted(set(clause_pairs) - set(MANDATORY_CLAUSES)):
        pairs = clause_pairs[clause]
        missing = ["%s(no-evidence %r)" % (p["probe"], p["contains"])
                   for p in pairs if p["contains"] not in haystack]
        clauses[clause] = {"covered": not missing and bool(pairs),
                           "pairs": pairs, "missing": missing}

    # Advertisement reconciliation, both directions. For an advertised token
    # every observation bound to it must be affirmative in the evidence; an
    # affirmative observation bound to a token the manifest does not
    # advertise is reported just as loudly.
    advertised = manifest.get("advertised_capabilities") or []
    advertisement: Dict[str, Any] = {"advertised": sorted(advertised)}
    mismatches: List[str] = []
    for token in sorted(set(advertised) | set(token_probe_presence)):
        probes = token_probe_presence.get(token, [])
        if token in advertised and not probes:
            mismatches.append("advertised_unobserved:%s(no probe exists)" % token)
            continue
        if token in advertised:
            requirements = token_requirements.get(token, [])
            absent = [r for r in requirements if r["contains"] not in haystack]
            missing_lines = [pid for pid in probes if pid not in probe_lines]
            if absent or missing_lines:
                where = absent[0]["probe"] if absent else missing_lines[0]
                mismatches.append(
                    "advertised_unobserved:%s(probe %s)" % (token, where))
        elif probes:
            any_present = any(pid in probe_lines for pid in probes)
            if any_present:
                mismatches.append(
                    "unadvertised_observed:%s(probe %s computes without an "
                    "advertisement)" % (token, probes[0]))
    advertisement["mismatches"] = mismatches
    defects.extend(mismatches)

    # Provenance: the observation is only usable by the gate when it is bound
    # to the SAME design the manifest describes.
    provenance_defects: List[str] = []
    if provenance is None:
        provenance_defects.append("stale_design_token:no provenance record")
    else:
        if provenance.get("profile") != profile:
            provenance_defects.append(
                "wrong_probe_profile:recorded at %r, claim profile is %r"
                % (provenance.get("profile"), profile))
        recorded = provenance.get("design_build_id")
        if design_id is not None and recorded != design_id:
            provenance_defects.append(
                "stale_design_token:recorded %s, current design identity %s"
                % (recorded, design_id))
        digest = provenance.get("test_binary_sha256")
        if binary_path and os.path.isfile(binary_path) and digest:
            if digest != sha256_file(binary_path):
                provenance_defects.append(
                    "stale_design_token:test binary changed since the record")
    defects.extend(provenance_defects)

    if evidence and evidence["verdict"] != "PASS":
        defects.append("probe_run_not_pass:verdict=%r" % evidence["verdict"])

    missing_clauses = [c for c in MANDATORY_CLAUSES if not clauses[c]["covered"]]
    accepted = (not missing_clauses) and (not defects)
    reasons = ["missing discovery clause: %s" % c for c in missing_clauses]
    reasons += defects
    report = {
        "schema_version": 1,
        "tool": "tools/run_discovery_probe.py",
        "claim": config["claim"],
        "independent": False,
        "independent_note": ("discovery-only software observations; no probe "
                             "here claims an independent oracle"),
        "inventory": inventory,
        "unprobed": config.get("unprobed", []),
        "clauses": clauses,
        "missing_clauses": missing_clauses,
        "advertisement": advertisement,
        "provenance_defects": provenance_defects,
        "defects": defects,
        "release": {
            "target": config["claim"]["target"],
            "profile": profile,
            "accepted": accepted,
            "verdict": "DISCOVERY_TARGET_ACCEPTED" if accepted
            else "DISCOVERY_TARGET_UNACCEPTED",
            "reasons": reasons,
        },
    }
    return report


# ---------------------------------------------------------------------------
# Negative controls (sandboxed): each tampering must be rejected by name
# ---------------------------------------------------------------------------

def negative_controls(config: Dict[str, Any], manifest: Dict[str, Any],
                      run_log: str, result_json: Dict[str, Any],
                      profile: str, design_id: Optional[str],
                      binary_path: Optional[str]) -> Tuple[bool, List[str]]:
    results: List[str] = []
    ok_all = True

    def sandbox_eval(mutate_log=None, mutate_result=None, mutate_manifest=None):
        log = run_log if mutate_log is None else mutate_log(run_log)
        doc = json.loads(json.dumps(result_json))
        if mutate_result:
            mutate_result(doc)
        man = json.loads(json.dumps(manifest))
        if mutate_manifest:
            mutate_manifest(man)
        evidence = parse_evidence(log, doc)
        report = evaluate(config, man, evidence, doc.get("provenance"),
                          profile, design_id, binary_path)
        return report

    # 1. wrong MISA advertisement: the manifest keeps advertising I while the
    #    recorded MISA fact flips to 0.
    def flip_misa(log: str) -> str:
        if "MISA I=1" not in log:
            raise RuntimeError("control expects a recorded 'MISA I=1' fact")
        return log.replace("MISA I=1", "MISA I=0")
    try:
        rep = sandbox_eval(mutate_log=flip_misa)
        hit = any(d.startswith("advertised_unobserved:I") for d in rep["defects"])
        results.append("wrong_misa_advertisement: %s"
                       % ("caught (advertised_unobserved:I)" if hit
                          else "MISSED"))
        ok_all &= hit
    except RuntimeError as exc:
        results.append("wrong_misa_advertisement: NOT RUN (%s)" % exc)
        ok_all = False

    # 2. absent CSR/instruction still advertised: the Zicsr probe line
    #    disappears from the evidence while Zicsr stays advertised.
    def drop_zicsr(log: str) -> str:
        kept = [ln for ln in log.splitlines()
                if not ln.startswith("PROBE csr.mscratch.rw")
                and "CSR mscratch rw=1" not in ln]
        return "\n".join(kept) + "\n"
    rep = sandbox_eval(mutate_log=drop_zicsr)
    hit = any(d.startswith("advertised_unobserved:Zicsr") for d in rep["defects"])
    results.append("absent_still_advertised: %s"
                   % ("caught (advertised_unobserved:Zicsr)" if hit else "MISSED"))
    ok_all &= hit

    # 3. stale design token.
    def stale_token(doc: Dict[str, Any]) -> None:
        if "provenance" in doc:
            doc["provenance"]["design_build_id"] = "stale" * 4
    rep = sandbox_eval(mutate_result=stale_token)
    hit = any(d.startswith("stale_design_token:") for d in rep["defects"])
    results.append("stale_design_token: %s"
                   % ("caught" if hit else "MISSED"))
    ok_all &= hit

    # 4. wrong probe profile.
    def wrong_profile(doc: Dict[str, Any]) -> None:
        if "provenance" in doc:
            doc["provenance"]["profile"] = "p1"
    rep = sandbox_eval(mutate_result=wrong_profile)
    hit = any(d.startswith("wrong_probe_profile:") for d in rep["defects"])
    results.append("wrong_probe_profile: %s" % ("caught" if hit else "MISSED"))
    ok_all &= hit

    return ok_all, results


# ---------------------------------------------------------------------------
# Ledger / registry proposals (the parent lane owns both files)
# ---------------------------------------------------------------------------

def emit_ledger_bindings(config: Dict[str, Any], evidence: Optional[Dict[str, Any]]
                         ) -> str:
    """The exact discovery_probe bindings the parent can paste into
    config/validation/rva23_acceptance.json's clause entries. Each binding
    names the affirmative substrings, so the gate stays unaccepted while the
    observation is absent."""
    clause_pairs: Dict[str, List[Dict[str, Any]]] = {}
    for entry in config["probes"]:
        ids = [entry["id"]] if "id" in entry else None
        if ids is None:
            pattern = entry["id_pattern"]
            star = pattern.endswith("*")
            prefix = pattern[:-1] if star else pattern
            if evidence:
                ids = [pid for pid in evidence["probe_lines"]
                       if pid == prefix or (star and pid.startswith(prefix))]
            else:
                ids = [pattern]
        for pid in ids:
            for clause, substring in entry.get("clauses", {}).items():
                clause_pairs.setdefault(clause, []).append(
                    {"probe": pid, "contains": substring})
            for clause, substrings in entry.get("contains_extra", {}).items():
                for substring in substrings:
                    clause_pairs.setdefault(clause, []).append(
                        {"probe": pid, "contains": substring})
    lines = []
    for clause in MANDATORY_CLAUSES:
        pairs = clause_pairs.get(clause)
        if not pairs:
            continue
        contains: List[str] = []
        probes: List[str] = []
        for pair in pairs:
            if pair["contains"] not in contains:
                contains.append(pair["contains"])
            if pair["probe"] not in probes:
                probes.append(pair["probe"])
        binding = {
            "case": CASE,
            "profile": config["claim"]["profile"],
            "contains": contains,
        }
        lines.append("  %s: %s   # probes: %s" % (
            clause, json.dumps(binding, sort_keys=True), ",".join(probes)))
    return "\n".join(lines)


REGISTRY_ENTRY_TEMPLATE = {
    "task": "I-098",
    "profiles": ["p3"],
    "profile_scope_reason": (
        "the discovery probe records software facts at the CLAIM profile "
        "(RVA23S64 at p3); its S/U/VS-mode and FP/V probes need the full "
        "p3 design, and the gate binds observed probes at the claim profile "
        "only"),
    "top": "mosaic_core_tb",
    "rtl": [
        "rtl/common/mosaic_pkg.sv",
        "rtl/common/mosaic_uop_pkg.sv",
        "rtl/common/mosaic_htlb_pkg.sv",
        "rtl/core/mmu/mosaic_l1_tlb.sv",
        "rtl/core/mmu/mosaic_l2_stlb.sv",
        "rtl/core/mmu/mosaic_hier_mmu.sv",
        "rtl/core/mmu/mosaic_pmask.sv",
        "rtl/core/mmu/mosaic_mmu_v31.sv",
        "rtl/core/backend/mosaic_dual_flags_rename.sv",
        "rtl/core/backend/mosaic_csa_agu.sv",
        "rtl/core/backend/mosaic_alu.sv",
        "rtl/core/frontend/mosaic_branch_cmp.sv",
        "rtl/core/frontend/mosaic_branch_target.sv",
        "rtl/core/frontend/mosaic_predictor.sv",
        "rtl/core/frontend/mosaic_fetch.sv",
        "rtl/core/frontend/mosaic_decoder.sv",
        "rtl/core/backend/mosaic_rename.sv",
        "rtl/core/backend/mosaic_rob.sv",
        "rtl/core/backend/mosaic_iq.sv",
        "rtl/core/backend/mosaic_prf.sv",
        "rtl/core/backend/mosaic_wb_arbiter.sv",
        "rtl/core/backend/mosaic_macro_desc.sv",
        "rtl/core/backend/mosaic_dispatch.sv",
        "rtl/core/backend/mosaic_steering.sv",
        "rtl/core/backend/mosaic_cluster.sv",
        "rtl/core/backend/mosaic_cluster_bypass.sv",
        "rtl/core/frontend/mosaic_redirect_arb.sv",
        "rtl/core/backend/mosaic_muldiv.sv",
        "rtl/core/backend/mosaic_retire.sv",
        "rtl/core/backend/mosaic_md_unit.sv",
        "rtl/core/lsu_cache/mosaic_lsu_pool.sv",
        "rtl/core/fpu_vpu/mosaic_vec_exec_pool.sv",
        "rtl/core/backend/mosaic_h_exec.sv",
        "rtl/core/backend/mosaic_core.sv",
        "rtl/core/lsu_cache/mosaic_owner_fsm.sv",
        "rtl/core/backend/mosaic_lane_broker.sv",
        "rtl/core/backend/mosaic_csr.sv",
        "rtl/core/backend/mosaic_interrupt.sv",
        "rtl/core/fpu_vpu/mosaic_fpu.sv",
        "rtl/core/fpu_vpu/mosaic_fp_unit.sv",
        "rtl/core/fpu_vpu/mosaic_vec_alu.sv",
        "rtl/core/fpu_vpu/mosaic_vec_cfg.sv",
        "rtl/core/fpu_vpu/mosaic_vec_chain.sv",
        "rtl/core/fpu_vpu/mosaic_vec_desc.sv",
        "rtl/core/fpu_vpu/mosaic_vec_fp.sv",
        "rtl/core/fpu_vpu/mosaic_vec_lsu.sv",
        "rtl/core/fpu_vpu/mosaic_vec_restart.sv",
        "rtl/core/fpu_vpu/mosaic_uvrf.sv",
        "rtl/core/fpu_vpu/mosaic_vrf.sv",
        "rtl/core/chimera/mosaic_slot0_hook_cam.sv",
        "rtl/core/chimera/mosaic_chimera_bndry_predec.sv",
        "rtl/core/chimera/mosaic_chimera_d0_slicer.sv",
        "rtl/core/chimera/mosaic_chimera_microstate.sv",
        "rtl/core/chimera/mosaic_chimera_d1_d2_pipe.sv",
        "rtl/core/chimera/mosaic_chimera_d3_fuser.sv",
        "rtl/core/chimera/mosaic_chimera_v31_fe_top.sv",
        "rtl/core/frontend/mosaic_dual_fe_arb.sv",
    ],
    "sv": ["sim/tb/unit_sv/mosaic_core_tb.sv"],
    "cpp": [
        "sim/unit/tb_core_discovery.cpp",
        "sim/common/memory_model.cpp",
    ],
    "max_cycles": 4000000,
    "seed": 1,
}


def emit_registry_entry() -> str:
    return json.dumps({CASE: REGISTRY_ENTRY_TEMPLATE}, indent=1)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", default=DEFAULT_PROFILE)
    parser.add_argument("--seed", type=int)
    parser.add_argument("--parse-only", action="store_true",
                        help="evaluate the recorded run without rebuilding")
    parser.add_argument("--negative", action="store_true",
                        help="sandboxed tamper controls over the report layer")
    parser.add_argument("--emit-ledger-bindings", action="store_true")
    parser.add_argument("--emit-registry-entry", action="store_true")
    parser.add_argument("--report", default=None,
                        help="report path (default %s/report.json)" % REPORT_DIR)
    args = parser.parse_args()

    config = load_json(os.path.join(REPO_ROOT, PROBE_CONFIG))
    if config.get("case") != CASE:
        print("FAIL config/discovery/probes.json names case %r, driver runs %r"
              % (config.get("case"), CASE))
        return 2

    if args.emit_registry_entry:
        print(emit_registry_entry())
        return 0

    ran = True
    if not args.parse_only and not args.emit_ledger_bindings:
        ran, detail = run_probe(args.profile, args.seed)
        if not ran:
            print("FAIL %s" % detail)
            return 1

    result_path, log_path = record_paths(args.profile)
    run_log: Optional[str] = None
    if os.path.isfile(log_path):
        with open(log_path, "r", encoding="utf-8", errors="replace") as handle:
            run_log = handle.read()
    elif not args.emit_ledger_bindings:
        print("FAIL no recorded probe run at %s (run without --parse-only)"
              % os.path.relpath(log_path, REPO_ROOT))
        return 1
    result_json: Optional[Dict[str, Any]] = None
    if run_log is not None and os.path.isfile(result_path):
        result_json = load_json(result_path)

    manifest_path = os.path.join(REPO_ROOT, "build", args.profile, "manifest.json")
    if not os.path.isfile(manifest_path):
        print("FAIL no same-build manifest at %s" % manifest_path)
        return 1
    manifest = load_json(manifest_path)

    design_id = None
    try:
        design_id = build_identity.design_build_id(REPO_ROOT, args.profile)
    except Exception as exc:  # a drifted tree must not hide the observation
        print("WARN could not recompute the design identity: %s" % exc)

    binary_path = os.path.join(REPO_ROOT, "build", args.profile, "unit", CASE, CASE)

    evidence = parse_evidence(run_log, result_json) if run_log is not None else None
    report = None
    if evidence is not None:
        report = evaluate(config, manifest, evidence,
                          (result_json or {}).get("provenance"), args.profile,
                          design_id, binary_path)
        report["evidence"] = {
            "result": os.path.relpath(result_path, REPO_ROOT),
            "run_log": os.path.relpath(log_path, REPO_ROOT),
            "manifest": os.path.relpath(manifest_path, REPO_ROOT),
        }
        report["recorded_provenance_present"] = bool(
            (result_json or {}).get("provenance"))

    if args.emit_ledger_bindings:
        print(emit_ledger_bindings(config, evidence))
        return 0

    if args.negative:
        # The controls need a recorded affirmative baseline; run them against
        # the just-parsed evidence (never against the tree).
        ok, lines = negative_controls(config, manifest, run_log or "",
                                      result_json or {}, args.profile,
                                      design_id, binary_path)
        report["negative_controls"] = {"all_caught": ok, "results": lines}
        for line in lines:
            print("CONTROL %s" % line)

    report_dir = os.path.join(REPO_ROOT, REPORT_DIR)
    os.makedirs(report_dir, exist_ok=True)
    report_path = args.report or os.path.join(report_dir, "report.json")
    with open(report_path, "w", encoding="utf-8") as handle:
        json.dump(report, handle, indent=1, sort_keys=True)

    inv_ok = sum(1 for item in report["inventory"] if item["affirmative"])
    print("INVENTORY probes=%d affirmative=%d absent=%d"
          % (len(report["inventory"]), inv_ok,
             len(report["inventory"]) - inv_ok))
    print("CLAUSES mandatory covered=%d/%d missing=%s"
          % (60 - len(report["missing_clauses"]), 60,
             ",".join(report["missing_clauses"]) or "none"))
    for defect in report["defects"]:
        print("DEFECT %s" % defect)
    print("RELEASE %s target=%s profile=%s (report: %s)"
          % (report["release"]["verdict"], report["release"]["target"],
             report["release"]["profile"], os.path.relpath(report_path, REPO_ROOT)))
    if args.negative and not report["negative_controls"]["all_caught"]:
        print("FAIL negative controls missed a tampering")
        return 1
    # The driver's exit code reports the EVALUATION outcome, not the target's
    # acceptance: a correct unaccepted report is a working tool (exit 0).
    return 0


if __name__ == "__main__":
    sys.exit(main())
