from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import run_alu_controls as alu
import run_zfa_controls as controls

case = 'core.b_program'
entry = dict(controls.run_unit.load_registry()['cases'][case])
entry['_case_id'] = case
output = Path(controls.REPO_ROOT) / 'results/controls/bitmanip_core'
output.mkdir(parents=True, exist_ok=True)
shipping = controls.run_cell(case, entry, [], 'p3', None, None, None)
records = [shipping]
if not shipping['accepted']:
    controls._write_summary(str(output), case, False, records)
    raise SystemExit('Shipping failure: ' + str(shipping.get('first_failed_check')))
for define, defect, expected in alu.mutants_for(case):
    source = 'rtl/core/mosaic_core.sv' if define.startswith('MOSAIC_CORE_') else 'rtl/core/mosaic_alu.sv'
    assert controls._define_presence(define, source)['present'], define
    record = controls.run_cell(case, entry, [define], 'p3', expected, source, defect)
    record['different_binary'] = record.get('binary_sha256') != shipping['binary_sha256']
    record['accepted'] = record['accepted'] and record['different_binary']
    records.append(record)
    print(define, record['accepted'], record.get('first_failed_check'), flush=True)
controls._write_summary(str(output), case, all(r['accepted'] for r in records), records)
raise SystemExit(0 if all(r['accepted'] for r in records) else 1)
