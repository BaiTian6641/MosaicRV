#!/usr/bin/env python3
"""Stamp the post-build manifest for the p0 finite corpora.

Template: tools/mosaic/p0_finite_support/stamp_build_manifest.py, emitted
verbatim by `python3 tools/host_oracle.py --record --p0-finite` to
<finite-dir>/../stamp_build_manifest.py, next to the generated Makefile.

    python3 stamp_build_manifest.py --generated <generated dir> [--out path]

Run by the `buildmanifest` rule of generated/Makefile after every finite
instance ELF is linked.  Reads the three record-time manifests
(directed/random/meta) and records, per instance, the SHA-256 of the linked
ELF and of its generated source, plus the toolchain identity.  The consumer
driver (sim/unit/tb_core_finite.cpp) re-hashes all of it and refuses the run
on any missing, duplicate or stale instance.

This script never builds anything and never edits the record-time manifests;
it only writes the single --out path (default <generated dir>/build/
buildmanifest.json), which lives with the build artifacts it describes.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys


def sha256_file(path: str) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def toolchain_identity() -> dict:
    cc = os.environ.get("CROSS", "riscv64-elf-") + "gcc"
    try:
        version = subprocess.run([cc, "--version"], capture_output=True,
                                 text=True, check=True).stdout.splitlines()[0]
    except (OSError, subprocess.CalledProcessError) as exc:
        raise SystemExit("stamp_build_manifest: cannot run %s: %s" % (cc, exc))
    return {"cc": cc, "version": version}


def main(argv: list) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--generated", required=True,
                        help="the generated corpus directory (contains the "
                             "suite manifests)")
    parser.add_argument("--out", default=None,
                        help="output path (default <generated>/build/"
                             "buildmanifest.json)")
    args = parser.parse_args(argv)

    generated = os.path.abspath(args.generated)
    entries = []
    seen = set()
    for suite in ("directed", "random", "meta"):
        manifest_path = os.path.join(generated, suite, "manifest.json")
        if not os.path.exists(manifest_path):
            raise SystemExit("stamp_build_manifest: no manifest at %s; run "
                             "the record flow" % manifest_path)
        with open(manifest_path) as handle:
            manifest = json.load(handle)
        for row in manifest["rows"]:
            case_id = row["case_id"]
            if case_id in seen:
                raise SystemExit("stamp_build_manifest: duplicate instance "
                                 "%s" % case_id)
            seen.add(case_id)
            elf_path = os.path.join(generated, row["elf"])
            source_path = os.path.join(generated, row["source"])
            if not os.path.exists(elf_path):
                raise SystemExit("stamp_build_manifest: %s was not built"
                                 % row["elf"])
            if not os.path.exists(source_path):
                raise SystemExit("stamp_build_manifest: missing source %s"
                                 % row["source"])
            source_hash = sha256_file(source_path)
            if source_hash != row["source_sha256"]:
                raise SystemExit(
                    "stamp_build_manifest: %s changed after the record "
                    "(stale source); rerun the record flow" % row["source"])
            entries.append({
                "case_id": case_id,
                "suite": suite,
                "elf": row["elf"],
                "elf_sha256": sha256_file(elf_path),
                "source": row["source"],
                "source_sha256": source_hash,
                "golden": row["golden"],
            })

    out = args.out or os.path.join(generated, "build", "buildmanifest.json")
    directory = os.path.dirname(out)
    if directory and not os.path.isdir(directory):
        os.makedirs(directory)
    document = {
        "schema_version": 1,
        "corpus": "p0-finite",
        "instance_count": len(entries),
        "entries": entries,
        "toolchain": toolchain_identity(),
    }
    with open(out, "w") as handle:
        handle.write(json.dumps(document, indent=1) + "\n")
    print("stamped %d instance hashes into %s" % (len(entries), out))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
