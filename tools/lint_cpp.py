#!/usr/bin/env python3
"""Syntax-check project C++ against current, source-bound simulator headers.

Old generated headers are not interface evidence. A header is eligible only
when its producing case recorded the current configuration, generated RTL,
RTL/SV sources and RTL include files. Missing current headers are named skips,
not clean files; no simulator is built or executed by this tool.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys

from mosaic import build_identity
import run_unit

ROOT = Path(run_unit.REPO_ROOT)
HEADER_RE = re.compile(r'^\s*#\s*include\s*[<"](V[A-Za-z0-9_]*\.h)[>"]', re.MULTILINE)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile', default='p0')
    parser.add_argument('--cxx', default='c++')
    parser.add_argument('--verilator-root', required=True)
    parser.add_argument('files', nargs='+')
    args = parser.parse_args()
    registry = run_unit.load_registry()['cases']
    config = build_identity.config_inputs(str(ROOT), args.profile)
    generated = build_identity.generated_inputs(str(ROOT), args.profile)
    rtl_includes = {p: digest for p, digest in
                    build_identity.production_rtl(str(ROOT)).items()
                    if p.endswith(('.svh', '.vh'))}
    digests: dict[str, str] = {}
    candidates: list[Path] = []
    for case, entry in sorted(registry.items()):
        directory = ROOT / 'build' / args.profile / 'unit' / case
        try:
            identity = json.loads((directory / run_unit.BUILD_IDENTITY_FILE).read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            continue
        if (identity.get('case') != case or identity.get('profile') != args.profile
                or identity.get('config_inputs') != config
                or identity.get('generated_rtl') != generated):
            continue
        recorded_rtl = identity.get('production_rtl', {})
        if any(recorded_rtl.get(p) != digest for p, digest in rtl_includes.items()):
            continue
        recorded_sources = identity.get('source_sha256', {})
        current = True
        for source in entry.get('rtl', []) + entry.get('sv', []):
            if source not in digests:
                path = ROOT / source
                digests[source] = build_identity.sha256_file(str(path)) if path.is_file() else ''
            if not digests[source] or recorded_sources.get(source) != digests[source]:
                current = False
                break
        if current and (directory / 'obj_dir').is_dir():
            candidates.append(directory / 'obj_dir')

    base_includes = ['-I' + str(ROOT / 'build' / args.profile / 'sim'),
                     '-I' + str(ROOT / 'sim/common'),
                     '-I' + str(Path(args.verilator_root) / 'include')]
    header_dirs: dict[str, Path | None] = {}
    clean = 0
    skipped: list[str] = []
    for source in args.files:
        includes = list(base_includes)
        unavailable = []
        for header in dict.fromkeys(HEADER_RE.findall((ROOT / source).read_text())):
            if header not in header_dirs:
                header_dirs[header] = next((d for d in candidates if (d / header).is_file()), None)
                if header_dirs[header] is not None:
                    print('lint-cpp: %s => %s' % (header, header_dirs[header].relative_to(ROOT)), flush=True)
            directory = header_dirs[header]
            if directory is None:
                unavailable.append(header)
            elif '-I' + str(directory) not in includes:
                includes.append('-I' + str(directory))
        if unavailable:
            skipped.append(source)
            print('lint-cpp: SKIPPED %s: no current source-bound header(s): %s' %
                  (source, ', '.join(unavailable)), file=sys.stderr)
            continue
        command = shlex.split(args.cxx) + ['-std=c++17', '-fsyntax-only',
                                          '-Wall', '-Wextra', '-Wshadow']
        command += includes + [source]
        result = subprocess.run(command, cwd=ROOT)
        if result.returncode:
            return result.returncode
        clean += 1
    print('lint-cpp: %d file(s) checked' % clean)
    if skipped:
        print('lint-cpp: %d file(s) SKIPPED; build their current cases before claiming a complete gate' %
              len(skipped), file=sys.stderr)
    return 0


if __name__ == '__main__':
    sys.exit(main())
