#!/usr/bin/env python3
"""Deterministic fail-closed acceptance gate for the RVA23U64/RVA23S64 claims.

    python3 tools/check_rva23_acceptance.py                 # release gate (text)
    python3 tools/check_rva23_acceptance.py --format json   # machine-readable
    python3 tools/check_rva23_acceptance.py --report out.json
    python3 tools/check_rva23_acceptance.py --inventory     # diagnostics only
    python3 tools/check_rva23_acceptance.py --negative      # self-test controls

Scope. This is the executable form of the plan's rule that "an unconditional DAG
is not a release licence" (docs/implementation-plan.md 3.2): a declared
RVA23U64/S64 clause is accepted only when ALL of the following hold for the SAME
design, re-derived here from the existing evidence conventions -- never from
this file's own opinions:

 1. implementation delivery: every implementation owner the capability ladder
    names for the clause (and the 3.2.1 group owner when the ladder has no
    entry) is in `config/status/implementation_status.json` delivered_tasks;
 2. verification delivery: the same test applied to every verify owner;
 3. registered, provenance-bound positive evidence: a case registered in
    tests/unit/registry.json with a recorded results/unit/<case>/<profile>/
    result.json that is PASS, has zero failures, clears the clause's check
    floor (or names explicit recorded consumer evidence), is not one of the
    known vacuous records (e.g. "profile has no supervisor mode"), AND carries
    the build provenance tools/run_unit.py stamps after an observed build/run:
    the design_build_id must still match the recomputed design identity
    (tools/mosaic/build_identity.py), the per-case source hashes must still
    match the tree, and the recorded test binary digest must match the binary
    when it is still present. A raw PASS without provenance, or one from a
    different design snapshot, is unaccepted. At least one positive binding
    must be recorded at the claim profile, because a p1 build is a different
    design and cannot stand in for the claimed one;
 4. named negative evidence: either a registered negative-expectation case with
    a recorded PASS, or a machine-readable control record under results/
    controls/ in which the named mutant/control is shown caught BY ITS OWN
    OBSERVED EXIT (a parent-level exit list is resolved index-aligned; a
    recorded FAIL verdict alone is never an observed exit), where the record
    shows the mutant was actually built (the -D<define> in the build command),
    ran a DISTINCT binary (digest differs from the shipping digest), failed on
    the defect the binding names (expect_failure must match the recorded first
    failure), and carries the baseline design_build_id for its profile;
    report-only controls do not close a clause;
 5. software discovery bound to an explicit observed probe: the clause's
    capability token appears in build/<profile>/manifest.json
    advertised_capabilities (or the declared manifest field / CSR file
    binding holds) AND the clause binds a discovery_probe -- a registered
    case recorded at the CLAIM profile, provenance-bound, whose recorded
    evidence contains the probe substrings the binding names (the MISA /
    ISA-string bit, the CSR, the device behaviour, the extension itself).
    A functional PASS from other evidence never substitutes: a wrong MISA
    fails discovery even when everything else computes;
 6. clause-level independent verification: an independent reference/oracle
    binding (kind reference_record) against a reference source the ledger pins
    (reference_sources), whose record PASSes, names the pinned reference
    identity, and is bound to the same design_build_id. Sources recorded as
    self-replay/DUT-internal can never close this leg, and a source recorded
    as not bindable cannot silently substitute another;
 7. the same-build manifest itself is genuine: build/<profile>/manifest.json
    exists, names the claim profile, every input hash it records still matches
    the tree, and the claim profile's design identity is derivable (generated
    RTL packages present). config/status and config/capability_ladder.json are
    deliberately excluded from that recheck (post-build bookkeeping); their
    advertisement-affecting projection is cross-checked instead (every
    advertised token must exist in the ladder and its implementation tasks
    must be delivered).

The canonical denominator is owned by THIS tool, not by the ledger:
docs/implementation-plan.md 3.2.1 as frozen by results/reports/I-092-rva23-matrix.md
-- 60 mandatory clauses (M01-M60, Sha expanded to its eight sub-items) and the 23
ratified options. config/validation/rva23_acceptance.json only binds which named
evidence would close each clause and which options the project selects. A
binding that names an unknown clause, package, case, option or target, a clause
binding that goes missing, or an unrecorded/uncaught control is rejected by
name. Nothing here writes to the registry, the status file or the ledger.

Verdicts and exit codes:
    0  RELEASE_CLAIM_ACCEPTED  -- claim registered, every mandatory clause and
                                  every selected option accepted, no defects
    0  NO_RELEASE_CLAIM        -- ledger declares claimed=false (explicitly not
                                  an acceptance; --require-claim inverts this)
    1  CLAIM_INCOMPLETE        -- claim registered but at least one mandatory
                                  clause or selected option is not accepted
    2  LEDGER_INVALID          -- the ledger/bindings/tree disagree (unknown
                                  identity, stale same-build manifest, ...)
                                  and no verdict can be trusted

`--inventory` runs the identical evaluation but labels its output as a
diagnostic inventory; it is never a release acceptance and never returns the
acceptance verdict. `--negative` copies the JSON evidence into a sandbox,
applies one mutation per control, and requires every mutation to be rejected by
name; it exits nonzero if any control is missed.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from mosaic import build_identity  # noqa: E402
from mosaic import jsonschema_mini  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LEDGER = os.path.join("config", "validation", "rva23_acceptance.json")
SCHEMA = os.path.join("config", "schema", "rva23_acceptance.schema.json")
STATUS = os.path.join("config", "status", "implementation_status.json")
LADDER = os.path.join("config", "capability_ladder.json")
REGISTRY = os.path.join("tests", "unit", "registry.json")
UNIT_RESULTS = os.path.join("results", "unit")

# Detail substrings that mark a recorded PASS as vacuous for the profile it was
# recorded under (the I-092 report's "profile has no supervisor mode" family).
VACUOUS_MARKERS = ("profile has no supervisor mode",)

DEFAULT_POSITIVE_FLOOR = 2

# ---------------------------------------------------------------------------
# Canonical denominator. Frozen from docs/implementation-plan.md 3.2.1 as
# recorded per-row in results/reports/I-092-rva23-matrix.md. Owners are taken
# from the capability ladder when it names the clause (that is the set the
# advertisement gate already consumes) and from the 3.2.1 group row otherwise;
# both are recorded so a discrepancy is visible instead of silent.
# ---------------------------------------------------------------------------

_G_BASE = ("I-001", "I-093"), ("V-085",)
_G_VEC = ("I-050", "I-051", "I-052", "I-053", "I-054", "I-055", "I-056",
          "I-057", "I-058", "I-093"), ("V-050", "V-051", "V-052", "V-053",
                                       "V-054", "V-055", "V-056", "V-057",
                                       "V-058", "V-059", "V-085")
_G_DIEL = ("I-093", "I-082"), ("V-085",)
_G_MEM = ("I-039", "I-040", "I-042", "I-093"), ("V-045", "V-046", "V-086")
_G_PM = ("I-094",), ("V-087",)
_G_PRIV = ("I-044", "I-045", "I-046", "I-093"), ("V-047", "V-048", "V-049",
                                                 "V-085")
_G_SHA = ("I-093",), ("V-085",)

_U64, _S64, _BOTH, _SHA = "mandatory_u64", "mandatory_s64", "mandatory_u64_s64", "sha"

# id, ladder capability (None = none), class, group owners, discovery bindings
CANONICAL_ROWS: List[Dict[str, Any]] = [
    ("M01", "I", _U64, _G_BASE, [{"kind": "capability", "name": "I"}]),
    ("M02", "M", _U64, _G_BASE, [{"kind": "capability", "name": "M"}]),
    ("M03", "A", _U64, _G_BASE, [{"kind": "capability", "name": "Zaamo"},
                                 {"kind": "capability", "name": "Zalrsc"}]),
    ("M04", "F", _U64, _G_BASE, [{"kind": "capability", "name": "F"}]),
    ("M05", "D", _U64, _G_BASE, [{"kind": "capability", "name": "D"}]),
    ("M06", "C", _U64, _G_BASE, [{"kind": "capability", "name": "C"}]),
    ("M07", "Zba", _U64, _G_BASE, [{"kind": "capability", "name": "Zba"}]),
    ("M08", "Zbb", _U64, _G_BASE, [{"kind": "capability", "name": "Zbb"}]),
    ("M09", "Zbs", _U64, _G_BASE, [{"kind": "capability", "name": "Zbs"}]),
    ("M10", "Zicsr", _U64, _G_BASE, [{"kind": "capability", "name": "Zicsr"}]),
    ("M11", "Zihintpause", _U64, _G_BASE, [{"kind": "capability", "name": "Zihintpause"}]),
    ("M12", "Zihintntl", _U64, _G_BASE, [{"kind": "capability", "name": "Zihintntl"}]),
    ("M13", "Zicond", _U64, _G_BASE, [{"kind": "capability", "name": "Zicond"}]),
    ("M14", "Zimop", _U64, _G_BASE, [{"kind": "capability", "name": "Zimop"}]),
    ("M15", "Zcmop", _U64, _G_BASE, [{"kind": "capability", "name": "Zcmop"}]),
    ("M16", "Zcb", _U64, _G_BASE, [{"kind": "capability", "name": "Zcb"}]),
    ("M17", "Zfa", _U64, _G_BASE, [{"kind": "capability", "name": "Zfa"}]),
    ("M18", "Zfhmin", _U64, _G_BASE, [{"kind": "capability", "name": "Zfhmin"}]),
    ("M19", "Zawrs", _U64, _G_BASE, [{"kind": "capability", "name": "Zawrs"}]),
    ("M20", "V", _U64, _G_VEC, [{"kind": "capability", "name": "V"}]),
    ("M21", "Zvfhmin", _U64, _G_VEC, [{"kind": "capability", "name": "Zvfhmin"}]),
    ("M22", "Zvbb", _U64, _G_VEC, [{"kind": "capability", "name": "Zvbb"}]),
    ("M23", "Zicntr", _U64, _G_VEC, [{"kind": "capability", "name": "Zicntr"}]),
    ("M24", "Zihpm", _U64, _G_VEC, [{"kind": "capability", "name": "Zihpm"}]),
    ("M25", "Zkt", _U64, _G_DIEL, [{"kind": "capability", "name": "Zkt"}]),
    ("M26", "Zvkt", _U64, _G_DIEL, [{"kind": "capability", "name": "Zvkt"}]),
    ("M27", "Ziccif", _U64, _G_MEM, [{"kind": "capability", "name": "Ziccif"}]),
    ("M28", "Ziccrse", _U64, _G_MEM, [{"kind": "capability", "name": "Ziccrse"}]),
    ("M29", "Ziccamoa", _U64, _G_MEM, [{"kind": "capability", "name": "Ziccamoa"}]),
    ("M30", "Zicclsm", _U64, _G_MEM, [{"kind": "capability", "name": "Zicclsm"}]),
    ("M31", "Za64rs", _U64, _G_MEM, [{"kind": "capability", "name": "Za64rs"}]),
    ("M32", "Zic64b", _U64, _G_MEM, [{"kind": "capability", "name": "Zic64b"}]),
    ("M33", "Zicbom", _U64, _G_MEM, [{"kind": "capability", "name": "Zicbom"}]),
    ("M34", "Zicbop", _U64, _G_MEM, [{"kind": "capability", "name": "Zicbop"}]),
    ("M35", "Zicboz", _U64, _G_MEM, [{"kind": "capability", "name": "Zicboz"}]),
    ("M36", "Supm", _U64, _G_PM, [{"kind": "capability", "name": "Supm"}]),
    ("M37", "Ssnpm", _S64, _G_PM, [{"kind": "capability", "name": "Ssnpm"}]),
    ("M38", "Zifencei", _U64, _G_PRIV, [{"kind": "capability", "name": "Zifencei"}]),
    ("M39", "Ss1p13", _S64, _G_PRIV, [{"kind": "manifest_field", "field": "privilege_modes", "contains": ["S", "U"]}]),
    ("M40", "Svbare", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "satp"}]),
    ("M41", "Sv39", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "satp"}]),
    ("M42", "Svade", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "satp"}]),
    ("M43", "Svpbmt", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/rva23_s.json", "csr": "menvcfg"}]),
    ("M44", "Svinval", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "satp"}]),
    ("M45", "Svnapot", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "satp"}]),
    ("M46", "Ssccptr", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "satp"}]),
    ("M47", "Sstvecd", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "stvec"}]),
    ("M48", "Sstvala", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "stval"}]),
    ("M49", "Sscounterenw", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/mode_su.json", "csr": "scounteren"}]),
    ("M50", "Sstc", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/rva23_s.json", "csr": "stimecmp"}]),
    ("M51", "Sscofpmf", _S64, _G_PRIV, [{"kind": "csr_file", "csr_file": "config/csr/rva23_s.json", "csr": "scountovf"}]),
    ("M52", "Ssu64xl", _S64, _G_PRIV, [{"kind": "manifest_field", "field": "privilege_modes", "contains": ["U"]}]),
    ("M53", "H", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "hstatus"}]),
    ("M54", "Ssstateen", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/stateen.json", "csr": "sstateen0"}]),
    ("M55", "Shcounterenw", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "hcounteren"}]),
    ("M56", "Shvstvala", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "vstval"}]),
    ("M57", "Shtvala", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "htval"}]),
    ("M58", "Shvstvecd", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "vstvec"}]),
    ("M59", "Shvsatpa", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "vsatp"}]),
    ("M60", "Shgatpa", _SHA, _G_SHA, [{"kind": "csr_file", "csr_file": "config/csr/hypervisor.json", "csr": "hgatp"}]),
]
CANONICAL_ROWS = [
    {"id": row_id, "ladder": ladder, "class": cls, "group": group, "discovery": disc}
    for row_id, ladder, cls, group, disc in CANONICAL_ROWS
]

_V_BF16 = ("I-082",), ("V-052", "V-053", "V-054", "V-055", "V-056", "V-057",
                       "V-058", "V-059", "V-085")
_V_AMO = ("I-039", "I-040", "I-093"), ("V-045", "V-086")
_V_VM = ("I-093",), ("V-085",)
CANONICAL_OPTIONS: Dict[str, Dict[str, Any]] = {
    # name: category, owners, hard selection constraints from V-090/3.2.1
    "Zvkng": {"category": "localized", "owners": (("I-096",), ("V-089",)), "requires": ()},
    "Zvksg": {"category": "localized", "owners": (("I-096",), ("V-089",)), "requires": ()},
    "Zabha": {"category": "development", "owners": _V_AMO, "requires": ()},
    "Zacas": {"category": "development", "owners": _V_AMO, "requires": ()},
    "Ziccamoc": {"category": "development", "owners": _V_AMO, "requires": ("Zacas",)},
    "Zama16b": {"category": "development", "owners": _V_AMO, "requires": ()},
    "Zvbc": {"category": "development", "owners": (("I-096",), ("V-089",)), "requires": ()},
    "Zfh": {"category": "u_expansion", "owners": (("I-050", "I-093"), ("V-050", "V-085")), "requires": ()},
    "Zbc": {"category": "u_expansion", "owners": (("I-050", "I-093"), ("V-050", "V-085")), "requires": ()},
    "Zfbfmin": {"category": "u_expansion", "owners": (("I-050", "I-093"), ("V-050", "V-085")), "requires": ()},
    "Zicfilp": {"category": "u_expansion", "owners": (("I-095",), ("V-088",)), "requires": ()},
    "Zicfiss": {"category": "u_expansion", "owners": (("I-095",), ("V-088",)), "requires": ()},
    "Zvfh": {"category": "u_expansion", "owners": _V_BF16, "requires": ()},
    "Zvfbfmin": {"category": "u_expansion", "owners": _V_BF16, "requires": ()},
    "Zvfbfwma": {"category": "u_expansion", "owners": _V_BF16, "requires": ()},
    "Sv48": {"category": "s_expansion", "owners": _V_VM, "requires": ()},
    "Sv57": {"category": "s_expansion", "owners": _V_VM, "requires": ()},
    "Svadu": {"category": "s_expansion", "owners": _V_VM, "requires": ()},
    "Svvptc": {"category": "s_expansion", "owners": _V_VM, "requires": ()},
    "Sspm": {"category": "s_expansion", "owners": (("I-094",), ("V-087",)), "requires": ()},
    "Zkr": {"category": "s_expansion", "owners": (("I-097",), ("V-090",)), "requires": ()},
    "Sdtrig": {"category": "s_expansion", "owners": (("I-097",), ("V-090",)), "requires": ()},
    "Ssstrict": {"category": "s_expansion", "owners": (("I-097",), ("V-090",)), "requires": ()},
}

TARGET_MODES = {"RVA23U64": ("U",), "RVA23S64": ("S", "U")}
# Which mandatory classes each target must close. RVA23S64 inherits ALL of
# RVA23U64 (plan 3.2.1: "RVA23S64 inherits all RVA23U64").
TARGET_CLASSES = {
    "RVA23U64": (_U64, _BOTH),
    "RVA23S64": (_U64, _BOTH, _S64, _SHA),
}

_INT = Tuple[List[str], List[str]]  # (impl owners, verify owners)


def _group_owners(group: Tuple[Tuple[str, ...], Tuple[str, ...]]) -> _INT:
    return list(group[0]), list(group[1])


def row_owners(row: Dict[str, Any], ladder_caps: Dict[str, Any]) -> _INT:
    impl, verify = _group_owners(row["group"])
    cap = ladder_caps.get(row["ladder"]) if row["ladder"] else None
    if cap:
        impl = sorted(set(impl) | set(cap.get("impl_tasks", [])))
        verify = sorted(set(verify) | set(cap.get("verify_tasks", [])))
    return impl, verify


def option_owners(name: str) -> _INT:
    spec = CANONICAL_OPTIONS[name]["owners"]
    return list(spec[0]), list(spec[1])


# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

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
# Evidence evaluation
# ---------------------------------------------------------------------------

def effective_checks(record: Dict[str, Any]) -> int:
    """The largest check-like count a record declares. Some drivers report the
    per-assertion counter in `checks` and the clause-level comparisons only in
    the detail string (`comparisons=36 checks=0`, "779 checks over 472
    cycles"); a floor on `checks` alone would misread those as vacuous."""
    values = [record.get("checks") or 0]
    detail = str(record.get("detail") or "")
    for match in re.finditer(r"(\w+)=(\d+)", detail):
        values.append(int(match.group(2)))
    for match in re.finditer(r"(\d[\d,]*) checks\b", detail):
        values.append(int(match.group(1).replace(",", "")))
    return max(values)


def _result_defects(where: str, record: Any, floor: int,
                    binding: Optional[Dict[str, Any]] = None,
                    root: Optional[str] = None) -> List[str]:
    if not isinstance(record, dict):
        return ["%s: record is not a result object" % where]
    if record.get("verdict") != "PASS":
        return ["%s: recorded verdict %r" % (where, record.get("verdict"))]
    if (record.get("acceptance_authorization") or {}).get("authorized") is False:
        return ["%s: acceptance run was not authorized" % where]
    if record.get("failures"):
        return ["%s: recorded %s failures" % (where, record["failures"])]
    text = str(record.get("detail") or "") + str(record.get("expect") or "")
    for marker in VACUOUS_MARKERS:
        if marker in text:
            return ["%s: vacuous for this profile (%s)" % (where, marker)]
    effective = effective_checks(record)
    if effective >= floor:
        return []
    # An outer reporter that counts one top-level scenario is not, by itself,
    # disqualifying: the binding may name explicit RECORDED consumer evidence
    # (a file whose text documents the comparisons the outer count hid). The
    # evidence must exist and contain the named substrings; a counter floor can
    # never replace it, and the vacuous-marker policy above is not waived.
    consumer = (binding or {}).get("consumer_evidence")
    if isinstance(consumer, dict) and root is not None:
        rel = consumer.get("record")
        substrings = consumer.get("contains") or []
        path = os.path.join(root, rel) if rel else ""
        if not rel or not os.path.isfile(path):
            return ["%s: below check floor (effective=%d < %d) and consumer "
                    "evidence %s not found" % (where, effective, floor, rel)]
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as handle:
                recorded = handle.read()
        except OSError as exc:
            return ["%s: consumer evidence %s unreadable (%s)" % (where, rel, exc)]
        lacking = [s for s in substrings if s not in recorded]
        if lacking:
            return ["%s: consumer evidence %s lacks %s" % (where, rel, lacking)]
        return []
    return ["%s: below check floor (effective=%d < %d)" % (where, effective, floor)]


def _design_identity(root: str, profile: str,
                     cache: Dict[str, Tuple[str, str]]) -> Tuple[str, str]:
    """('ok', design_build_id) or ('error', reason) for one profile, cached
    per evaluation: the tree must not be re-walked into a different answer
    mid-report."""
    if profile not in cache:
        try:
            cache[profile] = ("ok", build_identity.design_build_id(root, profile))
        except (build_identity.BuildIdentityError, OSError, ValueError) as exc:
            cache[profile] = ("error", str(exc))
    return cache[profile]


def _provenance_defects(where: str, provenance: Any, root: str,
                        case: Optional[str], profile: str,
                        design_cache: Dict[str, Tuple[str, str]]) -> List[str]:
    """Build provenance (stamped by tools/run_unit.py after an observed
    build/run) must still describe THIS tree: same case, same profile, same
    recomputed design identity, unchanged per-case sources, no input drift,
    and -- when the test binary still exists -- the same binary digest."""
    if not isinstance(provenance, dict):
        return ["%s: no build provenance recorded (tools/run_unit.py stamps it "
                "after an observed build/run); the raw result stays unaccepted"
                % where]
    defects: List[str] = []
    if provenance.get("profile") != profile:
        defects.append("%s: provenance names profile %r, binding claims %r"
                       % (where, provenance.get("profile"), profile))
    if case and provenance.get("case") not in (None, case):
        defects.append("%s: provenance names case %r, binding claims %r"
                       % (where, provenance.get("case"), case))
    status, value = _design_identity(root, profile, design_cache)
    if status == "error":
        defects.append("%s: design identity unavailable for profile %s (%s)"
                       % (where, profile, value))
    elif provenance.get("design_build_id") != value:
        defects.append("%s: provenance design_build_id %s is not the recomputed "
                       "design identity %s for profile %s (inputs changed since "
                       "the run)" % (where, provenance.get("design_build_id"),
                                     value, profile))
    if provenance.get("input_drift"):
        defects.append("%s: provenance recorded input drift after the run (%d "
                       "files)" % (where, len(provenance["input_drift"])))
    sources = provenance.get("source_sha256")
    if not isinstance(sources, dict) or not sources:
        defects.append("%s: provenance carries no per-case source hashes"
                       % where)
    else:
        for rel in sorted(sources):
            absolute = os.path.join(root, rel)
            if not os.path.isfile(absolute):
                defects.append("%s: recorded source %s no longer exists"
                               % (where, rel))
            elif sha256_file(absolute) != sources[rel]:
                defects.append("%s: recorded source %s changed since the run"
                               % (where, rel))
    digest = provenance.get("test_binary_sha256")
    if not isinstance(digest, str) or len(digest) != 64:
        defects.append("%s: provenance carries no test binary digest" % where)
    elif case:
        binary = os.path.join(root, "build", profile, "unit", case, case)
        if os.path.isfile(binary) and sha256_file(binary) != digest:
            defects.append("%s: recorded test binary digest does not match "
                           "%s (stale binary)" % (where, os.path.relpath(binary, root)))
    return defects


def check_recorded_positive(root: str, registry: Dict[str, Any],
                            binding: Dict[str, Any], claim_profile: str,
                            design_cache: Dict[str, Tuple[str, str]]) -> List[str]:
    """A positive case whose shipping result is recorded inside a controls
    summary rather than under results/unit (the H/timer family records its
    csr_block run this way). The record must be tied to a REGISTERED case, to
    an explicitly named p0-p3 profile that matches the record's own profile
    field, and to the same design identity as every other piece of evidence;
    a raw PASS entry inside a controls file proves nothing on its own."""
    record_rel = binding.get("record")
    entry_name = binding.get("entry", "shipping")
    case = binding.get("case")
    profile = binding.get("profile")
    if not case:
        return ["positive: record binding %s must name the registered case it "
                "is evidence for" % record_rel]
    if case not in registry.get("cases", {}):
        return ["positive: case %s is not registered in tests/unit/registry.json" % case]
    if profile not in ("p0", "p1", "p2", "p3"):
        return ["positive: record binding %s must name the profile the record "
                "was taken under" % record_rel]
    floor = binding.get("min_checks", DEFAULT_POSITIVE_FLOOR)
    path = os.path.join(root, record_rel)
    if not os.path.isfile(path):
        return ["positive: result record %s not found" % record_rel]
    try:
        document = load_json(path)
    except (OSError, ValueError) as exc:
        return ["positive: result record %s is not valid JSON (%s)" % (record_rel, exc)]
    if isinstance(document, dict) and document.get("profile") not in (None, profile):
        return ["positive: result record %s is for profile %s, binding claims %s"
                % (record_rel, document.get("profile"), profile)]
    matches = []
    for entry, _, hint in _walk_records(document):
        if isinstance(entry, dict) and (hint == entry_name
                                        or any(entry.get(key) == entry_name
                                               for key in _NAME_KEYS)):
            matches.append(entry)
    if not matches:
        return ["positive: result record %s has no entry named %s" % (record_rel, entry_name)]
    if len(matches) > 1:
        return ["positive: result record %s names %s ambiguously (%d entries)"
                % (record_rel, entry_name, len(matches))]
    entry = matches[0]
    if entry.get("case") not in (None, case):
        return ["positive: result record %s entry %s is for case %s, not %s"
                % (record_rel, entry_name, entry.get("case"), case)]
    result = entry.get("result", entry)
    where = ("positive: case %s via %s[%s]" % (case, record_rel, entry_name))
    defects = _result_defects(where, result, floor, binding, root)
    defects.extend(_provenance_defects(where, entry.get("provenance"), root,
                                       case, profile, design_cache))
    return defects


def recorded_result(root: str, case: str, profile: str) -> Optional[Dict[str, Any]]:
    path = os.path.join(root, UNIT_RESULTS, case, profile, "result.json")
    if not os.path.isfile(path):
        return None
    try:
        return load_json(path)
    except (OSError, ValueError):
        return None


def check_positive_binding(root: str, registry: Dict[str, Any], binding: Dict[str, Any],
                           claim_profile: str,
                           design_cache: Dict[str, Tuple[str, str]]) -> List[str]:
    """Return the list of reasons the binding fails; empty means it holds."""
    if binding.get("record"):
        return check_recorded_positive(root, registry, binding, claim_profile,
                                       design_cache)
    case = binding.get("case")
    profile = binding.get("profile")
    floor = binding.get("min_checks", DEFAULT_POSITIVE_FLOOR)
    entry = registry.get("cases", {}).get(case)
    if entry is None:
        return ["positive: case %s is not registered in tests/unit/registry.json" % case]
    record = recorded_result(root, case, profile)
    if record is None:
        return ["positive: case %s has no recorded result at %s" % (case, profile)]
    defects = _result_defects("positive: case %s at %s" % (case, profile),
                              record, floor, binding, root)
    defects.extend(_provenance_defects("positive: case %s at %s" % (case, profile),
                                       record.get("provenance"), root, case,
                                       profile, design_cache))
    return defects


def _positive_profile(binding: Dict[str, Any]) -> Optional[str]:
    """The profile a positive binding claims its evidence was taken under.
    Record-form bindings must name it explicitly (the gate rejects a record
    binding without one), so a binding with no profile can never stand in for
    the claim profile."""
    return binding.get("profile")


def _walk_records(node: Any, parent: Any = None, hint: str = "") -> List[Tuple[Any, Any, str]]:
    found: List[Tuple[Any, Any, str]] = []
    if isinstance(node, dict):
        found.append((node, parent, hint))
        for key, value in node.items():
            found.extend(_walk_records(value, node, str(key)))
    elif isinstance(node, list):
        for item in node:
            found.extend(_walk_records(item, parent, hint))
    return found


_NAME_KEYS = ("mutant", "label", "control", "name", "id", "define", "variant")
_EMBEDDING_KEYS = ("binary", "run_log", "first_failed_check", "first_mismatch")
_EXIT_KEYS = ("exit", "mutant_exit", "observed_exit", "parent_observed_exit")


def _entry_matches(entry: Dict[str, Any], hint: str, control: str) -> bool:
    for key in _NAME_KEYS:
        value = entry.get(key)
        if isinstance(value, str) and (value == control or control in value):
            return True
    if hint == control:
        return True
    for key in _EMBEDDING_KEYS:
        value = entry.get(key)
        if isinstance(value, str) and control in value:
            return True
    return False


def _collect_control_entries(document: Any) -> Tuple[List[Tuple[int, Dict[str, Any], str]],
                                                     Optional[Any]]:
    """Normalize the known control-record shapes into (entries, aligned_exits).

    entries is a list of (index, entry, hint). aligned_exits is the
    parent-observed, index-aligned exit list when the record keeps one
    (hypervisor_time_offset style: observed_mutant_exits beside a controls
    list), "misaligned" when such a list exists but does not match the entry
    count, and None when exits live on the entries themselves.
    """
    if isinstance(document, list):
        return ([(i, entry, str(entry.get("define") or entry.get("label") or i))
                 for i, entry in enumerate(document) if isinstance(entry, dict)],
                None)
    if not isinstance(document, dict):
        return [], None
    runs = document.get("runs")
    if isinstance(runs, list):
        return ([(i, entry, str(entry.get("label") or i))
                 for i, entry in enumerate(runs) if isinstance(entry, dict)],
                None)
    controls = document.get("controls")
    if isinstance(controls, list):
        exits = document.get("observed_mutant_exits")
        aligned: Optional[Any] = None
        if isinstance(exits, list):
            aligned = exits if len(exits) == len(controls) else "misaligned"
        return ([(i, entry, str(entry.get("label") or i))
                 for i, entry in enumerate(controls) if isinstance(entry, dict)],
                aligned)
    if isinstance(controls, dict):
        return ([(i, entry, name) for i, (name, entry) in
                 enumerate(sorted(controls.items())) if isinstance(entry, dict)],
                None)
    # Singular records: either the document itself carries the mutant fields
    # (scalar_diel style, "mutant" is a string), or a "mutant" object beside a
    # "shipping" object (machine_guest_trap_metadata style).
    mutant = document.get("mutant")
    if isinstance(mutant, dict):
        return [(0, mutant, str(mutant.get("label") or document.get("mutant")
                                or "mutant"))], None
    if isinstance(document.get("case"), str):
        return [(0, document, str(document.get("mutant") or "mutant"))], None
    return [], None


def _shipping_digest(document: Any) -> Optional[str]:
    """The recorded shipping binary digest of a control record, when present."""
    if isinstance(document, dict):
        for key in ("shipping_sha256", "shipping_binary_sha256"):
            value = document.get(key)
            if isinstance(value, str) and len(value) == 64:
                return value
        shipping = document.get("shipping")
        if isinstance(shipping, dict):
            value = shipping.get("sha256")
            if isinstance(value, str) and len(value) == 64:
                return value
    if isinstance(document, list):
        for entry in document:
            if isinstance(entry, dict) and entry.get("define") in ("shipping",) \
                    and isinstance(entry.get("sha256"), str):
                return entry["sha256"]
    if isinstance(document, dict):
        for collection in (document.get("runs"), document.get("controls")):
            if isinstance(collection, list):
                for entry in collection:
                    if isinstance(entry, dict) and entry.get("label") == "shipping" \
                            and isinstance(entry.get("sha256"), str):
                        return entry["sha256"]
    return None


def _entry_digest(entry: Dict[str, Any]) -> Optional[str]:
    for key in ("binary_sha256", "sha256", "mutant_sha256"):
        value = entry.get(key)
        if isinstance(value, str) and len(value) == 64:
            return value
    return None


def _entry_observed_exit(entry: Dict[str, Any], aligned_exits: Optional[Any],
                         index: int) -> Tuple[Optional[int], str]:
    """The exit this control's own run returned. Only an explicitly recorded
    number counts -- a FAIL verdict is a text claim about a check, never an
    observed process exit, so it is never inferred as one."""
    for key in _EXIT_KEYS:
        value = entry.get(key)
        if isinstance(value, int) and not isinstance(value, bool):
            return value, key
    if isinstance(aligned_exits, list):
        if index < len(aligned_exits):
            return aligned_exits[index], "observed_mutant_exits[%d]" % index
    return None, ""


def check_control_record(root: str, binding: Dict[str, Any],
                         design_cache: Dict[str, Tuple[str, str]]) -> List[str]:
    """A control closes negative evidence only when the record shows, for the
    NAMED entry: its own observed nonzero exit; the -D<define> actually present
    in its recorded build command; a binary DISTINCT from the shipping binary;
    a first failure matching the defect the binding names; and the baseline
    design identity for the profile it was recorded under. Everything else is
    named and unaccepted."""
    record_rel = binding.get("record")
    control = binding.get("control")
    if not record_rel or not control:
        return ["negative: control binding must name both record and control"]
    expect = binding.get("expect_failure")
    if not isinstance(expect, str) or not expect:
        return ["negative: control %s binding does not name the expected first "
                "failure (expect_failure); unaccepted" % control]
    path = os.path.join(root, record_rel)
    if not os.path.isfile(path):
        return ["negative: control record %s not found" % record_rel]
    try:
        document = load_json(path)
    except (OSError, ValueError) as exc:
        return ["negative: control record %s is not valid JSON (%s)" % (record_rel, exc)]

    entries, aligned_exits = _collect_control_entries(document)
    if aligned_exits == "misaligned":
        return ["negative: control %s: observed_mutant_exits in %s is not "
                "index-aligned with the controls list; unaccepted" % (control, record_rel)]
    matched = [(index, entry, hint) for index, entry, hint in entries
               if _entry_matches(entry, hint, control)]
    if not matched:
        return ["negative: control %s not present in %s" % (control, record_rel)]
    if len(matched) > 1:
        return ["negative: control %s named ambiguously in %s (%d entries)"
                % (control, record_rel, len(matched))]
    index, entry, _ = matched[0]
    defects: List[str] = []

    # 1. the control's own observed exit; the runner convention is exit 1 for
    # a caught mutant -- 0 means not caught, any other nonzero means the run
    # died for an unrelated reason and is not named-check evidence either.
    exit_value, exit_source = _entry_observed_exit(entry, aligned_exits, index)
    if exit_value is None:
        defects.append("negative: control %s has no observed exit in %s (a "
                       "recorded FAIL verdict alone is not an observed exit); "
                       "unaccepted" % (control, record_rel))
    elif exit_value != 1:
        defects.append("negative: control %s observed exit %d (%s) in %s -- "
                       "not caught: the runner's catch convention is exit 1"
                       % (control, exit_value, exit_source, record_rel))

    # 2. the mutant define was actually built in
    command = str(entry.get("build_command") or entry.get("command") or "")
    tokens = re.findall(r"(?<![\w-])-D(\w+)", command)
    defined = [token for token in tokens
               if token == control or token.endswith(control)]
    if not defined:
        defects.append("negative: control %s was not built with a -D define "
                       "matching its name in %s (absent -D); unaccepted"
                       % (control, record_rel))

    # 3. a distinct binary, not the shipping build re-run
    digest = _entry_digest(entry)
    shipping = _shipping_digest(document)
    if entry.get("different_binary") is False:
        defects.append("negative: control %s records different_binary false in "
                       "%s -- same binary as shipping; unaccepted"
                       % (control, record_rel))
    if digest is None:
        defects.append("negative: control %s records no binary digest in %s"
                       % (control, record_rel))
    elif shipping is not None and digest == shipping:
        defects.append("negative: control %s binary digest equals the shipping "
                       "binary digest in %s -- same binary, not a distinct "
                       "mutant build; unaccepted" % (control, record_rel))

    # 4. the named first failure matches the defect the binding expects
    texts: List[str] = []
    for key in ("first_failed_check", "first_latency_failure"):
        if entry.get(key):
            texts.append(str(entry[key]))
    result = entry.get("result")
    if isinstance(result, dict):
        for key in ("first_mismatch", "detail"):
            if result.get(key):
                texts.append(str(result[key]))
        for item in result.get("failed_checks") or []:
            if item:
                texts.append(str(item))
    if not texts:
        defects.append("negative: control %s records no first-failure text in %s"
                       % (control, record_rel))
    elif not any(expect in text for text in texts):
        defects.append("negative: control %s recorded first failure %r does not "
                       "match the expected defect %r named by the binding"
                       % (control, texts[0][:160], expect))

    # 5. baseline design identity for the record's profile
    profile = document.get("profile") if isinstance(document, dict) else None
    if profile is None and isinstance(document, dict) \
            and isinstance(document.get("variant"), str):
        profile = document["variant"]
    if profile not in ("p0", "p1", "p2", "p3"):
        defects.append("negative: control record %s does not name the p0-p3 "
                       "profile it was recorded under; unaccepted" % record_rel)
    else:
        recorded_id = (entry.get("design_build_id")
                       or entry.get("baseline_design_build_id")
                       or (document.get("design_build_id")
                           if isinstance(document, dict) else None))
        status, value = _design_identity(root, profile, design_cache)
        if not recorded_id:
            defects.append("negative: control %s carries no design_build_id "
                           "binding it to the baseline design of profile %s; "
                           "unaccepted" % (control, profile))
        elif status == "error":
            defects.append("negative: control %s: design identity unavailable "
                           "for profile %s (%s)" % (control, profile, value))
        elif recorded_id != value:
            defects.append("negative: control %s design_build_id %s is not the "
                           "recomputed baseline design identity %s for profile "
                           "%s (inputs changed since the control ran)"
                           % (control, recorded_id, value, profile))
        # A control that CLAIMS the current design also rechecks its recorded
        # per-case source hashes; records that carry no design identity are
        # already unaccepted above, so their historical hashes are not
        # compared against a tree they never claimed to describe.
        sources = document.get("source_sha256") if isinstance(document, dict) else None
        if recorded_id and isinstance(sources, dict):
            for rel in sorted(sources):
                absolute = os.path.join(root, rel)
                if not os.path.isfile(absolute):
                    defects.append("negative: control %s recorded source %s no "
                                   "longer exists" % (control, rel))
                elif sha256_file(absolute) != sources[rel]:
                    defects.append("negative: control %s recorded source %s "
                                   "changed since the control ran"
                                   % (control, rel))
    return defects


def check_negative_binding(root: str, registry: Dict[str, Any], binding: Dict[str, Any],
                           design_cache: Dict[str, Tuple[str, str]]) -> List[str]:
    kind = binding.get("kind")
    if kind == "registered_case":
        case = binding.get("case")
        profile = binding.get("profile")
        if not case or not profile:
            return ["negative: registered_case binding must name case and profile"]
        if case not in registry.get("cases", {}):
            return ["negative: case %s is not registered in tests/unit/registry.json" % case]
        reasons = check_positive_binding(root, registry, binding, profile, design_cache)
        return [reason.replace("positive:", "negative:", 1) for reason in reasons]
    if kind == "control_record":
        return check_control_record(root, binding, design_cache)
    return ["negative: unknown negative-binding kind %r" % kind]


def check_discovery(manifest: Dict[str, Any], root: str,
                    binding: Dict[str, Any]) -> List[str]:
    """Configuration leg of software discovery: the manifest advertises the
    token, or the declared manifest field / CSR definition holds. This alone
    is never discovery -- `check_observed_probe` supplies the required
    observed half."""
    kind = binding.get("kind")
    if kind == "capability":
        name = binding.get("name")
        if name not in manifest.get("advertised_capabilities", []):
            return ["discovery: capability %s is not advertised in the same-build manifest"
                    % name]
        return []
    if kind == "manifest_field":
        field = binding.get("field")
        values = binding.get("contains") or []
        actual = manifest.get(field)
        if not isinstance(actual, list):
            return ["discovery: manifest field %s is absent or not a list" % field]
        missing = [value for value in values if value not in actual]
        if missing:
            return ["discovery: manifest field %s lacks %s" % (field, ",".join(missing))]
        return []
    if kind == "csr_file":
        rel = binding.get("csr_file")
        csr = binding.get("csr")
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            return ["discovery: CSR file %s not found" % rel]
        try:
            document = load_json(path)
        except (OSError, ValueError) as exc:
            return ["discovery: CSR file %s is not valid JSON (%s)" % (rel, exc)]
        names = set()
        for mode in document.get("modes", []):
            for entry in mode.get("csrs", []):
                if isinstance(entry, dict) and entry.get("name"):
                    names.add(entry["name"])
        if csr not in names:
            return ["discovery: CSR %s is not defined in %s" % (csr, rel)]
        return []
    return ["discovery: unknown discovery kind %r" % kind]


def check_observed_probe(root: str, registry: Dict[str, Any], probe: Dict[str, Any],
                         claim_profile: str,
                         design_cache: Dict[str, Tuple[str, str]]) -> List[str]:
    """Observed leg of software discovery: an explicit probe of the capability
    itself -- the MISA/ISA-string bit, the CSR, the device behaviour, the
    extension -- recorded by a registered case on the CLAIM design, provenance-
    bound like any other evidence. A functional PASS from other work (FP math
    that happens to run) never substitutes: the recorded evidence must contain
    the probe substrings the binding names, so a wrong MISA fails this leg
    even when everything else computes."""
    case = probe.get("case")
    profile = probe.get("profile")
    substrings = probe.get("contains") or []
    if not case or profile is None or not substrings:
        return ["discovery: observed-probe binding must name case, profile and "
                "the recorded probe evidence substrings (contains); unaccepted"]
    if case not in registry.get("cases", {}):
        return ["discovery: probe case %s is not registered in tests/unit/registry.json"
                % case]
    if profile != claim_profile:
        return ["discovery: probe case %s is recorded at %s, not the claim "
                "profile %s (software discovery must be same-build)"
                % (case, profile, claim_profile)]
    record = recorded_result(root, case, profile)
    if record is None:
        return ["discovery: probe case %s has no recorded result at %s"
                % (case, profile)]
    where = "discovery: probe case %s at %s" % (case, profile)
    defects = _result_defects(where, record, probe.get("min_checks", 1),
                              probe, root)
    defects.extend(_provenance_defects(where, record.get("provenance"), root,
                                       case, profile, design_cache))
    texts = [str(record.get(key) or "")
             for key in ("detail", "expect", "first_mismatch")]
    run_log = os.path.join(root, UNIT_RESULTS, case, profile, "run.log")
    if os.path.isfile(run_log):
        try:
            with open(run_log, "r", encoding="utf-8", errors="replace") as handle:
                texts.append(handle.read())
        except OSError:
            pass
    haystack = "\n".join(texts)
    lacking = [s for s in substrings if s not in haystack]
    if lacking:
        defects.append("discovery: probe case %s records no evidence containing "
                       "%s (the probe must show the MISA/CSR/device/extension "
                       "check itself, not incidental correctness)"
                       % (case, lacking))
    return defects


def _canonical_json_sha256(obj: Any) -> str:
    payload = json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def check_reference_binding(root: str, registry: Dict[str, Any], binding: Dict[str, Any],
                            reference_sources: Dict[str, Any],
                            design_cache: Dict[str, Tuple[str, str]],
                            clause_id: Optional[str] = None,
                            clause_name: Optional[str] = None,
                            seen_records: Optional[Dict[str, str]] = None,
                            seen_checkpoints: Optional[Dict[str, str]] = None) -> List[str]:
    """Clause-level independent verification: a reference/oracle record bound
    to a ledger-pinned source. A source recorded as self-replay or as not
    bindable can never close this leg, the record's echoed reference identity
    must equal the pin (no substituted reference), the record is bound to
    the same design identity as every other piece of evidence, and every
    clause must carry a genuine, non-vacuous, distinct per-clause checkpoint
    comparing independent_reference_output == dut_output (refusing raw
    core.discovery self-clones or duplicated bindings)."""
    kind = binding.get("kind")
    if kind != "reference_record":
        return ["independent: unknown reference-binding kind %r" % kind]
    source_name = binding.get("source")
    source = reference_sources.get(source_name)
    if not isinstance(source, dict):
        return ["independent: unknown reference source %r" % source_name]
    if source.get("class") != "independent":
        return ["independent: source %s is class %r, not an independent "
                "reference (self-replay/DUT-internal models never close this "
                "leg)" % (source_name, source.get("class"))]
    if source.get("bindable") is False:
        return ["independent: source %s is recorded as not bindable (%s); it "
                "must not silently substitute the pinned reference"
                % (source_name, source.get("note") or "no note recorded")]
    record_rel = binding.get("record")
    path = os.path.join(root, record_rel) if record_rel else ""
    if not record_rel or not os.path.isfile(path):
        return ["independent: reference record %s not found" % record_rel]
    try:
        document = load_json(path)
    except (OSError, ValueError) as exc:
        return ["independent: reference record %s is not valid JSON (%s)"
                % (record_rel, exc)]
    if not isinstance(document, dict):
        return ["independent: reference record %s is not a result object" % record_rel]
    defects: List[str] = []
    where = "independent: reference record %s" % record_rel
    if document.get("verdict") != "PASS":
        defects.append("%s: recorded verdict %r" % (where, document.get("verdict")))
    if document.get("failures"):
        defects.append("%s: recorded %s failures" % (where, document["failures"]))
    case = binding.get("case")
    if case:
        if case not in registry.get("cases", {}):
            defects.append("independent: case %s is not registered in "
                           "tests/unit/registry.json" % case)
        elif document.get("case") not in (None, case):
            defects.append("%s: is for case %s, binding claims %s"
                           % (where, document.get("case"), case))
    profile = binding.get("profile") or document.get("profile")
    if profile not in ("p0", "p1", "p2", "p3"):
        defects.append("%s: does not name a p0-p3 profile" % where)
    else:
        defects.extend(_provenance_defects(where, document.get("provenance"),
                                           root, case, profile, design_cache))
    reference = document.get("reference")
    if not isinstance(reference, dict):
        defects.append("%s: does not name its reference engine identity; "
                       "unaccepted" % where)
    else:
        if reference.get("source") != source_name:
            defects.append("%s: names reference source %r, binding claims %r"
                           % (where, reference.get("source"), source_name))
        for pin, echo in (("commit", "commit"), ("build_sha256", "build_sha256")):
            if source.get(pin) and reference.get(echo) != source.get(pin):
                defects.append("%s: reference %s %r does not match the pinned "
                               "%s %r (substituted reference)" %
                               (where, echo, reference.get(echo), pin, source.get(pin)))
        tool = source.get("tool")
        if tool and not reference.get("tool_sha256"):
            defects.append("%s: does not pin the engine source hash (%s)"
                           % (where, tool))
        elif tool:
            tool_path = os.path.join(root, tool)
            if os.path.isfile(tool_path) and \
                    sha256_file(tool_path) != reference.get("tool_sha256"):
                defects.append("%s: reference engine %s changed since the "
                               "record" % (where, tool))
        generator = reference.get("generator")
        if generator:
            gen_path = os.path.join(root, generator)
            gen_sha = reference.get("generator_sha256")
            if not gen_sha:
                defects.append("%s: does not pin generator_sha256 for %s"
                               % (where, generator))
            elif os.path.isfile(gen_path) and sha256_file(gen_path) != gen_sha:
                defects.append("%s: reference generator %s changed since the "
                               "record" % (where, generator))

    # Per-clause independent checkpoint verification: refuse raw core.discovery
    # self-clones and require explicit clause_id, input_vector,
    # independent_reference_output == dut_output, comparison_verdict == "MATCH",
    # DUT record provenance binding, and cross-clause non-duplication.
    cp = document.get("clause_checkpoint")
    if not isinstance(cp, dict):
        if document.get("case") == "core.discovery" or case == "core.discovery":
            defects.append(
                "%s: raw core.discovery self-clone without per-clause "
                "clause_checkpoint comparison is rejected" % where
            )
        else:
            defects.append(
                "%s: missing per-clause clause_checkpoint object "
                "(input_vector, independent_reference_output, dut_output, "
                "comparison_verdict required)" % where
            )
    else:
        if document.get("record_kind") != "rva23_per_clause_independent_reference":
            defects.append(
                "%s: record_kind %r is not 'rva23_per_clause_independent_reference'"
                % (where, document.get("record_kind"))
            )
        cp_cid = cp.get("clause_id")
        if clause_id and cp_cid != clause_id:
            defects.append(
                "%s: clause_checkpoint.clause_id %r does not match clause %r"
                % (where, cp_cid, clause_id)
            )
        if clause_id and document.get("clause_id") not in (None, clause_id):
            defects.append(
                "%s: document clause_id %r does not match clause %r"
                % (where, document.get("clause_id"), clause_id)
            )
        cp_cname = cp.get("clause_name")
        if not isinstance(cp_cname, str) or not cp_cname.strip():
            defects.append("%s: clause_checkpoint missing non-empty clause_name" % where)
        elif clause_name and cp_cname != clause_name:
            defects.append(
                "%s: clause_checkpoint.clause_name %r does not match expected %r"
                % (where, cp_cname, clause_name)
            )
        inp = cp.get("input_vector")
        if not isinstance(inp, (dict, list)) or not inp:
            defects.append(
                "%s: clause_checkpoint missing non-empty input_vector" % where
            )
        elif cp.get("input_digest_sha256") and \
                cp.get("input_digest_sha256") != _canonical_json_sha256(inp):
            defects.append(
                "%s: clause_checkpoint.input_digest_sha256 does not match "
                "canonical SHA-256 of input_vector" % where
            )
        ref_out = cp.get("independent_reference_output")
        dut_out = cp.get("dut_output")
        if not isinstance(ref_out, (dict, list)) or not ref_out:
            defects.append(
                "%s: clause_checkpoint missing non-empty independent_reference_output"
                % where
            )
        if not isinstance(dut_out, (dict, list)) or not dut_out:
            defects.append(
                "%s: clause_checkpoint missing non-empty dut_output" % where
            )
        verdict_cmp = cp.get("comparison_verdict")
        if verdict_cmp != "MATCH":
            defects.append(
                "%s: clause_checkpoint.comparison_verdict is %r (expected 'MATCH')"
                % (where, verdict_cmp)
            )
        if isinstance(ref_out, (dict, list)) and isinstance(dut_out, (dict, list)) \
                and ref_out != dut_out:
            defects.append(
                "%s: clause_checkpoint independent_reference_output != dut_output "
                "(comparison mismatch)" % where
            )
        dut_rec_rel = cp.get("dut_record_path")
        dut_bin_sha = cp.get("dut_binary_sha256")
        if not isinstance(dut_rec_rel, str) or not dut_rec_rel.startswith("results/unit/"):
            defects.append(
                "%s: clause_checkpoint.dut_record_path %r must reference a "
                "recorded results/unit/ receipt" % (where, dut_rec_rel)
            )
        else:
            dut_rec_path = os.path.join(root, dut_rec_rel)
            if not os.path.isfile(dut_rec_path):
                defects.append(
                    "%s: clause_checkpoint.dut_record_path %s not found"
                    % (where, dut_rec_rel)
                )
            else:
                try:
                    dut_doc = load_json(dut_rec_path)
                    rec_bin_sha = (dut_doc.get("provenance") or {}).get("test_binary_sha256")
                    if not isinstance(dut_bin_sha, str) or len(dut_bin_sha) != 64:
                        defects.append(
                            "%s: clause_checkpoint.dut_binary_sha256 missing or invalid"
                            % where
                        )
                    elif rec_bin_sha and dut_bin_sha != rec_bin_sha:
                        defects.append(
                            "%s: clause_checkpoint.dut_binary_sha256 %s does not "
                            "match %s test_binary_sha256 %s"
                            % (where, dut_bin_sha, dut_rec_rel, rec_bin_sha)
                        )
                    prov_bin_sha = (document.get("provenance") or {}).get("test_binary_sha256")
                    if isinstance(dut_bin_sha, str) and prov_bin_sha and dut_bin_sha != prov_bin_sha:
                        defects.append(
                            "%s: clause_checkpoint.dut_binary_sha256 disagrees with "
                            "provenance.test_binary_sha256" % where
                        )
                except (OSError, ValueError) as exc:
                    defects.append(
                        "%s: clause_checkpoint.dut_record_path %s unreadable (%s)"
                        % (where, dut_rec_rel, exc)
                    )
        if clause_id and seen_records is not None:
            prior = seen_records.get(record_rel)
            if prior is not None and prior != clause_id:
                defects.append(
                    "%s: duplicate clause reference record reused across %s and %s "
                    "(distinct per-clause records required)"
                    % (where, prior, clause_id)
                )
            else:
                seen_records[record_rel] = clause_id
        if clause_id and seen_checkpoints is not None and isinstance(inp, (dict, list)) and inp:
            fp = _canonical_json_sha256({
                "input_vector": inp,
                "independent_reference_output": ref_out,
                "dut_output": dut_out,
            })
            prior_cp = seen_checkpoints.get(fp)
            if prior_cp is not None and prior_cp != clause_id:
                defects.append(
                    "%s: duplicate identical clause_checkpoint payload reused across "
                    "%s and %s" % (where, prior_cp, clause_id)
                )
            else:
                seen_checkpoints[fp] = clause_id
    return defects


# ---------------------------------------------------------------------------
# Gate
# ---------------------------------------------------------------------------

def evaluate(root: str) -> Dict[str, Any]:
    """Evaluate the ledger at `root`. Never raises for evidence problems:
    everything becomes a named defect or a named missing reason."""
    integrity: List[str] = []
    advert_defects: List[str] = []

    ledger_path = os.path.join(root, LEDGER)
    schema_path = os.path.join(root, SCHEMA)
    claim: Dict[str, Any] = {}
    try:
        ledger = load_json(ledger_path)
        claim = {
            "target": ledger.get("release_claim", {}).get("target"),
            "profile": ledger.get("release_claim", {}).get("profile"),
            "claimed": ledger.get("release_claim", {}).get("claimed"),
            "note": ledger.get("release_claim", {}).get("note", ""),
        }
    except (OSError, ValueError) as exc:
        return _invalid_report(["ledger %s unreadable: %s" % (LEDGER, exc)])
    try:
        schema = load_json(schema_path)
        for _, message in jsonschema_mini.validate(ledger, schema):
            integrity.append("ledger schema violation: %s" % message)
    except (OSError, ValueError) as exc:
        integrity.append("schema %s unreadable: %s" % (SCHEMA, exc))

    try:
        status = load_json(os.path.join(root, STATUS))
    except (OSError, ValueError) as exc:
        return _invalid_report(["status file unreadable: %s" % exc], claim)
    delivered = set(status.get("delivered_tasks", []))
    blocked = set(status.get("blocked_tasks", []))

    try:
        ladder_doc = load_json(os.path.join(root, LADDER))
    except (OSError, ValueError) as exc:
        return _invalid_report(["capability ladder unreadable: %s" % exc], claim)
    ladder_caps = {cap.get("name"): cap for cap in ladder_doc.get("capabilities", [])}

    try:
        registry = load_json(os.path.join(root, REGISTRY))
    except (OSError, ValueError) as exc:
        return _invalid_report(["unit registry unreadable: %s" % exc], claim)

    # --- claim identity -----------------------------------------------------
    claim = ledger.get("release_claim", {})
    target = claim.get("target")
    profile = claim.get("profile")
    if target not in TARGET_MODES:
        integrity.append("unknown release target %r (expected RVA23U64 or RVA23S64)"
                         % target)
        return _invalid_report(integrity, claim)
    if profile not in ("p0", "p1", "p2", "p3"):
        integrity.append("unknown claim profile %r" % profile)
        return _invalid_report(integrity, claim)

    # --- design identity -----------------------------------------------------
    # Recomputed from the current tree (tools/mosaic/build_identity.py). Every
    # recorded piece of evidence must still carry THIS identity for its own
    # profile, or it was taken on a different design and is named as stale.
    design_cache: Dict[str, Tuple[str, str]] = {}
    claim_design_status, claim_design_value = _design_identity(root, profile,
                                                               design_cache)
    if claim_design_status == "error":
        integrity.append("design identity unavailable for claim profile %s: %s"
                         % (profile, claim_design_value))

    # --- pinned reference sources ---------------------------------------------
    reference_sources = ledger.get("reference_sources") or {}
    for name in sorted(reference_sources):
        spec = reference_sources[name]
        if not isinstance(spec, dict) or not spec.get("class"):
            integrity.append("reference source %s does not declare its class "
                             "(independent vs self-replay)" % name)

    # --- same-build manifest ------------------------------------------------
    same_build_cfg = ledger.get("same_build", {})
    manifest_rel = same_build_cfg.get("manifest", "")
    manifest_path = os.path.join(root, manifest_rel)
    manifest: Dict[str, Any] = {}
    if not manifest_rel or not os.path.isfile(manifest_path):
        integrity.append("same-build manifest %s not found" % manifest_rel)
    else:
        try:
            manifest = load_json(manifest_path)
        except (OSError, ValueError) as exc:
            integrity.append("same-build manifest %s unreadable: %s" % (manifest_rel, exc))
        else:
            if manifest.get("profile") != profile:
                integrity.append("same-build manifest %s is for profile %r, claim is %r"
                                 % (manifest_rel, manifest.get("profile"), profile))
            required_modes = TARGET_MODES[target]
            modes = manifest.get("privilege_modes") or []
            lacking = [mode for mode in required_modes if mode not in modes]
            if lacking:
                integrity.append("same-build manifest privilege_modes lack %s needed by %s"
                                 % (",".join(lacking), target))
            if same_build_cfg.get("recheck_input_hashes", False):
                for rel, recorded in sorted((manifest.get("input_hashes") or {}).items()):
                    # Delivery bookkeeping is deliberately recorded after a build
                    # (the integration lead closes packages against an existing
                    # build), and the advertisement the discovery leg consumes is
                    # already frozen inside the manifest itself. Re-hashing those
                    # two would make every honest post-build record look stale, so
                    # the same-build recheck covers the physical config inputs.
                    if (rel.startswith("config/status/")
                            or rel == "config/capability_ladder.json"):
                        continue
                    absolute = os.path.join(root, rel)
                    if not os.path.isfile(absolute):
                        integrity.append("same-build manifest stale: %s no longer exists" % rel)
                    elif sha256_file(absolute) != recorded:
                        integrity.append("same-build manifest stale: %s changed since the build"
                                         % rel)

    # --- ledger vs canonical denominator -------------------------------------
    bindings_by_id: Dict[str, Dict[str, Any]] = {}
    for entry in ledger.get("clauses", []):
        row_id = entry.get("id")
        if row_id in bindings_by_id:
            integrity.append("duplicate clause binding for %s" % row_id)
            continue
        bindings_by_id[row_id] = entry
    canonical_ids = {row["id"] for row in CANONICAL_ROWS}
    for row_id in sorted(set(bindings_by_id) - canonical_ids):
        integrity.append("unknown clause binding %s (canonical set is M01-M60)" % row_id)
    for row in CANONICAL_ROWS:
        if row["id"] not in bindings_by_id:
            integrity.append("canonical clause %s (%s) has no binding in the ledger"
                             % (row["id"], row["ladder"] or row["id"]))

    options_by_name: Dict[str, Dict[str, Any]] = {}
    for entry in ledger.get("options", []):
        name = entry.get("name")
        if name in options_by_name:
            integrity.append("duplicate option binding for %s" % name)
            continue
        options_by_name[name] = entry
    for name in sorted(set(options_by_name) - set(CANONICAL_OPTIONS)):
        integrity.append("unknown option %s (not a ratified RVA23 option)" % name)
    for name in sorted(set(CANONICAL_OPTIONS) - set(options_by_name)):
        integrity.append("canonical option %s missing from the ledger" % name)
    for name, spec in CANONICAL_OPTIONS.items():
        if options_by_name.get(name, {}).get("selection") != "selected":
            continue
        for required in spec["requires"]:
            if options_by_name.get(required, {}).get("selection") != "selected":
                integrity.append(
                    "option %s is selected but its precondition %s is not (V-090)"
                    % (name, required))

    if integrity:
        return _invalid_report(integrity, claim)

    # --- advertisement cross-check -------------------------------------------
    advertised = manifest.get("advertised_capabilities") or []
    for token in advertised:
        if token not in ladder_caps:
            advert_defects.append(
                "advertised_capability_not_in_ladder: %s" % token)
    # The advertisement gate (tools/mosaic/config_check.py) publishes a
    # capability once its LADDER impl/verify tasks are delivered, so the
    # defect here must use the same set: a token whose ladder implementation
    # tasks are not all delivered must never appear in the manifest.
    for row in CANONICAL_ROWS:
        if row["ladder"] and row["ladder"] in advertised:
            cap = ladder_caps.get(row["ladder"]) or {}
            pending = sorted(set(cap.get("impl_tasks", [])) - delivered)
            if pending:
                advert_defects.append(
                    "advertised_without_clause_implementation: %s (clause %s, undelivered %s)"
                    % (row["ladder"], row["id"], ",".join(pending)))

    # --- per-clause evaluation ------------------------------------------------
    rows_report: List[Dict[str, Any]] = []
    seen_ref_records: Dict[str, str] = {}
    seen_checkpoints: Dict[str, str] = {}
    required_classes = TARGET_CLASSES[target]
    for row in CANONICAL_ROWS:
        in_scope = row["class"] in required_classes
        binding = bindings_by_id[row["id"]]
        impl, verify = row_owners(row, ladder_caps)
        missing: List[str] = []
        for owner in impl:
            if owner not in delivered:
                missing.append("impl owner %s not delivered" % owner)
            elif owner in blocked:
                missing.append("impl owner %s is recorded blocked" % owner)
        for owner in verify:
            if owner not in delivered:
                missing.append("verify owner %s not delivered" % owner)
            elif owner in blocked:
                missing.append("verify owner %s is recorded blocked" % owner)

        positives = binding.get("positive") or []
        if not positives:
            missing.append("positive: no case bound in the ledger")
        for positive in positives:
            missing.extend(check_positive_binding(root, registry, positive,
                                                  profile, design_cache))
        if positives and not any(_positive_profile(p) == profile
                                 for p in positives):
            missing.append("positive: no binding recorded at claim profile %s" % profile)

        negatives = binding.get("negative") or []
        if not negatives:
            missing.append("negative: no machine-readable negative evidence bound")
        for negative in negatives:
            missing.extend(check_negative_binding(root, registry, negative,
                                                  design_cache))

        # Software discovery = configuration leg AND an explicit observed
        # probe of the capability on the claim design. A functional PASS from
        # the clause's other evidence never substitutes for the probe.
        for discovery in row["discovery"]:
            missing.extend(check_discovery(manifest, root, discovery))
        probe = binding.get("discovery_probe")
        if probe is None:
            missing.append("discovery: no observed probe bound (a "
                           "provenance-bound MISA/CSR/device/extension probe "
                           "at the claim profile is owed); unaccepted")
        else:
            missing.extend(check_observed_probe(root, registry, probe, profile,
                                                design_cache))

        # Clause-level independent verification: a DUT-internal PASS never
        # closes a clause on its own; the independent leg is separate and
        # visible.
        independent = binding.get("independent") or []
        independent_missing: List[str] = []
        if not independent:
            independent_missing.append(
                "independent: no reference/oracle binding recorded "
                "(clause-level independent verification owed)")
        for reference in independent:
            independent_missing.extend(check_reference_binding(
                root, registry, reference, reference_sources, design_cache,
                clause_id=row["id"], clause_name=row["ladder"] or row["id"],
                seen_records=seen_ref_records, seen_checkpoints=seen_checkpoints))
        missing.extend(independent_missing)

        rows_report.append({
            "id": row["id"],
            "name": row["ladder"] or row["id"],
            "class": row["class"],
            "in_scope": in_scope,
            "impl_owners": impl,
            "verify_owners": verify,
            "accepted": in_scope and not missing,
            "missing": missing,
            "independent_missing": independent_missing,
            "evidence_note": binding.get("evidence_note", ""),
        })

    # --- per-option evaluation -------------------------------------------------
    options_report: List[Dict[str, Any]] = []
    for name in sorted(CANONICAL_OPTIONS):
        spec = CANONICAL_OPTIONS[name]
        entry = options_by_name[name]
        selected = entry.get("selection") == "selected"
        option = {
            "name": name,
            "category": spec["category"],
            "selection": entry.get("selection"),
            "accepted": False,
            "missing": [],
            "evidence_note": entry.get("evidence_note", ""),
        }
        if selected:
            impl, verify = option_owners(name)
            for owner in impl:
                if owner not in delivered:
                    option["missing"].append("impl owner %s not delivered" % owner)
            for owner in verify:
                if owner not in delivered:
                    option["missing"].append("verify owner %s not delivered" % owner)
            positives = entry.get("positive") or []
            if not positives:
                option["missing"].append("positive: no case bound in the ledger")
            for positive in positives:
                option["missing"].extend(check_positive_binding(root, registry,
                                                                positive,
                                                                profile, design_cache))
            if positives and not any(_positive_profile(p) == profile
                                     for p in positives):
                option["missing"].append("positive: no binding recorded at claim profile %s"
                                         % profile)
            negatives = entry.get("negative") or []
            if not negatives:
                option["missing"].append("negative: no machine-readable negative evidence bound")
            for negative in negatives:
                option["missing"].extend(check_negative_binding(root, registry,
                                                                negative, design_cache))
            discovery = entry.get("discovery")
            if discovery is None:
                option["missing"].append("discovery: no discovery binding for a selected option")
            else:
                option["missing"].extend(check_discovery(manifest, root, discovery))
            probe = entry.get("discovery_probe")
            if probe is None:
                option["missing"].append(
                    "discovery: no observed probe bound (a provenance-bound "
                    "MISA/CSR/device/extension probe at the claim profile "
                    "is owed); unaccepted")
            else:
                option["missing"].extend(check_observed_probe(
                    root, registry, probe, profile, design_cache))
            independent = entry.get("independent") or []
            if not independent:
                option["missing"].append(
                    "independent: no reference/oracle binding recorded "
                    "(clause-level independent verification owed)")
            for reference in independent:
                option["missing"].extend(check_reference_binding(
                    root, registry, reference, reference_sources, design_cache))
            option["accepted"] = not option["missing"]
        options_report.append(option)

    selected_options = [o for o in options_report if o["selection"] == "selected"]
    mandatory_rows = [r for r in rows_report if r["in_scope"]]
    accepted_rows = [r for r in mandatory_rows if r["accepted"]]
    accepted_options = [o for o in selected_options if o["accepted"]]

    claimed = bool(claim.get("claimed"))
    complete = (len(accepted_rows) == len(mandatory_rows)
                and len(accepted_options) == len(selected_options)
                and not advert_defects)
    if not claimed:
        verdict, exit_code = "NO_RELEASE_CLAIM", 0
    elif complete:
        verdict, exit_code = "RELEASE_CLAIM_ACCEPTED", 0
    else:
        verdict, exit_code = "CLAIM_INCOMPLETE", 1

    return {
        "tool": "tools/check_rva23_acceptance.py",
        "schema_version": 1,
        "mode": "gate",
        "verdict": verdict,
        "exit_code": exit_code,
        "claim": {
            "target": target,
            "profile": profile,
            "claimed": claimed,
            "note": claim.get("note", ""),
            "required_classes": list(required_classes),
        },
        "same_build": {
            "manifest": manifest_rel,
            "profile_matches": manifest.get("profile") == profile if manifest else False,
            "input_hashes_rechecked": len(manifest.get("input_hashes") or {})
            if same_build_cfg.get("recheck_input_hashes") else 0,
            "advertised_capabilities": advertised,
            "design_build_id": claim_design_value if claim_design_status == "ok" else None,
            "design_build_id_error": (claim_design_value
                                      if claim_design_status == "error" else None),
            "ok": not any("same-build" in item or "manifest" in item
                          or "design identity" in item for item in integrity),
        },
        "counts": {
            "mandatory_total": len(mandatory_rows),
            "mandatory_accepted": len(accepted_rows),
            "mandatory_missing": len(mandatory_rows) - len(accepted_rows),
            "options_total": len(options_report),
            "options_selected": len(selected_options),
            "options_accepted": len(accepted_options),
            "options_deferred": len(options_report) - len(selected_options),
            "integrity_defects": len(integrity),
            "advertisement_defects": len(advert_defects),
        },
        "integrity_defects": integrity,
        "advertisement_defects": advert_defects,
        "rows": rows_report,
        "options": options_report,
    }


def _invalid_report(defects: List[str], claim: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    return {
        "tool": "tools/check_rva23_acceptance.py",
        "schema_version": 1,
        "mode": "gate",
        "verdict": "LEDGER_INVALID",
        "exit_code": 2,
        "claim": claim or {},
        "same_build": {"ok": False},
        "counts": {
            "mandatory_total": len(CANONICAL_ROWS),
            "mandatory_accepted": 0,
            "mandatory_missing": len(CANONICAL_ROWS),
            "options_total": len(CANONICAL_OPTIONS),
            "options_selected": 0,
            "options_accepted": 0,
            "options_deferred": 0,
            "integrity_defects": len(defects),
            "advertisement_defects": 0,
        },
        "integrity_defects": defects,
        "advertisement_defects": [],
        "rows": [],
        "options": [],
    }


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

def render_text(report: Dict[str, Any], inventory: bool) -> str:
    lines: List[str] = []
    if inventory:
        lines.append("RVA23 ACCEPTANCE INVENTORY -- diagnostic only, NOT a release "
                     "acceptance verdict")
    else:
        lines.append("RVA23 ACCEPTANCE GATE")
    claim = report.get("claim") or {}
    lines.append("claim: target=%s profile=%s claimed=%s"
                 % (claim.get("target"), claim.get("profile"), claim.get("claimed")))
    same = report.get("same_build") or {}
    lines.append("same-build: manifest=%s profile_matches=%s input_hashes_rechecked=%s design_build_id=%s"
                 % (same.get("manifest"), same.get("profile_matches"),
                    same.get("input_hashes_rechecked"),
                    same.get("design_build_id") or "unavailable"))
    counts = report["counts"]
    lines.append("mandatory: %d/%d accepted (%d missing); options: %d selected, "
                 "%d accepted, %d deferred of %d"
                 % (counts["mandatory_accepted"], counts["mandatory_total"],
                    counts["mandatory_missing"], counts["options_selected"],
                    counts["options_accepted"], counts["options_deferred"],
                    counts["options_total"]))
    for defect in report.get("integrity_defects", []):
        lines.append("DEFECT: %s" % defect)
    for defect in report.get("advertisement_defects", []):
        lines.append("ADVERTISEMENT DEFECT: %s" % defect)
    if report.get("verdict") == "LEDGER_INVALID":
        lines.append("verdict: LEDGER_INVALID (exit 2) -- fix the ledger before any "
                     "verdict can be trusted")
        if inventory:
            lines.append("inventory is diagnostic only and no acceptance is implied")
        return "\n".join(lines)
    for row in report["rows"]:
        if not row["in_scope"]:
            continue
        if row["accepted"]:
            lines.append("  %-4s %-12s ACCEPTED" % (row["id"], row["name"]))
        else:
            lines.append("  %-4s %-12s MISSING:" % (row["id"], row["name"]))
            for reason in row["missing"]:
                lines.append("      - %s" % reason)
    for option in report["options"]:
        if option["selection"] != "selected":
            continue
        if option["accepted"]:
            lines.append("  OPT  %-12s ACCEPTED" % option["name"])
        else:
            lines.append("  OPT  %-12s MISSING:" % option["name"])
            for reason in option["missing"]:
                lines.append("      - %s" % reason)
    if inventory:
        lines.append("inventory complete -- diagnostic output only; NOT a release "
                     "acceptance verdict and no acceptance is implied")
        return "\n".join(lines)
    if report["verdict"] == "RELEASE_CLAIM_ACCEPTED":
        lines.append("verdict: RELEASE_CLAIM_ACCEPTED (exit 0)")
    elif report["verdict"] == "NO_RELEASE_CLAIM":
        lines.append("verdict: NO_RELEASE_CLAIM (exit 0) -- no claim is registered; "
                     "this is not an acceptance")
    else:
        lines.append("verdict: CLAIM_INCOMPLETE (exit 1) -- every missing obligation "
                     "is named above")
    return "\n".join(lines)


# ---------------------------------------------------------------------------
# Negative controls
# ---------------------------------------------------------------------------

class Sandbox:
    """A throwaway copy of every JSON input the gate reads. Directories that
    hold large non-JSON artifacts are reduced to their JSON files. The design
    identity is derived from the production RTL tree, the shared simulator
    sources and the generated RTL packages, so those are copied too (text
    only, small); test binaries are NOT copied -- the gate hashes a recorded
    binary only when it is still present, and a control that needs one writes
    a stand-in file whose digest the gate must then compare."""

    def __init__(self) -> None:
        self.root = tempfile.mkdtemp(prefix="mosaic-rva23-negative-")
        self._populate()

    def _populate(self) -> None:
        shutil.copytree(os.path.join(ROOT, "config"),
                        os.path.join(self.root, "config"))
        os.makedirs(os.path.join(self.root, "tests", "unit"))
        shutil.copy2(os.path.join(ROOT, REGISTRY),
                     os.path.join(self.root, REGISTRY))
        for subtree in ("unit", "controls", "reference"):
            source = os.path.join(ROOT, "results", subtree)
            target = os.path.join(self.root, "results", subtree)
            if not os.path.isdir(source):
                continue
            for current, _, files in os.walk(source):
                relative = os.path.relpath(current, source)
                destination = os.path.join(target, relative)
                os.makedirs(destination, exist_ok=True)
                for name in files:
                    if name.endswith(".json"):
                        shutil.copy2(os.path.join(current, name),
                                     os.path.join(destination, name))
        for rel_tool in ("tools/host_oracle.py", "scripts/gen_rva23_clause_reference.py"):
            src_tool = os.path.join(ROOT, rel_tool)
            if os.path.isfile(src_tool):
                dst_tool = os.path.join(self.root, rel_tool)
                os.makedirs(os.path.dirname(dst_tool), exist_ok=True)
                shutil.copy2(src_tool, dst_tool)
        for tree in ("rtl", "sim"):
            shutil.copytree(os.path.join(ROOT, tree),
                            os.path.join(self.root, tree))
        for profile in ("p0", "p1", "p2", "p3"):
            generated = os.path.join(ROOT, "build", profile, "rtl")
            if os.path.isdir(generated):
                shutil.copytree(generated,
                                os.path.join(self.root, "build", profile, "rtl"))
        manifest_rel = load_json(os.path.join(self.root, LEDGER))["same_build"]["manifest"]
        os.makedirs(os.path.dirname(os.path.join(self.root, manifest_rel)),
                    exist_ok=True)
        shutil.copy2(os.path.join(ROOT, manifest_rel),
                     os.path.join(self.root, manifest_rel))
        # The sandbox must start same-build CLEAN so a negative control's own
        # mutation is what gets caught: re-record the current hash of every
        # existing input, as if gen_manifest had just re-run for hashing. (The
        # real tree can legitimately be stale while a sibling session is
        # editing config; that is the real gate's job to report.)
        manifest_path = os.path.join(self.root, manifest_rel)
        manifest = load_json(manifest_path)
        for rel, recorded in sorted((manifest.get("input_hashes") or {}).items()):
            absolute = os.path.join(self.root, rel)
            if os.path.isfile(absolute):
                manifest["input_hashes"][rel] = sha256_file(absolute)
        with open(manifest_path, "w", encoding="utf-8") as handle:
            json.dump(manifest, handle, indent=1)

    def edit_json(self, relative: str, mutator) -> None:
        path = os.path.join(self.root, relative)
        document = load_json(path)
        mutator(document)
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(document, handle, indent=1)

    def ledger(self, mutator) -> None:
        self.edit_json(LEDGER, mutator)

    def write(self, relative: str, content: str) -> None:
        path = os.path.join(self.root, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(content)

    def cleanup(self) -> None:
        shutil.rmtree(self.root, ignore_errors=True)


def _write_selftest_control(sandbox: "Sandbox", per_entry_exit: bool = True,
                            aligned_exits: Optional[List[int]] = None,
                            source_prehash_drift: bool = False) -> str:
    """Write a fully-formed control record into the sandbox whose design
    identity is recomputed from the sandbox tree itself, so the ONLY defect is
    the one a control then mutates. `source_prehash_drift` records the
    pre-edit digest of rtl/core/backend/mosaic_alu.sv while the (post-edit) design
    identity still matches, isolating the source-drift check."""
    profile = "p1"
    source_rel = "rtl/core/backend/mosaic_alu.sv"
    source_path = os.path.join(sandbox.root, source_rel)
    pre_digest = sha256_file(source_path)
    if source_prehash_drift:
        with open(source_path, "a", encoding="utf-8") as handle:
            handle.write("\n// negative-control drift\n")
    record = {
        "case": "alu.boundaries",
        "profile": profile,
        "design_build_id": build_identity.design_build_id(sandbox.root, profile),
        "shipping_sha256": "a" * 64,
        "source_sha256": {source_rel: pre_digest},
        "controls": [
            {
                "label": "SELFTEST_A",
                "build_command": "verilator --cc --build "
                                 "-DMOSAIC_SELFTEST_SELFTEST_A -o case_a",
                "define_present": True,
                "binary_sha256": "b" * 64,
                "result": {
                    "verdict": "FAIL",
                    "first_mismatch": "MISMATCH SELFTEST_A: scalar-diel "
                                      "latency invariant mul route=fixed sweep=12",
                    "detail": "contract violated: SELFTEST_A intended defect",
                    "failed_checks": ["SELFTEST_A intended defect"],
                },
            },
            {
                "label": "SELFTEST_B",
                "build_command": "verilator --cc --build "
                                 "-DMOSAIC_SELFTEST_SELFTEST_B -o case_b",
                "define_present": True,
                "binary_sha256": "c" * 64,
                "result": {
                    "verdict": "FAIL",
                    "first_mismatch": "MISMATCH SELFTEST_B: unrelated defect",
                    "detail": "contract violated: SELFTEST_B intended defect",
                    "failed_checks": ["SELFTEST_B intended defect"],
                },
            },
        ],
    }
    if aligned_exits is not None:
        record["observed_mutant_exits"] = aligned_exits
    if per_entry_exit:
        for entry in record["controls"]:
            entry["observed_exit"] = 1
    rel = "results/controls/selftest_gate/summary.json"
    sandbox.write(rel, json.dumps(record, indent=1))
    return rel


def _bind_selftest_control(sandbox: "Sandbox", record_rel: str, control: str,
                           expect_failure: str) -> None:
    def mutate(document: Dict[str, Any]) -> None:
        for clause in document["clauses"]:
            if clause["id"] == "M38":
                clause["negative"] = [{
                    "kind": "control_record", "record": record_rel,
                    "control": control, "expect_failure": expect_failure}]

    sandbox.ledger(mutate)


def run_negative_controls() -> int:
    controls: List[Tuple[str, str, Any]] = []

    def unknown_clause(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["clauses"].append({
                "id": "M999", "positive": [], "negative": [], "evidence_note": ""})
        sandbox.ledger(mutate)
        return "unknown clause binding M999"

    def missing_clause(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["clauses"] = [c for c in document["clauses"] if c["id"] != "M60"]
        sandbox.ledger(mutate)
        return "canonical clause M60"

    def unknown_case(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M35" and clause["positive"]:
                    clause["positive"][0]["case"] = "core.not_a_case"
        sandbox.ledger(mutate)
        return "case core.not_a_case is not registered"

    def missing_positive_record(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["positive"] = [{"case": "alu.boundaries", "profile": "p3",
                                           "min_checks": 2}]
        sandbox.ledger(mutate)
        path = os.path.join(sandbox.root, UNIT_RESULTS, "alu.boundaries", "p3", "result.json")
        if os.path.isfile(path):
            os.unlink(path)
        return "positive: case alu.boundaries has no recorded result at p3"

    def vacuous_positive(sandbox: Sandbox) -> None:
        def mutate_registry(document: Dict[str, Any]) -> None:
            document["cases"]["rva23.negative_control_example"] = {
                "task": "I-001", "top": "mosaic_core_tb", "rtl": [],
                "cpp": ["sim/unit/tb_core.cpp"]}
        sandbox.edit_json(REGISTRY, mutate_registry)
        sandbox.write(
            "results/unit/rva23.negative_control_example/p3/result.json",
            json.dumps({
                "schema_version": 1, "case": "rva23.negative_control_example",
                "verdict": "PASS", "detail": "profile has no supervisor mode",
                "checks": 1, "failures": 0}, indent=1))

        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M38":
                    clause["positive"] = [{
                        "case": "rva23.negative_control_example", "profile": "p3",
                        "min_checks": 1}]
        sandbox.ledger(mutate)
        return "vacuous for this profile"

    def undelivered_impl_owner(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["delivered_tasks"] = [
                task for task in document["delivered_tasks"] if task != "I-012"]
        sandbox.edit_json(STATUS, mutate)
        return "impl owner I-012 not delivered"

    def stale_same_build(sandbox: Sandbox) -> None:
        path = os.path.join(sandbox.root, "config", "profiles", "p3.json")
        with open(path, "a", encoding="utf-8") as handle:
            handle.write("\n")
        return "same-build manifest stale: config/profiles/p3.json"

    def unknown_option(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["options"].append({"name": "Zvqdotq", "selection": "deferred"})
        sandbox.ledger(mutate)
        return "unknown option Zvqdotq"

    def unknown_target(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["release_claim"]["target"] = "RVA23 Secure"
        sandbox.ledger(mutate)
        return "unknown release target 'RVA23 Secure'"

    def missing_negative_record(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M25":
                    clause["negative"][0]["record"] = \
                        "results/controls/scalar_diel/p2/missing.json"
        sandbox.ledger(mutate)
        return "negative: control record results/controls/scalar_diel/p2/missing.json not found"

    def control_not_caught(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox)
        def mutate(document: Dict[str, Any]) -> None:
            document["controls"][0]["observed_exit"] = 0
        sandbox.edit_json(record_rel, mutate)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "control SELFTEST_A observed exit 0"

    def selected_option_without_evidence(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for option in document["options"]:
                if option["name"] == "Zvkng":
                    option["selection"] = "selected"
        sandbox.ledger(mutate)
        return "Zvkng: "

    def advertisement_defect(sandbox: Sandbox) -> None:
        def mutate_status(document: Dict[str, Any]) -> None:
            document["delivered_tasks"] = [
                task for task in document["delivered_tasks"] if task != "I-093"]
        sandbox.edit_json(STATUS, mutate_status)
        def mutate(document: Dict[str, Any]) -> None:
            if "Zba" not in document["advertised_capabilities"]:
                document["advertised_capabilities"].append("Zba")
        sandbox.edit_json("build/p3/manifest.json", mutate)
        return "advertised_without_clause_implementation: Zba"

    # --- provenance-bound positive evidence -----------------------------------

    def _stamp_unit_provenance(sandbox: Sandbox, design_build_id: str,
                               source_override: Optional[Dict[str, str]] = None,
                               binary_digest: str = "1" * 64) -> None:
        """Give results/unit/alu.boundaries/p1/result.json provenance that is
        correct except for the one field a control then corrupts."""
        registry = load_json(os.path.join(sandbox.root, REGISTRY))
        entry = registry["cases"]["alu.boundaries"]
        sources = build_identity.case_source_hashes(
            sandbox.root, entry, ["sim/common/sim_common.cpp"])
        if source_override:
            sources.update(source_override)

        def mutate(document: Dict[str, Any]) -> None:
            document["provenance"] = {
                "schema_version": 1,
                "tool": "tools/run_unit.py",
                "profile": "p1",
                "case": "alu.boundaries",
                "design_build_id": design_build_id,
                "source_sha256": sources,
                "test_binary_sha256": binary_digest,
                "build_command": "verilator --cc --build -o alu.boundaries",
                "observed_exit": 0,
            }
        sandbox.edit_json("results/unit/alu.boundaries/p1/result.json", mutate)

    def positive_acceptance_unauthorized(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["acceptance_authorization"] = {
                "authorized": False, "reason": "owning package retry stop"}
        sandbox.edit_json("results/unit/alu.boundaries/p1/result.json", mutate)
        return "acceptance run was not authorized"

    def positive_design_identity_mismatch(sandbox: Sandbox) -> None:
        _stamp_unit_provenance(sandbox, "0" * 64)
        return "is not the recomputed design identity"

    def positive_source_drift(sandbox: Sandbox) -> None:
        source_rel = "sim/unit/tb_alu.cpp"
        source_path = os.path.join(sandbox.root, source_rel)
        with open(source_path) as handle:
            pre_digest = hashlib.sha256(handle.read().encode("utf-8")).hexdigest()
        with open(source_path, "a", encoding="utf-8") as handle:
            handle.write("// negative-control drift\n")
        _stamp_unit_provenance(
            sandbox, build_identity.design_build_id(sandbox.root, "p1"),
            source_override={source_rel: pre_digest})
        return "recorded source sim/unit/tb_alu.cpp changed since the run"

    def positive_binary_mismatch(sandbox: Sandbox) -> None:
        binary = os.path.join(sandbox.root, "build", "p1", "unit",
                              "alu.boundaries", "alu.boundaries")
        os.makedirs(os.path.dirname(binary), exist_ok=True)
        with open(binary, "w") as handle:
            handle.write("stand-in binary; only its digest matters here\n")
        _stamp_unit_provenance(
            sandbox, build_identity.design_build_id(sandbox.root, "p1"))
        return "stale binary"

    def record_binding_without_profile(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M53":
                    clause["positive"][0].pop("profile", None)
        sandbox.ledger(mutate)
        # Shape stays schema-permissive; the gate names the missing profile on
        # the clause itself (no wholesale LEDGER_INVALID masking other rows).
        return "must name the profile the record"

    def record_binding_without_case(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M53":
                    clause["positive"][0].pop("case", None)
        sandbox.ledger(mutate)
        return "must name the registered case"

    # --- per-control negative evidence ----------------------------------------

    def control_index_exit_zero(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox, per_entry_exit=False,
                                             aligned_exits=[1, 1])
        path = os.path.join(sandbox.root, record_rel)
        record = load_json(path)
        record["observed_mutant_exits"] = [0, 1]
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle, indent=1)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "control SELFTEST_A observed exit 0"

    def control_index_exits_misaligned(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox, per_entry_exit=False,
                                             aligned_exits=[1])
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "not index-aligned with the controls list"

    def control_missing_observed_exit(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox, per_entry_exit=False)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "has no observed exit"

    def control_define_absent(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox)
        path = os.path.join(sandbox.root, record_rel)
        record = load_json(path)
        record["controls"][0]["build_command"] = \
            record["controls"][0]["build_command"].replace(
                "-DMOSAIC_SELFTEST_SELFTEST_A", "")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle, indent=1)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "absent -D"

    def control_same_binary(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox)
        path = os.path.join(sandbox.root, record_rel)
        record = load_json(path)
        record["controls"][0]["binary_sha256"] = record["shipping_sha256"]
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle, indent=1)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "same binary"

    def control_wrong_first_failure(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "vector-diel latency invariant vadd")
        return "does not match the expected defect"

    def control_design_identity_mismatch(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox)
        path = os.path.join(sandbox.root, record_rel)
        record = load_json(path)
        record["design_build_id"] = "0" * 64
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle, indent=1)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "is not the recomputed baseline design identity"

    def control_stale_source(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox, source_prehash_drift=True)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "changed since the control ran"

    # --- discovery -------------------------------------------------------------

    def control_exit_two(sandbox: Sandbox) -> None:
        record_rel = _write_selftest_control(sandbox)
        def mutate(document: Dict[str, Any]) -> None:
            document["controls"][0]["observed_exit"] = 2
        sandbox.edit_json(record_rel, mutate)
        _bind_selftest_control(sandbox, record_rel, "SELFTEST_A",
                               "scalar-diel latency invariant mul route=fixed sweep=12")
        return "the runner's catch convention is exit 1"

    def discovery_probe_wrong_profile(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["discovery_probe"] = {
                        "case": "core.act_dut", "profile": "p1",
                        "contains": ["MISA"]}
        sandbox.ledger(mutate)
        # claim profile is p3: a p1 probe is a different design
        return "software discovery must be same-build"

    def discovery_probe_evidence_missing(sandbox: Sandbox) -> None:
        # a fully provenance-bound p3 PASS whose recorded text never mentions
        # the probe: the discovery leg must still refuse it
        registry = load_json(os.path.join(sandbox.root, REGISTRY))
        entry = registry["cases"]["alu.boundaries"]
        sandbox.write("results/unit/alu.boundaries/p3/result.json", json.dumps({
            "schema_version": 1, "case": "alu.boundaries",
            "verdict": "PASS", "detail": "comparisons=352128",
            "checks": 1, "failures": 0,
            "provenance": {
                "schema_version": 1, "tool": "tools/run_unit.py",
                "profile": "p3", "case": "alu.boundaries",
                "design_build_id": build_identity.design_build_id(
                    sandbox.root, "p3"),
                "source_sha256": build_identity.case_source_hashes(
                    sandbox.root, entry, ["sim/common/sim_common.cpp"]),
                "test_binary_sha256": "d" * 64,
                "build_command": "verilator --cc --build -o alu.boundaries",
                "observed_exit": 0}}, indent=1))

        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["discovery_probe"] = {
                        "case": "alu.boundaries", "profile": "p3",
                        "contains": ["MISA I=1"]}
        sandbox.ledger(mutate)
        return "records no evidence containing"

    def discovery_not_advertised(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["advertised_capabilities"] = [
                token for token in document["advertised_capabilities"]
                if token != "I"]
        sandbox.edit_json("build/p3/manifest.json", mutate)
        return "capability I is not advertised"

    # --- independent reference --------------------------------------------------

    def independent_reference_absent(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "nemu_v004",
                        "record": "results/reference/absent/ref.json",
                        "case": "alu.boundaries", "profile": "p1"}]
        sandbox.ledger(mutate)
        return "reference record results/reference/absent/ref.json not found"

    def independent_self_replay(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            document["reference_sources"]["example_self_replay"] = {
                "class": "self_replay",
                "note": "Sail self-replay; not an independent oracle (EX-043)"}
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "example_self_replay",
                        "record": "results/reference/absent/ref.json"}]
        sandbox.ledger(mutate)
        return "not an independent reference"

    def independent_not_bindable(sandbox: Sandbox) -> None:
        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "nemu_rosetta",
                        "record": "results/reference/absent/ref.json"}]
        sandbox.ledger(mutate)
        return "must not silently substitute"

    def independent_design_identity_mismatch(sandbox: Sandbox) -> None:
        source = load_json(os.path.join(sandbox.root, LEDGER))["reference_sources"]["nemu_v004"]
        sandbox.write("results/reference/selftest/ref.json", json.dumps({
            "schema_version": 1,
            "case": "alu.boundaries", "profile": "p1",
            "verdict": "PASS", "failures": 0,
            "provenance": {
                "schema_version": 1, "tool": "tools/run_nemu_difftest.py",
                "profile": "p1", "case": "alu.boundaries",
                "design_build_id": "0" * 64,
                "source_sha256": {"sim/unit/tb_alu.cpp":
                                  build_identity.sha256_file(os.path.join(
                                      sandbox.root, "sim/unit/tb_alu.cpp"))},
                "test_binary_sha256": "1" * 64,
                "build_command": "verilator --cc --build -o alu.boundaries",
                "observed_exit": 0,
            },
            "reference": {"source": "nemu_v004",
                          "commit": source.get("commit"),
                          "build_sha256": source.get("build_sha256")},
        }, indent=1))

        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "nemu_v004",
                        "record": "results/reference/selftest/ref.json",
                        "case": "alu.boundaries", "profile": "p1"}]
        sandbox.ledger(mutate)
        return "is not the recomputed design identity"

    def _write_clean_clause_ref(sandbox: Sandbox, rel: str, clause_id: str,
                                clause_name: str, case: str = "rva23.v085_mandatory_isa_diel") -> Dict[str, Any]:
        registry = load_json(os.path.join(sandbox.root, REGISTRY))
        entry = registry["cases"][case]
        dut_rel = f"results/unit/{case}/p3/result.json"
        dut_doc = load_json(os.path.join(sandbox.root, dut_rel))
        dut_bin = dut_doc["provenance"]["test_binary_sha256"]
        inp = {"clause": clause_name, "x": "0x1234", "y": "0x5678"}
        ref_out = {"sum": "0x68ac", "ok": True}
        doc = {
            "schema_version": 2,
            "record_kind": "rva23_per_clause_independent_reference",
            "clause_id": clause_id,
            "clause_name": clause_name,
            "case": case,
            "profile": "p3",
            "verdict": "PASS",
            "checks": 2,
            "failures": 0,
            "clause_checkpoint": {
                "clause_id": clause_id,
                "clause_name": clause_name,
                "model_engine": "host_oracle_model:selftest",
                "input_vector": inp,
                "input_digest_sha256": _canonical_json_sha256(inp),
                "independent_reference_output": dict(ref_out),
                "dut_output": dict(ref_out),
                "comparison_verdict": "MATCH",
                "dut_record_path": dut_rel,
                "dut_binary_sha256": dut_bin,
            },
            "reference": {
                "source": "host_oracle_model",
                "tool": "tools/host_oracle.py",
                "tool_sha256": sha256_file(os.path.join(sandbox.root, "tools/host_oracle.py")),
                "generator": "scripts/gen_rva23_clause_reference.py",
                "generator_sha256": sha256_file(os.path.join(sandbox.root, "scripts/gen_rva23_clause_reference.py")),
            },
            "provenance": {
                "schema_version": 1,
                "tool": "scripts/gen_rva23_clause_reference.py",
                "profile": "p3",
                "case": case,
                "design_build_id": build_identity.design_build_id(sandbox.root, "p3"),
                "source_sha256": build_identity.case_source_hashes(
                    sandbox.root, entry, ["sim/common/sim_common.cpp"]),
                "test_binary_sha256": dut_bin,
                "build_command": "selftest",
                "observed_exit": 0,
            },
        }
        sandbox.write(rel, json.dumps(doc, indent=1))
        return doc

    def independent_missing_clause_checkpoint(sandbox: Sandbox) -> str:
        rel = "results/reference/selftest/missing_cp.json"
        doc = _write_clean_clause_ref(sandbox, rel, "M07", "Zba")
        del doc["clause_checkpoint"]
        sandbox.write(rel, json.dumps(doc, indent=1))

        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M07":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "host_oracle_model",
                        "record": rel, "case": "rva23.v085_mandatory_isa_diel",
                        "profile": "p3"}]
        sandbox.ledger(mutate)
        return "missing per-clause clause_checkpoint object"

    def independent_checkpoint_output_mismatch(sandbox: Sandbox) -> str:
        rel = "results/reference/selftest/mismatch_cp.json"
        doc = _write_clean_clause_ref(sandbox, rel, "M08", "Zbb")
        # Corrupt DUT output while forging comparison_verdict == "MATCH"
        doc["clause_checkpoint"]["dut_output"]["sum"] = "0xdead"
        doc["clause_checkpoint"]["comparison_verdict"] = "MATCH"
        sandbox.write(rel, json.dumps(doc, indent=1))

        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M08":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "host_oracle_model",
                        "record": rel, "case": "rva23.v085_mandatory_isa_diel",
                        "profile": "p3"}]
        sandbox.ledger(mutate)
        return "independent_reference_output != dut_output"

    def independent_raw_discovery_clone(sandbox: Sandbox) -> str:
        # Reproduce the exact old shortcut: copy core.discovery result.json and
        # bolt on a `reference` dict with NO per-clause checkpoint comparison.
        rel = "results/reference/selftest/raw_discovery_clone.json"
        disc_doc = load_json(os.path.join(sandbox.root, "results/unit/core.discovery/p3/result.json"))
        registry = load_json(os.path.join(sandbox.root, REGISTRY))
        entry = registry["cases"]["core.discovery"]
        disc_doc["provenance"]["design_build_id"] = build_identity.design_build_id(sandbox.root, "p3")
        disc_doc["provenance"]["source_sha256"] = build_identity.case_source_hashes(
            sandbox.root, entry, ["sim/common/sim_common.cpp"])
        disc_doc["reference"] = {
            "source": "host_oracle_model",
            "tool": "tools/host_oracle.py",
            "tool_sha256": sha256_file(os.path.join(sandbox.root, "tools/host_oracle.py")),
        }
        sandbox.write(rel, json.dumps(disc_doc, indent=1))

        def mutate(document: Dict[str, Any]) -> None:
            for clause in document["clauses"]:
                if clause["id"] == "M20":
                    clause["independent"] = [{
                        "kind": "reference_record", "source": "host_oracle_model",
                        "record": rel, "case": "core.discovery",
                        "profile": "p3"}]
        sandbox.ledger(mutate)
        return "raw core.discovery self-clone without per-clause"

    def independent_duplicate_clause_checkpoint(sandbox: Sandbox) -> str:
        # Bind M02 to M01's exact per-clause reference record -> must reject!
        def mutate(document: Dict[str, Any]) -> None:
            m01_ind = None
            for clause in document["clauses"]:
                if clause["id"] == "M01":
                    m01_ind = clause["independent"]
            for clause in document["clauses"]:
                if clause["id"] == "M02" and m01_ind:
                    clause["independent"] = list(m01_ind)
        sandbox.ledger(mutate)
        return "duplicate clause reference record reused across"

    controls = [
        ("unknown_clause_id", unknown_clause),
        ("missing_clause", missing_clause),
        ("unknown_case", unknown_case),
        ("missing_positive_record", missing_positive_record),
        ("vacuous_positive", vacuous_positive),
        ("undelivered_impl_owner", undelivered_impl_owner),
        ("stale_same_build", stale_same_build),
        ("unknown_option", unknown_option),
        ("unknown_target", unknown_target),
        ("missing_negative_record", missing_negative_record),
        ("control_not_caught", control_not_caught),
        ("selected_option_without_evidence", selected_option_without_evidence),
        ("advertisement_defect", advertisement_defect),
        ("positive_design_identity_mismatch", positive_design_identity_mismatch),
        ("positive_acceptance_unauthorized", positive_acceptance_unauthorized),
        ("positive_source_drift", positive_source_drift),
        ("positive_binary_mismatch", positive_binary_mismatch),
        ("record_binding_without_profile", record_binding_without_profile),
        ("record_binding_without_case", record_binding_without_case),
        ("control_index_exit_zero", control_index_exit_zero),
        ("control_index_exits_misaligned", control_index_exits_misaligned),
        ("control_missing_observed_exit", control_missing_observed_exit),
        ("control_define_absent", control_define_absent),
        ("control_same_binary", control_same_binary),
        ("control_wrong_first_failure", control_wrong_first_failure),
        ("control_design_identity_mismatch", control_design_identity_mismatch),
        ("control_stale_source", control_stale_source),
        ("control_exit_two", control_exit_two),
        ("discovery_not_advertised", discovery_not_advertised),
        ("discovery_probe_wrong_profile", discovery_probe_wrong_profile),
        ("discovery_probe_evidence_missing", discovery_probe_evidence_missing),
        ("independent_reference_absent", independent_reference_absent),
        ("independent_self_replay", independent_self_replay),
        ("independent_not_bindable", independent_not_bindable),
        ("independent_design_identity_mismatch", independent_design_identity_mismatch),
        ("independent_missing_clause_checkpoint", independent_missing_clause_checkpoint),
        ("independent_checkpoint_output_mismatch", independent_checkpoint_output_mismatch),
        ("independent_raw_discovery_clone", independent_raw_discovery_clone),
        ("independent_duplicate_clause_checkpoint", independent_duplicate_clause_checkpoint),
    ]

    failures: List[str] = []
    for name, control in controls:
        sandbox = Sandbox()
        try:
            expected = control(sandbox)
            report = evaluate(sandbox.root)
            haystack = "\n".join(
                report.get("integrity_defects", [])
                + report.get("advertisement_defects", [])
                + [reason for row in report.get("rows", []) for reason in row["missing"]]
                + ["%s: %s" % (option["name"], reason)
                   for option in report.get("options", [])
                   for reason in option["missing"]])
            if expected in haystack:
                print("  negative control %-34s caught: %s" % (name, expected))
            else:
                failures.append(name)
                print("  negative control %-34s MISSED (expected %r)" % (name, expected))
        except Exception as exc:  # a control that crashes is a missed control
            failures.append(name)
            print("  negative control %-34s ERROR: %s" % (name, exc))
        finally:
            sandbox.cleanup()

    print("negative controls: %d/%d caught" % (len(controls) - len(failures), len(controls)))
    return 1 if failures else 0


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def main() -> int:
    parser = argparse.ArgumentParser(
        description="Deterministic fail-closed RVA23U64/S64 acceptance gate "
                    "(see --inventory for the diagnostic mode).")
    parser.add_argument("--format", choices=("text", "json"), default="text",
                        help="report format (default text)")
    parser.add_argument("--report", metavar="PATH", default=None,
                        help="also write the machine-readable report here")
    parser.add_argument("--inventory", action="store_true",
                        help="diagnostic inventory of the clause denominator and "
                             "evidence bindings; never a release acceptance")
    parser.add_argument("--negative", action="store_true",
                        help="run the self-test negative controls and exit")
    parser.add_argument("--require-claim", action="store_true",
                        help="treat a ledger with claimed=false as incomplete "
                             "(exit 1) instead of NO_RELEASE_CLAIM")
    args = parser.parse_args()

    if args.negative:
        return run_negative_controls()

    report = evaluate(ROOT)
    if args.inventory:
        report["mode"] = "inventory"
        report["inventory_only"] = True
        report["exit_code"] = 2 if report["counts"]["integrity_defects"] else 0
    elif args.require_claim and report["verdict"] == "NO_RELEASE_CLAIM":
        report["verdict"] = "CLAIM_INCOMPLETE"
        report["exit_code"] = 1

    payload = json.dumps(report, indent=1)
    if args.report:
        os.makedirs(os.path.dirname(os.path.abspath(args.report)), exist_ok=True)
        with open(args.report, "w", encoding="utf-8") as handle:
            handle.write(payload + "\n")
    if args.format == "json":
        print(payload)
    else:
        print(render_text(report, inventory=args.inventory))
    return report["exit_code"]


if __name__ == "__main__":
    sys.exit(main())
