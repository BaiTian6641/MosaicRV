from pathlib import Path
import json
import subprocess
import sys
root = Path.cwd()
sys.path.insert(0, str(root / 'tools'))
from run_sail_difftest import CALIBRATION_EXPECTATION
records = []
for control in ['memory_byte', 'rd_value', 'pc', 'insn_bits', 'pc_after', 'csr_value', 'store_data']:
    output = root / 'results/controls/sail_reference' / control
    command = [sys.executable, 'tools/run_sail_difftest.py', '--profile', 'p3',
               '--elf', 'build/vector_fp_slide_reference.elf', '--case-id', 'nemu.vector_fp_slide',
               '--out-dir', str(output), '--calibrate', control]
    run = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(run.stdout, end='', flush=True)
    path = output / 'run.json'
    record = json.loads(path.read_text()) if path.exists() else {}
    expected = {CALIBRATION_EXPECTATION[control]}
    if control == 'csr_value': expected.add('CSR_MSTATUS_FIELD_MISMATCH')
    failures = record.get('failure_reasons', [])
    caught = run.returncode == 1 and record.get('verdict') == 'FAIL' and bool(failures) and failures[0].get('reason') in expected
    records.append({'control':control, 'command':command, 'observed_exit':run.returncode,
                    'record':str(path.relative_to(root)), 'caught':caught,
                    'failure_reasons':record.get('failure_reasons')})
summary = root / 'results/controls/sail_reference/summary.json'
summary.parent.mkdir(parents=True, exist_ok=True)
summary.write_text(json.dumps({'positive':'results/reference/sail_vector_fp_slide_after/run.json',
                              'controls':records,'all_caught':all(r['caught'] for r in records)},indent=2)+'\n')
print('PASS all7 Sail calibration controls' if all(r['caught'] for r in records) else 'FAIL Sail calibration controls')
sys.exit(0 if all(r['caught'] for r in records) else 1)
