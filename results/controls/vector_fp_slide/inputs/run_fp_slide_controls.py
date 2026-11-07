from pathlib import Path
import json
import shutil
import sys
sys.path.insert(0, str(Path.cwd() / 'tools'))
import run_zfa_controls as controls
import run_unit
root = Path.cwd()
registry = run_unit.load_registry()['cases']
specifications = {
    'rvv.fp_flags_reduction': [
        ('MOSAIC_VEC_FP_MUTANT_SLIDE_SOURCE_CURRENT', 'rtl/core/mosaic_vec_fp.sv', 'Neighbor source is replaced by the current element', 'fp-slide misc op7.vf'),
        ('MOSAIC_VEC_FP_MUTANT_SLIDE_SCALAR_AT_VSTART', 'rtl/core/mosaic_vec_fp.sv', 'Scalar is inserted at nonzero vstart instead of element0', 'fp-slide misc op7.vf'),
    ],
    'rvv.fp_core': [
        ('MOSAIC_CORE_MUTANT_VEC_SLIDE_GPR', 'rtl/core/mosaic_core.sv', 'FP slide reads the integer namespace and discards real f0', 'fp-slide-core sew32 cell0 element0'),
    ],
}
accepted = True
for case, mutants in specifications.items():
    output = root / 'results/controls/vector_fp_slide/controls' / case
    output.mkdir(parents=True, exist_ok=True)
    shipping = controls.run_cell(case, registry[case], [], 'p3', None, None, None)
    records = []
    if not shipping.get('accepted'):
        accepted = False
    else:
        for define, source, defect, expected in mutants:
            record = controls.run_cell(case, registry[case], [define], 'p3', expected, source, defect)
            record['different_binary'] = record.get('binary_sha256') != shipping.get('binary_sha256')
            record['accepted'] = bool(record.get('accepted') and record['different_binary'])
            records.append(record)
            accepted = accepted and record['accepted']
            print(case, define, record.get('observed_exit'), record.get('first_failed_check'), flush=True)
    manifest = {'schema_version': 1, 'case': case, 'profile': 'p3',
                'design_build_id': shipping['design_build_id'], 'source_sha256': shipping['source_sha256'],
                'shipping': shipping, 'controls': records,
                'all_controls_accepted': shipping.get('accepted', False) and all(r['accepted'] for r in records) and len(records) == len(mutants)}
    (output / 'summary.json').write_text(json.dumps(manifest, indent=2) + '\n')
    for record in [shipping] + records:
        source_output = root / 'results/controls/zfa_core' / case / ('out-' + record['label'])
        if source_output.exists():
            shutil.copytree(source_output, output / ('out-' + record['label']), dirs_exist_ok=True)
print('PASS all3 FP slide semantic controls' if accepted else 'FAIL FP slide semantic controls', flush=True)
sys.exit(0 if accepted else 1)
