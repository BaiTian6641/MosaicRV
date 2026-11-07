"""Deterministic design-build identity for MosaicRV.

The RVA23 acceptance gate and the unit runner must agree on what "the same
build" means. A profile directory is not an identity: re-running the generator
after an RTL edit leaves the same path pointing at a different design, and a
test binary hash alone says nothing about which configuration produced it.
This module derives one deterministic identifier over exactly the inputs that
determine the produced hardware:

    design_build_id(root, profile) = sha256 over a canonical JSON description of

      1. the normalized configuration inputs for that profile:
         config/profiles/<p>.json, config/geometry/<p>.json,
         config/memory/<p>.json, config/pmu/<p>.json (when present), plus the
         shared feature inputs config/csr/*.json and config/capability/*.json,
         plus config/safety/lockstep.json and its declaration schema.
         Files are hashed from their PARSED form (sorted-key canonical dump), so
         whitespace-only edits cannot rotate the identity;
      2. the generated RTL packages for that profile (build/<p>/rtl/**), i.e.
         the generated projection of those inputs;
      3. the canonical production RTL snapshot: every file under rtl/, hashed
         raw, in sorted relpath order -- the inventory the Core cases compile.

config/status/implementation_status.json and config/capability_ladder.json are
delivery bookkeeping recorded after a build; they are deliberately NOT identity
inputs. Their advertisement-affecting projection is NOT silently excluded: the
acceptance gate cross-checks the manifest's advertised_capabilities against the
ladder and the delivered task set (tools/check_rva23_acceptance.py), so a
bookkeeping edit that changes what the design claims is still detected there.

Case-specific artifacts never enter the design identity: the test binary
digest, the exact build command and the per-case source hashes are recorded
SEPARATELY (tools/run_unit.py stamps them into result.provenance after an
observed build/run, and the gate rechecks them). A mutant run keeps the
baseline design identity; only its actual -D defines and its distinct test
binary differ, and the gate requires exactly that pair.
"""

from __future__ import annotations

import hashlib
import json
import os
import sys
from typing import Any, Dict, List

PROFILES = ("p0", "p1", "p2", "p3")


class BuildIdentityError(ValueError):
    """The design identity for a profile cannot be derived from this tree."""


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _canonical_config_hash(path: str) -> str:
    """Hash a JSON config from its parsed form: identity follows meaning, not
    formatting. A file that is not valid JSON is an input error, not a new
    design."""
    with open(path, "r", encoding="utf-8") as handle:
        document = json.load(handle)
    canonical = json.dumps(document, sort_keys=True, separators=(",", ":"),
                           ensure_ascii=False)
    return _sha256_bytes(canonical.encode("utf-8"))


def _hash_tree(base: str, predicate) -> Dict[str, str]:
    found: Dict[str, str] = {}
    if not os.path.isdir(base):
        return found
    for current, _, files in os.walk(base):
        for name in sorted(files):
            absolute = os.path.join(current, name)
            relative = os.path.relpath(absolute, base).replace(os.sep, "/")
            if predicate(relative):
                found[relative] = sha256_file(absolute)
    return {key: found[key] for key in sorted(found)}


def config_inputs(root: str, profile: str) -> Dict[str, str]:
    """Normalized configuration inputs for `profile`, as {relpath: sha256}."""
    cfg_prefix = "config"
    logical_profile = profile
    axis_cfg = os.path.join(root, "build", "execution_axis_inputs", profile, "config")
    axis_manifest = os.path.join(root, "build", profile, "manifest.json")
    if profile not in PROFILES:
        if os.path.isdir(axis_cfg) and os.path.isfile(axis_manifest):
            with open(axis_manifest, "r", encoding="utf-8") as handle:
                logical_profile = json.load(handle).get("profile", "")
            if logical_profile not in PROFILES:
                raise BuildIdentityError("unknown profile %r (expected one of %s)"
                                         % (profile, ", ".join(PROFILES)))
            cfg_prefix = os.path.join("build", "execution_axis_inputs", profile, "config")
        else:
            raise BuildIdentityError("unknown profile %r (expected one of %s)"
                                     % (profile, ", ".join(PROFILES)))
    inputs: Dict[str, str] = {}
    scoped = [
        os.path.join(cfg_prefix, "profiles", "%s.json" % logical_profile),
        os.path.join(cfg_prefix, "geometry", "%s.json" % logical_profile),
        os.path.join(cfg_prefix, "memory", "%s.json" % logical_profile),
        os.path.join(cfg_prefix, "pmu", "%s.json" % logical_profile),
        os.path.join("config", "safety", "lockstep.json"),
        os.path.join("config", "schema", "lockstep.schema.json"),
    ]
    for rel in scoped:
        path = os.path.join(root, rel)
        if os.path.isfile(path):
            inputs[rel] = _canonical_config_hash(path)
        elif (rel.endswith("profiles/%s.json" % logical_profile)
              or rel.endswith("lockstep.json")
              or rel.endswith("lockstep.schema.json")):
            raise BuildIdentityError("required design config %s not found" % rel)
    for directory in ("csr", "capability"):
        base = os.path.join(root, cfg_prefix, directory)
        rel_dir = os.path.join(cfg_prefix, directory)
        if not os.path.isdir(base):
            base = os.path.join(root, "config", directory)
            rel_dir = os.path.join("config", directory)
        for name in sorted(os.listdir(base)) if os.path.isdir(base) else []:
            path = os.path.join(base, name)
            rel = os.path.join(rel_dir, name)
            if os.path.isfile(path) and name.endswith(".json"):
                inputs[rel] = _canonical_config_hash(path)
    return {key: inputs[key] for key in sorted(inputs)}

