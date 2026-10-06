from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'tools'))
import run_zfa_controls as controls

case = 'core.zicond_program'
entry = dict(controls.run_unit.load_registry()['cases'][case])
entry['_case_id'] = case
cells = [
    ('MOSAIC_ALU_MUTANT_6', 'rtl/core/mosaic_alu.sv',
     'retire 18 carries the ISA\'s value', 'Condition incorrectly truncates to32bits'),
    ('MOSAIC_CORE_MUTANT_ZICOND_FUNCT3', 'rtl/core/mosaic_core.sv',
     'czero.* with reserved funct3 0 takes exactly two traps', 'Reserved funct3 executes instead of trapping'),
]
output = Path(controls.REPO_ROOT) / 'results/controls/zicond_core'
output.mkdir(parents=True, exist_ok=True)
shipping = controls.run_cell(case, entry, [], 'p2', None, None, None)
records = [shipping]
if not shipping['accepted']:
    controls._write_summary(str(output), case, False, records)
    raise SystemExit('Shipping failure: ' + str(shipping.get('first_failed_check')))
for define, source, expected, defect in cells:
    assert controls._define_presence(define, source)['present'], define
    record = controls.run_cell(case, entry, [define], 'p2', expected, source, defect)
    record['different_binary'] = record.get('binary_sha256') != shipping['binary_sha256']
    record['accepted'] = record['accepted'] and record['different_binary']
    records.append(record)
    print(define, record['accepted'], record.get('first_failed_check'), flush=True)
controls._write_summary(str(output), case, all(r['accepted'] for r in records), records)
raise SystemExit(0 if all(r['accepted'] for r in records) else 1)
