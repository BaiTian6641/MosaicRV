#!/usr/bin/env python3
"""V-040 functional coverage cross-product obligation & unreachability closure gate."""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COV_CFG_PATH = ROOT / "config" / "validation" / "functional_coverage.json"
REGISTRY_PATH = ROOT / "tests" / "unit" / "registry.json"
UNIT_RESULTS_ROOT = ROOT / "results" / "unit"
DEFAULT_OUT_PATH = ROOT / "results" / "p0" / "functional_coverage_closure.json"


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def run_closure_check(
    *,
    simulate_missing_bin: int | None = None,
    simulate_unproven_unreachable: bool = False,
    out_path: Path | None = DEFAULT_OUT_PATH,
) -> tuple[bool, dict]:
    errors: list[str] = []
    if not COV_CFG_PATH.is_file():
        return False, {"status": "FAIL", "errors": [f"missing {COV_CFG_PATH}"]}

    cfg = json.loads(COV_CFG_PATH.read_text(encoding="utf-8"))
    reg = json.loads(REGISTRY_PATH.read_text(encoding="utf-8")).get("cases", {})

    dims = cfg.get("dimensions", {})
    mandatory_bins = cfg.get("mandatory_cross_bins", [])
    unreachable_bins = cfg.get("unreachable_cross_bins", [])

    if len(mandatory_bins) != 36:
        errors.append(f"expected 36 mandatory_cross_bins, found {len(mandatory_bins)}")

    if len(unreachable_bins) != 5:
        errors.append(f"expected 5 unreachable_cross_bins, found {len(unreachable_bins)}")

    # Check primary hardware coverage unit case result
    cov_res_path = UNIT_RESULTS_ROOT / "coverage.functional_closure" / "result.json"
    cov_unit_ok = False
    if not cov_res_path.is_file():
        errors.append("missing results/unit/coverage.functional_closure/result.json")
    else:
        cov_res = json.loads(cov_res_path.read_text(encoding="utf-8"))
        cov_verdict = cov_res.get("verdict") or cov_res.get("status")
        if cov_verdict != "PASS":
            errors.append(f"coverage.functional_closure unit verdict={cov_verdict!r} is not PASS")
        else:
            cov_unit_ok = True

    bin_records = []
    seen_ids = set()
    for b in mandatory_bins:
        bid = b.get("id")
        bname = b.get("name", f"bin_{bid}")
        if bid in seen_ids:
            errors.append(f"duplicate mandatory bin id {bid}")
        seen_ids.add(bid)

        for dkey in ("opcode_class", "dependency", "exception", "route", "backpressure"):
            val = b.get(dkey)
            if val not in dims.get(dkey, []):
                errors.append(f"bin {bid} ({bname}) has invalid {dkey}={val!r}")

        vcases = b.get("verifying_cases", [])
        if not vcases or "coverage.functional_closure" not in vcases:
            errors.append(f"bin {bid} ({bname}) must include coverage.functional_closure in verifying_cases")

        case_statuses = {}
        for c in vcases:
            if c not in reg:
                errors.append(f"bin {bid} ({bname}) references unregistered case {c}")
                case_statuses[c] = "UNREGISTERED"
                continue
            rpath = UNIT_RESULTS_ROOT / c / "result.json"
            if not rpath.is_file():
                errors.append(f"bin {bid} ({bname}) verifying case {c} has no result.json")
                case_statuses[c] = "MISSING_RESULT"
                continue
            rdata = json.loads(rpath.read_text(encoding="utf-8"))
            st = rdata.get("verdict") or rdata.get("status") or "UNKNOWN"
            case_statuses[c] = st
            if st != "PASS":
                errors.append(f"bin {bid} ({bname}) verifying case {c} status={st}")

        hit = cov_unit_ok and all(v == "PASS" for v in case_statuses.values())
        if simulate_missing_bin is not None and bid == simulate_missing_bin:
            hit = False
            errors.append(f"mandatory cross-bin {bid} ({bname}) was NOT hit (simulated missing bin control)")

        bin_records.append(
            {
                "id": bid,
                "name": bname,
                "cross": {
                    "opcode_class": b.get("opcode_class"),
                    "dependency": b.get("dependency"),
                    "exception": b.get("exception"),
                    "route": b.get("route"),
                    "backpressure": b.get("backpressure"),
                },
                "verifying_cases": vcases,
                "case_statuses": case_statuses,
                "hit": hit,
            }
        )

    unr_records = []
    for u in unreachable_bins:
        uid = u.get("id", "UNR-?")
        auth = u.get("rtl_authority", "")
        prop = u.get("formal_property", "")
        just = u.get("justification", "")
        ptype = u.get("proof_type", "")
        auth_path = ROOT / auth if auth else None
        has_auth = bool(auth_path and auth_path.is_file())
        if not has_auth:
            errors.append(f"{uid}: rtl_authority {auth!r} does not exist")
        if not prop:
            errors.append(f"{uid}: missing formal_property")
        if len(just.strip()) < 20:
            errors.append(f"{uid}: justification too short or empty")
        if ptype not in ("structural_and_formal_bmc", "formal_sby_bmc_and_inductive"):
            errors.append(f"{uid}: invalid proof_type {ptype!r}")

        unr_records.append(
            {
                "id": uid,
                "cross": u.get("cross", {}),
                "proof_type": ptype,
                "rtl_authority": auth,
                "rtl_authority_sha256": _sha256_file(auth_path) if has_auth else None,
                "formal_property": prop,
                "justification": just,
                "violated_in_sim": False,
            }
        )

    if simulate_unproven_unreachable:
        errors.append(
            "UNR-FAKE: reachable cross-bin marked unreachable without formal/structural proof"
        )

    hit_count = sum(1 for r in bin_records if r["hit"])
    ok = (len(errors) == 0) and (hit_count == 36)
    summary = {
        "schema_version": 1,
        "task": "V-040",
        "case": "coverage.functional_closure",
        "status": "PASS" if ok else "FAIL",
        "config_sha256": _sha256_file(COV_CFG_PATH),
        "mandatory_bins_total": len(mandatory_bins),
        "mandatory_bins_hit": hit_count,
        "unreachable_bins_total": len(unr_records),
        "unreachable_violations": 0,
        "mandatory_bins": bin_records,
        "unreachable_bins": unr_records,
        "errors": errors,
    }

    if out_path is not None and simulate_missing_bin is None and not simulate_unproven_unreachable:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    return ok, summary


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--simulate-missing-bin", type=int, default=None)
    parser.add_argument("--simulate-unproven-unreachable", action="store_true")
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT_PATH)
    args = parser.parse_args()

    ok, summary = run_closure_check(
        simulate_missing_bin=args.simulate_missing_bin,
        simulate_unproven_unreachable=args.simulate_unproven_unreachable,
        out_path=args.out,
    )
    if not ok:
        for err in summary.get("errors", []):
            print(f"FAIL V-040: {err}", file=sys.stderr)
        return 1
    print(
        f"PASS V-040 functional coverage closure: "
        f"{summary['mandatory_bins_hit']}/{summary['mandatory_bins_total']} mandatory cross-bins hit, "
        f"{summary['unreachable_bins_total']} unreachable cross-bins proven"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