def generated_inputs(root: str, profile: str) -> Dict[str, str]:
    """Generated RTL packages for `profile` (build/<p>/rtl/**), raw bytes."""
    base = os.path.join(root, "build", profile, "rtl")
    if not os.path.isdir(base):
        raise BuildIdentityError(
            "generated RTL packages for profile %s not found (build/%s/rtl); "
            "run the configuration generator before deriving a build identity"
            % (profile, profile))
    return _hash_tree(base, lambda rel: True)


def production_rtl(root: str) -> Dict[str, str]:
    """Canonical production RTL snapshot: every file under rtl/."""
    return _hash_tree(os.path.join(root, "rtl"), lambda rel: True)


def design_description(root: str, profile: str) -> Dict[str, Any]:
    """The canonical description the identifier is derived from."""
    return {
        "schema_version": 1,
        "profile": profile,
        "config_inputs": config_inputs(root, profile),
        "generated_rtl": generated_inputs(root, profile),
        "production_rtl": production_rtl(root),
    }


def description_id(description: Dict[str, Any]) -> str:
    """Digest of an already-derived description (shared with the runner)."""
    blob = json.dumps(description, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False)
    return _sha256_bytes(blob.encode("utf-8"))


def design_build_id(root: str, profile: str) -> str:
    """Deterministic identifier of the design `profile` projects onto."""
    return description_id(design_description(root, profile))


def case_source_files(entry: dict, extra: List[str] = ()) -> List[str]:
    """The source files a registry case compiles, in registry order. `extra`
    carries runner-added shared sources (tools/run_unit.py always links
    sim/common/sim_common.cpp)."""
    files: List[str] = []
    rtl = entry.get("rtl", [])
    packages = [p for p in rtl if os.path.basename(p) == "mosaic_pkg.sv"]
    rest = [p for p in rtl if p not in packages]
    for rel in (packages + rest + entry.get("sv", []) + entry.get("cpp", [])
                + list(extra)):
        if rel not in files:
            files.append(rel)
    return files


def case_source_hashes(root: str, entry: dict, extra: List[str] = ()) -> Dict[str, str]:
    """Per-case source hashes ({relpath: sha256}). A source that does not
    exist hashes to "" so a stamped record can never silently stand in for a
    file that was missing at run time."""
    sources = {}
    for rel in case_source_files(entry, extra):
        path = os.path.join(root, rel)
        sources[rel] = sha256_file(path) if os.path.isfile(path) else ""
    # Harness headers are compiler inputs too. Track the shared simulation
    # header tree conservatively; a command-line source digest alone would
    # reuse a stale binary after an inline helper or protocol type changes.
    for rel, digest in _hash_tree(
            os.path.join(root, "sim"),
            lambda rel: rel.endswith((".h", ".hpp", ".hh", ".hxx"))).items():
        sources["sim/" + rel] = digest
    return sources


def main() -> int:
    """Read-only CLI: print the design identity of one profile as JSON.

        python3 tools/mosaic/build_identity.py --profile p2 [--root PATH]

    Fails (nonzero exit, named reason) instead of inventing an identity when
    the profile or its generated RTL packages are absent.
    """
    import argparse

    default_root = os.path.dirname(os.path.dirname(os.path.dirname(
        os.path.abspath(__file__))))
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--profile", required=True, choices=list(PROFILES))
    parser.add_argument("--root", default=default_root)
    args = parser.parse_args()
    try:
        payload = design_description(args.root, args.profile)
    except (BuildIdentityError, OSError, ValueError) as exc:
        print("BUILD_IDENTITY_ERROR: %s" % exc, file=sys.stderr)
        return 1
    payload["design_build_id"] = description_id(payload)
    print(json.dumps(payload, indent=1, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
