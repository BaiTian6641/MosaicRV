from pathlib import Path
import json
import subprocess
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import run_unit
from mosaic import build_identity

root = Path(run_unit.REPO_ROOT)
case = 'diel.scalar_core'
profile = 'p3'
entry = run_unit.load_registry()['cases'][case]
run_unit.enforce_acceptance_stop(case, entry)
description = build_identity.design_description(str(root), profile)
sources = build_identity.case_source_hashes(str(root), entry, run_unit.SHARED_CPP)
command = [sys.executable, 'tools/run_scalar_diel_controls.py', '--profile', profile]
result = subprocess.run(command, cwd=root, capture_output=True, text=True)
print(result.stdout, end='')
print(result.stderr, end='', file=sys.stderr)
build = root / 'build' / profile / 'scalar_diel_controls'
output = root / 'results/controls/scalar_diel' / profile
output.mkdir(parents=True, exist_ok=True)
(output / 'run.log').write_text(result.stdout + result.stderr)
if result.returncode:
    raise SystemExit(result.returncode)
record = json.loads((build / 'control_result.json').read_text())
record['design_build_id'] = build_identity.description_id(description)
record['source_sha256'] = sources
record['build_command'] = (build / record['mutant'] / 'build_command.txt').read_text().strip()
record['inputs_unchanged'] = (description == build_identity.design_description(str(root), profile)
                              and sources == build_identity.case_source_hashes(str(root), entry, run_unit.SHARED_CPP))
record['command'] = command
(output / 'summary.json').write_text(json.dumps(record, indent=1) + '\n')
if not record['inputs_unchanged'] or not record['caught']:
    raise SystemExit('Control unaccepted: source drift or intended timing failure absent')
