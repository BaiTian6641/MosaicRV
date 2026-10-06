#!/usr/bin/env python3
"""Stamp the post-build manifest for the programs-v1 workload corpus.

    python3 stamp_build_manifest.py --generated <generated dir> [--out path]

Run by the `buildmanifest` rule of generated/Makefile after the 36 instance
ELFs are linked.  Reads generated/manifest.json (the record-time manifest) and
records, per instance, the SHA-256 of the linked ELF, of the generated source
and of the inputs/golden documents, plus the toolchain identity.  The result
is the build-time provenance half of the finite-36 denominator: the consumer
driver (sim/unit/tb_core_programs.cpp) re-hashes every file and refuses the
run on any missing, duplicate or stale instance.

This script never builds anything and never edits the record-time manifest;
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
                        help="the generated corpus directory (contains "
                             "manifest.json)")
    parser.add_argument("--out", default=None,
                        help="output path (default <generated>/build/"
                             "buildmanifest.json)")
    args = parser.parse_args(argv)

    generated = os.path.abspath(args.generated)
    manifest_path = os.path.join(generated, "manifest.json")
    if not os.path.exists(manifest_path):
        sys.stderr.write("stamp_build_manifest: no manifest at %s; run the "
                         "record flow first\n" % manifest_path)
        return 2
    with open(manifest_path) as handle:
        manifest = json.load(handle)

    instances = manifest["programs"]
    seen = set()
    entries = []
    for row in instances:
        key = (row["program"], row["input"])
        if key in seen:
            sys.stderr.write("stamp_build_manifest: duplicate instance %s.i%d"
                             % key)
            return 2
        seen.add(key)
        elf = os.path.join(generated, row["elf"])
        source = os.path.join(generated, row["source"])
        inputs = os.path.join(generated, row["inputs"])
        golden = os.path.join(generated, row["golden"])
        for label, path in (("elf", elf), ("source", source),
                            ("inputs", inputs), ("golden", golden)):
            if not os.path.exists(path):
                sys.stderr.write("stamp_build_manifest: missing %s %s\n"
                                 % (label, path))
                return 2
        entries.append({
            "program": row["program"],
            "input": row["input"],
            "elf": row["elf"],
            "elf_sha256": sha256_file(elf),
            "source": row["source"],
            "source_sha256": sha256_file(source),
            "inputs": row["inputs"],
            "inputs_sha256": sha256_file(inputs),
            "golden": row["golden"],
            "golden_sha256": sha256_file(golden),
            "sig": row["sig"],
            "work": row["work"],
        })

    document = {
        "schema_version": 1,
        "corpus": manifest["corpus"],
        "instance_count": len(entries),
        "toolchain": toolchain_identity(),
        "generated_by": "python3 tests/programs/prog/stamp_build_manifest.py",
        "entries": entries,
    }

    out = args.out or os.path.join(generated, "build", "buildmanifest.json")
    directory = os.path.dirname(out)
    if directory and not os.path.isdir(directory):
        os.makedirs(directory)
    with open(out, "w") as handle:
        handle.write(json.dumps(document, indent=2, sort_keys=True) + "\n")
    print("stamped %s (%d instance(s))" % (out, len(entries)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
