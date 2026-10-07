#!/usr/bin/env python3
"""Throwaway invocation of the established source-bound canonical cell recorder."""
import json
from pathlib import Path
import shutil
import sys

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / 'tools'))
import run_unit
import run_zfa_controls as recorder
from mosaic import build_identity

case = 'rvv.integer_mask_permute'
profile = 'p3'
entry = run_unit.load_registry()['cases'][case]
out = root / 'results/controls/vector_wide_source/controls'
out.mkdir(parents=True, exist_ok=True)
shipping = recorder.run_cell(case, entry, [], profile, None, None, None)
summary = {'schema_version': 1, 'case': case, 'profile': profile,
           'design_build_id': shipping['design_build_id'],
           'source_sha256': shipping['source_sha256'],
           'shipping': shipping, 'shipping_sha256': shipping.get('binary_sha256'),
           'shipping_ok': shipping['accepted'], 'controls': []}
assert shipping['accepted'], shipping
for define, defect in (
    ('MOSAIC_VEC_ALU_MUTANT_WIDE_SOURCE_TRUNCATE', 'already-wide vs2 is truncated to SEW'),
    ('MOSAIC_VEC_ALU_MUTANT_WIDE_NARROW_SIGN', 'signed narrow operand is zero extended'),
    ('MOSAIC_VEC_ALU_MUTANT_WIDE_SOURCE_EEW_NARROW', 'VRF source2 reads use narrow EEW/EMUL')):
    cell = recorder.run_cell(case, entry, [define], profile, 'wide-source',
                             'rtl/core/mosaic_vec_alu.sv', defect)
    cell['different_binary'] = cell.get('binary_sha256') != shipping.get('binary_sha256')
    cell['accepted'] = bool(cell['accepted'] and cell['different_binary'])
    summary['controls'].append(cell)
    (out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(define, 'PASS' if cell['accepted'] else 'MISS', cell.get('first_failed_check'), flush=True)
source = root / 'results/controls/zfa_core' / case
for child in source.iterdir():
    if child.is_dir():
        shutil.copytree(child, out / child.name, dirs_exist_ok=True)
summary['all_controls_accepted'] = all(cell['accepted'] for cell in summary['controls'])
(out / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
assert summary['all_controls_accepted'], summary
print('PASS three real clean/distinct/exit1/first-semantic wide-source controls', flush=True)
